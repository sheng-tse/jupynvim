-- Requests and edits across the cells of a notebook (notebook mode).
--
-- A server that holds a notebook as cell documents (lsp/notebook.lua) knows
-- positions as (cell document, row in the cell); Neovim knows rows of the one
-- buffer. This module is the table of what that means for each request:
--
--   TR.methods[method] = { kind, split, join }
--
--   kind   "position"  a request about one place (params.position, or a
--                      range): hover, completion, definition, rename ...
--          "document"  a request about the whole document: one request per
--                      cell, answers merged in cell order (documentSymbol,
--                      semanticTokens, inlayHint over a range)
--          "resolve"   a request with no document of its own, made from an
--                      answer of an earlier one (completionItem/resolve,
--                      codeAction/resolve, inlayHint/resolve); the item's rows
--                      are those of that answer, read on its layout (a code
--                      action's stamp, the completion's cell start at the join)
--          "server"    a request the server makes (workspace/applyEdit,
--                      window/showDocument): `join(ctx, params)` returns the
--                      params Neovim's handler gets, and there is no `split`
--   split  fn(ctx, params) -> { { cell, params, method? } ... }: the requests
--          to send, one per cell the request concerns, with the cell's
--          document URI and cell rows. An empty list answers nil without
--          asking the server (a position on a markdown cell, an output row or
--          a separator, a notebook with no code cell).
--   join   fn(ctx, answers) -> result: `answers` is the list of
--          { cell, uri, params, result } of the parts that answered, in cell
--          order (`params` what the part sent);
--          the result is what a server that held the notebook as one
--          document would have answered, every cell position on the buffer's
--          rows. Neovim's own handler is called once with it. A join that
--          needs the answers of more requests first returns M.more(parts)
--          (parts as split's, each with a `key`): they are sent, and the join
--          is called again with the same answers and, third, the list
--          { cell, uri, key, result } of the parts that answered.
--
-- `ctx = { buf, layout, buffer_uri, version, cell_by_uri, uri_by_cell, ... }`
-- is made by TR.context for one request (the bridge adds `supports(method)`,
-- whether the server answers that method, and `edit_version(state, uri,
-- version)`, the buffer version a TextDocumentEdit of a cell gets, before a
-- join). Positions and
-- ranges name the buffer's rows, or a cell's rows (cell.start is the buffer
-- row of cell row 0); a name of a cell in an answer (a location, an edit, a
-- symbol) becomes the notebook's own URI, and one that names another file is
-- not touched. A cell that is not there (any more) in an answer is left out,
-- never mapped to another cell's rows.
--
-- Answers come from the decoder fresh and are changed in place.

local M = {}

local CV = require("jupynvim.lsp.codeview")
local NBP = require("jupynvim.lsp.notebook")
-- the field of an edit moved from a cell document onto the buffer's rows: the
-- edit is made against the cell's own text (lsp/edits.lua applies it as it is)
local ED = require("jupynvim.lsp.edits")
local CELL_EDIT = ED.CELL

local CELL_SCHEME = "vscode-notebook-cell:"
-- a character past every row end: LSP clamps it to the row's length
local LAST = 2147483647

local function is_cell_uri(uri)
  return type(uri) == "string" and uri:sub(1, #CELL_SCHEME) == CELL_SCHEME
end
M.is_cell_uri = is_cell_uri

local function copy(t)
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

local MORE = {}
function M.more(parts) return setmetatable({ parts = parts }, MORE) end
function M.is_more(r) return type(r) == "table" and getmetatable(r) == MORE end

-- ── the context of one request ──────────────────────────────────────────────

-- The cell a document URI names and the state of the notebook it belongs to:
-- the request's own notebook first, then any other notebook the same client
-- holds (a rename or a reference search can name those). Only a cell the
-- server was sent counts.
local function find(ctx, uri)
  local st = ctx.st
  if st.by_uri[uri] then
    local cell = ctx.idx.by_uri[uri]
    if cell then return cell, st end
    return nil
  end
  local other = ctx.jnv.cells[uri]
  if other and other ~= st and other.by_uri[uri] and not other.closed then
    local lay = CV.layout(other.buf)
    local cell = lay and NBP.cell_uris(lay, other.uri).by_uri[uri]
    if cell then return cell, other end
  end
  return nil
end

-- `jnv` is the bridge table of the client, `buf` the notebook buffer and `st`
-- the bridge state of (client, buf). nil when the buffer has no layout.
function M.context(jnv, buf, st, encoding)
  local lay = CV.layout(buf)
  if not lay then return nil end
  local idx = NBP.cell_uris(lay, st.uri)
  local ctx = {
    buf = buf, layout = lay, buffer_uri = st.uri, st = st, jnv = jnv, idx = idx,
    version = vim.lsp.util.buf_versions[buf], encoding = encoding or "utf-16",
  }
  ctx.find = function(uri) return find(ctx, uri) end
  ctx.uri_by_cell = setmetatable({}, { __index = function(_, cell) return idx.uris[cell.idx] end })
  ctx.cell_by_uri = setmetatable({}, { __index = function(_, uri) return (find(ctx, uri)) end })
  return ctx
end

-- ── positions, ranges, locations ────────────────────────────────────────────

-- The code cell that holds buffer position `pos` and the position in that
-- cell, or nil for a row that is no code row (markdown, a separator, an
-- output row).
function M.to_cell(layout, pos)
  if type(pos) ~= "table" or type(pos.line) ~= "number" then return nil end
  local cell = CV.cell_at(layout, pos.line)
  if not cell or cell.type ~= "code" then return nil end
  return cell, { line = pos.line - cell.start, character = pos.character }
end

local function pos_to_buffer(cell, pos)
  local n = cell.stop - cell.start
  local l = pos.line
  if l < 0 then return { line = cell.start, character = 0 } end
  if l >= n then return { line = cell.start + n - 1, character = LAST } end
  return { line = cell.start + l, character = pos.character }
end
M.pos_to_buffer = pos_to_buffer

-- The range of cell `cell`'s document on the buffer's rows. A position past
-- the cell's last row is the end of its last row.
function M.range_to_buffer(cell, range)
  return { start = pos_to_buffer(cell, range.start), ["end"] = pos_to_buffer(cell, range["end"]) }
end
local range_to_buffer = M.range_to_buffer

-- the same, back: a range on the buffer's rows as the cell's own
local function range_to_cell(cell, range)
  local base = cell.start
  local s, e = range.start, range["end"]
  return {
    start = { line = s.line - base, character = s.character },
    ["end"] = { line = e.line - base, character = e.character },
  }
end
M.range_to_cell = range_to_cell

local function valid_range(r)
  return type(r) == "table" and type(r.start) == "table" and type(r["end"]) == "table"
    and type(r.start.line) == "number" and type(r["end"].line) == "number"
end

-- A Location or LocationLink of the server on the buffer; nil when it names a
-- cell that is not there. A location in another file is returned as it is.
-- `origin` is the cell the request was about (a LocationLink's
-- originSelectionRange lies in it).
function M.location_to_buffer(ctx, loc, origin)
  if type(loc) ~= "table" then return nil end
  if loc.targetUri ~= nil then
    local out = loc
    local cell, nst = ctx.find(loc.targetUri)
    if cell then
      if valid_range(loc.targetRange) then loc.targetRange = range_to_buffer(cell, loc.targetRange) end
      if valid_range(loc.targetSelectionRange) then
        loc.targetSelectionRange = range_to_buffer(cell, loc.targetSelectionRange)
      end
      loc.targetUri = nst.uri
    elseif is_cell_uri(loc.targetUri) then
      return nil
    end
    if origin and valid_range(loc.originSelectionRange) then
      loc.originSelectionRange = range_to_buffer(origin, loc.originSelectionRange)
    end
    return out
  end
  if loc.uri ~= nil then
    local cell, nst = ctx.find(loc.uri)
    if cell then
      if valid_range(loc.range) then loc.range = range_to_buffer(cell, loc.range) end
      loc.uri = nst.uri
    elseif is_cell_uri(loc.uri) then
      return nil
    end
  end
  return loc
end
local location_to_buffer = M.location_to_buffer

-- Location | Location[] | LocationLink[] | nil
local function locations(ctx, result, origin)
  if type(result) ~= "table" then return result end
  if result.uri ~= nil or result.targetUri ~= nil then return location_to_buffer(ctx, result, origin) end
  local out, n = {}, 0
  for _, l in ipairs(result) do
    local m = location_to_buffer(ctx, l, origin)
    if m then
      n = n + 1
      out[n] = m
    end
  end
  return out
end

-- ── text edits and workspace edits ──────────────────────────────────────────

-- A TextEdit, AnnotatedTextEdit, SnippetTextEdit or InsertReplaceEdit of
-- `cell`'s document on the buffer's rows (changed in place), marked as made
-- against the cell's own text.
local function edit_to_buffer1(cell, e)
  if type(e) ~= "table" then return e end
  if valid_range(e.range) then e.range = range_to_buffer(cell, e.range) end
  if valid_range(e.insert) then e.insert = range_to_buffer(cell, e.insert) end
  if valid_range(e.replace) then e.replace = range_to_buffer(cell, e.replace) end
  e[CELL_EDIT] = true
  return e
end

local function edits_to_buffer(cell, edits)
  if type(edits) ~= "table" then return edits end
  for _, e in ipairs(edits) do edit_to_buffer1(cell, e) end
  return edits
end

-- the edit as the server made it (the way back): the cell's rows, and no
-- field of the plugin's
local function edit_to_cell1(cell, e)
  local out = copy(e)
  out[CELL_EDIT] = nil
  if valid_range(e.range) then out.range = range_to_cell(cell, e.range) end
  if valid_range(e.insert) then out.insert = range_to_cell(cell, e.insert) end
  if valid_range(e.replace) then out.replace = range_to_cell(cell, e.replace) end
  return out
end

-- The cells of `ctx`'s notebook named in `map` (uri -> value), in cell order:
-- { { cell, nst, value } ... } for the cells the client holds; `rest` gets the
-- keys that are no cell of it (another file, or a cell that is gone: dropped
-- by the caller when it is a cell URI).
local function by_cell_order(ctx, map)
  local cells, rest = {}, {}
  for uri, v in pairs(map) do
    local cell, nst = ctx.find(uri)
    if cell then
      cells[#cells + 1] = { cell = cell, nst = nst, value = v }
    else
      rest[uri] = v
    end
  end
  table.sort(cells, function(a, b)
    if a.nst ~= b.nst then return a.nst.uri < b.nst.uri end
    return a.cell.idx < b.cell.idx
  end)
  return cells, rest
end

-- A WorkspaceEdit of the server on the buffer: the edits of a cell become
-- edits of its notebook's URI (the edits of several cells of one notebook
-- are one list, in cell order), a TextDocumentEdit carries the buffer's
-- current version, an edit of a cell that is not there is dropped, and a file
-- operation or an edit of another file is not touched.
function M.edit_to_buffer(ctx, edit)
  if type(edit) ~= "table" then return edit end
  if type(edit.changes) == "table" then
    local cells, rest = by_cell_order(ctx, edit.changes)
    local out = {}
    for uri, edits in pairs(rest) do
      if not is_cell_uri(uri) then out[uri] = edits end
    end
    local lists = {}
    for _, c in ipairs(cells) do
      local list = out[c.nst.uri]
      if not list then
        list = {}
        out[c.nst.uri] = list
      end
      lists[list] = c.nst.buf
      for _, e in ipairs(c.value) do list[#list + 1] = edit_to_buffer1(c.cell, e) end
    end
    edit.changes = out
    -- (its rows are on the buffer now: stamped, for the moment Neovim applies them)
    for list, buf in pairs(lists) do ED.stamp(list, buf, ctx.encoding) end
  end
  if type(edit.documentChanges) == "table" then
    local out, at, bufs = {}, {}, {}
    for _, ch in ipairs(edit.documentChanges) do
      local td = type(ch) == "table" and ch.textDocument
      if type(td) == "table" and type(td.uri) == "string" then
        local cell, nst = ctx.find(td.uri)
        if cell then
          -- the buffer's version: the current one, or, when the context says (`ctx.edit_version`, set by the bridge
          -- for the answer or the server message), the one that makes Neovim refuse an edit the server computed
          -- on code that has changed since (the oldest of the cells' versions when several cells are joined)
          local ev = ctx.edit_version and ctx.edit_version(nst, td.uri, td.version) or vim.lsp.util.buf_versions[nst.buf]
          local tgt = at[nst.uri]
          if not tgt then
            tgt = {
              textDocument = { uri = nst.uri, version = ev },
              edits = {},
            }
            at[nst.uri] = tgt
            bufs[tgt] = nst.buf
            out[#out + 1] = tgt
          elseif ev < tgt.textDocument.version then
            tgt.textDocument.version = ev
          end
          for _, e in ipairs(type(ch.edits) == "table" and ch.edits or {}) do
            tgt.edits[#tgt.edits + 1] = edit_to_buffer1(cell, e)
          end
        elseif not is_cell_uri(td.uri) then
          out[#out + 1] = ch
        end
      else
        out[#out + 1] = ch
      end
    end
    edit.documentChanges = out
    -- (stamped as it is now, unless it is for code that is not the code now: it keeps its older version and Neovim
    -- refuses it)
    for tgt, buf in pairs(bufs) do
      if tgt.textDocument.version == vim.lsp.util.buf_versions[buf] then ED.stamp(tgt, buf, ctx.encoding) end
    end
  end
  return edit
end
local edit_to_buffer = M.edit_to_buffer

-- `ctx` with the cells of layout `lay` of the same buffer (the rows and the cell names as they were then); `ctx` itself
-- for no layout or the layout now
local function ctx_at(ctx, lay)
  if lay == nil or lay == ctx.layout then return ctx end
  return setmetatable({ layout = lay, idx = NBP.cell_uris(lay, ctx.buffer_uri) }, { __index = ctx })
end

-- The buffer's WorkspaceEdit `edit` as the cells' own (the way back, for the
-- edit an action brings to codeAction/resolve): each edit goes to the cell
-- that holds the start of its range, and an edit that starts on no code row
-- is dropped. The rows of the edit are the ones it was put on the buffer with
-- (each list or TextDocumentEdit the bridge stamped, ED.stamped_layout, else
-- `lay`, the layout of the action that holds it), never the rows now: output
-- rows drawn while the menu was open move the cells, not the edit. An empty
-- `changes` stays a map (a server reads `[]` as a list and refuses it).
local function edit_to_cells(ctx, edit, lay)
  if type(edit) ~= "table" then return edit end
  local out = copy(edit)
  local function split_edits(t, edits)
    local c = ctx_at(ctx, ED.stamped_layout(t, ctx.buf) or lay)
    local per = {}
    for _, e in ipairs(edits) do
      local cell = type(e) == "table" and valid_range(e.range) and M.to_cell(c.layout, e.range.start)
      local uri = cell and c.idx.uris[cell.idx]
      if uri and ctx.st.by_uri[uri] then
        local l = per[uri]
        if not l then
          l = { cell = cell, edits = {} }
          per[uri] = l
        end
        l.edits[#l.edits + 1] = edit_to_cell1(cell, e)
      end
    end
    return per
  end
  if type(edit.changes) == "table" then
    local changes = vim.empty_dict()
    for uri, edits in pairs(edit.changes) do
      if uri == ctx.buffer_uri then
        if type(edits) == "table" then
          for cu, l in pairs(split_edits(edits, edits)) do changes[cu] = l.edits end
        end
      else
        changes[uri] = edits
      end
    end
    out.changes = changes
  end
  if type(edit.documentChanges) == "table" then
    local list = {}
    for _, ch in ipairs(edit.documentChanges) do
      local td = type(ch) == "table" and ch.textDocument
      if type(td) == "table" and td.uri == ctx.buffer_uri then
        local per = split_edits(ch, type(ch.edits) == "table" and ch.edits or {})
        local uris = vim.tbl_keys(per)
        table.sort(uris, function(a, b) return per[a].cell.idx < per[b].cell.idx end)
        for _, cu in ipairs(uris) do
          local e = ctx.st.by_uri[cu]
          list[#list + 1] = { textDocument = { uri = cu, version = e and e.version }, edits = per[cu].edits }
        end
      else
        list[#list + 1] = ch
      end
    end
    out.documentChanges = list
  end
  return out
end

-- ── diagnostics a request carries ───────────────────────────────────────────

-- A diagnostic of the buffer (a codeAction's context) as the cell's own: nil
-- when its range does not start in `cell`.
local function diag_to_cell(ctx, cell, d)
  if type(d) ~= "table" or not valid_range(d.range) then return nil end
  local row = d.range.start.line
  if row < cell.start or row >= cell.stop then return nil end
  local out = copy(d)
  out.range = range_to_cell(cell, d.range)
  if type(d.relatedInformation) == "table" then
    local rel = {}
    for i, ri in ipairs(d.relatedInformation) do
      local loc = type(ri) == "table" and ri.location
      if type(loc) == "table" and loc.uri == ctx.buffer_uri and valid_range(loc.range) then
        local c = M.to_cell(ctx.layout, loc.range.start)
        local u = c and ctx.idx.uris[c.idx]
        if u then
          ri = copy(ri)
          ri.location = { uri = u, range = range_to_cell(c, loc.range) }
        end
      end
      rel[i] = ri
    end
    out.relatedInformation = rel
  end
  return out
end

-- a diagnostic of a cell on the buffer (an action's `diagnostics`), in place
local function diag_to_buffer(ctx, cell, d)
  if type(d) ~= "table" then return d end
  if valid_range(d.range) then d.range = range_to_buffer(cell, d.range) end
  if type(d.relatedInformation) == "table" then
    for _, ri in ipairs(d.relatedInformation) do
      local loc = type(ri) == "table" and ri.location
      if type(loc) == "table" then ri.location = location_to_buffer(ctx, loc, cell) or loc end
    end
  end
  return d
end

-- ── helpers for the split and join functions ────────────────────────────────

-- the params of a request about cell `cell`: a copy with the cell's document
local function cell_params(ctx, cell, params)
  local uri = ctx.idx.uris[cell.idx]
  if not ctx.st.by_uri[uri] then return nil, nil end
  local p = copy(params)
  local td = {}
  if type(params.textDocument) == "table" then
    for k, v in pairs(params.textDocument) do td[k] = v end
  end
  td.uri = uri
  p.textDocument = td
  return p, uri
end

local function position_split(ctx, params)
  local cell, cpos = M.to_cell(ctx.layout, params.position)
  if not cell then return {} end
  local p, uri = cell_params(ctx, cell, params)
  if not p then return {} end
  p.position = cpos
  return { { cell = cell, params = p, uri = uri } }
end

-- one part per sent code cell, in document order
local function document_split(ctx, params, method)
  local parts = {}
  for _, e in ipairs(ctx.st.sent) do
    local cell = ctx.idx.by_uri[e.uri]
    if cell then
      local p = cell_params(ctx, cell, params)
      if p then parts[#parts + 1] = { cell = cell, params = p, uri = e.uri, method = method } end
    end
  end
  return parts
end

-- `r` (a range of the buffer's rows) cut to `cell` and moved onto the cell's
-- own rows, or nil when it does not touch the cell (a range that ends at column
-- 0 of a row does not include that row)
local function clip_to_cell(cell, r)
  if not valid_range(r) then return nil end
  local r0, r1 = r.start.line, r["end"].line
  if r["end"].character == 0 and r1 > r0 then r1 = r1 - 1 end
  if cell.start > r1 or cell.stop <= r0 then return nil end
  local n = cell.stop - cell.start
  local s, e = r.start, r["end"]
  local sl, sc = 0, 0
  if s.line >= cell.start then sl, sc = s.line - cell.start, s.character end
  local el, ec = n - 1, LAST
  if e.line < cell.stop then el, ec = e.line - cell.start, e.character end
  return { start = { line = sl, character = sc }, ["end"] = { line = el, character = ec } }
end

-- one part per sent code cell that `params.range` touches, with the range cut
-- to the cell
local function range_split(ctx, params, method)
  local r = params.range
  if not valid_range(r) then return {} end
  local parts = {}
  for _, cell in ipairs(ctx.layout.cells) do
    if cell.type == "code" then
      local clipped = clip_to_cell(cell, r)
      if clipped then
        local p, uri = cell_params(ctx, cell, params)
        if p then
          p.range = clipped
          parts[#parts + 1] = { cell = cell, params = p, uri = uri, method = method }
        end
      end
    end
  end
  return parts
end

-- the results of `answers` that are tables, concatenated in cell order; nil
-- when no part gave a list
local function concat_lists(answers, each)
  local out, n, any = {}, 0, false
  for _, a in ipairs(answers) do
    if type(a.result) == "table" then
      any = true
      for _, v in ipairs(a.result) do
        local m = each(a, v)
        if m ~= nil then
          n = n + 1
          out[n] = m
        end
      end
    end
  end
  return any and out or nil
end

local function first_result(answers)
  local a = answers[1]
  return a, a and a.result
end

-- The rows of a cell, read from the buffer once per `rows` table.
local function cell_lines(ctx, rows)
  return function(cell)
    local r = rows[cell]
    if not r then
      r = vim.api.nvim_buf_get_lines(ctx.buf, cell.start, cell.stop, false)
      rows[cell] = r
    end
    return r
  end
end

-- the length of a row in the server's units (`enc`), and the byte offset of
-- column `c` of it (a column past the end is the end); an ASCII row needs no
-- conversion
local function row_units(line, enc)
  return line:find("[\128-\255]") and vim.str_utfindex(line, enc) or #line
end
local function row_byte(line, enc, c)
  if not line:find("[\128-\255]") then return math.min(c, #line) end
  return vim.str_byteindex(line, enc, c, false)
end

-- ── the methods ─────────────────────────────────────────────────────────────

local methods = {}
M.methods = methods

methods["textDocument/hover"] = {
  kind = "position",
  split = position_split,
  join = function(_, answers)
    local a, r = first_result(answers)
    if type(r) == "table" and valid_range(r.range) then r.range = range_to_buffer(a.cell, r.range) end
    return r
  end,
}

-- CompletionItem: textEdit (TextEdit or InsertReplaceEdit) and
-- additionalTextEdits; CompletionList.itemDefaults.editRange (a Range or
-- {insert, replace}).
local function completion_map(ctx, cell, r)
  local items = r.items or r
  if type(items) == "table" then
    local lists = {}
    for _, it in ipairs(items) do
      if type(it) == "table" then
        if type(it.textEdit) == "table" then edit_to_buffer1(cell, it.textEdit) end
        if type(it.additionalTextEdits) == "table" then
          edits_to_buffer(cell, it.additionalTextEdits)
          lists[#lists + 1] = it.additionalTextEdits
        end
      end
    end
    -- (Neovim applies an item's additionalTextEdits when the item is accepted, long after: stamped)
    if lists[1] ~= nil then ED.stamp_copies(lists, ctx.buf, ctx.encoding) end
  end
  local d = r.itemDefaults
  if type(d) == "table" and type(d.editRange) == "table" then
    local er = d.editRange
    if valid_range(er) then
      d.editRange = range_to_buffer(cell, er)
    else
      if valid_range(er.insert) then er.insert = range_to_buffer(cell, er.insert) end
      if valid_range(er.replace) then er.replace = range_to_buffer(cell, er.replace) end
    end
  end
  return r
end

methods["textDocument/completion"] = {
  kind = "position",
  split = function(ctx, params)
    local parts = position_split(ctx, params)
    local part = parts[1]
    if part then
      -- the cell completionItem/resolve maps with: the latest completion
      ctx.st.completion = { uri = part.uri, base = part.cell.start }
    end
    return parts
  end,
  join = function(ctx, answers)
    local a, r = first_result(answers)
    if type(r) ~= "table" then return r end
    -- (the items are put on the cell's rows as they are now, which outputs drawn while the request was out moved: an
    -- item sent back to completionItem/resolve is read from these)
    if a.cell and a.uri then ctx.st.completion = { uri = a.uri, base = a.cell.start } end
    return completion_map(ctx, a.cell, r)
  end,
}

-- The item as the server made it: edits on the cell's rows again. `base` is
-- the buffer row of the cell's row 0 that the item was made for.
local function item_to_cell(item, base)
  local out = copy(item)
  local function shift(r)
    if not valid_range(r) then return r end
    return {
      start = { line = r.start.line - base, character = r.start.character },
      ["end"] = { line = r["end"].line - base, character = r["end"].character },
    }
  end
  if type(item.textEdit) == "table" then
    local te = copy(item.textEdit)
    te.range, te.insert, te.replace = shift(te.range), shift(te.insert), shift(te.replace)
    te[CELL_EDIT] = nil
    out.textEdit = te
  end
  if type(item.additionalTextEdits) == "table" then
    local list = {}
    for i, e in ipairs(item.additionalTextEdits) do
      local c = copy(e)
      c.range = shift(c.range)
      c[CELL_EDIT] = nil
      list[i] = c
    end
    out.additionalTextEdits = list
  end
  return out
end

methods["completionItem/resolve"] = {
  kind = "resolve",
  split = function(ctx, params)
    local last = ctx.st.completion
    local cell = last and ctx.cell_by_uri[last.uri]
    if not last or not cell then return {} end
    return { { cell = cell, params = item_to_cell(params, last.base), uri = last.uri } }
  end,
  join = function(ctx, answers)
    local a, r = first_result(answers)
    if type(r) ~= "table" then return r end
    if type(r.textEdit) == "table" then edit_to_buffer1(a.cell, r.textEdit) end
    if type(r.additionalTextEdits) == "table" then
      edits_to_buffer(a.cell, r.additionalTextEdits)
      ED.stamp_copies({ r.additionalTextEdits }, ctx.buf, ctx.encoding)
    end
    return r
  end,
}

methods["textDocument/signatureHelp"] = {
  kind = "position",
  split = position_split,
  join = function(_, answers)
    local _, r = first_result(answers)
    return r
  end,
}

local function location_method()
  return {
    kind = "position",
    split = position_split,
    join = function(ctx, answers)
      local a, r = first_result(answers)
      return locations(ctx, r, a and a.cell)
    end,
  }
end
methods["textDocument/definition"] = location_method()
methods["textDocument/declaration"] = location_method()
methods["textDocument/typeDefinition"] = location_method()
methods["textDocument/implementation"] = location_method()
methods["textDocument/references"] = location_method()

-- ── answers that may be the notebook's ──────────────────────────────────────
--
-- An answer about one cell whose items carry no document name (a
-- DocumentHighlight, a DocumentSymbol) may hold the whole notebook's: a server
-- that runs the notebook as one program can answer with every item of every
-- cell, each range in the rows of its own cell and nothing naming which cell
-- that is (ty 0.0.104 does for documentHighlight and documentSymbol). Read as
-- the asked cell's own, those ranges land on other text of that cell. So
-- such an answer is placed by something that names the cells: the
-- documentSymbol join by the list's notebook order and definition requests
-- (below), the documentHighlight join by a references request at the same
-- place, whose Locations name each cell. An item that nothing places is shown
-- only where it is sure to be right. The answers of the other methods here
-- were measured per cell (hover's range, prepareRename, inlayHint, semantic
-- tokens, completion's edits).

local REFERENCES = "textDocument/references"

local function range_key(r)
  return r.start.line .. ":" .. tostring(r.start.character) .. "-" .. r["end"].line .. ":"
    .. tostring(r["end"].character)
end
M.range_key = range_key

-- The text of range `r` on the rows of `cell`, or nil when the range is not
-- on one row of the cell with both columns on that row.
local function range_text(lines, enc, cell, r)
  if r.start.line ~= r["end"].line or r.start.line < 0 then return nil end
  local line = lines(cell)[r.start.line + 1]
  local s, e = r.start.character, r["end"].character
  if not line or type(s) ~= "number" or type(e) ~= "number" or s < 0 or e < s or e > row_units(line, enc) then
    return nil
  end
  return line:sub(row_byte(line, enc, s) + 1, row_byte(line, enc, e))
end

-- the identifier at (or just before) cell position `pos`, nil when there is none
local function word_at(lines, enc, cell, pos)
  if type(pos) ~= "table" or type(pos.line) ~= "number" or type(pos.character) ~= "number" then return nil end
  local line = pos.line >= 0 and lines(cell)[pos.line + 1]
  if not line then return nil end
  local b = row_byte(line, enc, math.max(pos.character, 0))
  local s, e = b, b
  while s > 0 and line:sub(s, s):find("^[%w_\128-\255]") do s = s - 1 end
  while e < #line and line:sub(e + 1, e + 1):find("^[%w_\128-\255]") do e = e + 1 end
  if e == s then return nil end
  return line:sub(s + 1, e)
end

-- The highlights of the answer about `cell`, placed. With `refs` (the
-- references at the same place: Locations naming cells), the answer is the
-- cell's own when each range is a reference of that cell as many times as the
-- answer gives it; otherwise it is the notebook's, and the k-th highlight of a
-- range goes to the k-th cell, in notebook order, whose reference has that
-- range. A highlight no reference places (no references, or a range they do
-- not give) is kept only on the cell's own rows that hold the word at the
-- request's place, never on columns of other text. Each buffer range is
-- given once, with the kind the server gave it.
local function place_highlights(ctx, cell, list, word, refs, lines)
  local enc = ctx.encoding
  local by = {}
  if type(refs) == "table" then
    if refs.uri ~= nil then refs = { refs } end
    local locs = {}
    for _, l in ipairs(refs) do
      if type(l) == "table" and type(l.uri) == "string" and valid_range(l.range) then
        local c, nst = ctx.find(l.uri)
        if c and nst == ctx.st then locs[#locs + 1] = { cell = c, range = l.range } end
      end
    end
    table.sort(locs, function(x, y)
      if x.cell.idx ~= y.cell.idx then return x.cell.idx < y.cell.idx end
      local p, q = x.range.start, y.range.start
      if p.line ~= q.line then return p.line < q.line end
      return p.character < q.character
    end)
    for _, l in ipairs(locs) do
      local k = range_key(l.range)
      local cs = by[k]
      if not cs then cs = {}; by[k] = cs end
      cs[#cs + 1] = l.cell
    end
  end
  local count = {}
  for _, h in ipairs(list) do
    local k = range_key(h.range)
    count[k] = (count[k] or 0) + 1
  end
  local own = true
  for k, n in pairs(count) do
    local cs = by[k]
    if cs then
      local mine = 0
      for _, c in ipairs(cs) do
        if c == cell then mine = mine + 1 end
      end
      if n > mine then own = false end
    end
  end
  local out, used, seen = {}, {}, {}
  for _, h in ipairs(list) do
    local k = range_key(h.range)
    local cs, target = by[k], nil
    if cs then
      if own then
        target = cell
      else
        local u = (used[k] or 0) + 1
        if cs[u] then target, used[k] = cs[u], u end
      end
    end
    if not target and word and range_text(lines, enc, cell, h.range) == word then target = cell end
    if target and not seen[target.idx .. " " .. k] then
      seen[target.idx .. " " .. k] = true
      h.range = range_to_buffer(target, h.range)
      out[#out + 1] = h
    end
  end
  return out
end

-- Is the answer about `cell` its own for sure, with no request more: every
-- range holds the word at the request's place on the cell's rows, no range
-- twice, and no other code cell of the notebook has that word in its text
-- (an occurrence in another cell is written there)?
local function own_by_text(ctx, cell, list, word, lines)
  if not word then return false end
  local seen = {}
  for _, h in ipairs(list) do
    local k = range_key(h.range)
    if seen[k] or range_text(lines, ctx.encoding, cell, h.range) ~= word then return false end
    seen[k] = true
  end
  for _, e in ipairs(ctx.st.sent) do
    local c = ctx.idx.by_uri[e.uri]
    if c and c ~= cell then
      for _, line in ipairs(lines(c)) do
        if line:find(word, 1, true) then return false end
      end
    end
  end
  return true
end

methods["textDocument/documentHighlight"] = {
  kind = "position",
  split = position_split,
  join = function(ctx, answers, extra)
    local a, r = first_result(answers)
    if type(r) ~= "table" or not a or not a.cell then return r end
    local list = {}
    for _, h in ipairs(r) do
      if type(h) == "table" and valid_range(h.range) then list[#list + 1] = h end
    end
    if #list == 0 then return list end
    local cell = a.cell
    local pos = a.params and a.params.position
    local lines = cell_lines(ctx, {})
    local word = word_at(lines, ctx.encoding, cell, pos)
    if extra == nil then
      if own_by_text(ctx, cell, list, word, lines) then
        for _, h in ipairs(list) do h.range = range_to_buffer(cell, h.range) end
        return list
      end
      if type(pos) == "table" and ctx.supports and ctx.supports(REFERENCES) then
        return M.more({ { cell = cell, uri = a.uri, method = REFERENCES, key = "references",
          params = { textDocument = { uri = a.uri }, position = { line = pos.line, character = pos.character },
                     context = { includeDeclaration = true } } } })
      end
    end
    local refs
    for _, x in ipairs(extra or {}) do
      if x.key == "references" then refs = x.result end
    end
    return place_highlights(ctx, cell, list, word, refs, lines)
  end,
}

methods["textDocument/prepareRename"] = {
  kind = "position",
  split = position_split,
  join = function(_, answers)
    local a, r = first_result(answers)
    if type(r) ~= "table" then return r end
    if valid_range(r) then return range_to_buffer(a.cell, r) end
    if valid_range(r.range) then r.range = range_to_buffer(a.cell, r.range) end
    return r
  end,
}

methods["textDocument/rename"] = {
  kind = "position",
  split = position_split,
  join = function(ctx, answers)
    local _, r = first_result(answers)
    return edit_to_buffer(ctx, r)
  end,
}

-- A CodeAction or Command of the server: its edit and its diagnostics on the
-- buffer's rows.
local function action_to_buffer(ctx, cell, act)
  if type(act) ~= "table" then return act end
  if act.edit ~= nil then act.edit = edit_to_buffer(ctx, act.edit) end
  if cell and type(act.diagnostics) == "table" then
    for _, d in ipairs(act.diagnostics) do diag_to_buffer(ctx, cell, d) end
  end
  -- (Neovim sends the action back to codeAction/resolve when it is picked, maybe long after: the rows of its
  -- diagnostics are read on the layout of now, the stamp's)
  ED.stamp(act, ctx.buf, ctx.encoding)
  return act
end

methods["textDocument/codeAction"] = {
  kind = "position",
  split = function(ctx, params)
    local parts = range_split(ctx, params)
    local diags = type(params.context) == "table" and params.context.diagnostics
    for _, part in ipairs(parts) do
      local c = copy(params.context or {})
      local list = {}
      for _, d in ipairs(type(diags) == "table" and diags or {}) do
        local m = diag_to_cell(ctx, part.cell, d)
        if m then list[#list + 1] = m end
      end
      c.diagnostics = list
      part.params.context = c
    end
    return parts
  end,
  join = function(ctx, answers)
    return concat_lists(answers, function(a, act) return action_to_buffer(ctx, a.cell, act) end)
  end,
}

-- The action Neovim sends back is the one the join handed it (codeAction or a round of it), its rows those of the
-- layout it was stamped with (ED.stamped_layout); its cells are read on that layout, and the answer is placed on the
-- same cell as it is now.
methods["codeAction/resolve"] = {
  kind = "resolve",
  split = function(ctx, params)
    local p = copy(params)
    local lay = ED.stamped_layout(params, ctx.buf)
    local actx = ctx_at(ctx, lay)
    local cell
    if type(params.diagnostics) == "table" then
      local list = {}
      for _, d in ipairs(params.diagnostics) do
        local c = type(d) == "table" and valid_range(d.range) and M.to_cell(actx.layout, d.range.start)
        local m = c and diag_to_cell(actx, c, d)
        if m then
          list[#list + 1] = m
          cell = cell or ctx.idx.by_uri[actx.idx.uris[c.idx]] or c
        end
      end
      p.diagnostics = list
    end
    if params.edit ~= nil then p.edit = edit_to_cells(ctx, params.edit, lay) end
    return { { cell = cell, params = p } }
  end,
  join = function(ctx, answers)
    local a, r = first_result(answers)
    return action_to_buffer(ctx, a and a.cell, r)
  end,
}

-- DocumentSymbol (range, selectionRange, children) or SymbolInformation
-- (location) of a cell, on the buffer
local function symbol_to_buffer(ctx, cell, s)
  if type(s) ~= "table" then return nil end
  if s.location ~= nil then
    local loc = location_to_buffer(ctx, s.location, cell)
    if not loc then return nil end
    s.location = loc
    return s
  end
  if valid_range(s.range) then s.range = range_to_buffer(cell, s.range) end
  if valid_range(s.selectionRange) then s.selectionRange = range_to_buffer(cell, s.selectionRange) end
  if type(s.children) == "table" then
    local kids = {}
    for _, k in ipairs(s.children) do
      local m = symbol_to_buffer(ctx, cell, k)
      if m then kids[#kids + 1] = m end
    end
    s.children = kids
  end
  return s
end

-- The rows of the cells a join reads, each cell's fetched once, and whether
-- a DocumentSymbol reads as itself on them: its selection (the name's range)
-- lies in the cell and holds its name, and with `strict` its whole range is
-- made of rows and columns the cell has (an end past the end of a row cannot
-- be a range of this cell).
local function cell_reader(ctx)
  local rows, width = {}, {}
  local enc = ctx.encoding
  local lines = cell_lines(ctx, rows)
  -- the length of a row in the server's units
  local function units(cell, line, i)
    local w = width[cell]
    if not w then w = {}; width[cell] = w end
    local v = w[i]
    if v == nil then
      v = row_units(line, enc)
      w[i] = v
    end
    return v
  end
  local function fits(cell, r)
    local ls = lines(cell)
    for _, p in ipairs({ r.start, r["end"] }) do
      local line = p.line >= 0 and ls[p.line + 1]
      if not line or p.character > units(cell, line, p.line + 1) then return false end
    end
    return true
  end
  local function byte(line, c) return row_byte(line, enc, c) end
  return function(cell, s, strict)
    local r = valid_range(s.selectionRange) and s.selectionRange or s.range
    if not valid_range(r) or type(s.name) ~= "string" then return false end
    local ls = lines(cell)
    local row = r.start.line
    local line = row >= 0 and ls[row + 1]
    if not line then return false end
    if strict and (not fits(cell, r) or (valid_range(s.range) and not fits(cell, s.range))) then return false end
    if r["end"].line ~= row then return true end
    local text = line:sub(byte(line, r.start.character) + 1, byte(line, r["end"].character))
    return text ~= "" and (text == s.name or s.name:find(text, 1, true) ~= nil or text:find(s.name, 1, true) ~= nil)
  end
end

-- A server may answer a cell's documentSymbol with the symbols of the whole
-- notebook, each range in the rows of the cell that defines it and no word of
-- which cell that is (ty does: every cell's answer is the same list, in
-- notebook order). Taken as each cell's own, the list would repeat for every
-- cell, on rows its symbols are not on.
--
-- Two or more cells that answer the same list are a group. The list is the
-- own answer of each of them only when every symbol of it is a symbol of
-- every one of them (cells with the same definitions); otherwise it is the
-- notebook's, and each symbol is placed in the one cell that holds it:
--   1. the cells it can be in: its name at its selection, its whole range on
--      rows and columns the cell has;
--   2. the order: the list goes through the cells in order, and two symbols
--      of one cell never start at the same place, so of the symbols that
--      start at one place each is in a later cell than the one before it (a
--      name bound again at the same place in later cells, `df = ...` then
--      `df = df.dropna()`);
--   3. a symbol that still has two or more possible cells (its name at the
--      same place in another cell, used or bound there) is asked about: one
--      textDocument/definition at its place in each of those cells (the join
--      returns M.more and is called again with the answers), and a cell whose
--      answer does not name that very binding (a use names a binding
--      elsewhere) is not its cell.
-- Every symbol of the list is placed once. One that the answers still leave
-- between several cells (a server with no definitions) goes to the earliest
-- cell consistent with all the others; one whose name is in no cell (the
-- cell changed while the server answered) is left out. The cells are read
-- only along the order, so the work grows with the cells plus the symbols.

local DEFINITION = "textDocument/definition"

local function sym_sel(s)
  return valid_range(s.selectionRange) and s.selectionRange or s.range
end

-- where a symbol starts in its cell: two symbols of one cell never share it
local function place_key(s)
  local r = sym_sel(s)
  return r.start.line .. ":" .. r.start.character
end

local function same_range(a, b)
  return valid_range(a) and valid_range(b) and a.start.line == b.start.line
    and a.start.character == b.start.character and a["end"].line == b["end"].line
    and a["end"].character == b["end"].character
end

-- Does the answer to a definition request at the place of symbol `s` in the
-- cell of document `uri` name that very binding: a LocationLink whose
-- selection is the symbol's in that cell, or a Location there whose range is
-- the symbol's selection or its whole range (servers give either)?
local function names_binding(result, uri, s)
  if type(result) ~= "table" then return false end
  local list = (result.uri ~= nil or result.targetUri ~= nil) and { result } or result
  local sel = sym_sel(s)
  for _, l in ipairs(list) do
    if type(l) == "table" then
      if l.targetUri ~= nil then
        if l.targetUri == uri and same_range(l.targetSelectionRange, sel) then return true end
      elseif l.uri == uri and (same_range(l.range, sel) or same_range(l.range, s.range)) then
        return true
      end
    end
  end
  return false
end

-- For entries 1..n in order, `keys[k]` the place of entry k and `ok(k, j)`
-- whether it can be in group cell j (1..g): the earliest and the latest cell
-- each can have when the cells only go forward along the list and two
-- entries at one place are never in the same cell; nil when no placement
-- meets that. `ok` is asked only along the way: n + g times at most a pass.
local function order_bounds(n, g, keys, ok)
  local prev, nxt, seen = {}, {}, {}
  for k = 1, n do
    local p = seen[keys[k]]
    if p then prev[k] = p; nxt[p] = k end
    seen[keys[k]] = k
  end
  local first, last = {}, {}
  local lo = 1
  for k = 1, n do
    local j = lo
    if prev[k] and first[prev[k]] + 1 > j then j = first[prev[k]] + 1 end
    while j <= g and not ok(k, j) do j = j + 1 end
    if j > g then return nil end
    first[k], lo = j, j
  end
  local hi = g
  for k = n, 1, -1 do
    local j = hi
    if nxt[k] and last[nxt[k]] - 1 < j then j = last[nxt[k]] - 1 end
    while j >= 1 and not ok(k, j) do j = j - 1 end
    if j < 1 then return nil end
    last[k], hi = j, j
  end
  return first, last
end

-- The symbols of the list `group` shares, placed: a table group index ->
-- list of placed symbols; false when the list is each cell's own; or
-- M.more(...) with the definition requests that tell the cells apart.
-- `extra` is the list of those answers on the second call.
local function place_group(ctx, group, extra)
  local g = #group
  local reads = cell_reader(ctx)
  local E, K, n = {}, {}, 0
  for _, s in ipairs(group[1].result) do
    if type(s) == "table" and type(s.name) == "string" and valid_range(sym_sel(s)) then
      n = n + 1
      E[n], K[n] = s, place_key(s)
    end
  end
  local tables = n
  -- loose[k]: no cell holds the whole range of entry k, its selection alone
  -- counts; denied[(k, j)]: the server's answer says cell j is not k's
  local memo, loose, denied = {}, {}, {}
  local function text_ok(k, j)
    local key = (k - 1) * g + j
    local v = memo[key]
    if v == nil then
      v = reads(group[j].cell, E[k], not loose[k])
      memo[key] = v
    end
    return v
  end
  local function ok(k, j) return not denied[(k - 1) * g + j] and text_ok(k, j) end
  local function any_cell(k)
    for j = 1, g do
      if text_ok(k, j) then return true end
    end
    return false
  end
  local first, last = order_bounds(n, g, K, text_ok)
  if not first then
    -- an entry no cell holds as a whole (the server's range is wider than
    -- its cell) counts by its selection; one whose name is in no cell is
    -- left out
    local E2, K2, L2, m = {}, {}, {}, 0
    for k = 1, n do
      local keep = any_cell(k)
      if not keep then
        loose[k] = true
        for j = 1, g do memo[(k - 1) * g + j] = nil end
        keep = any_cell(k)
      end
      if keep then
        m = m + 1
        E2[m], K2[m], L2[m] = E[k], K[k], loose[k]
      end
    end
    -- the kept entries, numbered again (the memo goes with the old numbers)
    E, K, n, loose, memo = E2, K2, m, L2, {}
    first, last = order_bounds(n, g, K, text_ok)
  end
  local function qkey(j, k) return group[j].uri .. " " .. K[k] end
  -- what to ask: each possible cell of an entry the order leaves open (one
  -- request per cell and place); nothing when no order fits the list
  local asks, parts = {}, {}
  for k = 1, first and n or 0 do
    if first[k] ~= last[k] then
      for j = first[k], last[k] do
        local q = qkey(j, k)
        if not asks[q] and text_ok(k, j) then
          asks[q] = true
          local a, at = group[j], sym_sel(E[k]).start
          parts[#parts + 1] = { cell = a.cell, uri = a.uri, method = DEFINITION, key = q,
            params = { textDocument = { uri = a.uri }, position = { line = at.line, character = at.character } } }
        end
      end
    end
  end
  if #parts > 0 and extra == nil and ctx.supports and ctx.supports(DEFINITION) then
    return M.more(parts)
  end
  if extra then
    local said = {}
    for _, x in ipairs(extra) do
      if x.key then said[x.key] = { result = x.result } end
    end
    for k = 1, first and n or 0 do
      local open, kept = 0, 0
      for j = first[k], last[k] do
        local ans = said[qkey(j, k)]
        if ans and text_ok(k, j) then
          open = open + 1
          if names_binding(ans.result, group[j].uri, E[k]) then
            kept = kept + 1
          else
            denied[(k - 1) * g + j] = true
          end
        end
      end
      -- answers that leave the entry no cell tell nothing
      if open > 0 and kept == 0 then
        for j = 1, g do denied[(k - 1) * g + j] = nil end
      end
    end
  end
  -- each cell's own list: every entry is a symbol of every cell of the group
  if n == tables then
    local own, seen = true, {}
    for k = 1, n do
      if seen[K[k]] then own = false; break end
      seen[K[k]] = true
    end
    for k = 1, own and n or 0 do
      for j = 1, g do
        if not ok(k, j) then own = false; break end
      end
      if not own then break end
    end
    if own then return false end
  end
  local pick = order_bounds(n, g, K, ok)
  if not pick and next(denied) then pick = order_bounds(n, g, K, text_ok) end
  local placed, used = {}, {}
  for j = 1, g do placed[j] = {} end
  for k = 1, n do
    local j = pick and pick[k]
    if not j then
      -- answers that no placement in order fits: the first cell that can
      -- hold the entry and has none at its place yet (else the first that
      -- can hold it)
      local any
      for c = 1, g do
        if text_ok(k, c) then
          any = any or c
          if not used[c .. " " .. K[k]] then j = c; break end
        end
      end
      j = j or any or 1
    end
    used[j .. " " .. K[k]] = true
    local sym = symbol_to_buffer(ctx, group[j].cell, E[k])
    if sym then placed[j][#placed[j] + 1] = sym end
  end
  return placed
end

-- Are two lists of DocumentSymbol the same, value for value? What
-- vim.deep_equal answers, with ranges compared as their four numbers (a
-- notebook-wide answer is compared once per cell, so this is on the path).
local SYMBOL_RANGES = { range = true, selectionRange = true }
local function same_pos(p, q)
  return type(p) == "table" and type(q) == "table" and p.line == q.line and p.character == q.character
end
local function same_symbols(a, b)
  local n = #a
  if n ~= #b then return false end
  for i = 1, n do
    local x, y = a[i], b[i]
    if x ~= y then
      if type(x) ~= "table" or type(y) ~= "table" then return false end
      local keys = 0
      for k, v in pairs(x) do
        keys = keys + 1
        local w = y[k]
        if v ~= w then
          if SYMBOL_RANGES[k] and type(v) == "table" and type(w) == "table" then
            if not (same_pos(v.start, w.start) and same_pos(v["end"], w["end"])) then return false end
          elseif k == "children" and type(v) == "table" and type(w) == "table" then
            if not same_symbols(v, w) then return false end
          elseif not vim.deep_equal(v, w) then
            return false
          end
        end
      end
      for _ in pairs(y) do keys = keys - 1 end
      if keys ~= 0 then return false end
    end
  end
  return true
end

-- a SymbolInformation on the buffer, as a key: the same symbol named by the
-- answers of two cells is listed once
local function info_key(s)
  local r = s.location and s.location.range
  if not valid_range(r) then return nil end
  return table.concat({ tostring(s.name), tostring(s.kind), tostring(s.location.uri), r.start.line,
    r.start.character, r["end"].line, r["end"].character }, " ")
end

methods["textDocument/documentSymbol"] = {
  kind = "document",
  split = function(ctx, params) return document_split(ctx, params) end,
  join = function(ctx, answers, extra)
    local group, first = {}, nil
    for _, a in ipairs(answers) do
      local r = a.result
      if type(r) == "table" and #r > 0 and type(r[1]) == "table" and r[1].location == nil and a.cell then
        first = first or a
        if first == a or same_symbols(first.result, r) then group[#group + 1] = a end
      end
    end
    local placed
    if #group >= 2 then
      placed = place_group(ctx, group, extra)
      if M.is_more(placed) then return placed end
    end
    local slot = {}
    if placed then
      for j, a in ipairs(group) do slot[a] = j end
    end
    local out, n, any, seen = {}, 0, false, {}
    local function add(sym)
      if sym.location ~= nil then
        local key = info_key(sym)
        if key then
          if seen[key] then return end
          seen[key] = true
        end
      end
      n = n + 1
      out[n] = sym
    end
    for _, a in ipairs(answers) do
      local j = slot[a]
      if j then
        any = true
        for _, sym in ipairs(placed[j]) do add(sym) end
      elseif type(a.result) == "table" then
        any = true
        for _, s in ipairs(a.result) do
          local sym = symbol_to_buffer(ctx, a.cell, s)
          if sym then add(sym) end
        end
      end
    end
    return any and out or nil
  end,
}

-- ── semantic tokens ─────────────────────────────────────────────────────────

-- The tokens of several cells as one document's: `parts` is a list of
-- { base, data } in cell order, `data` the cell's encoded tokens (five
-- integers per token, each relative to the one before) and `base` the buffer
-- row of the cell's row 0. Every token is decoded to its absolute position,
-- its row shifted by `base`, and encoded again in buffer order.
function M.tokens_merge(parts)
  local out, n = {}, 0
  local pl, pc = 0, 0
  for _, part in ipairs(parts) do
    local d, base = part.data, part.base
    local line, col = 0, 0
    for i = 1, #d - 4, 5 do
      local dl = d[i]
      line = line + dl
      if dl == 0 then col = col + d[i + 1] else col = d[i + 1] end
      local al = base + line
      local dline = al - pl
      out[n + 1] = dline
      out[n + 2] = dline == 0 and col - pc or col
      out[n + 3] = d[i + 2]
      out[n + 4] = d[i + 3]
      out[n + 5] = d[i + 4]
      n = n + 5
      pl, pc = al, col
    end
  end
  return out
end

local function tokens_join(_, answers)
  local parts, any = {}, false
  for _, a in ipairs(answers) do
    if type(a.result) == "table" and type(a.result.data) == "table" then
      any = true
      parts[#parts + 1] = { base = a.cell.start, data = a.result.data }
    end
  end
  if not any then return nil end
  -- no resultId: a delta request is always answered with the full tokens
  return { data = M.tokens_merge(parts) }
end

methods["textDocument/semanticTokens/full"] = {
  kind = "document",
  split = function(ctx, params) return document_split(ctx, params) end,
  join = tokens_join,
}

-- the delta Neovim asks for is answered as the full tokens
methods["textDocument/semanticTokens/full/delta"] = {
  kind = "document",
  split = function(ctx, params)
    local p = copy(params)
    p.previousResultId = nil
    return document_split(ctx, p, "textDocument/semanticTokens/full")
  end,
  join = tokens_join,
}

methods["textDocument/semanticTokens/range"] = {
  kind = "document",
  split = function(ctx, params) return range_split(ctx, params) end,
  join = tokens_join,
}

-- ── formatting ──────────────────────────────────────────────────────────────

-- One part per sent code cell for the whole-document request, one per cell a
-- range touches (its ranges cut to the cell) for the range requests. The
-- server holds each cell as a document of its own, so a request about the
-- notebook's buffer becomes the requests about its cells, and a server that
-- does not answer the method is not asked.
local function ranges_split(ctx, params, method)
  local ranges = params.ranges
  if type(ranges) ~= "table" then return {} end
  local parts = {}
  for _, cell in ipairs(ctx.layout.cells) do
    if cell.type == "code" then
      local list = {}
      for _, r in ipairs(ranges) do
        local clipped = clip_to_cell(cell, r)
        if clipped then list[#list + 1] = clipped end
      end
      if #list > 0 then
        local p, uri = cell_params(ctx, cell, params)
        if p then
          p.ranges = list
          parts[#parts + 1] = { cell = cell, params = p, uri = uri, method = method }
        end
      end
    end
  end
  return parts
end

local function formatting_method(method, splitter)
  return {
    kind = "document",
    split = function(ctx, params)
      if type(params) ~= "table" or (ctx.supports and not ctx.supports(method)) then return {} end
      return splitter(ctx, params, method)
    end,
    -- every cell's edits on the buffer's rows (marked as made against the cell's
    -- own text, as every edit of a notebook-mode server is), in cell order
    join = function(_, answers)
      return concat_lists(answers, function(a, e) return edit_to_buffer1(a.cell, e) end)
    end,
  }
end

methods["textDocument/formatting"] = formatting_method("textDocument/formatting", document_split)
methods["textDocument/rangeFormatting"] = formatting_method("textDocument/rangeFormatting", range_split)
methods["textDocument/rangesFormatting"] = formatting_method("textDocument/rangesFormatting", ranges_split)

-- ── inlay hints ─────────────────────────────────────────────────────────────

-- an InlayHint of `cell` on the buffer: position, textEdits, label parts'
-- locations
local function hint_to_buffer(ctx, cell, h)
  if type(h) ~= "table" then return nil end
  if type(h.position) == "table" and type(h.position.line) == "number" then
    h.position = pos_to_buffer(cell, h.position)
  end
  if type(h.textEdits) == "table" then edits_to_buffer(cell, h.textEdits) end
  if type(h.label) == "table" then
    for _, part in ipairs(h.label) do
      if type(part) == "table" and type(part.location) == "table" then
        part.location = location_to_buffer(ctx, part.location, cell) or part.location
      end
    end
  end
  return h
end

methods["textDocument/inlayHint"] = {
  kind = "document",
  split = function(ctx, params) return range_split(ctx, params) end,
  join = function(ctx, answers)
    return concat_lists(answers, function(a, h) return hint_to_buffer(ctx, a.cell, h) end)
  end,
}

-- the hint as the server made it: the cell's rows again
local function hint_to_cell(ctx, cell, h)
  local out = copy(h)
  if type(h.position) == "table" and type(h.position.line) == "number" then
    out.position = { line = h.position.line - cell.start, character = h.position.character }
  end
  if type(h.textEdits) == "table" then
    local list = {}
    for i, e in ipairs(h.textEdits) do list[i] = edit_to_cell1(cell, e) end
    out.textEdits = list
  end
  if type(h.label) == "table" then
    local label = {}
    for i, part in ipairs(h.label) do
      local loc = type(part) == "table" and part.location
      if type(loc) == "table" and loc.uri == ctx.buffer_uri and valid_range(loc.range) then
        local c = M.to_cell(ctx.layout, loc.range.start)
        local u = c and ctx.idx.uris[c.idx]
        if u then
          part = copy(part)
          part.location = { uri = u, range = range_to_cell(c, loc.range) }
        end
      end
      label[i] = part
    end
    out.label = label
  end
  return out
end

methods["inlayHint/resolve"] = {
  kind = "resolve",
  split = function(ctx, params)
    local cell = type(params.position) == "table" and M.to_cell(ctx.layout, params.position)
    local uri = cell and ctx.idx.uris[cell.idx]
    if not cell or not ctx.st.by_uri[uri] then return {} end
    return { { cell = cell, params = hint_to_cell(ctx, cell, params), uri = uri } }
  end,
  join = function(ctx, answers)
    local a, r = first_result(answers)
    return a and hint_to_buffer(ctx, a.cell, r) or nil
  end,
}

-- ── what the server asks of the client ──────────────────────────────────────

-- The notebook state of the first cell named in `uris` that `jnv` holds.
local function cell_state(jnv, uris)
  for _, u in ipairs(uris) do
    local st = is_cell_uri(u) and jnv.cells[u]
    if st and not st.closed then return st end
  end
  return nil
end

-- The cell URIs a WorkspaceEdit names.
local function edit_uris(edit)
  local uris = {}
  if type(edit) ~= "table" then return uris end
  if type(edit.changes) == "table" then
    for u in pairs(edit.changes) do uris[#uris + 1] = u end
  end
  if type(edit.documentChanges) == "table" then
    for _, ch in ipairs(edit.documentChanges) do
      local td = type(ch) == "table" and ch.textDocument
      if type(td) == "table" and type(td.uri) == "string" then uris[#uris + 1] = td.uri end
    end
  end
  return uris
end

methods["workspace/applyEdit"] = {
  kind = "server",
  -- the context for these params: the notebook that holds a cell they name,
  -- or nil when they name none
  context = function(jnv, params)
    local st = cell_state(jnv, edit_uris(type(params) == "table" and params.edit))
    return st and M.context(jnv, st.buf, st)
  end,
  join = function(ctx, params)
    local out = copy(params)
    out.edit = edit_to_buffer(ctx, params.edit)
    return out
  end,
}

methods["window/showDocument"] = {
  kind = "server",
  context = function(jnv, params)
    local st = type(params) == "table" and cell_state(jnv, { params.uri })
    return st and M.context(jnv, st.buf, st)
  end,
  join = function(ctx, params)
    local cell, nst = ctx.find(params.uri)
    local out = copy(params)
    if not cell then return out end
    out.uri = nst.uri
    if valid_range(params.selection) then out.selection = range_to_buffer(cell, params.selection) end
    return out
  end,
}

-- ── answers that can name another document ──────────────────────────────────
--
-- TR.cross[method] = shape lists every answer or server message that can name
-- a document other than the one asked about, and so a cell of a notebook, on
-- every client (also one that never met a notebook, or one attached only to
-- other buffers). A method that is not listed is never walked.
--
--   locations  Location | Location[] | LocationLink[]
--   edit       WorkspaceEdit (rename)
--   actions    (CodeAction | Command)[] (the edit of each)
--   action     CodeAction (codeAction/resolve)
--   symbols    SymbolInformation[] | WorkspaceSymbol[]
--   symbol     WorkspaceSymbol (workspaceSymbol/resolve)
--   applyEdit  the params of workspace/applyEdit
--   show       the params of window/showDocument
--   publish    the params of textDocument/publishDiagnostics
--
-- TR.place(jnv, method, result) walks one such answer, with the bridge table
-- `jnv` of the client (jnv.cells: the cell URIs of the notebooks it holds;
-- jnv.client), and puts what names a notebook on its rows. What it finds is
-- one of these:
--   a URI of no notebook             passes untouched
--   a bridge cell URI the client     is placed on the notebook's rows with
--   holds (jnv.cells)                M.location_to_buffer or M.edit_to_buffer
--                                    in its notebook's context
--   a bridge cell URI the client     left out: the cell is no longer sent
--   does not hold, notebook loaded
--   `<notebook>.ipynb#<n>`, the      left out: a server's own reading of the
--   notebook loaded                  file on disk (basedpyright); the
--                                    entries of the code view or of the
--                                    cells it was shown are the exact ones
--   either of those, the notebook    left out, and said: an edit is not
--   is no loaded notebook            applied (one warning per answer names the
--                                    file and the count), a location is left
--                                    out (one notice)
-- so Neovim never makes a buffer of a cell URI, never writes at cell
-- positions into the notebook's rows, and never applies an edit to a file
-- that is not open as the server computed it. A symbol or a diagnostic left
-- out for a notebook that is not open is not said (a search that asks as the
-- user types would say it at every key). Returns the placed result and
-- `info = { left, closed }` (the entries left out, and those of them in a
-- notebook that is not open).

M.cross = {
  ["textDocument/definition"] = "locations",
  ["textDocument/declaration"] = "locations",
  ["textDocument/typeDefinition"] = "locations",
  ["textDocument/implementation"] = "locations",
  ["textDocument/references"] = "locations",
  ["textDocument/rename"] = "edit",
  ["textDocument/codeAction"] = "actions",
  ["codeAction/resolve"] = "action",
  ["workspace/symbol"] = "symbols",
  ["workspaceSymbol/resolve"] = "symbol",
  ["workspace/applyEdit"] = "applyEdit",
  ["window/showDocument"] = "show",
  ["textDocument/publishDiagnostics"] = "publish",
}

local PASS, GONE, DISK = { "pass" }, { "gone" }, { "disk" }

-- the same file as a path that follows links, for two spellings of one URI
local function canonical(uri)
  local ok, p = pcall(vim.uri_to_fname, uri)
  if not ok or type(p) ~= "string" then return uri end
  return vim.uv.fs_realpath(p) or p
end

-- Is the file at `base` (a file URI without fragment) a notebook loaded in a
-- jupynvim buffer?
local function notebook_loaded(base)
  local all = require("jupynvim.notebook").all()
  local api = vim.api
  for b in pairs(all) do
    if api.nvim_buf_is_loaded(b) and vim.uri_from_bufnr(b) == base then return true end
  end
  local want
  for b in pairs(all) do
    if api.nvim_buf_is_loaded(b) then
      want = want or canonical(base)
      if canonical(vim.uri_from_bufnr(b)) == want then return true end
    end
  end
  return false
end

-- What kind of name `uri` is for the client `jnv` (memoized in `memo`): PASS,
-- { "cell", state }, GONE, DISK or { "closed", file URI }.
local function classify(jnv, memo, uri)
  local c = memo[uri]
  if c then return c end
  c = PASS
  if type(uri) == "string" then
    if uri:sub(1, #CELL_SCHEME) == CELL_SCHEME then
      local st = jnv.cells[uri]
      if st and not st.closed and vim.api.nvim_buf_is_valid(st.buf) then
        c = { "cell", st }
      else
        local base = "file:" .. uri:sub(#CELL_SCHEME + 1):gsub("#.*$", "")
        c = notebook_loaded(base) and GONE or { "closed", base }
      end
    elseif uri:find("#", 1, true) then
      local base = uri:match("^([^#]*)#")
      if base and base:sub(-6):lower() == ".ipynb" then
        c = notebook_loaded(base) and DISK or { "closed", base }
      end
    end
  end
  memo[uri] = c
  return c
end

-- The context of notebook state `st`, made once per walk; nil when its
-- buffer has no layout.
local function walk_ctx(S, st)
  local c = S.ctxs[st]
  if c == nil then
    local jnv = S.jnv
    c = M.context(jnv, st.buf, st, jnv.client and jnv.client.offset_encoding) or false
    S.ctxs[st] = c
  end
  return c or nil
end

-- Count one entry (`n` edits or results) left out; `base` the file URI of a
-- notebook that is not open, when that is why.
local function left_out(S, n, base)
  S.left = S.left + n
  if base then
    S.closed = S.closed + n
    if not S.closed_files[base] then
      S.closed_files[base] = true
      S.closed_list[#S.closed_list + 1] = vim.fn.fnamemodify(canonical(base), ":~:.")
    end
  end
end

-- A Location or LocationLink of the walk: placed, or nil when left out.
local function place_location(S, loc)
  if type(loc) ~= "table" then return loc end
  local c = classify(S.jnv, S.memo, loc.targetUri ~= nil and loc.targetUri or loc.uri)
  local kind = c[1]
  if kind == "pass" then return loc end
  if kind == "cell" then
    local ctx = walk_ctx(S, c[2])
    local m = ctx and location_to_buffer(ctx, loc)
    if m then return m end
    left_out(S, 1)
    return nil
  end
  left_out(S, 1, kind == "closed" and c[2] or nil)
  return nil
end

local function place_locations(S, result)
  if result.uri ~= nil or result.targetUri ~= nil then return place_location(S, result) end
  local out, n = {}, 0
  for _, l in ipairs(result) do
    local m = place_location(S, l)
    if m ~= nil then
      n = n + 1
      out[n] = m
    end
  end
  return out
end

local function place_symbol(S, sym)
  if type(sym) ~= "table" or type(sym.location) ~= "table" then return sym end
  local loc = place_location(S, sym.location)
  if loc == nil then return nil end
  sym.location = loc
  return sym
end

local function place_symbols(S, result)
  if result.name ~= nil then return place_symbol(S, result) end
  local out, n = {}, 0
  for _, sym in ipairs(result) do
    local m = place_symbol(S, sym)
    if m ~= nil then
      n = n + 1
      out[n] = m
    end
  end
  return out
end

-- Does a WorkspaceEdit hold any change at all?
local function edit_has_text(edit)
  if type(edit) ~= "table" then return false end
  if type(edit.changes) == "table" and next(edit.changes) ~= nil then return true end
  return type(edit.documentChanges) == "table" and #edit.documentChanges > 0
end
M.edit_has_text = edit_has_text

-- Does WorkspaceEdit `edit` hold an edit of the document `uri`?
function M.edit_names(edit, uri)
  if type(edit) ~= "table" then return false end
  local list = type(edit.changes) == "table" and edit.changes[uri]
  if type(list) == "table" and #list > 0 then return true end
  if type(edit.documentChanges) == "table" then
    for _, ch in ipairs(edit.documentChanges) do
      local td = type(ch) == "table" and ch.textDocument
      if type(td) == "table" and td.uri == uri and type(ch.edits) == "table" and #ch.edits > 0 then return true end
    end
  end
  return false
end

-- A WorkspaceEdit of the walk (changed in place): the entries of documents that
-- cannot be placed are left out first, then the cells of the notebooks the
-- client holds become edits of their notebooks.
local function place_edit(S, edit)
  if type(edit) ~= "table" then return edit end
  local ctx0
  local function stays(uri, n)
    local c = classify(S.jnv, S.memo, uri)
    local kind = c[1]
    if kind == "pass" then return true end
    if kind == "cell" then
      local ctx = walk_ctx(S, c[2])
      if ctx then
        ctx0 = ctx0 or ctx
        return true
      end
      left_out(S, n)
      return false
    end
    left_out(S, n, kind == "closed" and c[2] or nil)
    return false
  end
  if type(edit.changes) == "table" then
    local keep = {}
    for uri, edits in pairs(edit.changes) do
      if stays(uri, type(edits) == "table" and #edits or 1) then keep[uri] = edits end
    end
    edit.changes = keep
  end
  if type(edit.documentChanges) == "table" then
    local keep = {}
    for _, ch in ipairs(edit.documentChanges) do
      local td = type(ch) == "table" and ch.textDocument
      if type(td) == "table" and type(td.uri) == "string" then
        if stays(td.uri, type(ch.edits) == "table" and #ch.edits or 1) then keep[#keep + 1] = ch end
      else
        keep[#keep + 1] = ch
      end
    end
    edit.documentChanges = keep
  end
  if ctx0 then edit = edit_to_buffer(ctx0, edit) end
  return edit
end

local function place_action(S, act)
  if type(act) ~= "table" or act.edit == nil then return act end
  local had = edit_has_text(act.edit)
  act.edit = place_edit(S, act.edit)
  -- an action whose only change was left out would do nothing
  if had and not edit_has_text(act.edit) and act.command == nil then return nil end
  return act
end

local function place_actions(S, result)
  local out, n = {}, 0
  for _, act in ipairs(result) do
    local m = place_action(S, act)
    if m ~= nil then
      n = n + 1
      out[n] = m
    end
  end
  return out
end

local function place_apply_edit(S, params)
  params.edit = place_edit(S, params.edit)
  return params
end

local function place_show(S, params)
  local c = classify(S.jnv, S.memo, params.uri)
  local kind = c[1]
  if kind == "pass" then return params end
  if kind == "cell" then
    local ctx = walk_ctx(S, c[2])
    local cell, nst
    if ctx then cell, nst = ctx.find(params.uri) end
    if cell then
      local out = copy(params)
      out.uri = nst.uri
      if valid_range(params.selection) then out.selection = range_to_buffer(cell, params.selection) end
      return out
    end
  end
  left_out(S, 1, kind == "closed" and c[2] or nil)
  return nil
end

-- diagnostics are placed by the bridge for the cells it holds; one for the
-- file a server read from disk, or for a cell no longer there, is dropped
local function place_publish(S, params)
  local kind = classify(S.jnv, S.memo, params.uri)[1]
  if kind == "pass" or kind == "cell" then return params end
  return nil
end

local WALK = {
  locations = place_locations, edit = place_edit, actions = place_actions, action = place_action,
  symbols = place_symbols, symbol = place_symbol, applyEdit = place_apply_edit, show = place_show,
  publish = place_publish,
}
local EDITING = { edit = true, actions = true, action = true, applyEdit = true }

-- the one warning or notice of an answer that named notebooks that are not open
local function report(S, shape)
  local n = S.closed
  if n == 0 then return end
  local name = S.jnv.client and S.jnv.client.name or "the language server"
  local files = table.concat(S.closed_list, ", ")
  local be = #S.closed_list > 1 and "which are not open" or "which is not open"
  if EDITING[shape] then
    vim.notify(("jupynvim: %s wanted to change %s, %s: %d edit(s) not applied; open it and try again")
      :format(name, files, be, n), vim.log.levels.WARN)
  elseif shape == "locations" or shape == "show" then
    -- (a symbol search that asks as the user types would say it for every key: symbols are left out silently)
    vim.notify(("jupynvim: %s found %d result(s) in %s, %s: left out; open it to see them")
      :format(name, n, files, be), vim.log.levels.INFO)
  end
end

function M.place(jnv, method, result)
  local shape = M.cross[method]
  if not shape or type(result) ~= "table" then return result end
  local S = { jnv = jnv, memo = {}, ctxs = {}, left = 0, closed = 0, closed_files = {}, closed_list = {} }
  local out = WALK[shape](S, result)
  report(S, shape)
  return out, S
end

return M
