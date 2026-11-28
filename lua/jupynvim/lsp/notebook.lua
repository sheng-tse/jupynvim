-- The LSP notebook protocol (notebookDocument/*) for a server that supports
-- it (ty, ruff, any server whose notebookDocumentSync names the notebook).
--
-- The server is told the notebook the way VS Code tells it, built from the
-- code view's layout (lsp/codeview.lua) and nothing else:
--
--   * the notebook is the buffer's own file URI (vim.uri_from_bufnr), and the
--     server is never sent a textDocument/* message about it (the bridge,
--     lsp/bridge.lua, turns the buffer's didOpen, didChange, didSave and
--     didClose into the messages below, and answers a request about the
--     buffer's URI itself);
--   * a cell is a document of its own, vscode-notebook-cell:<notebook URI
--     without its scheme>#<percent-encoded cell id>, `~<index>` after the id
--     of a cell that repeats one (a copied notebook has them);
--   * only the code cells the selector names are sent, in document order,
--     with their exact source (markdown and raw cells never, nor an output
--     row, nor a separator);
--   * a change of the set of cells (a cell added, deleted, moved, its type
--     changed) is one array change that replaces the whole list, with didOpen
--     for the cell documents that came and didClose for those that went; a
--     change of text sends the cell's full text at its version + 1;
--   * the notebook's version moves by one with every message that changes it.
--
-- What the server sends back is a cell's, so it is mapped onto the buffer:
-- push diagnostics by the layout at the time they arrive, kept per cell and
-- handed to Neovim as one list for the buffer's URI; a pull Neovim makes for
-- the buffer becomes one pull per sent cell (the cell's previousResultId,
-- `unchanged` reusing the cell's last items) answered as one.
--
-- A client's diagnostics of a notebook come by one of the two, never both:
-- a server may push a cell's diagnostics although the client told it it can
-- pull, and answer the pull as well (ruff and ty do, for a notebook), and
-- Neovim keeps the two in separate namespaces, so each would show twice.
-- Once the server has pushed a diagnostic for a cell, the client is a push
-- client for every notebook: a pull of it is answered with no items without
-- asking the server, and what an earlier pull answer gave Neovim is taken
-- back in the same step that hands it the pushed list. A server that only
-- answers pulls (and at most publishes an empty list) keeps the pull.
--
-- State of one (client, buffer), made by the bridge (BR._new_state) and kept
-- in the client's bridge table `jnv` (`jnv.bufs[buf]`):
--   st.nbsync   the server's notebookDocumentSync
--   st.version  the notebook's version on the server
--   st.lang     the language the cell documents were opened with
--   st.sent     the cell documents the server holds, in order:
--               { uri, text, version }
--   st.by_uri   the same by cell URI
--   st.diag     cell URI -> the diagnostics the server last published for it
--   st.pulls    cell URI -> { rid, items } of its last pull answer
--   st.closed   the notebook is closed on the server (the state stays until
--               Neovim's own didClose arrives, so that message is dropped, or
--               a new open replaces it)
--   st.detached Neovim detached the client from the buffer and the notebook is
--               still open on the server: a read of the notebook may end in
--               the client put back (nothing is sent), or in a close (the
--               bridge's finish_detach, or M.close); Neovim's didClose is
--               dropped meanwhile (st.close_dropped: the state ends with the
--               close, as that message would have ended it)
--   jnv.cells   cell URI -> the state it belongs to
--   jnv.cell_push   the server has pushed a diagnostic for a cell: the
--               client's notebooks take their diagnostics from its pushes
--   jnv.take_back   what Neovim was given from pulls is still to be taken
--               back (done with the next delivery of a pushed list)
--   jnv.pull_shown  buffer -> identifier -> the context of the last answer
--               to a pull of Neovim's own (its handler) for that buffer, kept
--               until the client becomes a push client, so that it can be
--               taken back (by buffer: a reopened notebook gets a new state)

local M = {}

local api = vim.api
local CV = require("jupynvim.lsp.codeview")
local Notebook = require("jupynvim.notebook")

local NOTEBOOK_TYPE = "jupyter-notebook"
local CELL_SCHEME = "vscode-notebook-cell:"
local KIND_CODE = 2
local PULL = "textDocument/diagnostic"
local REQUEST_CANCELLED, SERVER_CANCELLED = -32800, -32802

-- ── which notebooks and cells a server names ────────────────────────────────

local function path_of(buf)
  local name = api.nvim_buf_get_name(buf)
  return name ~= "" and vim.fn.fnamemodify(name, ":p") or ""
end

-- Does a glob (a string, or a RelativePattern) match the notebook's path?
local function glob_matches(pattern, buf)
  local path = path_of(buf)
  local glob, base = pattern, nil
  if type(pattern) == "table" then
    glob = pattern.pattern
    local b = pattern.baseUri
    if type(b) == "table" then b = b.uri end
    if type(b) == "string" then base = b:find("^%a[%w+.-]*:") and vim.uri_to_fname(b) or b end
  end
  if type(glob) ~= "string" then return false end
  if base then
    if path:sub(1, #base) ~= base then return false end
    path = path:sub(#base + 1):gsub("^/", "")
  end
  local ok, lpeg = pcall(vim.glob.to_lpeg, glob)
  return ok and lpeg ~= nil and lpeg:match(path) ~= nil
end

-- Does `filter` (a notebook type string or a NotebookDocumentFilter) name the
-- notebook of `buf`? Notebooks here are jupyter notebooks on a file.
local function filter_names(filter, buf)
  if filter == nil then return true end
  if type(filter) == "string" then return filter == "*" or filter == NOTEBOOK_TYPE end
  if type(filter) ~= "table" then return false end
  if filter.notebookType ~= nil and filter.notebookType ~= NOTEBOOK_TYPE then return false end
  if filter.scheme ~= nil and filter.scheme ~= "file" then return false end
  if filter.pattern ~= nil and not glob_matches(filter.pattern, buf) then return false end
  return true
end

-- Do the `cells` of a selector entry name `lang`? Absent: every cell.
local function cells_name(cells, lang)
  if cells == nil then return true end
  if type(cells) ~= "table" then return false end
  for _, c in ipairs(cells) do
    if type(c) == "table" and type(c.language) == "string" and c.language:lower() == lang then return true end
  end
  return false
end

local function language_of(nb)
  return (Notebook.language_label(nb) or "Python"):lower()
end

-- Does the notebookDocumentSync `sync` of a server name notebook `buf` whose
-- cells are in `lang` (default: the notebook's own)?
function M.matches(sync, buf, lang)
  if type(sync) ~= "table" or type(sync.notebookSelector) ~= "table" then return false end
  if not lang then
    local nb = Notebook.get(buf)
    if not nb then return false end
    lang = language_of(nb)
  end
  for _, entry in ipairs(sync.notebookSelector) do
    if type(entry) == "table" and filter_names(entry.notebook, buf) and cells_name(entry.cells, lang) then
      return true
    end
  end
  return false
end

-- ── the cells ───────────────────────────────────────────────────────────────

-- The URIs of the cells of layout `lay` of the notebook at `uri`: uris[i] of
-- layout cell i, by_uri the layout cell of a URI. A cell id repeated in the
-- notebook gets `~<index>` (the first keeps its id). Cached on the layout.
function M.cell_uris(lay, uri)
  local c = rawget(lay, "_nbp")
  if c and c.uri == uri then return c end
  local prefix = CELL_SCHEME .. uri:gsub("^[^:]+:", "") .. "#"
  local uris, by_uri, seen = {}, {}, {}
  for i, cell in ipairs(lay.cells) do
    local id = cell.id
    if type(id) ~= "string" or id == "" then id = "cell" .. i end
    local frag = vim.uri_encode(id)
    if seen[frag] then
      frag = frag .. "~" .. i
      while seen[frag] do frag = frag .. "~" .. i end
    end
    seen[frag] = true
    uris[i] = prefix .. frag
    by_uri[uris[i]] = cell
  end
  c = { uri = uri, uris = uris, by_uri = by_uri }
  rawset(lay, "_nbp", c)
  return c
end

-- The cell documents the server must hold for `buf` now, in order:
-- { uri, text } of every code cell the selector names.
local function wanted(st, buf, lay)
  local out = {}
  if not M.matches(st.nbsync, buf, lay.lang) then return out end
  local idx = M.cell_uris(lay, st.uri)
  local n = 0
  for i, cell in ipairs(lay.cells) do
    if cell.type == "code" then
      n = n + 1
      out[n] = { uri = idx.uris[i], text = table.concat(CV.cell_lines(buf, cell) or {}, "\n") }
    end
  end
  return out
end

local function cell_docs_of(st)
  local docs = {}
  for i, e in ipairs(st.sent) do docs[i] = { uri = e.uri } end
  return docs
end

-- ── diagnostics: cell rows to buffer rows ───────────────────────────────────

-- A position of a cell's document on the buffer: the cell starts at row
-- `base` and has `n` rows. A row past the cell's last is its last (end of
-- file diagnostics), whole row for an end.
local function map_range(r, base, n)
  local s, e = r.start, r["end"]
  local sl, sc, el, ec = s.line, s.character, e.line, e.character
  if sl < 0 then sl, sc = 0, 0 end
  if sl >= n then sl, sc = n - 1, 0 end
  if el < sl then el, ec = sl, sc end
  if el >= n then el, ec = n - 1, 2147483647 end
  return { start = { line = base + sl, character = sc }, ["end"] = { line = base + el, character = ec } }
end

local function map_related(related, idx, st)
  local out = {}
  for i, ri in ipairs(related) do
    local loc = type(ri) == "table" and ri.location
    local cell = type(loc) == "table" and idx.by_uri[loc.uri]
    if cell and type(loc.range) == "table" and loc.range.start and loc.range["end"] then
      ri = vim.tbl_extend("force", {}, ri)
      ri.location = { uri = st.uri, range = map_range(loc.range, cell.start, cell.stop - cell.start) }
    end
    out[i] = ri
  end
  return out
end

-- The diagnostics of every sent cell on the buffer's rows by the layout now.
local function merged(st, buf)
  local out = {}
  local lay = CV.layout(buf)
  if not lay then return out, "" end
  local idx = M.cell_uris(lay, st.uri)
  local n, sig = 0, {}
  for _, e in ipairs(st.sent) do
    local items = st.diag[e.uri]
    local cell = items and #items > 0 and idx.by_uri[e.uri]
    if cell then
      sig[#sig + 1] = e.uri .. "@" .. cell.start .. "/" .. cell.stop
      local rows = cell.stop - cell.start
      for _, d in ipairs(items) do
        local r = d.range
        if type(r) == "table" and r.start and r["end"] then
          local nd = vim.tbl_extend("force", {}, d)
          nd.range = map_range(r, cell.start, rows)
          if type(d.relatedInformation) == "table" then nd.relatedInformation = map_related(d.relatedInformation, idx, st) end
          n = n + 1
          out[n] = nd
        end
      end
    end
  end
  return out, table.concat(sig, "\n")
end

-- Hand Neovim the merged list for the buffer.
local function deliver(client, jnv, buf, st)
  if not (api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(buf)) or not jnv.deliver then return end
  local list, sig = merged(st, buf)
  st.pub_sig = sig
  jnv.deliver(client, st.uri, list)
end

-- What Neovim's own pulls of the client's notebooks gave it is taken back:
-- its pull handler is given an answer with no items for each of them (the
-- way Neovim clears what a pull put there), so that only the pushed list is
-- left.
local function take_back(client, jnv)
  local shown = jnv.pull_shown
  jnv.take_back, jnv.pull_shown = nil, nil
  local h = (client.handlers or {})[PULL] or vim.lsp.handlers[PULL]
  if not (shown and h) then return end
  for buf, by_id in pairs(shown) do
    if api.nvim_buf_is_loaded(buf) then
      local uri = vim.uri_from_bufnr(buf)
      for _, ctx in pairs(by_id) do
        -- only while the buffer still has the URI it was pulled by (Neovim
        -- would make a buffer for a URI no buffer has); one Neovim no longer
        -- pulls for (detached) has nothing to take back
        if ctx.params.textDocument.uri == uri then
          pcall(h, nil, { kind = "full", items = {} }, ctx)
        end
      end
    end
  end
end

-- A cell's push diagnostics (a textDocument/publishDiagnostics whose URI is a
-- cell's): kept, and the buffer's list handed on (once for a burst of them).
-- The first push that carries a diagnostic makes the client a push client
-- (jnv.cell_push). Returns true when the URI was a cell's (a gone cell's own
-- empty publish included: it is dropped, so Neovim never makes a buffer of a
-- cell URI).
function M.on_publish(client, jnv, result)
  local st = jnv.cells[result.uri]
  if not st then return result.uri:sub(1, #CELL_SCHEME) == CELL_SCHEME end
  st.diag[result.uri] = result.diagnostics
  if not jnv.cell_push and #result.diagnostics > 0 then
    jnv.cell_push, jnv.take_back = true, true
  end
  -- a server publishes every cell of a notebook at its open: the list is
  -- handed to Neovim once for all the publishes that arrive together
  if not st.closed and not st.deliver_pending then
    st.deliver_pending = true
    vim.schedule(function()
      st.deliver_pending = nil
      -- what pulls gave is taken back in the same step the pushed list is
      -- handed on, so the two never show at once
      if jnv.take_back then take_back(client, jnv) end
      if st.closed or jnv.bufs[st.buf] ~= st then return end
      deliver(client, jnv, st.buf, st)
    end)
  end
  return true
end

-- Where the sent cells that have diagnostics are now: the second value of `merged`, without the list.
local function placed_sig(st, buf)
  local lay = CV.layout(buf)
  if not lay then return "" end
  local idx = M.cell_uris(lay, st.uri)
  local sig = {}
  for _, e in ipairs(st.sent) do
    local items = st.diag[e.uri]
    local cell = items and #items > 0 and idx.by_uri[e.uri]
    if cell then sig[#sig + 1] = e.uri .. "@" .. cell.start .. "/" .. cell.stop end
  end
  return table.concat(sig, "\n")
end

-- Does the server of `st` have a diagnostic for a cell?
function M.has_diagnostics(st)
  for _, items in pairs(st.diag) do
    if items[1] ~= nil then return true end
  end
  return false
end

-- The buffer's rows moved (a cell above grew, a cell moved) with no publish:
-- the list is handed on again when a cell's rows are not where it was. The
-- bridge calls it after every change of the buffer while a cell has a
-- diagnostic (BR's watcher), so the list follows every frame of a cell that
-- prints.
function M.remap(client, jnv, buf, st)
  if st.closed or next(st.diag) == nil then return end
  if placed_sig(st, buf) ~= st.pub_sig then deliver(client, jnv, buf, st) end
end

-- ── open, change, save, close ───────────────────────────────────────────────

-- Open the notebook of `buf` on the server (`client`; `jnv` is its bridge
-- table, `st` the state of the buffer): notebookDocument/didOpen.
function M.open(client, jnv, buf, st)
  local lay = CV.layout(buf)
  if not lay then return end
  st.closed, st.closing = nil, nil
  st.lang = lay.lang
  st.diag, st.pulls = {}, {}
  local want = wanted(st, buf, lay)
  st.version = (st.version or 0) + 1
  local cells, docs, sent, by = {}, {}, {}, {}
  for i, w in ipairs(want) do
    cells[i] = { kind = KIND_CODE, document = w.uri }
    docs[i] = { uri = w.uri, languageId = lay.lang, version = 1, text = w.text }
    local e = { uri = w.uri, text = w.text, version = 1 }
    sent[i], by[w.uri] = e, e
    jnv.cells[w.uri] = st
  end
  st.sent, st.by_uri = sent, by
  jnv.send(client, "notebookDocument/didOpen", {
    notebookDocument = { uri = st.uri, notebookType = NOTEBOOK_TYPE, version = st.version, cells = cells },
    cellTextDocuments = docs,
  })
end

-- Close the notebook on the server: notebookDocument/didClose with its cell
-- documents. The cells' diagnostics are taken back from Neovim.
function M.close(client, jnv, buf, st)
  if st.closed then return end
  st.closed, st.closing = true, true
  local had_diag = next(st.diag) ~= nil
  local docs = cell_docs_of(st)
  for _, e in ipairs(st.sent) do jnv.cells[e.uri] = nil end
  st.sent, st.by_uri, st.diag, st.pulls = {}, {}, {}, {}
  jnv.send(client, "notebookDocument/didClose", { notebookDocument = { uri = st.uri }, cellTextDocuments = docs })
  st.closing = nil
  if had_diag then pcall(deliver, client, jnv, buf, st) end
end

-- Bring the server's cells in step with the buffer's: nothing when the sent
-- cells have not changed (a markdown edit, an output row), else one
-- notebookDocument/didChange. Returns true when a message was sent.
function M.sync(client, jnv, buf, st)
  if st.closed or st.closing then return false end
  local lay = CV.layout(buf)
  if not lay then return false end
  if lay.lang ~= st.lang then
    -- another language (the kernel's): the cell documents are opened afresh
    M.close(client, jnv, buf, st)
    M.open(client, jnv, buf, st)
    return true
  end
  local want = wanted(st, buf, lay)
  local old, by = st.sent, st.by_uri
  local same = #old == #want
  if same then
    for i = 1, #want do
      if old[i].uri ~= want[i].uri then same = false; break end
    end
  end
  local new_sent, new_by, changes, opened = {}, {}, {}, {}
  for i, w in ipairs(want) do
    local o = by[w.uri]
    local e
    if o then
      if o.text ~= w.text then
        e = { uri = w.uri, text = w.text, version = o.version + 1 }
        changes[#changes + 1] = { document = { uri = w.uri, version = e.version }, changes = { { text = w.text } } }
      else
        e = o
      end
    else
      e = { uri = w.uri, text = w.text, version = 1 }
      opened[#opened + 1] = { uri = w.uri, languageId = st.lang, version = 1, text = w.text }
    end
    new_sent[i], new_by[w.uri] = e, e
  end
  local closed = {}
  for _, o in ipairs(old) do
    if not new_by[o.uri] then closed[#closed + 1] = { uri = o.uri } end
  end
  local structural = not same or #opened > 0 or #closed > 0
  if not structural and #changes == 0 then return false end
  local cells = {}
  if structural then
    local arr = {}
    for i, e in ipairs(new_sent) do arr[i] = { kind = KIND_CODE, document = e.uri } end
    cells.structure = {
      array = { start = 0, deleteCount = #old, cells = arr },
      didOpen = #opened > 0 and opened or nil,
      didClose = #closed > 0 and closed or nil,
    }
  end
  if #changes > 0 then cells.textContent = changes end
  -- the state first: sending can flush another change of Neovim's, which
  -- must find what this message says
  st.sent, st.by_uri = new_sent, new_by
  st.version = st.version + 1
  local dropped_diag = false
  for _, c in ipairs(closed) do
    jnv.cells[c.uri] = nil
    if st.diag[c.uri] ~= nil then dropped_diag = true end
    st.diag[c.uri], st.pulls[c.uri] = nil, nil
  end
  for _, o in ipairs(opened) do jnv.cells[o.uri] = st end
  jnv.send(client, "notebookDocument/didChange", {
    notebookDocument = { uri = st.uri, version = st.version },
    change = { cells = cells },
  })
  if dropped_diag then deliver(client, jnv, buf, st) end
  return true
end

-- notebookDocument/didSave, when the server asks for it.
function M.save(client, jnv, st)
  if st.closed or type(st.nbsync) ~= "table" or st.nbsync.save ~= true then return end
  jnv.send(client, "notebookDocument/didSave", { notebookDocument = { uri = st.uri } })
end

-- ── pull diagnostics ────────────────────────────────────────────────────────

-- Neovim's textDocument/diagnostic for the buffer, as one pull per sent
-- cell. `orig` is the client's own request function; `handler` is Neovim's.
-- Answers {kind = "full", items = <every cell's, on buffer rows>}. A cell
-- that errors counts as none (logged once per client); a cancelled pull
-- (Neovim made a newer one) is dropped, a server's own cancel is handed on
-- as the error, so Neovim retriggers as it does for a document. A push
-- client's pull (jnv.cell_push, also one that became so while the pull was
-- out) is answered with no items: the pushes carry them.
function M.pull(client, jnv, orig, buf, st, params, handler, bufnr)
  local inner = handler or client.handlers[PULL] or vim.lsp.handlers[PULL]
  local ctx = { method = PULL, client_id = client.id, bufnr = buf, params = params }
  local list = {}
  if not jnv.cell_push then
    for i, e in ipairs(st.sent) do list[i] = e end
  end
  local results, pending = {}, #list
  local finished, cancelled, server_cancel = false, false, nil
  local function finish()
    if finished then return end
    finished = true
    if cancelled or not inner then return end
    if jnv.cell_push then return inner(nil, { kind = "full", items = {} }, ctx) end
    if server_cancel then return inner(server_cancel, nil, ctx) end
    if not handler then
      -- Neovim's own pull: what it is given now may have to be taken back
      local shown = jnv.pull_shown or {}
      jnv.pull_shown = shown
      shown[buf] = shown[buf] or {}
      shown[buf][tostring(params.identifier)] = ctx
    end
    local out = {}
    local lay = api.nvim_buf_is_valid(buf) and CV.layout(buf)
    if lay then
      local idx = M.cell_uris(lay, st.uri)
      for _, e in ipairs(list) do
        local items, cell = results[e.uri], idx.by_uri[e.uri]
        if items and cell and st.by_uri[e.uri] then
          local rows = cell.stop - cell.start
          for _, d in ipairs(items) do
            local r = d.range
            if type(r) == "table" and r.start and r["end"] then
              local nd = vim.tbl_extend("force", {}, d)
              nd.range = map_range(r, cell.start, rows)
              if type(d.relatedInformation) == "table" then nd.relatedInformation = map_related(d.relatedInformation, idx, st) end
              out[#out + 1] = nd
            end
          end
        end
      end
    end
    return inner(nil, { kind = "full", items = out }, ctx)
  end
  if pending == 0 then
    vim.schedule(finish)
    return true, 0
  end
  local first_id
  for _, e in ipairs(list) do
    local prev = st.pulls[e.uri]
    local uri = e.uri
    local done = false
    local function got(err, result)
      if done then return end
      done = true
      if err then
        if err.code == REQUEST_CANCELLED then
          cancelled = true
        elseif err.code == SERVER_CANCELLED then
          server_cancel = server_cancel or err
        else
          st.pulls[uri] = nil
          if not jnv.pull_error_logged then
            jnv.pull_error_logged = true
            pcall(function()
              require("jupynvim.log").warn("lsp: " .. PULL .. " of a notebook cell failed for "
                .. tostring(client.name) .. " (counted as no diagnostics): " .. tostring(err.message or err.code))
            end)
          end
        end
      elseif type(result) == "table" then
        if result.kind == "unchanged" then
          if prev then
            results[uri] = prev.items
            if result.resultId ~= nil and st.pulls[uri] == prev then prev.rid = result.resultId end
          end
        else
          local items = type(result.items) == "table" and result.items or {}
          results[uri] = items
          if st.by_uri[uri] then st.pulls[uri] = { rid = result.resultId, items = items } end
        end
      end
      pending = pending - 1
      if pending == 0 then finish() end
    end
    local p = { textDocument = { uri = uri }, identifier = params.identifier,
                previousResultId = prev and prev.rid or nil }
    local ok, id = orig(client, PULL, p, got, bufnr)
    if not ok then got(nil, nil) else first_id = first_id or id end
  end
  return true, first_id or 0
end

return M
