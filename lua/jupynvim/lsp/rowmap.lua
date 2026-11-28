-- Rows between a language server and a notebook, moved from one layout to another.
--
-- A server that is shown the code view of a notebook (lsp/bridge.lua, text mode) holds the code as of its
-- last change of code; the notebook's rows move whenever the plugin draws (a run's output, a markdown cell,
-- a separator), with nothing sent to the server. Every row the server is sent is therefore moved from the
-- buffer's layout now to the layout the server holds, and every row it names comes back from the layout it
-- held (when its request was sent, or the version of its message) to the buffer's layout now. The map is
-- CV.map(from, to) (lsp/codeview.lua): a function from a row to a row, or nil for a row that has no place
-- in the layout (a cell that is gone).
--
--   RM.params(params, f, uris, doc)   a copy of a request's params with the places it names moved by `f`
--   RM.result(result, f, doc, uris, method, params)
--                                     an answer, or a message of the server, with the places it names moved
--                                     in place; nil when the whole answer has no place
--   RM.tokens(data, f)                semantic tokens data (delta encoded) with every token's row moved
--
-- What is moved: a position (a table with a number `line` and a number `character`) or a foldingRange's
-- startLine and endLine, in the document it is in: the nearest enclosing `uri`, `targetUri`, `textDocument.uri`
-- or key of `changes` names it, and a place with none is in `doc` (the document asked about). Only the places
-- in a document of `uris` (a set of the names of the notebook) are moved; a place in another document is the
-- server's own business. A LocationLink's originSelectionRange is in `doc`; the `fromRanges` of a call are in
-- the document of its `from` (incoming) or of the request's `item` (outgoing). What the server keeps for
-- itself (`data`, a command's `arguments`) is never touched. An element of a list one of whose places has no
-- row is left out of the list.

local M = {}

local SKIP = { data = true, arguments = true }

local walk

-- the elements of list `t` that can be placed, compacted in place
local function walk_list(t, scope, S)
  local n = #t
  local w = 0
  for i = 1, n do
    local e = t[i]
    local keep = true
    if type(e) == "table" then keep = walk(e, scope, S) end
    if keep then
      w = w + 1
      if w ~= i then t[w] = e end
    end
  end
  for i = w + 1, n do t[i] = nil end
  return true
end

-- Move the places of table `t` (in document `scope`); false when one of them has no row.
walk = function(t, scope, S)
  if t[1] ~= nil then return walk_list(t, scope, S) end
  local s = scope
  local u = t.uri
  if type(u) == "string" then
    s = u
  elseif type(t.targetUri) == "string" then
    s = t.targetUri
  else
    local td = t.textDocument
    if type(td) == "table" and type(td.uri) == "string" then s = td.uri end
  end
  local mapped = s ~= nil and S.uris[s] == true
  if type(t.line) == "number" and type(t.character) == "number" then
    if mapped then
      local r = S.f(t.line)
      if r == nil then return false end
      t.line = r
    end
    return true
  end
  for k, v in pairs(t) do
    if type(v) == "table" and not SKIP[k] then
      if k == "changes" then
        -- WorkspaceEdit.changes: uri -> TextEdit[]
        for uri, list in pairs(v) do
          if type(list) == "table" then walk(list, uri, S) end
        end
      else
        local sc = s
        if k == "originSelectionRange" then
          sc = S.doc
        elseif k == "fromRanges" then
          sc = type(t.from) == "table" and t.from.uri or S.item_uri
        end
        if not walk(v, sc, S) then return false end
      end
    end
  end
  if mapped and type(t.startLine) == "number" then
    local a = S.f(t.startLine)
    if a == nil then return false end
    t.startLine = a
    if type(t.endLine) == "number" then
      local b = S.f(t.endLine)
      if b == nil then return false end
      t.endLine = b
    end
  end
  return true
end

local function scope_of(f, doc, uris, params)
  return {
    f = f, doc = doc, uris = uris,
    item_uri = type(params) == "table" and type(params.item) == "table" and params.item.uri or nil,
  }
end

function M.result(result, f, doc, uris, method, params)
  if type(result) ~= "table" then return result end
  local S = scope_of(f, doc, uris, params)
  if not walk(result, doc, S) then return nil end
  return result
end

-- a copy of position table `p` with its row moved, or nil
local function pos(p, f)
  if type(p) ~= "table" or type(p.line) ~= "number" then return p end
  local r = f(p.line)
  if r == nil then return nil end
  local out = {}
  for k, v in pairs(p) do out[k] = v end
  out.line = r
  return out
end

-- a copy of range `r` with both rows moved, or nil
local function range(r, f)
  if type(r) ~= "table" or (r.start == nil and r["end"] == nil) then return r end
  local a, b = pos(r.start, f), pos(r["end"], f)
  if a == nil or b == nil then return nil end
  local out = {}
  for k, v in pairs(r) do out[k] = v end
  out.start, out["end"] = a, b
  return out
end

local function copy(t)
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

-- Params with the places a request names moved by `f` (a copy; the caller's table is never changed), or nil when
-- one has no row. Moved: position, positions, range, ranges, the range of each diagnostic of the context, the range
-- and selectionRange of a call or type hierarchy `item` in a document of `uris`, and, in the items of a resolve
-- request (they have no document of their own, `doc` is the one they are about), the edits and diagnostics they hold.
function M.params(params, f, uris, doc)
  local p = copy(params)
  if params.position ~= nil then
    p.position = pos(params.position, f)
    if p.position == nil then return nil end
  end
  if params.range ~= nil then
    p.range = range(params.range, f)
    if p.range == nil then return nil end
  end
  if type(params.positions) == "table" then
    local list = {}
    for i, v in ipairs(params.positions) do
      list[i] = pos(v, f)
      if list[i] == nil then return nil end
    end
    p.positions = list
  end
  if type(params.ranges) == "table" then
    local list = {}
    for i, v in ipairs(params.ranges) do
      list[i] = range(v, f)
      if list[i] == nil then return nil end
    end
    p.ranges = list
  end
  local ctx = params.context
  if type(ctx) == "table" and type(ctx.diagnostics) == "table" then
    local c = copy(ctx)
    local list = {}
    for i, d in ipairs(ctx.diagnostics) do
      local dd = d
      if type(d) == "table" and d.range ~= nil then
        dd = copy(d)
        dd.range = range(d.range, f)
        if dd.range == nil then return nil end
      end
      list[i] = dd
    end
    c.diagnostics = list
    p.context = c
  end
  local item = params.item
  if uris and type(item) == "table" and type(item.uri) == "string" and uris[item.uri] then
    local it = copy(item)
    if item.range ~= nil then
      it.range = range(item.range, f)
      if it.range == nil then return nil end
    end
    if item.selectionRange ~= nil then
      it.selectionRange = range(item.selectionRange, f)
      if it.selectionRange == nil then return nil end
    end
    p.item = it
  end
  if uris and doc then
    -- an item sent back to a resolve request: its own edits and diagnostics are places too
    for _, key in ipairs({ "textEdit", "additionalTextEdits", "edit", "diagnostics", "textEdits", "label", "location" }) do
      local v = params[key]
      if type(v) == "table" then
        local c = vim.deepcopy(v)
        local S = scope_of(f, doc, uris, params)
        if not walk(c, doc, S) then return nil end
        p[key] = c
      end
    end
  end
  return p
end

-- Semantic tokens data (five numbers a token: deltaLine, deltaStart, length, type, modifiers) with the row of
-- every token moved by `f`; a token whose row has no place is left out. Returns a new array.
function M.tokens(data, f)
  local n = 0
  local rows, cols, rest = {}, {}, {}
  local line, col = 0, 0
  local i, len = 1, #data
  local sorted, pl, pc = true, -1, -1
  while i + 4 <= len do
    local dl, ds = data[i], data[i + 1]
    line = line + dl
    col = dl == 0 and col + ds or ds
    local r = f(line)
    if r ~= nil then
      n = n + 1
      rows[n], cols[n], rest[n] = r, col, i
      if r < pl or (r == pl and col < pc) then sorted = false end
      pl, pc = r, col
    end
    i = i + 5
  end
  local order
  if not sorted then
    order = {}
    for k = 1, n do order[k] = k end
    table.sort(order, function(a, b)
      if rows[a] ~= rows[b] then return rows[a] < rows[b] end
      if cols[a] ~= cols[b] then return cols[a] < cols[b] end
      return a < b
    end)
  end
  local out, w = {}, 0
  local prow, pcol = 0, 0
  for k = 1, n do
    local j = order and order[k] or k
    local r, c, at = rows[j], cols[j], rest[j]
    local dl = r - prow
    out[w + 1] = dl
    out[w + 2] = dl == 0 and c - pcol or c
    out[w + 3] = data[at + 2]
    out[w + 4] = data[at + 3]
    out[w + 5] = data[at + 4]
    w = w + 5
    prow, pcol = r, c
  end
  return out
end

-- The tokens `raw` after the edits of a delta answer (each { start, deleteCount, data? }, indexes into the array
-- of numbers), as a new array.
function M.apply_token_edits(raw, edits)
  local sorted = {}
  for i, e in ipairs(edits) do sorted[i] = e end
  table.sort(sorted, function(a, b) return a.start < b.start end)
  local out, n = {}, 0
  local idx = 1
  for _, e in ipairs(sorted) do
    for k = idx, e.start do
      n = n + 1
      out[n] = raw[k]
    end
    if type(e.data) == "table" then
      for _, v in ipairs(e.data) do
        n = n + 1
        out[n] = v
      end
    end
    idx = e.start + e.deleteCount + 1
  end
  for k = idx, #raw do
    n = n + 1
    out[n] = raw[k]
  end
  return out
end

return M
