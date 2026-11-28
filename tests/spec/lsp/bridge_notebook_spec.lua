-- Notebook mode: a server that supports the LSP notebook protocol is told the
-- notebook the way VS Code tells it.
--
-- A server whose notebookDocumentSync names the notebook gets no
-- textDocument/* message about the notebook buffer. It gets
-- notebookDocument/didOpen with the notebook's file URI and the code cells
-- only (a cell document per cell, vscode-notebook-cell:<path>#<id>, the
-- cell's exact text), notebookDocument/didChange when the set of those cells
-- or the text of one changes, didSave when it asks for it, and didClose. Its
-- push diagnostics are given back to Neovim on the buffer's own rows, and a
-- pull Neovim makes for the buffer is one pull per cell
-- (lua/jupynvim/lsp/notebook.lua, lua/jupynvim/lsp/bridge.lua).
--
-- The servers are tests/lib/lsp/fake_server.py processes (never in-process),
-- so capabilities, framing and sync are the real client's. What a server
-- holds is read back with its own fake/state request; the expectations come
-- from an oracle written here from the buffer and the cell types alone, never
-- from the module under test.
--
--   N1  own client: no textDocument/* about the buffer, a file URI, the code
--       cells only with their exact text, cell URIs (encoded ids, `~<index>`
--       for a duplicate id), a remote notebook's bare path, the foreign
--       client's close-then-open
--   N2  the server's cells equal the oracle after every edit, structure
--       change (one array replace, didOpen and didClose only for the cells
--       that came and went), type change, reload, language change, close and
--       reopen; versions
--   N3  push diagnostics: mapped by the layout at publish time, a cell that
--       grew above, a move, a removal, nothing for a gone cell URI
--   N3b while a cell prints a row every 50 ms (review of 2026-11-27): the diagnostics a server pushed for the cells
--       below are on their rows of now after every frame (what Neovim stores, a quickfix list), and a code edit made
--       then reaches the server though nothing was sent since the open (Neovim's own wait for a quiet moment before it
--       sends starts again with every frame)
--   N4  pull on a foreign client: one request per sent cell with its
--       previousResultId, `unchanged` reuses, an erroring cell gives none
--       (logged once), Neovim's own re-pulls and workspace/diagnostic/refresh;
--       a pushing own client is never pulled; a foreign client whose server
--       pushes a cell's diagnostics and answers the pull as well shows each
--       once (started on the notebook, or reused from a .py file; the push
--       before or after the first pull answer; after an edit and :e!)
--   N5  an own client's initialize carries no pull diagnostics; a foreign
--       client's does; the config's own before_init still runs
--   N6  the mode rule: selector shapes, pylsp, basedpyright (own and
--       foreign), a server in NO_CELL_PULL
--   N7  didSave when the server asks for it, never when it does not; didClose
--       on wipeout, :bdelete and detach; a request on a row that is no code
--       row gets nil (the translated requests are translate_spec.lua's)
--   N8  the bridge's other paths in notebook mode
--   N10 an answer in flight while the plugin draws outputs (F19): hover, signatureHelp, inlayHint, documentHighlight,
--       completion, a rename and a workspace/applyEdit with the cells' versions reach Neovim as on a file whose text
--       did not change, and are dropped or refused when the code changed meanwhile, whichever client answers last
--       (the plugin's own kernel client, kept waiting by a busy kernel, too: the hover's range on the rows now); in a
--       session whose main loop turns (tests/lib/lsp/mainloop.lua) a hover or signature float stays while frames
--       move the cursor, beside its text, and a real move, typing or a frame after a code change closes it
--   N11 an edit applied after a menu, an input or any delay (F22, T24): the code actions that fix c1 and c3 picked
--       from the menu (changes, documentChanges with the cells' versions), a completion's auto-import accepted after
--       its menu, a round of two servers, with outputs drawn meanwhile (Z3, Z2n, Z4, Z5n); a character typed
--       meanwhile is Neovim's own rule
--
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/bridge_notebook_spec.lua" -c 'cquit 3'
-- from the repository root, inside tests/lib/suite/test_env.sh.

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end

vim.notify = function() end

local ROOT = vim.fn.getcwd()
local FAKE = ROOT .. "/tests/lib/lsp/fake_server.py"
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local CellMode = require("jupynvim.notebook.cellmode")
local Log = require("jupynvim.log")
local have_br, BR = pcall(require, "jupynvim.lsp.bridge")
if not have_br then BR = nil end
J.setup({ log_level = "warn" })

-- the hooks the plugin has for a language server (nil on a tree that has none:
-- the checks then fail on their own)
local function lsp_refresh(buf)
  local m = require("jupynvim.lsp")
  if m.refresh then return m.refresh(buf) end
end
local function lsp_close(buf)
  local m = require("jupynvim.lsp")
  if m.close then return m.close(buf) end
end

local function wait_for(fn, ms) return vim.wait(ms or 5000, fn, 10) end
local function poll_for(fn, ms)
  local deadline = vim.uv.hrtime() / 1e6 + (ms or 5000)
  while true do
    local v = fn()
    if v then return v end
    if vim.uv.hrtime() / 1e6 > deadline then return false end
    vim.wait(20)
  end
end
local function dump(t) return vim.inspect(t):gsub("%s+", " ") end

-- the plugin's warnings, captured (the error of a pulled cell is logged once)
local warned = {}
do
  local orig = Log.warn
  Log.warn = function(...)
    warned[#warned + 1] = table.concat({ ... }, " ")
    return orig(...)
  end
end

-- ── the fake servers ───────────────────────────────────────────────────────
local SEL_PY = { { notebook = { notebookType = "jupyter-notebook", scheme = "file" }, cells = { { language = "python" } } } }

local function nb_caps(o)
  o = o or {}
  local c = {
    textDocumentSync = { openClose = true, change = o.change or 2, save = o.text_save or nil },
    notebookDocumentSync = { notebookSelector = o.selector or SEL_PY, save = o.save or false },
  }
  if o.pull then c.diagnosticProvider = { interFileDependencies = false, workspaceDiagnostics = false } end
  return c
end

local function fake_cmd(name, caps, push)
  local cmd = { "python3", "-I", FAKE, "--log", tmp .. "/" .. name .. ".log", "--caps", vim.json.encode(caps), "--name", name }
  if push then cmd[#cmd + 1] = "--push" end
  return cmd
end

local function log_records(name)
  local out = {}
  local f = io.open(tmp .. "/" .. name .. ".log")
  if not f then return out end
  for line in f:lines() do
    local ok, rec = pcall(vim.json.decode, line)
    if ok and rec then out[#out + 1] = rec end
  end
  f:close()
  return out
end

-- the messages the server received, in order: { seq, method, params, id }
local function received(name)
  local out = {}
  for _, r in ipairs(log_records(name)) do
    local m = r.msg
    if r.dir == "in" and m and m.method then
      out[#out + 1] = { seq = r.seq, method = m.method, params = m.params or {}, id = m.id }
    end
  end
  return out
end

local function count(name, method, pred)
  local n = 0
  for _, m in ipairs(received(name)) do
    if m.method == method and (not pred or pred(m.params, m)) then n = n + 1 end
  end
  return n
end

-- every textDocument/* message (a notification or a request) about `uri`
local function text_doc_messages(name, uri)
  local out = {}
  for _, m in ipairs(received(name)) do
    local td = m.params.textDocument
    if m.method:sub(1, 13) == "textDocument/" and type(td) == "table" and td.uri == uri then
      out[#out + 1] = m.method
    end
  end
  return out
end

vim.lsp.config("nbfake", { cmd = fake_cmd("nbfake", nb_caps({ save = true, text_save = true })), filetypes = { "python", "julia" } })
vim.lsp.enable({ "nbfake" })

local function client_of(buf, name) return vim.lsp.get_clients({ bufnr = buf, name = name })[1] end

local function fake_state(client, buf)
  local res = client:request_sync("fake/state", {}, 5000, buf)
  return res and res.result or nil
end

-- the cell document `uri` of fake/state `st` ({} when the server has none)
local function cdoc(st, uri) return st and st.cells and st.cells[uri] or {} end

-- ── notebooks ───────────────────────────────────────────────────────────────
local function write_nb(name, cells, lang)
  lang = lang or "python"
  local p = tmp .. "/" .. name .. ".ipynb"
  local cs = {}
  for i, c in ipairs(cells) do
    local ty, src = c[1], c[2]
    local cc = { cell_type = ty, id = c.id or ("c" .. i), metadata = vim.empty_dict(), source = src }
    if ty == "code" then cc.execution_count = vim.NIL; cc.outputs = c.outputs or {} end
    cs[#cs + 1] = cc
  end
  local f = io.open(p, "w")
  f:write(vim.json.encode({
    cells = cs, nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = lang, language = lang, name = lang == "python" and "python3" or lang },
                 language_info = { name = lang } },
  }))
  f:close()
  return p
end

-- open `path`; the kernel start after the open is held back
local function edit(path)
  local start_kernel = J.start_kernel
  J.start_kernel = function() end
  local ok, res = pcall(function()
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local buf = vim.fn.bufnr(path)
    vim.wait(4000, function() return NB.get(buf) ~= nil and vim.b[buf].jupynvim_filetype ~= nil end, 20)
    vim.wait(300)
    return buf
  end)
  J.start_kernel = start_kernel
  if not ok then error(res, 0) end
  return res
end

-- the client is up and holds the notebook of `buf`
local function settle(buf, name)
  name = name or "nbfake"
  local uri = vim.uri_from_bufnr(buf)
  wait_for(function() local c = client_of(buf, name); return c ~= nil and c.initialized end, 8000)
  local c = client_of(buf, name)
  if c then
    poll_for(function()
      local st = fake_state(c, buf)
      return st and st.nb[uri] ~= nil
    end, 5000)
  end
  return c
end

local function set_modifiable(buf) vim.bo[buf].modifiable = true end

local function row_of_text(buf, needle)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if l:find(needle, 1, true) then return i - 1 end
  end
end

-- ── the oracle: the cells a notebook server must hold ─────────────────────────
local function enc(id)
  return (id:gsub("[^%w%-%._~]", function(ch) return ("%%%02x"):format(ch:byte()) end))
end

-- { id, uri, text } of the code cells of `buf`, in order. The text is the
-- cell's source rows joined by newlines, as the buffer holds them with the
-- escape of a marker-like row taken off.
local function oracle(buf)
  local nb = NB.get(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local cells, cur, in_out = {}, { rows = {} }, false
  for _, l in ipairs(lines) do
    if l == NB.CELL_SEP then
      cells[#cells + 1] = cur
      cur, in_out = { rows = {} }, false
    elseif l == NB.OUT_SEP then
      in_out = true
    elseif not in_out then
      if #l > #NB.OUT_SEP and l:byte(-1) == 32 and NB._marker_ish(l) then l = l:sub(1, -2) end
      cur.rows[#cur.rows + 1] = l
    end
  end
  cells[#cells + 1] = cur
  local nburi = vim.uri_from_bufnr(buf)
  local out, seen = {}, {}
  for i, c in ipairs(cells) do
    local m = nb.cells[i]
    local id = m and m.id or ("cell" .. i)
    local frag = enc(id)
    if seen[frag] then frag = frag .. "~" .. i end
    seen[frag] = true
    if m and m.cell_type == "code" then
      out[#out + 1] = { id = id, uri = "vscode-notebook-cell:" .. nburi:sub(6) .. "#" .. frag, text = table.concat(c.rows, "\n") }
    end
  end
  return out
end

local prevs = {} -- buf -> { uris = {...}, docs = { uri = { text, version } }, version }

-- the server's cells of `buf` (`name`'s client) are the oracle's; the
-- versions follow the rule (a text change is +1, a new cell is 1, the
-- notebook moves +1 for a change and stays for none)
local function check_cells(label, buf, name, expect_change, loose)
  name = name or "nbfake"
  local c = client_of(buf, name)
  local st = c and fake_state(c, buf)
  local uri = vim.uri_from_bufnr(buf)
  local nbs = st and st.nb[uri]
  if not nbs then chk(label .. ": the server holds the notebook", false, "no notebook " .. uri); return end
  local want = oracle(buf)
  local got_uris, want_uris = {}, {}
  for i, x in ipairs(nbs.cells) do got_uris[i] = x.document end
  for i, x in ipairs(want) do want_uris[i] = x.uri end
  chk(label .. ": the server's cells are the code cells in order", vim.deep_equal(got_uris, want_uris),
      dump(got_uris) .. " wanted " .. dump(want_uris))
  local kinds_ok = true
  for _, x in ipairs(nbs.cells) do if x.kind ~= 2 then kinds_ok = false end end
  chk(label .. ": every cell is a code cell (kind 2)", kinds_ok)
  local prefix = "vscode-notebook-cell:" .. uri:sub(6) .. "#"
  local texts_ok, detail = true, nil
  for _, w in ipairs(want) do
    local d = st.cells[w.uri]
    if not d or d.text ~= w.text then texts_ok = false; detail = (detail or "") .. ("%s: server %q wanted %q; "):format(w.uri, d and d.text, w.text) end
    if d and d.languageId ~= "python" then texts_ok = false; detail = (detail or "") .. "languageId " .. tostring(d.languageId) end
  end
  chk(label .. ": every cell holds its exact text", texts_ok, detail)
  local extra = {}
  for u in pairs(st.cells) do
    if u:sub(1, #prefix) == prefix then
      local found = false
      for _, w in ipairs(want) do if w.uri == u then found = true end end
      if not found then extra[#extra + 1] = u end
    end
  end
  chk(label .. ": no document of a cell that is gone", #extra == 0, dump(extra))
  -- versions
  local prev = prevs[buf]
  local changed = false
  local vers_ok, vdetail = true, nil
  for _, w in ipairs(want) do
    local d = st.cells[w.uri]
    local p = prev and prev.docs[w.uri]
    local ev
    if not p then ev = 1; changed = true
    elseif p.text ~= w.text then ev = p.version + 1; changed = true
    else ev = p.version end
    if d and d.version ~= ev then vers_ok = false; vdetail = (vdetail or "") .. ("%s version %s wanted %s; "):format(w.uri, tostring(d.version), ev) end
  end
  if prev then
    for u in pairs(prev.docs) do
      local found = false
      for _, w in ipairs(want) do if w.uri == u then found = true end end
      if not found then changed = true end
    end
    if not vim.deep_equal(prev.uris, want_uris) then changed = true end
  end
  -- a step that is several edits with a backend round trip between them (the
  -- undo of a cell operation) can reach the server as more than one change
  if not loose then chk(label .. ": cell versions follow the rule", vers_ok, vdetail) end
  if prev and not loose then
    local ev = prev.version + (changed and 1 or 0)
    chk(label .. ": the notebook version " .. (changed and "moved by one" or "did not move"), nbs.version == ev,
        ("server %s wanted %s"):format(tostring(nbs.version), ev))
    if expect_change ~= nil then
      chk(label .. ": a message was " .. (expect_change and "" or "not ") .. "sent", changed == expect_change,
          "changed=" .. tostring(changed))
    end
  end
  local docs = {}
  for _, w in ipairs(want) do docs[w.uri] = { text = w.text, version = (st.cells[w.uri] or {}).version } end
  prevs[buf] = { uris = want_uris, docs = docs, version = nbs.version }
end

local function nb_messages(name, uri)
  local out = {}
  for _, m in ipairs(received(name)) do
    local nbd = m.params.notebookDocument
    if m.method:sub(1, 17) == "notebookDocument/" and type(nbd) == "table" and nbd.uri == uri then
      out[#out + 1] = m
    end
  end
  return out
end

local function last_nb_change(name, uri)
  local last
  for _, m in ipairs(nb_messages(name, uri)) do
    if m.method == "notebookDocument/didChange" then last = m.params end
  end
  return last
end

-- ═══ N1: an own client ══════════════════════════════════════════════════════
io.write("-- N1 own client\n")
local N1_PATH = write_nb("n1 a#b%é", {
  { "code", "import numpy as np\ndef helper():\n    return 1", id = "c1",
    outputs = { { output_type = "execute_result", execution_count = 1, metadata = vim.empty_dict(),
                  data = { ["text/plain"] = "1" } } } },
  { "markdown", "# Title\nwords", id = "m1" },
  { "code", "x = np.arange(3)\ny = helper()\nx", id = "a b#c%é" },
  { "raw", "raw text", id = "r1" },
  { "code", "%matplotlib inline\n!ls\nz = ERR", id = "c4" },
  { "code", "", id = "c5" },
  { "code", "# %%[jupynvim:cell-sep]\nmarker = 1", id = "c6" },
  { "markdown", "tail", id = "m2" },
})
local bufN1 = edit(N1_PATH)
local cN1 = settle(bufN1)
local uriN1 = vim.uri_from_bufnr(bufN1)
chk("N1 the notebook opened and nbfake is attached", cN1 ~= nil and NB.get(bufN1) ~= nil)
chk("N1 the buffer's URI is a file URI (encoded)", uriN1:sub(1, 8) == "file:///" and uriN1:find("a%%23b%%25", 1) ~= nil, uriN1)
do
  local tdm = text_doc_messages("nbfake", uriN1)
  chk("N1 the log holds no textDocument/* message about the buffer", #tdm == 0, dump(tdm))
  local st = cN1 and fake_state(cN1, bufN1)
  local opened = st and st.notebooks[uriN1]
  chk("N1 notebookDocument/didOpen carries the buffer's file URI", opened ~= nil and opened.notebookDocument.uri == uriN1)
  chk("N1 the notebook type is jupyter-notebook", opened and opened.notebookDocument.notebookType == "jupyter-notebook")
  local want = oracle(bufN1)
  chk("N1 only the code cells are sent (five)", #want == 5 and opened and #opened.notebookDocument.cells == 5,
      opened and tostring(#opened.notebookDocument.cells))
  check_cells("N1", bufN1)
  chk("N1 the cell URI is vscode-notebook-cell: + the notebook URI without file: + # + the encoded id",
      want[1].uri == "vscode-notebook-cell:" .. uriN1:sub(6) .. "#c1", want[1].uri)
  chk("N1 an id with a space, # and % and a non-ASCII letter is percent-encoded",
      want[2].uri:sub(-#"#a%20b%23c%25%c3%a9") == "#a%20b%23c%25%c3%a9", want[2].uri)
  chk("N1 a magic row and an empty cell are sent exactly", cdoc(st, want[3].uri).text == "%matplotlib inline\n!ls\nz = ERR"
      and cdoc(st, want[4].uri).text == "", dump(cdoc(st, want[3].uri)))
  chk("N1 a source row that reads like a marker is sent without its escape space",
      cdoc(st, want[5].uri).text == "# %%[jupynvim:cell-sep]\nmarker = 1", dump(cdoc(st, want[5].uri).text))
  local d1 = cdoc(st, want[1].uri)
  chk("N1 an output row never reaches the server", d1.text == "import numpy as np\ndef helper():\n    return 1")
  chk("N1 every cell is opened at version 1 as python", d1.version == 1 and d1.languageId == "python")
  chk("N1 the notebook is opened at version 1", opened and opened.notebookDocument.version == 1)
end

-- duplicate cell ids in one notebook (a copied notebook has them). The backend
-- gives a repeated id a fresh one at the open (the first cell keeps its id), so
-- the server's cell documents are named by distinct ids; a model that repeats
-- an id anyway (nothing in the open makes one, but an older backend's answer
-- could) gets `~<index>` for the repeats, which the second half drives.
do
  local p = write_nb("n1dup", {
    { "code", "one = 1", id = "dup" }, { "code", "two = 2", id = "dup" },
    { "markdown", "md", id = "dup" }, { "code", "three = 3", id = "dup" },
  })
  local buf = edit(p)
  local c = settle(buf)
  local uri = vim.uri_from_bufnr(buf)
  local st = c and fake_state(c, buf)
  local nbs = st and st.nb[uri]
  local got = {}
  for _, x in ipairs(nbs and nbs.cells or {}) do got[#got + 1] = x.document:match("#(.*)$") end
  local distinct = {}
  for _, id in ipairs(got) do distinct[id] = true end
  chk("N1 a repeated id in the file: the first cell keeps it and the others have ids of their own",
      #got == 3 and got[1] == "dup" and vim.tbl_count(distinct) == 3 and not vim.tbl_contains(got, "dup~2"), dump(got))
  check_cells("N1 duplicate ids in the file", buf)
  set_modifiable(buf)
  local r = row_of_text(buf, "two = 2")
  vim.api.nvim_buf_set_text(buf, r, 7, r, 7, { "2" })
  vim.wait(60)
  check_cells("N1 duplicate ids in the file, after an edit of the second", buf, nil, true)
  -- the model repeats an id: the repeats are `~<index>` (the first keeps the plain id)
  local nb = NB.get(buf)
  for i = 1, 4 do nb.cells[i].id = "dup" end
  nb._lsp_gen = (nb._lsp_gen or 0) + 1
  require("jupynvim.lsp").refresh(buf)
  wait_for(function()
    local s2 = fake_state(c, buf)
    local n2 = s2 and s2.nb[uri]
    if not n2 or #n2.cells ~= 3 then return false end
    return n2.cells[2].document:match("#(.*)$") == "dup~2"
  end, 3000)
  got = {}
  nbs = fake_state(c, buf).nb[uri]
  for _, x in ipairs(nbs and nbs.cells or {}) do got[#got + 1] = x.document:match("#(.*)$") end
  chk("N1 a model that repeats an id gets ~<index> (the first keeps the plain id)", vim.deep_equal(got, { "dup", "dup~2", "dup~4" }), dump(got))
  check_cells("N1 a model that repeats an id", buf, nil, nil, true)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- a remote notebook: its buffer is named by the path on the remote (a bare
-- path), and that is the notebook URI the server is told, whatever machine
-- the buffer's file is on
do
  local rhome = tmp .. "/rhome"
  vim.fn.mkdir(rhome, "p")
  J.config.remote = J.config.remote or {}
  J.config.remote.nbstub = {
    host = "nbstub.invalid",
    transport_cmd = { "env", "JNV_SIDE=remote", "HOME=" .. rhome,
                      vim.env.JUPYNVIM_TEST_CORE or vim.fn.fnamemodify("core/target/release/jupynvim-core", ":p") },
  }
  local p = write_nb("n1 remote", {
    { "code", "import os\nos.getcwd()", id = "r1" },
    { "markdown", "# remote", id = "rm" },
    { "code", "y = ERR", id = "r2" },
  })
  local start_kernel = J.start_kernel
  J.start_kernel = function() end
  local okr, buf = pcall(function()
    J.use_remote("nbstub")
    return J.open(p, { alias = "nbstub" })
  end)
  vim.wait(500)
  chk("N1 remote: the notebook opened on its remote backend", okr and buf and NB.get(buf) ~= nil and NB.get(buf).alias == "nbstub",
      okr and tostring(NB.get(buf or -1) and NB.get(buf).alias) or tostring(buf))
  if okr and buf and NB.get(buf) then
    local c = settle(buf)
    local uri = vim.uri_from_bufnr(buf)
    chk("N1 remote: nbfake is attached", c ~= nil)
    local st = c and fake_state(c, buf)
    local nbs = st and st.nb[uri]
    chk("N1 remote: the notebook URI is the buffer's bare path as a file URI",
        nbs ~= nil and uri == vim.uri_from_fname(vim.api.nvim_buf_get_name(buf)) and uri:sub(1, 8) == "file:///", uri)
    chk("N1 remote: no textDocument/* about it", #text_doc_messages("nbfake", uri) == 0, dump(text_doc_messages("nbfake", uri)))
    check_cells("N1 remote", buf)
    set_modifiable(buf)
    local r = row_of_text(buf, "y = ERR")
    vim.api.nvim_buf_set_text(buf, r, 0, r, 0, { "x" })
    vim.wait(60)
    check_cells("N1 remote after an edit", buf, nil, true)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  J.start_kernel = start_kernel
  pcall(J.use_local)
end

-- ═══ N2: the cells follow every change ══════════════════════════════════════
io.write("-- N2 the cells follow\n")
local N2_PATH = write_nb("n2", {
  { "code", "import os\nvalue = 1", id = "c1" },
  { "markdown", "# heading\nsome words", id = "m1" },
  { "code", "def f(a):\n    return a\nf(1)", id = "c3" },
  { "code", "tail = 3", id = "c4" },
})
local bufN2 = edit(N2_PATH)
local cN2 = settle(bufN2)
local uriN2 = vim.uri_from_bufnr(bufN2)
local nN2 = NB.get(bufN2)
check_cells("N2 open", bufN2)

local function step(label, fn, expect_change, loose)
  local tick = vim.api.nvim_buf_get_changedtick(bufN2)
  set_modifiable(bufN2)
  fn()
  vim.wait(60)
  chk(label .. ": the buffer changed", vim.api.nvim_buf_get_changedtick(bufN2) ~= tick)
  check_cells(label, bufN2, nil, expect_change, loose)
end

do
  local r = row_of_text(bufN2, "value = 1")
  step("N2 typing in a code row", function() vim.api.nvim_buf_set_text(bufN2, r, 9, r, 9, { "0" }) end, true)
  local ch = last_nb_change("nbfake", uriN2)
  local tc = ch and ch.change.cells and ch.change.cells.textContent
  chk("N2 a text change is one entry with the cell's full text and no structure change",
      ch and ch.change.cells.structure == nil and tc and #tc == 1 and tc[1].changes[1].range == nil
      and tc[1].changes[1].text == "import os\nvalue = 10", dump(ch and ch.change))
  chk("N2 the entry names the cell at its new version (2)", tc and tc[1].document.version == 2, dump(tc))
end

do
  local r = row_of_text(bufN2, "some words")
  local n0 = count("nbfake", "notebookDocument/didChange")
  step("N2 typing in a markdown row", function() vim.api.nvim_buf_set_text(bufN2, r, 4, r, 4, { "more " }) end, false)
  chk("N2 a markdown edit sends no notebook message", count("nbfake", "notebookDocument/didChange") == n0)
end

do
  local r = row_of_text(bufN2, "return a")
  step("N2 a row added in a code cell", function() vim.api.nvim_buf_set_lines(bufN2, r + 1, r + 1, false, { "    # added" }) end, true)
  step("N2 a row removed from a code cell", function() vim.api.nvim_buf_set_lines(bufN2, r + 1, r + 2, false, {}) end, true)
  step("N2 the last code row emptied", function()
    local t = row_of_text(bufN2, "tail = 3")
    vim.api.nvim_buf_set_lines(bufN2, t, t + 1, false, { "" })
  end, true)
  step("N2 the last code row typed again", function()
    local rg = CellMode.ranges(bufN2)[4]
    vim.api.nvim_buf_set_lines(bufN2, rg.start, rg.start + 1, false, { "tail = 3" })
  end, true)
end

-- output rows written by a run and cleared never reach the server
do
  local c3 = nN2.cells[3]
  local n0 = count("nbfake", "notebookDocument/didChange")
  step("N2 output rows written", function()
    c3.outputs = { { output_type = "stream", name = "stdout", text = "out one\nout two\n" } }
    J._apply_output_sync(nN2, { [c3.id] = true })
  end, false)
  step("N2 outputs cleared", function() J.clear_outputs(bufN2) end, false)
  chk("N2 output rows sent no notebook message", count("nbfake", "notebookDocument/didChange") == n0)
end

-- cell add, move, delete and their undo and redo (each a backend round trip)
local function cell_op(fn)
  fn()
  wait_for(function() return (J._cellops[bufN2] or 0) == 0 end, 5000)
  vim.wait(200)
end
local function cursor_to_cell(idx)
  local r = CellMode.ranges(bufN2)[idx]
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
end
local function cell_index(id)
  for i, c in ipairs(nN2.cells) do if c.id == id then return i end end
end
local function order() return table.concat(vim.tbl_map(function(c) return c.id end, nN2.cells), ",") end

do
  cursor_to_cell(1)
  local n0 = #nN2.cells
  local sent0 = #oracle(bufN2)
  step("N2 a cell added", function() cell_op(function() J.add_cell(bufN2, "below") end) end, true)
  chk("N2 the cell was added (precondition)", #nN2.cells == n0 + 1)
  local ch = last_nb_change("nbfake", uriN2)
  local st = ch and ch.change.cells.structure
  chk("N2 an added cell is one array change replacing the whole list, with a didOpen for it only",
      st and st.array.start == 0 and st.array.deleteCount == sent0 and #st.array.cells == sent0 + 1
      and st.didOpen and #st.didOpen == 1 and st.didClose == nil,
      dump(st and { a = st.array.start, d = st.array.deleteCount, n = #st.array.cells, o = st.didOpen and #st.didOpen }))
  local new_id = nN2.cells[2].id
  step("N2 text typed into the new cell", function()
    local r = CellMode.ranges(bufN2)[2]
    vim.api.nvim_buf_set_lines(bufN2, r.start, r.stop, false, { "new = 1", "new" })
  end, true)
  -- a code cell moved past a markdown cell: the code cells keep their order
  cursor_to_cell(cell_index(new_id))
  local order0 = order()
  local n_msgs = count("nbfake", "notebookDocument/didChange")
  step("N2 a code cell moved past a markdown cell", function() cell_op(function() J.move_cell(bufN2, 1) end) end, false)
  chk("N2 the cell was moved (precondition)", order() ~= order0, order0 .. " -> " .. order())
  chk("N2 a move that leaves the code cells' order sends nothing", count("nbfake", "notebookDocument/didChange") == n_msgs)
  -- past a code cell: the order of the sent cells changes
  cursor_to_cell(cell_index(new_id))
  order0 = order()
  local before_n = #oracle(bufN2)
  step("N2 a code cell moved past a code cell", function() cell_op(function() J.move_cell(bufN2, 1) end) end, true)
  chk("N2 the cell was moved again (precondition)", order() ~= order0, order0 .. " -> " .. order())
  ch = last_nb_change("nbfake", uriN2)
  st = ch and ch.change.cells.structure
  chk("N2 a move is one array change with no didOpen and no didClose",
      st and st.array.start == 0 and st.array.deleteCount == before_n and #st.array.cells == before_n
      and st.didOpen == nil and st.didClose == nil, dump(st))
  step("N2 that move undone", function() cell_op(function() CellMode.undo_cell(bufN2, J) end) end, nil, true)
  step("N2 that move redone", function() cell_op(function() CellMode.redo_cell(bufN2, J) end) end, nil, true)
  -- a code cell deleted: one didClose; undo opens it again
  cursor_to_cell(cell_index(new_id))
  local n1 = #nN2.cells
  step("N2 a cell deleted", function() cell_op(function() J.delete_cell(bufN2) end) end, true)
  chk("N2 the cell was deleted (precondition)", #nN2.cells == n1 - 1)
  ch = last_nb_change("nbfake", uriN2)
  st = ch and ch.change.cells.structure
  chk("N2 a delete is one array change with a didClose for it only",
      st and st.array.start == 0 and st.didClose and #st.didClose == 1 and st.didOpen == nil, dump(st))
  step("N2 that delete undone", function() cell_op(function() CellMode.undo_cell(bufN2, J) end) end, nil, true)
  chk("N2 the delete was undone (precondition)", #nN2.cells == n1)
  step("N2 that delete redone", function() cell_op(function() CellMode.redo_cell(bufN2, J) end) end, nil, true)
  step("N2 the delete undone again", function() cell_op(function() CellMode.undo_cell(bufN2, J) end) end, nil, true)
end

-- undo and redo of text edits
do
  local r = row_of_text(bufN2, "import os")
  step("N2 a row typed", function() vim.api.nvim_buf_set_text(bufN2, r, 0, r, 0, { "# " }) end, true)
  step("N2 that edit undone", function() vim.api.nvim_buf_call(bufN2, function() vim.cmd("silent undo") end) end, true)
  step("N2 that edit redone", function() vim.api.nvim_buf_call(bufN2, function() vim.cmd("silent redo") end) end, true)
end

-- a cell type change: the text does not change, the cell set does
do
  local rg = CellMode.ranges(bufN2)
  local code_idx
  for i, c in ipairs(nN2.cells) do if c.cell_type == "code" and i > 1 then code_idx = i; break end end
  vim.api.nvim_win_set_cursor(0, { rg[code_idx].start + 1, 0 })
  local tick = vim.api.nvim_buf_get_changedtick(bufN2)
  local n_before = #oracle(bufN2)
  J.set_cell_type(bufN2, "markdown")
  vim.wait(150)
  chk("N2 a type change does not change the buffer text", vim.api.nvim_buf_get_changedtick(bufN2) == tick)
  check_cells("N2 code made markdown", bufN2, nil, true)
  chk("N2 the cell left the server (one fewer)", #oracle(bufN2) == n_before - 1)
  local ch = last_nb_change("nbfake", uriN2)
  local st = ch and ch.change.cells.structure
  chk("N2 a code cell made markdown is a didClose in one array change", st and st.didClose and #st.didClose == 1 and st.didOpen == nil, dump(st))
  J.set_cell_type(bufN2, "code")
  vim.wait(150)
  check_cells("N2 markdown made code again", bufN2, nil, true)
  ch = last_nb_change("nbfake", uriN2)
  st = ch and ch.change.cells.structure
  chk("N2 a markdown cell made code is a didOpen with its text", st and st.didOpen and #st.didOpen == 1 and st.didClose == nil
      and st.didOpen[1].version == 1 and st.didOpen[1].languageId == "python", dump(st))
end

-- :e! reload of the buffer
do
  local start_kernel = J.start_kernel
  J.start_kernel = function() end
  local tick = vim.api.nvim_buf_get_changedtick(bufN2)
  vim.bo[bufN2].modified = false
  local ok, err = pcall(function()
    vim.cmd("silent edit!")
    vim.wait(1500)
  end)
  J.start_kernel = start_kernel
  chk("N2 :e! ran", ok, tostring(err))
  chk("N2 :e! reloaded the buffer (precondition)", vim.api.nvim_buf_get_changedtick(bufN2) ~= tick)
  prevs[bufN2] = nil
  check_cells("N2 after :e!", bufN2)
  chk("N2 after :e! the server was never sent a textDocument/* message", #text_doc_messages("nbfake", uriN2) == 0,
      dump(text_doc_messages("nbfake", uriN2)))
end

-- a long run of random edits: the server never drifts
do
  math.randomseed(20261119)
  local fine, detail = true, nil
  for i = 1, 40 do
    local r = CellMode.ranges(bufN2)
    local c = math.random(1, #r)
    local rng = r[c]
    local row = math.random(rng.start, math.max(rng.start, rng.stop - 1))
    local line = vim.api.nvim_buf_get_lines(bufN2, row, row + 1, false)[1] or ""
    local op = math.random(1, 3)
    set_modifiable(bufN2)
    if op == 1 and not line:find("[\128-\255]") then
      local c1 = math.random(0, #line)
      local c2 = math.random(c1, #line)
      vim.api.nvim_buf_set_text(bufN2, row, c1, row, c2, { "q" .. i })
    elseif op == 2 and rng.stop - rng.start > 1 then
      vim.api.nvim_buf_set_lines(bufN2, row, row + 1, false, {})
    else
      vim.api.nvim_buf_set_lines(bufN2, row, row, false, { "r" .. i .. " = " .. i })
    end
    vim.wait(20)
    if i % 4 == 0 then
      local cc = client_of(bufN2, "nbfake")
      local st = fake_state(cc, bufN2)
      local want = oracle(bufN2)
      local ok = st and st.nb[uriN2] and #st.nb[uriN2].cells == #want
      for _, w in ipairs(want) do
        if not (st and st.cells[w.uri] and st.cells[w.uri].text == w.text) then ok = false end
      end
      if not ok then fine = false; detail = "after edit " .. i end
    end
  end
  chk("N2 sixty random edits: the server's cells equal the oracle every fourth edit", fine, detail)
end

-- a kernel of another language: the selector names python only
do
  local nb2 = NB.get(bufN2)
  local lang_before = nb2.kernel_language
  nb2.kernel_language = "julia"
  lsp_refresh(bufN2)
  vim.wait(150)
  local c = client_of(bufN2, "nbfake")
  local st = fake_state(c, bufN2)
  local held = 0
  local prefix = "vscode-notebook-cell:" .. uriN2:sub(6) .. "#"
  for u in pairs(st.cells) do if u:sub(1, #prefix) == prefix then held = held + 1 end end
  chk("N2 a kernel of another language than the selector's: no cell is sent", held == 0, held .. " cells")
  nb2.kernel_language = lang_before
  lsp_refresh(bufN2)
  vim.wait(150)
  prevs[bufN2] = nil
  check_cells("N2 the kernel back to python", bufN2)
end

-- close and reopen after :bdelete
do
  local n_close = count("nbfake", "notebookDocument/didClose", function(p) return p.notebookDocument.uri == uriN2 end)
  local n_open = count("nbfake", "notebookDocument/didOpen", function(p) return p.notebookDocument.uri == uriN2 end)
  vim.bo[bufN2].modified = false
  vim.cmd("bdelete " .. bufN2)
  vim.wait(300)
  local st = fake_state(cN2, bufN1)
  local held, prefix = 0, "vscode-notebook-cell:" .. uriN2:sub(6) .. "#"
  for u in pairs(st and st.cells or {}) do if u:sub(1, #prefix) == prefix then held = held + 1 end end
  chk("N2 :bdelete closes the notebook on the server and drops its cells", st and st.nb[uriN2] == nil and held == 0, held .. " cells")
  chk("N2 and sent one didClose", count("nbfake", "notebookDocument/didClose", function(p) return p.notebookDocument.uri == uriN2 end) == n_close + 1)
  bufN2 = edit(N2_PATH)
  nN2 = NB.get(bufN2)
  cN2 = settle(bufN2)
  prevs[bufN2] = nil
  check_cells("N2 after :bdelete and reopen", bufN2)
  chk("N2 and one more didOpen", count("nbfake", "notebookDocument/didOpen", function(p) return p.notebookDocument.uri == uriN2 end) == n_open + 1)
  chk("N2 and still no textDocument/* about the notebook", #text_doc_messages("nbfake", uriN2) == 0)
end
pcall(vim.api.nvim_buf_delete, bufN2, { force = true })

-- ═══ N3: push diagnostics ═══════════════════════════════════════════════════
io.write("-- N3 push diagnostics\n")
do
  local p = write_nb("n3", {
    { "code", "a = 1\nb = 2", id = "c1" },
    { "markdown", "text", id = "m1" },
    { "code", "ok = 1\nbad = ERR\nok2 = 2", id = "c3" },
    { "code", "z = ERR", id = "c4" },
  })
  local buf = edit(p)
  local c = settle(buf)
  vim.cmd("buffer " .. buf)
  local uri = vim.uri_from_bufnr(buf)
  local ns = vim.lsp.diagnostic.get_namespace(c.id)
  local function rows()
    local out = {}
    for _, d in ipairs(vim.diagnostic.get(buf, { namespace = ns })) do out[#out + 1] = d.lnum end
    table.sort(out)
    return out
  end
  local function want_rows()
    local r = CellMode.ranges(buf)
    return { r[3].start + 1, r[4].start }
  end
  local ok = poll_for(function() return vim.deep_equal(rows(), want_rows()) end, 5000)
  chk("N3 ERR in c3 and c4 land on their buffer rows", ok, dump(rows()) .. " wanted " .. dump(want_rows()))
  local d1 = vim.diagnostic.get(buf, { namespace = ns })[1]
  chk("N3 the diagnostic is on the buffer's own document (its URI is the notebook's)",
      d1 ~= nil and d1.bufnr == buf, dump(d1 and d1.bufnr))
  local junk = false
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b):find("vscode%-notebook%-cell") then junk = true end
  end
  chk("N3 no buffer is made for a cell URI", not junk)
  -- a cell above grows by two rows: the server republishes c1, the others move
  set_modifiable(buf)
  local r1 = CellMode.ranges(buf)[1]
  vim.api.nvim_buf_set_lines(buf, r1.stop, r1.stop, false, { "c = 3", "d = 4" })
  vim.wait(60)
  fake_state(c, buf) -- flushes the change
  ok = poll_for(function() return vim.deep_equal(rows(), want_rows()) end, 5000)
  chk("N3 after c1 grew by two rows the diagnostics are two rows lower", ok, dump(rows()) .. " wanted " .. dump(want_rows()))
  -- a markdown cell grows: no message to the server, rows still right
  local rm = CellMode.ranges(buf)[2]
  local n0 = count("nbfake", "notebookDocument/didChange")
  vim.api.nvim_buf_set_lines(buf, rm.stop, rm.stop, false, { "more", "words" })
  vim.wait(60)
  fake_state(c, buf)
  ok = poll_for(function() return vim.deep_equal(rows(), want_rows()) end, 5000)
  chk("N3 after a markdown cell grew the diagnostics follow the layout", ok, dump(rows()) .. " wanted " .. dump(want_rows()))
  chk("N3 and the server was told nothing", count("nbfake", "notebookDocument/didChange") == n0)
  -- the server republishes one cell with a diagnostic of its own
  local cell3 = oracle(buf)[2].uri
  c:request_sync("fake/publish", { uri = cell3, diagnostics = { {
    range = { start = { line = 2, character = 0 }, ["end"] = { line = 2, character = 3 } },
    severity = 2, message = "explicit", source = "nbfake" } } }, 3000, buf)
  ok = poll_for(function()
    local r = CellMode.ranges(buf)
    return vim.deep_equal(rows(), { r[3].start + 2, r[4].start })
  end, 3000)
  chk("N3 a published diagnostic replaces that cell's entry and keeps the others", ok, dump(rows()))
  -- a move: the diagnostics go with their cells
  vim.api.nvim_win_set_cursor(0, { CellMode.ranges(buf)[4].start + 1, 0 })
  local function cellop(fn) fn(); wait_for(function() return (J._cellops[buf] or 0) == 0 end, 5000); vim.wait(200) end
  cellop(function() J.move_cell(buf, -1) end)
  fake_state(c, buf)
  local want = {}
  do
    local r = CellMode.ranges(buf)
    local nb = NB.get(buf)
    for i, cell in ipairs(nb.cells) do
      if cell.id == "c4" then want[#want + 1] = r[i].start end
      if cell.id == "c3" then want[#want + 1] = r[i].start + 2 end
    end
    table.sort(want)
  end
  ok = poll_for(function() return vim.deep_equal(rows(), want) end, 5000)
  chk("N3 after a move the diagnostics sit on their moved cells", ok, dump(rows()) .. " wanted " .. dump(want))
  -- a removal
  local n = #NB.get(buf).cells
  for i, cell in ipairs(NB.get(buf).cells) do
    if cell.id == "c4" then vim.api.nvim_win_set_cursor(0, { CellMode.ranges(buf)[i].start + 1, 0 }) end
  end
  cellop(function() J.delete_cell(buf) end)
  chk("N3 the cell was deleted (precondition)", #NB.get(buf).cells == n - 1)
  fake_state(c, buf)
  ok = poll_for(function()
    local want_c3
    local r = CellMode.ranges(buf)
    for i, cell in ipairs(NB.get(buf).cells) do if cell.id == "c3" then want_c3 = r[i].start + 2 end end
    return vim.deep_equal(rows(), { want_c3 })
  end, 5000)
  chk("N3 a deleted cell's diagnostics leave", ok, dump(rows()))
  junk = false
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b):find("vscode%-notebook%-cell") then junk = true end
  end
  chk("N3 the empty publish of the gone cell made no buffer", not junk)
  -- a server that publishes every cell at once (its open) is one delivery
  do
    local NBP = require("jupynvim.lsp.notebook")
    local jnv = c._jnv
    local st = jnv and jnv.bufs[buf]
    if not (NBP.on_publish and jnv and st) then
      chk("N3 a burst of cell publishes is handed to Neovim once", false, "no notebook-mode state")
    else
      local delivered, last = 0, nil
      local real = jnv.deliver
      jnv.deliver = function(cl, u, list) delivered = delivered + 1; last = list; return real(cl, u, list) end
      local uris = vim.tbl_map(function(e) return e.uri end, vim.deepcopy(st.sent))
      for _, u in ipairs(uris) do
        NBP.on_publish(c, jnv, { uri = u, diagnostics = { {
          range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 1 } },
          severity = 2, message = "burst", source = "nbfake" } } })
      end
      vim.wait(100)
      chk("N3 a burst of cell publishes is handed to Neovim once", delivered == 1, tostring(delivered))
      chk("N3 and carries every cell's diagnostic", last ~= nil and #last == #uris, last and #last or "nil")
      jnv.deliver = real
      for _, u in ipairs(uris) do NBP.on_publish(c, jnv, { uri = u, diagnostics = {} }) end
      vim.wait(100)
    end
  end
  -- a type change makes a cell leave
  for i, cell in ipairs(NB.get(buf).cells) do
    if cell.id == "c3" then vim.api.nvim_win_set_cursor(0, { CellMode.ranges(buf)[i].start + 1, 0 }) end
  end
  J.set_cell_type(buf, "markdown")
  vim.wait(150)
  ok = poll_for(function() return #rows() == 0 end, 3000)
  chk("N3 a code cell made markdown loses its diagnostics", ok, dump(rows()))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ═══ N3b: push diagnostics and a code edit while a cell prints ══════════════
io.write("-- N3b while a cell prints\n")
do
  local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
  local p = write_nb("n3b", {
    { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
    { "markdown", "text", id = "m1" },
    { "code", "ok = 1\nbad = ERR\nok2 = 2", id = "c3" },
  })
  local buf = edit(p)
  local c = settle(buf)
  vim.cmd("buffer " .. buf)
  local uri = vim.uri_from_bufnr(buf)
  local ns = vim.lsp.diagnostic.get_namespace(c.id)
  local function rows()
    local out = {}
    for _, d in ipairs(vim.diagnostic.get(buf, { namespace = ns })) do out[#out + 1] = d.lnum end
    table.sort(out)
    return out
  end
  local first = poll_for(function() return vim.deep_equal(rows(), { row_of_text(buf, "bad = ERR") }) end, 5000)
  chk("N3b the open's push is on the row of `bad = ERR` (precondition)", first, dump(rows()))
  local changes0 = count("nbfake", "notebookDocument/didChange")
  local n, timer = 0, vim.uv.new_timer()
  timer:start(0, 50, vim.schedule_wrap(function()
    n = n + 1
    if vim.api.nvim_buf_is_valid(buf) then
      O.arrive(buf, 1, ("line\n"):rep(n))
    elseif not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end))
  wait_for(function() return n >= 20 end, 5000)
  chk("N3b after 20 frames what Neovim stores is on the row of `bad = ERR` now", vim.deep_equal(rows(),
      { row_of_text(buf, "bad = ERR") }), dump(rows()) .. " wanted " .. tostring(row_of_text(buf, "bad = ERR")))
  vim.diagnostic.setqflist({ namespace = ns, open = false })
  local q = {}
  for _, it in ipairs(vim.fn.getqflist()) do
    if it.bufnr == buf then q[#q + 1] = it.lnum - 1 end
  end
  vim.fn.setqflist({}, "r")
  chk("N3b a quickfix list made from it names that row", vim.deep_equal(q, { row_of_text(buf, "bad = ERR") }), dump(q))
  chk("N3b the outputs sent the server nothing (precondition)", count("nbfake", "notebookDocument/didChange") == changes0,
      tostring(count("nbfake", "notebookDocument/didChange")))
  -- a code edit while the cell prints (nothing was sent since the open)
  set_modifiable(buf)
  local r = row_of_text(buf, "ok2 = 2")
  vim.api.nvim_buf_set_lines(buf, r + 1, r + 1, false, { "zz = ERR" })
  vim.bo[buf].modifiable = false
  -- (nothing here asks the server: a request would send Neovim's pending changes first)
  local got = wait_for(function() return vim.deep_equal(rows(), { row_of_text(buf, "bad = ERR"), row_of_text(buf, "zz = ERR") }) end, 4000)
  chk("N3b the row typed while the cell prints reaches the server, and its push lands on that row", got,
      dump(rows()) .. " wanted " .. dump({ row_of_text(buf, "bad = ERR"), row_of_text(buf, "zz = ERR") }))
  local n1 = n
  wait_for(function() return n >= n1 + 10 end, 3000)
  chk("N3b after 10 more frames both are on their rows of now", vim.deep_equal(rows(),
      { row_of_text(buf, "bad = ERR"), row_of_text(buf, "zz = ERR") }), dump(rows()))
  timer:stop()
  timer:close()
  O.settled(buf, 4000)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ═══ N4: pull on a foreign client ═══════════════════════════════════════════
io.write("-- N4 pull\n")
do
  local p = write_nb("n4", {
    { "code", "a = 1", id = "c1" },
    { "markdown", "text", id = "m1" },
    { "code", "ok = 1\nbad = ERR", id = "c3" },
    { "code", "z = ERR", id = "c4" },
  })
  local buf = edit(p)
  settle(buf)
  vim.cmd("buffer " .. buf)
  local uri = vim.uri_from_bufnr(buf)
  local id = vim.lsp.start({ name = "nbpull", cmd = fake_cmd("nbpull", nb_caps({ pull = true, text_save = true })), root_dir = tmp }, { bufnr = buf })
  local c
  poll_for(function() c = vim.lsp.get_client_by_id(id or -1); return c and c.initialized and (fake_state(c, buf) or { nb = {} }).nb[uri] ~= nil end, 8000)
  chk("N4 the foreign client is attached and holds the notebook", c ~= nil and (fake_state(c, buf) or { nb = {} }).nb[uri] ~= nil)
  vim.wait(500)
  check_cells("N4 foreign open", buf, "nbpull")
  local recs = received("nbpull")
  local first_td_open, td_close, nb_open
  for _, m in ipairs(recs) do
    if m.method == "textDocument/didOpen" and m.params.textDocument.uri == uri and not first_td_open then first_td_open = m.seq end
    if m.method == "textDocument/didClose" and m.params.textDocument.uri == uri and not td_close then td_close = m.seq end
    if m.method == "notebookDocument/didOpen" and not nb_open then nb_open = m.seq end
  end
  chk("N4 a foreign client is sent textDocument/didClose for the buffer, then notebookDocument/didOpen",
      td_close ~= nil and nb_open ~= nil and td_close < nb_open, dump({ open = first_td_open, close = td_close, nb = nb_open }))
  set_modifiable(buf)
  local r = row_of_text(buf, "a = 1")
  vim.api.nvim_buf_set_text(buf, r, 5, r, 5, { "0" })
  vim.wait(60)
  fake_state(c, buf)
  local after_close = 0
  for _, m in ipairs(received("nbpull")) do
    if td_close and m.seq > td_close and m.method:sub(1, 13) == "textDocument/" and m.params.textDocument
        and m.params.textDocument.uri == uri and m.method ~= "textDocument/diagnostic" then
      after_close = after_close + 1
    end
  end
  chk("N4 after the close no textDocument/* message about the buffer reaches the foreign client", after_close == 0, after_close .. " messages")
  check_cells("N4 foreign after an edit", buf, "nbpull")

  local function pulls_since(seq)
    local out = {}
    for _, m in ipairs(received("nbpull")) do
      if m.method == "textDocument/diagnostic" and m.seq > seq then out[#out + 1] = m end
    end
    return out
  end
  local function last_seq()
    local recs2 = log_records("nbpull")
    return recs2[#recs2] and recs2[#recs2].seq or 0
  end
  local cells = oracle(buf)
  -- let Neovim's own pulls settle, then ask once
  vim.wait(600)
  local mark = last_seq()
  local res = c:request_sync("textDocument/diagnostic", { textDocument = { uri = uri } }, 5000, buf)
  local reqs = pulls_since(mark)
  local per_cell = {}
  for _, m in ipairs(reqs) do per_cell[m.params.textDocument.uri] = (per_cell[m.params.textDocument.uri] or 0) + 1 end
  local ok_cells = #reqs == #cells
  for _, w in ipairs(cells) do if per_cell[w.uri] ~= 1 then ok_cells = false end end
  chk("N4 one pull of the buffer is one request per sent cell and none for the buffer URI", ok_cells and per_cell[uri] == nil, dump(per_cell))
  local items = res and res.result and res.result.items or {}
  local want_rows = {}
  do
    local rg = CellMode.ranges(buf)
    want_rows = { rg[3].start + 1, rg[4].start }
  end
  local got_rows = {}
  for _, it in ipairs(items) do got_rows[#got_rows + 1] = it.range.start.line end
  table.sort(got_rows)
  chk("N4 the answer is {kind = full} with the cells' items on buffer rows", res and res.result and res.result.kind == "full"
      and vim.deep_equal(got_rows, want_rows), dump(res and res.result) .. " wanted rows " .. dump(want_rows))
  -- the second pull carries each cell's previousResultId and gets `unchanged`
  mark = last_seq()
  res = c:request_sync("textDocument/diagnostic", { textDocument = { uri = uri } }, 5000, buf)
  reqs = pulls_since(mark)
  local with_prev = 0
  for _, m in ipairs(reqs) do if type(m.params.previousResultId) == "string" then with_prev = with_prev + 1 end end
  chk("N4 the next pull sends each cell's previousResultId", #reqs == #cells and with_prev == #cells, ("%d of %d"):format(with_prev, #reqs))
  items = res and res.result and res.result.items or {}
  got_rows = {}
  for _, it in ipairs(items) do got_rows[#got_rows + 1] = it.range.start.line end
  table.sort(got_rows)
  chk("N4 `unchanged` cells reuse their last items", vim.deep_equal(got_rows, want_rows), dump(got_rows))
  -- a cell edit: that cell answers in full, the other `unchanged`
  local r3 = row_of_text(buf, "ok = 1")
  vim.api.nvim_buf_set_lines(buf, r3 + 1, r3 + 1, false, { "also = ERR" })
  vim.wait(60)
  fake_state(c, buf)
  vim.wait(400)
  mark = last_seq()
  res = c:request_sync("textDocument/diagnostic", { textDocument = { uri = uri } }, 5000, buf)
  got_rows = {}
  for _, it in ipairs(res and res.result and res.result.items or {}) do got_rows[#got_rows + 1] = it.range.start.line end
  table.sort(got_rows)
  local rg = CellMode.ranges(buf)
  chk("N4 an edited cell's new items arrive with the reused ones", vim.deep_equal(got_rows, { rg[3].start + 1, rg[3].start + 2, rg[4].start }),
      dump(got_rows))
  -- a cell that errors counts as none, and is logged once for the client
  local c1uri = cells[1].uri
  local c4uri = cells[3].uri
  c:request_sync("fake/setpull", { uri = c4uri, fail = true }, 3000, buf)
  warned = {}
  res = c:request_sync("textDocument/diagnostic", { textDocument = { uri = uri } }, 5000, buf)
  got_rows = {}
  for _, it in ipairs(res and res.result and res.result.items or {}) do got_rows[#got_rows + 1] = it.range.start.line end
  table.sort(got_rows)
  chk("N4 a cell whose pull errors gives no items and the rest still arrive", res and res.err == nil and res.result and res.result.kind == "full"
      and vim.deep_equal(got_rows, { rg[3].start + 1, rg[3].start + 2 }), dump(res))
  res = c:request_sync("textDocument/diagnostic", { textDocument = { uri = uri } }, 5000, buf)
  local logged = 0
  for _, w in ipairs(warned) do if w:find("diagnostic", 1, true) then logged = logged + 1 end end
  chk("N4 the error is logged once per client, not once per pull", logged == 1, logged .. " lines: " .. dump(warned))
  c:request_sync("fake/setpull", { uri = c4uri }, 3000, buf)
  -- Neovim's own pull after an edit (the bridge makes the notify event Neovim waits for)
  local ns = vim.lsp.diagnostic.get_namespace(c.id, true)
  vim.wait(300)
  mark = last_seq()
  local r4 = row_of_text(buf, "z = ERR")
  vim.api.nvim_buf_set_text(buf, r4, 0, r4, 0, { "w = 1; " })
  local ok = poll_for(function() return #pulls_since(mark) >= #cells end, 4000)
  chk("N4 Neovim's own pull follows an edit and is fanned out per cell", ok, #pulls_since(mark) .. " pulls")
  local n_pulls = #pulls_since(mark)
  vim.wait(400)
  chk("N4 and is at most one request per sent cell (B6)", n_pulls == #cells and #pulls_since(mark) == n_pulls,
      #pulls_since(mark) .. " pulls for " .. #cells .. " cells")
  ok = poll_for(function()
    local rows = {}
    for _, d in ipairs(vim.diagnostic.get(buf, { namespace = ns })) do rows[#rows + 1] = d.lnum end
    table.sort(rows)
    local rg2 = CellMode.ranges(buf)
    return vim.deep_equal(rows, { rg2[3].start + 1, rg2[3].start + 2, rg2[4].start })
  end, 4000)
  chk("N4 the pulled diagnostics are on the buffer's rows in Neovim's diagnostic store", ok)
  -- workspace/diagnostic/refresh: Neovim re-pulls, fanned out again
  vim.wait(300)
  mark = last_seq()
  if vim.lsp.handlers["workspace/diagnostic/refresh"] then
    c:request_sync("fake/refresh", {}, 3000, buf)
    ok = poll_for(function() return #pulls_since(mark) >= #cells end, 4000)
    chk("N4 workspace/diagnostic/refresh makes Neovim re-pull, one request per sent cell again", ok and #pulls_since(mark) == #cells,
        #pulls_since(mark) .. " pulls for " .. #cells .. " cells")
  else
    -- Neovim 0.11 has no handler for it: nothing re-pulls, with or without the bridge
    chk("N4 workspace/diagnostic/refresh: this Neovim has no handler for it (n/a)", true)
  end
  -- a server that answers pulls and publishes an empty list for a cell (as
  -- one does to clear a cell) still has its pulls shown
  c:request_sync("fake/publish", { uri = cells[2].uri, diagnostics = {} }, 3000, buf)
  vim.wait(200)
  mark = last_seq()
  local r5 = row_of_text(buf, "a = 10")
  vim.api.nvim_buf_set_text(buf, r5, 0, r5, 0, { "e = 1; " })
  ok = poll_for(function() return #pulls_since(mark) >= #cells end, 4000)
  vim.wait(400)
  local rows5 = {}
  for _, d in ipairs(vim.diagnostic.get(buf, { namespace = ns })) do rows5[#rows5 + 1] = d.lnum end
  table.sort(rows5)
  local rg5 = CellMode.ranges(buf)
  chk("N4 an empty publish for a cell keeps a pulling server's pulls (fanned out, shown)",
      ok and vim.deep_equal(rows5, { rg5[3].start + 1, rg5[3].start + 2, rg5[4].start }),
      #pulls_since(mark) .. " pulls, rows " .. dump(rows5))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- an own client whose server declares diagnosticProvider and pushes (ruff): Neovim
-- must not pull it as well, or every diagnostic shows twice
do
  vim.lsp.enable("nbfake", false)
  vim.lsp.config("nbpush", { cmd = fake_cmd("nbpush", nb_caps({ pull = true }), true), filetypes = { "python" } })
  vim.lsp.enable("nbpush")
  local p = write_nb("n4b", {
    { "code", "a = 1", id = "c1" }, { "markdown", "text", id = "m1" },
    { "code", "ok = 1\nbad = ERR", id = "c3" }, { "code", "z = ERR", id = "c4" },
  })
  local buf = edit(p)
  local c = settle(buf, "nbpush")
  vim.cmd("buffer " .. buf)
  chk("N4 the own client's server declares the pull provider (precondition)",
      c and c.server_capabilities.diagnosticProvider ~= nil)
  local function all_diags() return vim.diagnostic.get(buf) end
  local rg = CellMode.ranges(buf)
  local ok = poll_for(function() return #all_diags() == 2 end, 5000)
  chk("N4 a pushing own client shows each diagnostic once", ok, #all_diags() .. " diagnostics")
  set_modifiable(buf)
  local r = row_of_text(buf, "bad = ERR")
  vim.api.nvim_buf_set_text(buf, r, 0, r, 0, { "x" })
  vim.wait(60)
  fake_state(c, buf)
  vim.wait(500)
  chk("N4 and after an edit still once", #all_diags() == 2, #all_diags() .. " diagnostics")
  chk("N4 Neovim's pulls of that client never reached the server", count("nbpush", "textDocument/diagnostic") == 0,
      count("nbpush", "textDocument/diagnostic") .. " pulls")
  local res = c:request_sync("textDocument/diagnostic", { textDocument = { uri = vim.uri_from_bufnr(buf) } }, 3000, buf)
  chk("N4 a pull of it is answered nil", res ~= nil and res.err == nil and res.result == nil, dump(res))
  vim.lsp.enable("nbpush", false)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.lsp.enable("nbfake")
  vim.wait(300)
end

-- A foreign client (it announces pull) whose server pushes a cell's
-- diagnostics anyway and answers the pull as well, as ruff and ty do for a
-- notebook: each diagnostic shows once, whichever of the two comes first,
-- on both foreign paths: the server started on the notebook by vim.lsp.start
-- (a legacy manager, a user's autocmd), and a client Neovim started for a
-- .py file that the notebook's open then reuses (same name and root).
-- `order`: nil, the server pushes from its open on (before Neovim's first
-- pull is answered); "late", its first push comes after the first pull
-- answer; "mid", its first push comes while a pull of Neovim's is out.
do
  local function run_both(label, path, order)
    local name = "nbboth" .. label
    local caps = nb_caps({ pull = true })
    local late = order ~= nil
    local p = write_nb("n4" .. label, {
      { "code", "a = 1", id = "c1" }, { "markdown", "text", id = "m1" },
      { "code", "ok = 1\nbad = ERR", id = "c3" }, { "code", "z = ERR", id = "c4" },
    })
    local c, buf, pybuf
    if path == "start" then
      buf = edit(p)
      settle(buf)
      vim.cmd("buffer " .. buf)
      local id = vim.lsp.start({ name = name, cmd = fake_cmd(name, caps, not late), root_dir = tmp }, { bufnr = buf })
      c = vim.lsp.get_client_by_id(id or -1)
    else
      -- Neovim starts the server for a .py file of the project (FileType)
      local dir = tmp .. "/" .. name
      vim.fn.mkdir(dir, "p")
      local f = io.open(dir .. "/mod.py", "w"); f:write("x = 1\n"); f:close()
      vim.lsp.config(name, { cmd = fake_cmd(name, caps, not late), filetypes = { "python" }, root_dir = dir })
      -- a notebook that is open when a config is enabled gets that server at once
      -- (the vim.lsp.enable wrap, lsp/init.lua: spec/lsp/attach_spec.lua), bridged
      -- and in the project's root, so the server this case needs Neovim to start
      -- for the .py file is started with no notebook open
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if NB.get(b) then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
      end
      vim.lsp.enable(name)
      vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/mod.py"))
      pybuf = vim.api.nvim_get_current_buf()
      vim.bo[pybuf].filetype = "python"
      local pyc
      poll_for(function() pyc = client_of(pybuf, name); return pyc ~= nil and pyc.initialized end, 8000)
      chk("N4 " .. label .. ": Neovim started the server for the .py file, unbridged (precondition)",
          pyc ~= nil and pyc._jnv == nil, tostring(pyc and pyc._jnv))
      local np = dir .. "/n4" .. label .. ".ipynb"
      vim.uv.fs_rename(p, np)
      p = np
      buf = edit(p)
      vim.cmd("buffer " .. buf)
      poll_for(function() c = client_of(buf, name); return c ~= nil end, 8000)
      chk("N4 " .. label .. ": the notebook's open reused that client", c ~= nil and pyc ~= nil and c.id == pyc.id,
          dump({ c and c.id, pyc and pyc.id }))
    end
    local uri = vim.uri_from_bufnr(buf)
    poll_for(function() return c and c.initialized and (fake_state(c, buf) or { nb = {} }).nb[uri] ~= nil end, 8000)
    local st = c and c._jnv and c._jnv.bufs[buf]
    chk("N4 " .. label .. ": a foreign client (it announces pull) in notebook mode holds the notebook",
        c ~= nil and c.capabilities.textDocument.diagnostic ~= nil and st ~= nil and st.mode == "notebook"
        and (fake_state(c, buf) or { nb = {} }).nb[uri] ~= nil, dump({ st and st.mode }))
    -- the most diagnostics of this server the buffer ever held at once
    local most = 0
    local function mine()
      local out = {}
      for _, d in ipairs(vim.diagnostic.get(buf)) do if d.source == name then out[#out + 1] = d end end
      return out
    end
    local au = vim.api.nvim_create_autocmd("DiagnosticChanged", { buffer = buf, callback = function()
      most = math.max(most, #mine())
    end })
    local push_ns = c and vim.lsp.diagnostic.get_namespace(c.id)
    local function rows(push_only)
      local out = {}
      for _, d in ipairs(mine()) do
        if not push_only or d.namespace == push_ns then out[#out + 1] = d.lnum end
      end
      table.sort(out)
      return out
    end
    local function want()
      local rg = CellMode.ranges(buf)
      return { rg[3].start + 1, rg[4].start }
    end
    if late then
      local ok = poll_for(function() return vim.deep_equal(rows(), want()) end, 5000)
      chk("N4 " .. label .. ": Neovim's pull shows each diagnostic once, before any push", ok and #rows(true) == 0,
          dump(rows()) .. " pushed " .. dump(rows(true)) .. " wanted " .. dump(want()))
    end
    if order == "late" then
      c:request_sync("fake/pushcells", {}, 3000, buf)
    elseif order == "mid" then
      -- an edit makes Neovim pull; the server pushes every cell, then answers
      -- that pull 400 ms later
      c:request_sync("fake/pushonpull", { delay_ms = 400 }, 3000, buf)
      local recs = log_records(name)
      local mark0 = recs[#recs] and recs[#recs].seq or 0
      set_modifiable(buf)
      local r0 = row_of_text(buf, "a = 1")
      vim.api.nvim_buf_set_lines(buf, r0 + 1, r0 + 1, false, { "m = 1" })
      local function answered()
        local n, pushed_first = 0, false
        for _, rec in ipairs(log_records(name)) do
          local m = rec.msg
          if rec.seq > mark0 and rec.dir == "out" and m then
            if m.method == "textDocument/publishDiagnostics" and n == 0 then pushed_first = true end
            if type(m.result) == "table" and m.result.kind ~= nil then n = n + 1 end
          end
        end
        return n >= 3 and pushed_first
      end
      chk("N4 " .. label .. ": the server pushed while Neovim's pull was out, then answered it (precondition)",
          poll_for(answered, 6000))
      vim.wait(400)
    end
    local ok = poll_for(function() return vim.deep_equal(rows(true), want()) end, 5000)
    vim.wait(400)
    local how = ({ late = " (the first push after the first pull answer)", mid = " (the first push while a pull was out)" })[order] or ""
    chk("N4 " .. label .. ": each diagnostic once, from the pushes" .. how,
        ok and vim.deep_equal(rows(), want()), dump(rows()) .. " pushed " .. dump(rows(true)) .. " wanted " .. dump(want()))
    chk("N4 " .. label .. ": never both at once", most <= 2, most .. " at most")
    -- an edit: two rows into c1, the cells below move
    local mark = 0
    do
      local recs = log_records(name)
      mark = recs[#recs] and recs[#recs].seq or 0
    end
    set_modifiable(buf)
    local r = row_of_text(buf, "a = 1")
    vim.api.nvim_buf_set_lines(buf, r + 1, r + 1, false, { "k1 = 1", "k2 = 2" })
    vim.wait(60)
    fake_state(c, buf)
    ok = poll_for(function() return vim.deep_equal(rows(true), want()) end, 5000)
    vim.wait(600)
    chk("N4 " .. label .. ": after an edit each diagnostic still once, on its moved row",
        ok and vim.deep_equal(rows(), want()), dump(rows()) .. " wanted " .. dump(want()))
    chk("N4 " .. label .. ": never both at once after the edit", most <= 2, most .. " at most")
    local pulled = 0
    for _, m in ipairs(received(name)) do
      if m.seq > mark and m.method == "textDocument/diagnostic" then pulled = pulled + 1 end
    end
    chk("N4 " .. label .. ": a push client's pulls no longer reach the server", pulled == 0, pulled .. " pulls")
    if path == "reuse" and not late then
      -- :e! reopens the notebook on the same client (the open attaches it
      -- again, as it did the first time)
      local start_kernel = J.start_kernel
      J.start_kernel = function() end
      vim.bo[buf].modified = false
      local okr, err = pcall(function() vim.cmd("silent edit!"); vim.wait(1500) end)
      J.start_kernel = start_kernel
      chk("N4 " .. label .. ": :e! ran", okr, tostring(err))
      ok = poll_for(function() return vim.deep_equal(rows(true), want()) end, 5000)
      vim.wait(600)
      chk("N4 " .. label .. ": after :e! each diagnostic once", ok and vim.deep_equal(rows(), want()),
          dump(rows()) .. " wanted " .. dump(want()))
      chk("N4 " .. label .. ": never both at once after :e!", most <= 2, most .. " at most")
    end
    pcall(vim.api.nvim_del_autocmd, au)
    if path == "reuse" then vim.lsp.enable(name, false) end
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    if pybuf then pcall(vim.api.nvim_buf_delete, pybuf, { force = true }) end
    if c then c:stop(true) end
    vim.wait(200)
  end
  run_both("start", "start")
  run_both("startlate", "start", "late")
  run_both("startmid", "start", "mid")
  run_both("reuse", "reuse")
  run_both("reuselate", "reuse", "late")
  run_both("reusemid", "reuse", "mid")
end

-- ═══ N5: the capabilities an own client announces ═══════════════════════════
io.write("-- N5 capabilities\n")
do
  local function init_caps(name)
    for _, m in ipairs(received(name)) do
      if m.method == "initialize" then return m.params.capabilities end
    end
  end
  local own = init_caps("nbfake")
  chk("N5 an own client's initialize has no textDocument.diagnostic", own ~= nil and own.textDocument ~= nil
      and own.textDocument.diagnostic == nil, dump(own and own.textDocument and own.textDocument.diagnostic))
  chk("N5 and no workspace.diagnostics (no refresh of pulls to ask for)", own ~= nil and own.workspace ~= nil
      and own.workspace.diagnostics == nil, dump(own and own.workspace and own.workspace.diagnostics))
  chk("N5 and keeps the other capabilities (hover and applyEdit are announced)", own and own.textDocument and own.textDocument.hover ~= nil
      and own.workspace and own.workspace.applyEdit ~= nil)
  local foreign = init_caps("nbpull")
  -- workspace.diagnostics is announced by Neovim 0.12 and later only
  chk("N5 a foreign client announces pull diagnostics", foreign ~= nil and foreign.textDocument ~= nil
      and foreign.textDocument.diagnostic ~= nil
      and (vim.fn.has("nvim-0.12") == 0 or foreign.workspace.diagnostics ~= nil))
  -- the config's own before_init runs, before the capability goes
  local ran, saw = false, nil
  vim.lsp.config("nbhook", {
    cmd = fake_cmd("nbhook", nb_caps({ pull = true })), filetypes = { "python" },
    before_init = function(params) ran = true; saw = params.capabilities.textDocument.diagnostic ~= nil end,
  })
  vim.lsp.enable("nbhook")
  local p = write_nb("n5", { { "code", "a = 1", id = "c1" } })
  local buf = edit(p)
  settle(buf, "nbhook")
  vim.lsp.enable("nbhook", false)
  local hook = init_caps("nbhook")
  chk("N5 the config's before_init still runs (and saw the pull capability)", ran and saw, tostring(ran) .. " " .. tostring(saw))
  chk("N5 and the client announced no pull diagnostics anyway", hook ~= nil and hook.textDocument.diagnostic == nil)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  -- a before_init that fails does not keep the capability in
  vim.lsp.config("nbboom", {
    cmd = fake_cmd("nbboom", nb_caps({ pull = true })), filetypes = { "python" },
    before_init = function() error("boom") end,
  })
  vim.lsp.enable("nbboom")
  local p2 = write_nb("n5b", { { "code", "a = 1", id = "c1" } })
  local buf2 = edit(p2)
  settle(buf2, "nbboom")
  vim.lsp.enable("nbboom", false)
  local boom = init_caps("nbboom")
  chk("N5 a before_init that raises still leaves the client without pull diagnostics", boom ~= nil and boom.textDocument.diagnostic == nil)
  pcall(vim.api.nvim_buf_delete, buf2, { force = true })
end

-- ═══ N6: the mode rule ══════════════════════════════════════════════════════
io.write("-- N6 mode\n")
do
  local function stub(name, nbsync, pull)
    local caps = { textDocument = {} }
    if pull then caps.textDocument.diagnostic = { dynamicRegistration = false } end
    return { name = name, capabilities = caps, server_capabilities = { notebookDocumentSync = nbsync } }
  end
  local pybuf = edit(write_nb("n6py", { { "code", "a = 1", id = "c1" } }, "python"))
  local jlbuf = edit(write_nb("n6jl", { { "code", "a = 1", id = "c1" } }, "julia"))
  local function mode(c, b) return BR and BR.mode(c, b) end
  local function sel(cells, notebook) return { notebookSelector = { { notebook = notebook, cells = cells } } } end
  local py = { { language = "python" } }
  local cases = {
    { "notebook = '*'", sel(nil, "*"), pybuf, "notebook" },
    { "notebook = 'jupyter-notebook'", sel(nil, "jupyter-notebook"), pybuf, "notebook" },
    { "notebook = another type", sel(nil, "interactive"), pybuf, "text" },
    { "notebook absent, cells python", sel(py, nil), pybuf, "notebook" },
    { "filter notebookType and scheme file", sel(py, { notebookType = "jupyter-notebook", scheme = "file" }), pybuf, "notebook" },
    { "filter with no field", sel(py, {}), pybuf, "notebook" },
    { "filter scheme untitled", sel(py, { scheme = "untitled" }), pybuf, "text" },
    { "filter notebookType of another kind", sel(py, { notebookType = "marimo" }), pybuf, "text" },
    { "filter pattern that matches", sel(py, { pattern = "**/*.ipynb" }), pybuf, "notebook" },
    { "filter pattern that does not", sel(py, { pattern = "**/*.txt" }), pybuf, "text" },
    { "cells name julia for a python notebook", sel({ { language = "julia" } }, "*"), pybuf, "text" },
    { "cells name julia for a julia notebook", sel({ { language = "julia" } }, "*"), jlbuf, "notebook" },
    { "cells name python for a julia notebook", sel(py, "*"), jlbuf, "text" },
    { "cells name markdown only", sel({ { language = "markdown" } }, "*"), pybuf, "text" },
    { "cells an empty list", sel({}, "*"), pybuf, "text" },
    { "cells python and markdown", sel({ { language = "markdown" }, { language = "python" } }, "*"), pybuf, "notebook" },
    { "two entries, the second matches", { notebookSelector = { { notebook = "interactive" }, { notebook = "*", cells = py } } }, pybuf, "notebook" },
    { "an empty selector list", { notebookSelector = {} }, pybuf, "text" },
    { "no selector", {}, pybuf, "text" },
  }
  for _, k in ipairs(cases) do
    chk("N6 selector: " .. k[1], mode(stub("someserver", k[2]), k[3]) == k[4], tostring(mode(stub("someserver", k[2]), k[3])))
  end
  chk("N6 a server with no notebookDocumentSync is text", mode(stub("someserver", nil), pybuf) == "text")
  chk("N6 notebookDocumentSync = false is text", mode(stub("someserver", false), pybuf) == "text")
  chk("N6 a client with no capabilities table (a stub) is judged by the server's", BR and BR.mode(
      { name = "x", server_capabilities = { notebookDocumentSync = sel(nil, "*") } }, pybuf) == "notebook")

  local any = sel(nil, "*")
  chk("N6 pylsp is text mode though it is notebook-capable", mode(stub("pylsp", any), pybuf) == "text")
  chk("N6 basedpyright is text mode with or without pull (the audit's TEXT_MODE)",
      mode(stub("basedpyright", any, false), pybuf) == "text" and mode(stub("basedpyright", any, true), pybuf) == "text")
  chk("N6 ty and ruff are notebook mode", mode(stub("ty", any, true), pybuf) == "notebook" and mode(stub("ruff", any, false), pybuf) == "notebook")
  if BR and BR.NO_CELL_PULL then
    BR.NO_CELL_PULL.nopullfake = true
    chk("N6 a NO_CELL_PULL server that announces pull is text mode", mode(stub("nopullfake", any, true), pybuf) == "text")
    chk("N6 the same server without pull (an own client) is notebook mode", mode(stub("nopullfake", any, false), pybuf) == "notebook")
    BR.NO_CELL_PULL.nopullfake = nil
  else
    chk("N6 the bridge exposes NO_CELL_PULL", false)
  end
  chk("N6 the audit's tables hold what T1 settled",
      BR and BR.TEXT_MODE and BR.TEXT_MODE.pylsp == true and BR.TEXT_MODE.basedpyright == true
      and BR.NO_CELL_PULL and BR.NO_CELL_PULL.basedpyright == true)
  pcall(vim.api.nvim_buf_delete, pybuf, { force = true })
  pcall(vim.api.nvim_buf_delete, jlbuf, { force = true })
end

-- selector shapes on running fakes: which cells each is sent
do
  vim.lsp.enable("nbfake", false)
  vim.wait(300)
  local function enable(name, caps)
    vim.lsp.config(name, { cmd = fake_cmd(name, caps), filetypes = { "python" } })
    vim.lsp.enable(name)
  end
  enable("nbany", nb_caps({ selector = { { notebook = "*" } } }))
  enable("nbmd", nb_caps({ selector = { { notebook = "jupyter-notebook", cells = { { language = "markdown" }, { language = "python" } } } } }))
  enable("nbjl", nb_caps({ selector = { { notebook = "*", cells = { { language = "julia" } } } } }))
  local p = write_nb("n6sel", {
    { "code", "import os\nx = 1", id = "c1" }, { "markdown", "md", id = "m1" }, { "raw", "raw", id = "r1" },
    { "code", "%matplotlib inline\ny = x", id = "c4" } })
  local buf = edit(p)
  local uri = vim.uri_from_bufnr(buf)
  for _, n in ipairs({ "nbany", "nbmd", "nbjl" }) do
    wait_for(function() local c = client_of(buf, n); return c ~= nil and c.initialized end, 8000)
  end
  for _, n in ipairs({ "nbany", "nbmd" }) do
    local c = client_of(buf, n)
    local st
    poll_for(function() st = c and fake_state(c, buf); return st and st.nb[uri] ~= nil end, 5000)
    local want = oracle(buf)
    local got = {}
    for _, x in ipairs(st and st.nb[uri] and st.nb[uri].cells or {}) do got[#got + 1] = x.document end
    local want_uris = vim.tbl_map(function(x) return x.uri end, want)
    chk("N6 " .. n .. ": the code cells only, never markdown or raw", vim.deep_equal(got, want_uris) and #want == 2, dump(got))
    chk("N6 " .. n .. ": and no textDocument/* about the notebook", #text_doc_messages(n, uri) == 0)
  end
  do
    local c = client_of(buf, "nbjl")
    local st
    poll_for(function() st = c and fake_state(c, buf); return st and st.documents[uri] ~= nil end, 5000)
    chk("N6 a server whose cells name julia, on a python notebook, is sent the code view as text",
        st and st.documents[uri] ~= nil and st.nb[uri] == nil and #nb_messages("nbjl", uri) == 0, dump(st and st.documents[uri]))
  end
  vim.lsp.enable({ "nbany", "nbmd", "nbjl" }, false)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.wait(300)
end

-- the same rule on running fakes: what each server is sent
do
  local function enable(name, caps)
    vim.lsp.config(name, { cmd = fake_cmd(name, caps), filetypes = { "python" } })
    vim.lsp.enable(name)
  end
  vim.lsp.enable("nbfake", false)
  vim.wait(300)
  enable("pylsp", nb_caps({ pull = false }))
  enable("basedpyright", nb_caps({ pull = true }))
  local p = write_nb("n6run", {
    { "code", "import os\nx = 1", id = "c1" }, { "markdown", "md", id = "m1" }, { "code", "%matplotlib inline\ny = x", id = "c3" } })
  local buf = edit(p)
  local uri = vim.uri_from_bufnr(buf)
  for _, n in ipairs({ "pylsp", "basedpyright" }) do
    wait_for(function() local c = client_of(buf, n); return c ~= nil and c.initialized end, 8000)
  end
  local function joined(rows) return table.concat(rows, "\n") .. "\n" end
  local function code_view_ok(name)
    local c = client_of(buf, name)
    local st
    poll_for(function() st = c and fake_state(c, buf); return st and st.documents[uri] ~= nil end, 5000)
    local d = st and st.documents[uri]
    return d ~= nil and d.text == joined({ "import os", "x = 1", "", "", "", "", "y = x" }) and #nb_messages(name, uri) == 0 and st.nb[uri] == nil, st
  end
  local ok, st = code_view_ok("pylsp")
  chk("N6 a notebook-capable pylsp is sent the code view as text and no notebook message", ok, dump(st and st.documents[uri]))
  chk("N6 its client is in text mode", client_of(buf, "pylsp") and client_of(buf, "pylsp")._jnv
      and client_of(buf, "pylsp")._jnv.bufs[buf] and client_of(buf, "pylsp")._jnv.bufs[buf].mode == "text")
  ok, st = code_view_ok("basedpyright")
  chk("N6 an own basedpyright is sent the code view as text (TEXT_MODE)", ok, dump(st and st.documents[uri]))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  -- a foreign pulling basedpyright
  vim.lsp.enable({ "pylsp", "basedpyright" }, false)
  vim.wait(300)
  vim.lsp.enable("nbfake")
  local p2 = write_nb("n6for", { { "code", "import os\nx = 1", id = "c1" }, { "markdown", "md", id = "m1" }, { "code", "y = x", id = "c3" } })
  local buf2 = edit(p2)
  settle(buf2)
  local uri2 = vim.uri_from_bufnr(buf2)
  local id = vim.lsp.start({ name = "basedpyright", cmd = fake_cmd("basedpyright_foreign", nb_caps({ pull = true })), root_dir = tmp }, { bufnr = buf2 })
  local c
  poll_for(function() c = vim.lsp.get_client_by_id(id or -1); return c and c.initialized and (fake_state(c, buf2) or { documents = {} }).documents[uri2] ~= nil end, 8000)
  vim.wait(400)
  local st2 = c and fake_state(c, buf2)
  chk("N6 a foreign pulling basedpyright is in text mode: the code view as text, no notebook",
      st2 and st2.documents[uri2] and st2.documents[uri2].text == table.concat({ "import os", "x = 1", "", "", "", "y = x" }, "\n") .. "\n"
      and st2.nb[uri2] == nil
      and #nb_messages("basedpyright_foreign", uri2) == 0, dump(st2 and st2.documents[uri2]))
  pcall(vim.api.nvim_buf_delete, buf2, { force = true })
end

-- ═══ N8: the bridge's other paths in notebook mode ══════════════════════════
io.write("-- N8 other paths\n")
do
  vim.lsp.enable("nbfake")
  local p = write_nb("n8", { { "code", "a = 1", id = "c1" }, { "markdown", "md", id = "m1" }, { "code", "b = 2", id = "c3" } })
  local buf = edit(p)
  settle(buf)
  vim.cmd("buffer " .. buf)
  local uri = vim.uri_from_bufnr(buf)
  -- a client nobody bridged at LspAttach, met at its first didChange
  local attach_acs = vim.api.nvim_get_autocmds({ event = "LspAttach", buffer = buf })
  chk("N8 the notebook has its LspAttach autocmd (precondition)", #attach_acs >= 1)
  for _, ac in ipairs(attach_acs) do vim.api.nvim_del_autocmd(ac.id) end
  local id = vim.lsp.start({ name = "nblate", cmd = fake_cmd("nblate", nb_caps({})), root_dir = tmp }, { bufnr = buf })
  local late
  poll_for(function() late = vim.lsp.get_client_by_id(id or -1); return late and late.initialized and (fake_state(late, buf) or { documents = {} }).documents[uri] ~= nil end, 8000)
  chk("N8 a client nobody bridged holds the buffer's own rows (precondition)", late ~= nil and late._jnv == nil)
  if late and BR then BR.install(late) end
  set_modifiable(buf)
  local r = row_of_text(buf, "b = 2")
  vim.api.nvim_buf_set_text(buf, r, 4, r, 5, { "5" })
  local st = late and fake_state(late, buf)
  local want = oracle(buf)
  chk("N8 its first didChange closes the text document and opens the notebook",
      st and st.nb[uri] ~= nil and st.documents[uri] == nil and #st.nb[uri].cells == #want
      and cdoc(st, want[2].uri).text == "b = 5", dump(st and st.nb[uri]))
  -- a didChange without a buffer number (Neovim 0.11) is the notebook's too
  vim.api.nvim_buf_set_text(buf, r, 4, r, 5, { "6" })
  late:notify("textDocument/didChange", { textDocument = { uri = uri, version = vim.lsp.util.buf_versions[buf] },
    contentChanges = { { text = "junk\n" } } })
  st = fake_state(late, buf)
  chk("N8 a didChange sent without a buffer number carries the notebook's cells", st and cdoc(st, want[2].uri).text == "b = 6",
      dump(cdoc(st, want[2].uri)))
  local after_close = 0
  local close_seq
  for _, m in ipairs(received("nblate")) do
    if m.method == "textDocument/didClose" and m.params.textDocument.uri == uri then close_seq = m.seq end
  end
  for _, m in ipairs(received("nblate")) do
    if close_seq and m.seq > close_seq and m.method:sub(1, 13) == "textDocument/" and m.params.textDocument
        and m.params.textDocument.uri == uri then after_close = after_close + 1 end
  end
  chk("N8 and nothing textDocument/* reached it after the close", after_close == 0, tostring(after_close))
  -- the bridge's own resync and refresh (the cell type, the kernel's language)
  vim.api.nvim_win_set_cursor(0, { CellMode.ranges(buf)[3].start + 1, 0 })
  J.set_cell_type(buf, "markdown")
  vim.wait(150)
  st = fake_state(late, buf)
  chk("N8 a type change reaches a foreign notebook client too (the cell is closed)",
      st and st.nb[uri] and #st.nb[uri].cells == 1 and cdoc(st, want[2].uri).text == nil, dump(st and st.nb[uri]))
  J.set_cell_type(buf, "code")
  vim.wait(150)
  -- closed state: nothing sent while the notebook is closed by close(), the next change opens it
  lsp_close(buf)
  vim.wait(60)
  st = fake_state(late, buf)
  chk("N8 close(buf) closes the notebook on the server", st and st.nb[uri] == nil)
  local n_tdoc = #text_doc_messages("nblate", uri)
  vim.api.nvim_buf_set_text(buf, r, 4, r, 5, { "7" })
  st = fake_state(late, buf)
  chk("N8 the next change of the buffer opens the notebook again with its text", st and st.nb[uri] ~= nil
      and cdoc(st, oracle(buf)[2].uri).text == "b = 7", dump(st and st.nb[uri]))
  chk("N8 and the server was sent no textDocument/* message for it", #text_doc_messages("nblate", uri) == n_tdoc)
  local held_cells = 0
  for _ in pairs(late._jnv and late._jnv.cells or {}) do held_cells = held_cells + 1 end
  chk("N8 the bridge indexes the open cells (two)", held_cells == #oracle(buf), tostring(held_cells))
  late:stop(true)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.wait(200)
end

-- a notebook server that names no text sync at all (notebookDocumentSync alone):
-- Neovim sends it no didOpen, no didChange and no didClose
do
  vim.lsp.config("nbonly", {
    cmd = fake_cmd("nbonly", { notebookDocumentSync = { notebookSelector = SEL_PY } }), filetypes = { "python" } })
  vim.lsp.enable("nbonly")
  local p = write_nb("n8only", { { "code", "a = 1", id = "c1" }, { "markdown", "md", id = "m1" }, { "code", "b = 2", id = "c3" } })
  local buf = edit(p)
  local c = settle(buf, "nbonly")
  local uri = vim.uri_from_bufnr(buf)
  chk("N8 a notebook-only server holds the notebook after the open (no textDocument/*)",
      c ~= nil and #text_doc_messages("nbonly", uri) == 0 and #nb_messages("nbonly", uri) == 1)
  check_cells("N8 notebook-only open", buf, "nbonly")
  set_modifiable(buf)
  local r = row_of_text(buf, "b = 2")
  vim.api.nvim_buf_set_text(buf, r, 4, r, 5, { "9" })
  local ok = poll_for(function()
    local st = fake_state(c, buf)
    local want = oracle(buf)
    return st and cdoc(st, want[2].uri).text == "b = 9"
  end, 3000)
  chk("N8 a notebook-only server follows an edit (driven by the buffer's own events)", ok)
  check_cells("N8 notebook-only after an edit", buf, "nbonly")
  local rm = row_of_text(buf, "md")
  local n0 = count("nbonly", "notebookDocument/didChange")
  vim.api.nvim_buf_set_text(buf, rm, 0, rm, 0, { "x" })
  vim.wait(500)
  chk("N8 and a markdown edit sends it nothing", count("nbonly", "notebookDocument/didChange") == n0)
  vim.api.nvim_win_set_cursor(0, { CellMode.ranges(buf)[3].start + 1, 0 })
  J.set_cell_type(buf, "markdown")
  vim.wait(200)
  check_cells("N8 notebook-only after a type change", buf, "nbonly")
  -- a detach is the only way it can learn the notebook is closed
  vim.lsp.buf_detach_client(buf, c.id)
  vim.wait(200)
  chk("N8 detaching it sends notebookDocument/didClose", count("nbonly", "notebookDocument/didClose", function(p) return p.notebookDocument.uri == uri end) == 1)
  chk("N8 and the bridge keeps no cell of the detached notebook (its state is closed)",
      c._jnv ~= nil and c._jnv.bufs[buf] ~= nil and c._jnv.bufs[buf].closed == true and next(c._jnv.cells or {}) == nil)
  vim.lsp.enable("nbonly", false)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.wait(200)
end

-- ═══ N9: a read that fails ════════════════════════════════════════════════════
-- :e! on a notebook whose file does not parse unloads the buffer (Neovim
-- detaches every client and sends the ones that open and close documents a
-- didClose) and puts it back as it was; the server keeps its notebook through
-- that, with no didClose and no second didOpen, whether it syncs text too (nbfake)
-- or holds the notebook only through notebookDocumentSync (nbkeep, which
-- the bridge drives from the buffer's events). A read that ends in a new
-- notebook, and a :bdelete, still close it.
io.write("-- N9 a read that fails\n")
do
  vim.lsp.config("nbkeep", {
    cmd = fake_cmd("nbkeep", { notebookDocumentSync = { notebookSelector = SEL_PY } }), filetypes = { "python" } })
  vim.lsp.enable("nbkeep")
  local p = write_nb("n9", { { "code", "a = 1", id = "c1" }, { "markdown", "md", id = "m1" }, { "code", "b = 2", id = "c3" } })
  local good = io.open(p):read("*a")
  local buf = edit(p)
  local cf = settle(buf, "nbfake")
  local ck = settle(buf, "nbkeep")
  local uri = vim.uri_from_bufnr(buf)
  chk("N9 both servers hold the notebook after the open", cf ~= nil and ck ~= nil
      and #nb_messages("nbfake", uri) == 1 and #nb_messages("nbkeep", uri) == 1)
  local function methods(name)
    local out = {}
    for _, m in ipairs(nb_messages(name, uri)) do out[#out + 1] = m.method end
    return out
  end
  local f = io.open(p, "w"); f:write("<<<<<<< HEAD\nnot json at all\n"); f:close()
  pcall(vim.cmd, "edit!")
  vim.wait(1500)
  for _, n in ipairs({ "nbfake", "nbkeep" }) do
    chk("N9 through a read that fails " .. n .. " is sent nothing about the notebook (its one didOpen)",
        vim.deep_equal(methods(n), { "notebookDocument/didOpen" }), dump(methods(n)))
    local c = client_of(buf, n)
    local st = c and c._jnv and c._jnv.bufs[buf]
    chk("N9 and " .. n .. " is attached again, to the state it had, open and no longer detached",
        c ~= nil and st ~= nil and not st.closed and not st.detached, dump(st and { closed = st.closed, detached = st.detached }))
  end
  check_cells("N9 after the read that failed", buf, "nbfake", nil, true)
  check_cells("N9 after the read that failed, nbkeep", buf, "nbkeep", nil, true)
  -- the put back buffer is edited: both servers follow
  vim.cmd("buffer " .. buf)
  set_modifiable(buf)
  local r = row_of_text(buf, "b = 2")
  vim.api.nvim_buf_set_text(buf, r, 4, r, 5, { "7" })
  local ok = poll_for(function()
    local want = oracle(buf)
    for _, pair in ipairs({ { cf, "b = 7" }, { ck, "b = 7" } }) do
      local st = fake_state(pair[1], buf)
      if not (st and cdoc(st, want[2].uri).text == pair[2]) then return false end
    end
    return true
  end, 3000)
  chk("N9 an edit after the read reaches both servers (the notebook-only one is driven again)", ok)
  check_cells("N9 nbfake after the edit", buf, "nbfake", nil, true)
  check_cells("N9 nbkeep after the edit", buf, "nbkeep", nil, true)
  -- a read that ends in a new notebook closes it and opens the new one
  local f2 = io.open(p, "w"); f2:write(good); f2:close()
  vim.bo[buf].modified = false
  vim.cmd("edit!")
  vim.wait(2500, function()
    return count("nbkeep", "notebookDocument/didOpen", function(q) return q.notebookDocument.uri == uri end) == 2
  end, 20)
  for _, n in ipairs({ "nbfake", "nbkeep" }) do
    local ms = methods(n)
    local closes, opens = 0, 0
    for _, m in ipairs(ms) do
      if m == "notebookDocument/didClose" then closes = closes + 1 elseif m == "notebookDocument/didOpen" then opens = opens + 1 end
    end
    chk("N9 a read that ends in a new notebook closes it on " .. n .. " and opens it again",
        closes == 1 and opens == 2 and ms[#ms - 1] == "notebookDocument/didClose" and ms[#ms] == "notebookDocument/didOpen", dump(ms))
  end
  -- :bdelete closes it
  vim.bo[buf].modified = false
  vim.cmd("bdelete " .. buf)
  vim.wait(500)
  for _, n in ipairs({ "nbfake", "nbkeep" }) do
    local ms = methods(n)
    chk("N9 :bdelete closes it on " .. n, ms[#ms] == "notebookDocument/didClose", dump(ms))
  end
  vim.lsp.enable("nbkeep", false)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.wait(200)
end

-- ═══ N7: save, close, detach and the requests that get nil ═══════════════════
io.write("-- N7 save, close, detach, requests\n")
do
  local p = write_nb("n7", { { "code", "a = 1", id = "c1" }, { "markdown", "md", id = "m1" }, { "code", "b = ERR", id = "c3" } })
  local buf = edit(p)
  local c = settle(buf)
  vim.cmd("buffer " .. buf)
  local uri = vim.uri_from_bufnr(buf)
  -- didSave: nbfake asks for it
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = buf, modeline = false })
  vim.wait(100)
  fake_state(c, buf)
  chk("N7 didSave is sent when notebookDocumentSync.save is true",
      count("nbfake", "notebookDocument/didSave", function(p) return p.notebookDocument.uri == uri end) == 1)
  local st = fake_state(c, buf)
  chk("N7 and the server counted it", st.nb[uri] and st.nb[uri].saves == 1)
  chk("N7 and no textDocument/didSave reaches the server", count("nbfake", "textDocument/didSave") == 0)
  -- a server that does not ask for it never gets one
  local id = vim.lsp.start({ name = "nbnosave", cmd = fake_cmd("nbnosave", nb_caps({ save = false, text_save = true })), root_dir = tmp }, { bufnr = buf })
  local c2
  poll_for(function() c2 = vim.lsp.get_client_by_id(id or -1); return c2 and c2.initialized and (fake_state(c2, buf) or { nb = {} }).nb[uri] ~= nil end, 8000)
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = buf, modeline = false })
  vim.wait(100)
  fake_state(c2, buf)
  chk("N7 didSave is not sent when the server does not ask for it", count("nbnosave", "notebookDocument/didSave") == 0
      and count("nbnosave", "textDocument/didSave") == 0)
  -- requests other than the pull: a position on a row that is no code row is
  -- nil, never the server (the translated requests of a code row are
  -- tests/spec/lsp/translate_spec.lua's), and none ever names the notebook's own URI
  local nreq = count("nbfake", "textDocument/hover")
  local md_row
  for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if l == "md" then md_row = i - 1 end
  end
  local res = c:request_sync("textDocument/hover", { textDocument = { uri = uri }, position = { line = md_row or 0, character = 0 } }, 3000, buf)
  chk("N7 a hover on a markdown row is answered nil without asking the server",
      md_row ~= nil and res ~= nil and res.err == nil and res.result == nil and count("nbfake", "textDocument/hover") == nreq, dump(res))
  res = c:request_sync("textDocument/hover", { textDocument = { uri = uri }, position = { line = 0, character = 0 } }, 3000, buf)
  chk("N7 a hover on a code row asks the server about the cell, never about the notebook",
      res ~= nil and count("nbfake", "textDocument/hover") == nreq + 1
      and count("nbfake", "textDocument/hover", function(p) return p.textDocument.uri:sub(1, 21) == "vscode-notebook-cell:" end) == nreq + 1)
  chk("N7 and no textDocument/* request reached the server", #text_doc_messages("nbfake", uri) == 0, dump(text_doc_messages("nbfake", uri)))
  -- detach: the foreign client's notebook is closed
  vim.lsp.buf_detach_client(buf, c2.id)
  vim.wait(200)
  local ncl = count("nbnosave", "notebookDocument/didClose", function(p) return p.notebookDocument.uri == uri end)
  chk("N7 detaching a client sends it notebookDocument/didClose", ncl == 1, tostring(ncl))
  chk("N7 and no textDocument/didClose after the first", count("nbnosave", "textDocument/didClose", function(p) return p.textDocument.uri == uri end) == 1)
  c2:stop(true)
  -- wipeout
  local ncl0 = count("nbfake", "notebookDocument/didClose", function(p) return p.notebookDocument.uri == uri end)
  local open_uris = vim.tbl_map(function(x) return x.uri end, oracle(buf))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.wait(300)
  do
    local last
    for _, m in ipairs(received("nbfake")) do
      if m.method == "notebookDocument/didClose" and m.params.notebookDocument.uri == uri then last = m.params end
    end
    local got = vim.tbl_map(function(x) return x.uri end, last and last.cellTextDocuments or {})
    chk("N7 the close names every cell document that was open", vim.deep_equal(got, open_uris), dump(got) .. " wanted " .. dump(open_uris))
  end
  local c3 = vim.lsp.get_clients({ name = "nbfake" })[1]
  local st3 = c3 and c3:request_sync("fake/state", {}, 3000)
  st3 = st3 and st3.result
  chk("N7 a wipeout closes the notebook once", count("nbfake", "notebookDocument/didClose", function(p) return p.notebookDocument.uri == uri end) == ncl0 + 1)
  chk("N7 and the server holds nothing of it", st3 and st3.nb[uri] == nil)
  local leaked = 0
  for _, b in ipairs(c3 and c3._jnv and vim.tbl_keys(c3._jnv.bufs) or {}) do
    if not vim.api.nvim_buf_is_valid(b) then leaked = leaked + 1 end
  end
  chk("N7 and the bridge keeps no state of the wiped buffer", c3 ~= nil and c3._jnv ~= nil and leaked == 0
      and next(c3._jnv.cells or {}) == nil, tostring(leaked))
  chk("N7 and still no textDocument/* about the notebook, close included", #text_doc_messages("nbfake", uri) == 0, dump(text_doc_messages("nbfake", uri)))
end

-- ═══ N10 (F19, T21): an answer that was in flight while the plugin drew outputs, notebook mode ═══════════════
-- The same rule as bridge_text_spec's Y1 to Y4 for a server that holds the cells: while a request is out the
-- notebook's output rows are drawn (O.arrive_now), and Neovim's handler must still get the answer (ctx.version the
-- changedtick, ctx.params on the rows now, a TextDocumentEdit at the changedtick); when the code changed meanwhile
-- (a character typed into c3) Neovim drops or refuses it, as on a file.
io.write("-- N10 an answer in flight while outputs are drawn (F19)\n")
do
  -- Neovim's own rule, which a control expects, is the rule of the version that runs: 0.12 drops a hover or a
  -- signatureHelp whose changedtick or cursor moved; 0.11 drops one only when the buffer is no longer the current one,
  -- so there a character typed during the flight still opens the window
  local OWN_DROPS = vim.fn.has("nvim-0.12") == 1
  local function window_wanted(variant) return variant ~= "edit" or not OWN_DROPS end
  local function window_says(want, variant, what)
    if not want then return ": no window (Neovim's own rule)" end
    return ": a float holds " .. what .. (variant == "edit" and " (Neovim 0.11's own rule)" or "")
  end
  local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
  local printed = {}
  local print0 = print
  print = function(...)
    local t = {}
    for i = 1, select("#", ...) do t[#t + 1] = tostring((select(i, ...))) end
    printed[#printed + 1] = table.concat(t, " ")
  end
  local function printed_has(s)
    for _, m in ipairs(printed) do
      if m:find(s, 1, true) then return true end
    end
    return false
  end
  local caps = nb_caps({ save = true })
  caps.renameProvider = true
  caps.hoverProvider = true
  caps.signatureHelpProvider = { triggerCharacters = { "(" } }
  caps.inlayHintProvider = true
  caps.documentHighlightProvider = true
  caps.executeCommandProvider = { commands = { "fake.applydc" } }
  caps.completionProvider = { resolveProvider = false }
  local cmd = fake_cmd("nbwin", caps)
  vim.list_extend(cmd, { "--answer-delay", "300", "--edits" })
  vim.lsp.config("nbwin", { cmd = cmd, filetypes = { "python" } })
  vim.lsp.enable("nbwin")

  local LINES3 = "one\ntwo\nthree\n"
  local function lines_of(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end
  local function buf_row(buf, text)
    for i, l in ipairs(lines_of(buf)) do
      if l == text then return i - 1 end
    end
  end
  local function floats()
    local out = {}
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then
        out[#out + 1] = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false), "\n")
      end
    end
    return out
  end
  local function close_floats()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then pcall(vim.api.nvim_win_close, w, true) end
    end
  end
  local function float_has(s)
    for _, t in ipairs(floats()) do
      if t:find(s, 1, true) then return true end
    end
    return false
  end
  local function type_in_c3(buf)
    vim.bo[buf].modifiable = true
    local r
    for i, l in ipairs(lines_of(buf)) do
      if l:find("c = a * 2", 1, true) then r = i - 1 end
    end
    vim.api.nvim_buf_set_text(buf, r, 0, r, 0, { "x" })
  end
  local n = 0
  -- one member: the notebook open in `mode`, the cursor on c3's `a` in `c = a * 2`; `start(buf, c)` sends the request;
  -- `variant` "arrive" (outputs drawn in c1 while it is out), "edit" (a character typed into c3) or "none";
  -- `observe(buf, c, variant, mid)` judges once the answer is in (`mid` the rows right after the arrival or the edit)
  -- (`variant` "between": the outputs drawn opts.between ms after the ask, after the server's answer and before the
  -- kernel client's; opts.wait: how long the answers are waited for after the arrival, 700 ms by default)
  local function run(label, mode, variant, start, observe, opts)
    opts = opts or {}
    n = n + 1
    local path = write_nb("f19nb" .. n, {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2", id = "c3" },
    })
    local buf = edit(path)
    vim.cmd("buffer " .. buf)
    local c = settle(buf, "nbwin")
    -- a notebook that has been changed before (Neovim's version of a buffer that was never changed is 0, which no
    -- check reads): c1's output is replaced
    O.arrive_now(buf, 1, "uno\n")
    vim.wait(400)
    -- the cursor is in c3 when the cell edit mode is entered, so that c3 is the cell being edited
    vim.api.nvim_win_set_cursor(0, { buf_row(buf, "c = a * 2") + 1, 4 })
    if mode == "edit" then CellMode.enter_edit(buf) end
    vim.api.nvim_win_set_cursor(0, { buf_row(buf, "c = a * 2") + 1, 4 })
    local rows0 = vim.api.nvim_buf_line_count(buf)
    printed = {}
    start(buf, c)
    local mid
    if variant == "stream" or variant == "typing" then
      -- the notebook changes every 100 ms while the answers are out (a stream of output, or of typing)
      for k = 1, 5 do
        if variant == "stream" then O.arrive_now(buf, 1, k % 2 == 1 and LINES3 or "uno\ndos\ntres\n") else type_in_c3(buf) end
        if k == 1 then mid = lines_of(buf) end
        if k < 5 then vim.wait(100) end
      end
      vim.wait(30)
    else
      if variant == "between" then vim.wait(opts.between or 450) end
      if variant == "arrive" or variant == "between" then O.arrive_now(buf, 1, LINES3) elseif variant == "edit" then type_in_c3(buf) end
      mid = lines_of(buf)
    end
    if variant == "arrive" or variant == "stream" or variant == "between" then
      chk(label .. ": the outputs added rows while the answer was out (precondition)", #mid > rows0, rows0 .. " then " .. #mid)
      chk(label .. ": and the cursor is on c3's `c = a * 2` still (precondition)",
          vim.api.nvim_win_get_cursor(0)[1] - 1 == buf_row(buf, "c = a * 2"))
    end
    if variant ~= "stream" and variant ~= "typing" then vim.wait(opts.wait or 700) end
    observe(buf, c, variant, mid)
    close_floats()
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  local function ctl(v) return v == "edit" and "control: a character typed into c3" or v end
  local MODES = function(f)
    for _, mode in ipairs({ "command", "edit" }) do
      for _, variant in ipairs({ "arrive", "none", "edit" }) do
        if variant ~= "edit" or mode == "edit" then f(mode, variant) end
      end
    end
  end

  -- Y1 hover, Y2 signatureHelp and inlayHint
  MODES(function(mode, variant)
    local label = ("Y1 hover [%s, %s]"):format(mode, ctl(variant))
    run(label, mode, variant, function() vim.lsp.buf.hover() end, function()
      local want = window_wanted(variant)
      chk(label .. window_says(want, variant, "the answer's text"), float_has("defined on row") == want, dump(floats()))
    end)
    label = ("Y2 signatureHelp [%s, %s]"):format(mode, ctl(variant))
    run(label, mode, variant, function() vim.lsp.buf.signature_help() end, function()
      local want = window_wanted(variant)
      chk(label .. window_says(want, variant, "the signature"), float_has("sig(a)") == want, dump(floats()))
    end)
  end)
  -- inlay hints are asked again whenever the buffer is told of a change (LspNotify), so while the notebook keeps
  -- changing every answer is stale for Neovim: the hint must be there while it streams
  for _, mode in ipairs({ "command", "edit" }) do
    for _, variant in ipairs({ "stream", "none", "typing" }) do
      if variant ~= "typing" or mode == "edit" then
        local label = ("Y2 inlayHint [%s, %s]"):format(mode, variant == "typing" and "control: a character typed into c3 every 100 ms" or variant)
        run(label, mode, variant, function(buf) vim.lsp.inlay_hint.enable(true, { bufnr = buf }) end, function(buf)
          local want = variant ~= "typing"
          local rows = {}
          for _, h in ipairs(vim.lsp.inlay_hint.get({ bufnr = buf })) do rows[#rows + 1] = h.inlay_hint.position.line end
          table.sort(rows)
          local wantrows = {}
          for _, t in ipairs({ "a = 1", "b = a + 1", "c = a * 2" }) do wantrows[#wantrows + 1] = buf_row(buf, t) end
          table.sort(wantrows)
          chk(label .. (want and ": a hint on each row with `=`, on the rows now, before the stream ends" or ": no hint while the code changes (Neovim's own rule)"),
              want and vim.deep_equal(rows, wantrows) or (not want and #rows == 0), dump(rows) .. " wanted " .. dump(wantrows))
          vim.lsp.inlay_hint.enable(false, { bufnr = buf })
        end)
      end
    end
  end
  -- Y2 documentHighlight: Neovim has no staleness check, the rows are the buffer's now
  for _, mode in ipairs({ "command", "edit" }) do
    for _, variant in ipairs({ "arrive", "none" }) do
      local label = ("Y2 documentHighlight [%s, %s]"):format(mode, variant)
      run(label, mode, variant, function() vim.lsp.buf.document_highlight() end, function(buf)
        local rows = {}
        for name, ns in pairs(vim.api.nvim_get_namespaces()) do
          if name:find("reference", 1, true) then
            for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})) do rows[#rows + 1] = m[2] end
          end
        end
        table.sort(rows)
        local want = { buf_row(buf, "b = a + 1"), buf_row(buf, "c = a * 2") }
        chk(label .. ": the highlights are on c3's two rows with `a`, where they are now", vim.deep_equal(rows, want),
            dump(rows) .. " wanted " .. dump(want))
        vim.lsp.buf.clear_references()
      end)
    end
  end

  -- Y3 rename to dc_aa (documentChanges with the cells' versions)
  MODES(function(mode, variant)
    local label = ("Y3 rename dc_aa [%s, %s]"):format(mode, ctl(variant))
    run(label, mode, variant, function() vim.lsp.buf.rename("dc_aa", { name = "nbwin" }) end, function(buf, _, _, mid)
      local now = lines_of(buf)
      if variant == "edit" then
        chk(label .. ": Neovim refuses the edit (`newer than edits`) and nothing is renamed",
            printed_has("newer than edits") and buf_row(buf, "a = 1") ~= nil and buf_row(buf, "dc_aa = 1") == nil, dump(printed))
      else
        local renamed = { ["a = 1"] = "dc_aa = 1", ["print(a)"] = "print(dc_aa)", ["b = a + 1"] = "b = dc_aa + 1",
                          ["c = a * 2"] = "c = dc_aa * 2" }
        local want = {}
        for i, l in ipairs(mid) do want[i] = renamed[l] or l end
        chk(label .. ": every `a` is renamed on the right rows and nothing else changed", vim.deep_equal(now, want),
            dump(now) .. " wanted " .. dump(want))
        chk(label .. ": no `newer than edits`", not printed_has("newer than edits"), dump(printed))
      end
    end)
  end)

  -- Y4 workspace/applyEdit with the cell's version (fake.applydc)
  MODES(function(mode, variant)
    local label = ("Y4 fake.applydc [%s, %s]"):format(mode, ctl(variant))
    run(label, mode, variant, function(buf, c)
      local st = fake_state(c, buf)
      local cell_uri
      for u, d in pairs(st.cells) do
        if (d.text or ""):find("c = a * 2", 1, true) then cell_uri = u end
      end
      c:exec_cmd({ title = "fake.applydc", command = "fake.applydc", arguments = { cell_uri, 1 } }, { bufnr = buf })
    end, function(buf)
      local fixed = buf_row(buf, "# fixed")
      local crow = buf_row(buf, "c = a * 2")
      if variant == "edit" then
        chk(label .. ": Neovim refuses the edit (`newer than edits`), no `# fixed` row", printed_has("newer than edits") and fixed == nil,
            dump(printed))
      else
        chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now", fixed ~= nil and crow ~= nil and fixed == crow - 1,
            tostring(fixed) .. " above " .. tostring(crow))
        chk(label .. ": and no `newer than edits`", not printed_has("newer than edits"), dump(printed))
      end
    end)
  end)

  -- Y2 completion (vim.lsp.completion): in the insert mode of the cell being edited, outputs drawn in c1 while the
  -- answer is out; the plugin's drawing moved the cursor's row, which Neovim reads as a reason to drop the answer,
  -- so the row Neovim keeps is moved with it and the item is offered
  for _, variant in ipairs({ "arrive", "none" }) do
    local label = ("Y2 completion [edit mode, %s]"):format(variant)
    local path = write_nb("f19nbcomp" .. variant, {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2\nc", id = "c3" },
    })
    local buf = edit(path)
    vim.cmd("buffer " .. buf)
    local c = settle(buf, "nbwin")
    local crow = buf_row(buf, "c")
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    CellMode.enter_edit(buf)
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    vim.lsp.completion.enable(true, c.id, buf, { autotrigger = false })
    local got = {}
    _G.__y_comp = function()
      got.mode = vim.api.nvim_get_mode().mode
      local r0 = vim.api.nvim_buf_line_count(buf)
      local row0 = vim.api.nvim_win_get_cursor(0)[1]
      vim.lsp.completion.get()
      if variant == "arrive" then O.arrive_now(buf, 1, LINES3) end
      got.added = vim.api.nvim_buf_line_count(buf) - r0
      got.moved = vim.api.nvim_win_get_cursor(0)[1] - row0
      vim.wait(1800, function() return #(vim.fn.complete_info({ "items" }).items or {}) > 0 end, 20)
      got.items = vim.tbl_map(function(i) return i.word end, vim.fn.complete_info({ "items" }).items or {})
    end
    vim.api.nvim_feedkeys(vim.keycode("A<Cmd>lua __y_comp()<CR><Esc>"), "nx", false)
    _G.__y_comp = nil
    chk(label .. ": the completion was asked in insert mode (precondition)", got.mode == "i" or got.mode == "ic", tostring(got.mode))
    if variant == "arrive" then
      chk(label .. ": the outputs added rows and the cursor moved with its row while the answer was out (precondition)",
          (got.added or 0) > 0 and got.moved == got.added, dump(got))
    end
    chk(label .. ": the item `c` is offered", vim.tbl_contains(got.items or {}, "c"), dump(got.items))
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end

  -- Y1 and Y2 when another client answers after the frame: jupynvim's own kernel client (lsp/kernel.lua), which a
  -- kernel running a cell keeps waiting (bridge_text_spec, "the kernel client answering last"); the busy kernel is
  -- played by the backend the client asks (J._live_client), answering 800 ms late with an error
  local function busy_kernel(buf, delay)
    local live0 = J._live_client
    local nb = NB.get(buf)
    local asked = {}
    J._live_client = function(x)
      if x ~= nil and x == nb then
        return { call = function(_, method, _, cb)
          asked[#asked + 1] = method
          vim.defer_fn(function() cb({ message = "the kernel did not answer in time" }, nil) end, delay)
          return true
        end }
      end
      return live0(x)
    end
    return asked, function() J._live_client = live0 end
  end
  -- the rows Neovim highlights the hovered range on (0.12: its namespace nvim.lsp.hover_range; 0.11 draws none)
  local HOVER_NS = vim.fn.has("nvim-0.12") == 1 and vim.api.nvim_create_namespace("nvim.lsp.hover_range") or nil
  local function hover_rows(buf)
    local out = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, HOVER_NS, 0, -1, {})) do out[#out + 1] = m[2] end
    return out
  end
  for _, mode in ipairs({ "command", "edit" }) do
    for _, variant in ipairs({ "arrive", "between", "none", "edit" }) do
      if variant ~= "edit" or mode == "edit" then
        local label = ("Y1 hover, the kernel client answering last [%s, %s]"):format(mode, ctl(variant))
        local asked, restore = {}, function() end
        run(label, mode, variant, function(buf)
          chk(label .. ": the kernel client is on the notebook (precondition)", client_of(buf, "jupynvim_kernel") ~= nil)
          asked, restore = busy_kernel(buf, 800)
          vim.lsp.buf.hover()
        end, function(buf)
          restore()
          chk(label .. ": the kernel client was asked (precondition)", vim.tbl_contains(asked, "inspect"), dump(asked))
          local want = window_wanted(variant)
          chk(label .. window_says(want, variant, "the server's answer"), float_has("defined on row") == want, dump(floats()))
          -- the server's answer was kept while the kernel client's was out (and the outputs were drawn meanwhile in
          -- "between"): the range Neovim highlights is the hovered `a` of c3 as it is now
          if want and HOVER_NS then
            local rows, wr = hover_rows(buf), buf_row(buf, "c = a * 2")
            chk(label .. ": the hovered range is highlighted on the rows now (c3's `a`)",
                #rows > 0 and rows[1] == wr and rows[#rows] == wr,
                ("highlighted rows %s, `c = a * 2` now on row %s"):format(dump(rows), tostring(wr)))
          end
        end, { wait = variant == "between" and 950 or 1300 })
      end
    end
  end
  -- ("omnifunc": the LSP omnifunc Neovim sets on an LspAttach, i_CTRL-X_CTRL-O, the outputs drawn as in "between")
  for _, variant in ipairs({ "arrive", "between", "stream", "omnifunc", "none", "edit" }) do
    local label = ("Y2 completion, the kernel client answering last [edit mode, %s]"):format(
      variant == "edit" and "control: a character typed into c3, outputs drawn" or variant)
    local path = write_nb("f19nbkcomp" .. variant, {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2\nc", id = "c3" },
    })
    local buf = edit(path)
    vim.cmd("buffer " .. buf)
    local c = settle(buf, "nbwin")
    local kc = client_of(buf, "jupynvim_kernel")
    chk(label .. ": the kernel client is on the notebook (precondition)", kc ~= nil)
    local crow = buf_row(buf, "c")
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    CellMode.enter_edit(buf)
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    -- completion on for every client that offers it, as Neovim's docs show it in an LspAttach
    vim.lsp.completion.enable(true, c.id, buf, { autotrigger = false })
    if kc then vim.lsp.completion.enable(true, kc.id, buf, { autotrigger = false }) end
    local asked, restore = busy_kernel(buf, 800)
    local got = {}
    local function items() return vim.fn.complete_info({ "items" }).items or {} end
    _G.__y_comp = function()
      got.mode = vim.api.nvim_get_mode().mode
      local r0 = vim.api.nvim_buf_line_count(buf)
      local row0 = vim.api.nvim_win_get_cursor(0)[1]
      if variant == "omnifunc" then vim.lsp.omnifunc(1, "") else vim.lsp.completion.get() end
      if variant == "arrive" then
        O.arrive_now(buf, 1, LINES3)
      elseif variant == "between" or variant == "omnifunc" then
        vim.wait(450)
        O.arrive_now(buf, 1, LINES3)
      elseif variant == "edit" then
        type_in_c3(buf)
        O.arrive_now(buf, 1, LINES3)
      elseif variant == "stream" then
        for k = 1, 14 do
          if #items() > 0 then break end
          -- (the output grows by a row with every frame, as a stream does)
          O.arrive_now(buf, 1, string.rep("line\n", k + 1))
          vim.wait(100)
        end
      end
      got.added = vim.api.nvim_buf_line_count(buf) - r0
      got.moved = vim.api.nvim_win_get_cursor(0)[1] - row0
      vim.wait(2000, function() return #items() > 0 end, 20)
      got.items = vim.tbl_map(function(i) return i.word end, items())
    end
    vim.api.nvim_feedkeys(vim.keycode("A<Cmd>lua __y_comp()<CR><Esc>"), "nx", false)
    _G.__y_comp = nil
    restore()
    chk(label .. ": the completion was asked in insert mode (precondition)", got.mode == "i" or got.mode == "ic", tostring(got.mode))
    chk(label .. ": the kernel client was asked (precondition)", vim.tbl_contains(asked, "complete"), dump(asked))
    if variant ~= "none" then
      chk(label .. ": the outputs added rows and the cursor moved with its row while the answers were out (precondition)",
          (got.added or 0) > 0 and got.moved == got.added, dump(got))
    end
    if variant == "edit" then
      chk(label .. ": nothing is offered (Neovim's own rule: the code changed and the cursor's row moved)",
          #(got.items or {}) == 0, dump(got.items))
    else
      chk(label .. ": the item `c` is offered", vim.tbl_contains(got.items or {}, "c"), dump(got.items))
    end
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end

  -- Y1 and Y2 in a session, Neovim's main loop turning (bridge_text_spec, "in a session whose main loop turns"): a float
  -- opened on the notebook stays while output frames above the cursor move its row, beside the text it is about; j,
  -- typing, and a frame once the code changed, close it
  io.write("-- Y1 and Y2 in a session whose main loop turns\n")
  do
    local ML = dofile(ROOT .. "/tests/lib/lsp/mainloop.lua")
    local mcmd = fake_cmd("nbmain", caps)
    vim.list_extend(mcmd, { "--edits" })
    local hover = "vim.lsp.buf.hover()"
    ML.float_cases(chk, {
      root = ROOT, label = "Y1 and Y2 in a session", word = "c = a * 2", col = 4, edit_row = "b = a + 1",
      path = function(tag)
        return write_nb("f19nb" .. tag, {
          { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
          { "markdown", "notes", id = "c2" },
          { "code", "b = a + 1\nc = a * 2", id = "c3" },
        })
      end,
      servers = { { "nbmain", mcmd } },
      cases = {
        { name = "hover, command mode", mode = "command", ask = hover, text = "defined on row", hover_row = "c = a * 2",
          close = "j", close_says = "j" },
        { name = "hover, cell edit mode", mode = "edit", ask = hover, text = "defined on row", hover_row = "c = a * 2",
          close = "k", close_says = "k" },
        { name = "hover, cell edit mode, typing", mode = "edit", ask = hover, text = "defined on row",
          hover_row = "c = a * 2", close = "ix", close_says = "a character typed" },
        { name = "signatureHelp, cell edit mode, insert mode", mode = "edit", keys = "A",
          ask = "vim.lsp.buf.signature_help()", text = "sig(", close = "x", close_says = "a character typed" },
        { name = "hover, command mode, control: the code changed, then a frame", mode = "command", ask = hover,
          text = "defined on row", code_first = true },
      },
    })
  end

  vim.lsp.enable("nbwin", false)
  for _, cl in ipairs(vim.lsp.get_clients({ name = "nbwin" })) do cl:stop(true) end

  -- ═══ F22 (T24): an edit applied after a menu, an input or any delay lands on the rows as they are then, notebook mode ═══
  -- The rule of bridge_text_spec's Z section for a server that holds the cells: `vim.ui.select` is replaced by a menu that
  -- picks 1000 ms after it is shown, and 40 output rows are drawn into c1 meanwhile.
  --   Z3  the code actions "fake: fix all cells" (changes) and "fake: fix all cells dc" (documentChanges with the cells'
  --       versions), which fix c1 and c3, picked after the menu; the notebook with a markdown cell first as well; controls:
  --       no outputs, and a character typed into c3 (the versioned edit is refused, the unversioned one applied)
  --   Z2n a completion's additionalTextEdits accepted after the menu showed
  --   Z4  controls: apply = true while the answer is out, a server's workspace/applyEdit 1 s after its command
  io.write("-- Z3 a code action picked from the menu, notebook mode\n")
  local MENU_MS = 1000
  local OUT40 = {}
  for i = 1, 40 do OUT40[i] = "out " .. i end
  OUT40 = table.concat(OUT40, "\n") .. "\n"
  local zmsgs = {}
  local notify_before_z = vim.notify
  vim.notify = function(msg, lvl) zmsgs[#zmsgs + 1] = { tostring(msg), lvl or vim.log.levels.INFO } end
  local function z_warns()
    local out = {}
    for _, m in ipairs(zmsgs) do
      if m[2] >= vim.log.levels.WARN then out[#out + 1] = m[1] end
    end
    return out
  end
  local function z_caps(resolve)
    local c = nb_caps({ save = true })
    c.codeActionProvider = true
    c.renameProvider = true
    c.documentFormattingProvider = true
    c.completionProvider = { resolveProvider = resolve == true }
    c.executeCommandProvider = { commands = { "fake.apply", "fake.applydc", "fake.fixall", "fake.fixalldc" } }
    return c
  end
  local z_n = 0
  local function z_server(flags, resolve)
    z_n = z_n + 1
    local name = "nbz" .. z_n
    local cmd = fake_cmd(name, z_caps(resolve))
    vim.list_extend(cmd, { "--edits", "--fixall", "--fixall-cells" })
    vim.list_extend(cmd, flags or {})
    vim.lsp.config(name, { cmd = cmd, filetypes = { "python" } })
    vim.lsp.enable(name)
    return name
  end
  local function z_stop(name)
    vim.lsp.enable(name, false)
    for _, cl in ipairs(vim.lsp.get_clients({ name = name })) do cl:stop(true) end
    vim.wait(1500, function() return #vim.lsp.get_clients({ name = name }) == 0 end, 10)
  end
  local ZNB = {
    plain = {
      { "code", "x=1\nprint(x)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "import re\ny=2\nprint(y)", id = "c3" },
    },
    md_first = {
      { "markdown", "# Title", id = "c0" },
      { "code", "x=1\nprint(x)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "import re\ny=2\nprint(y)", id = "c3" },
    },
    -- a magic row between two rows the fix changes lies inside the edit of c3 (kept as it is: it is made against the
    -- cell's own text, where the code view shows that row blank)
    magic = {
      { "code", "x=1\nprint(x)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "import re\n%matplotlib inline\ny=2\nprint(y)", id = "c3" },
    },
    comp = {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2\no", id = "c3" },
    },
  }
  local z_nbn = 0
  local function z_open(cells, name, mode, at)
    z_nbn = z_nbn + 1
    local buf = edit(write_nb("znb" .. z_nbn, cells))
    vim.cmd("buffer " .. buf)
    local c = settle(buf, name)
    local ci
    for i, cc in ipairs(cells) do
      if cc.id == "c1" then ci = i end
    end
    -- a notebook that has been changed before (Neovim's version of a buffer that was never changed is 0)
    O.arrive_now(buf, ci, "uno\n")
    vim.wait(500)
    local crow = buf_row(buf, at)
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    if mode == "edit" then CellMode.enter_edit(buf) end
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    return buf, ci, c
  end
  local function z_close(buf)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  local function z_menu(pick)
    local st = { shown = false, picked = false }
    local orig = vim.ui.select
    vim.ui.select = function(items, _, on_choice)
      st.shown = true
      local choice
      for _, it in ipairs(items) do
        if pick(it) then choice = it; break end
      end
      st.chosen = choice
      vim.defer_fn(function()
        st.picked = true
        on_choice(choice)
      end, MENU_MS)
    end
    return st, function() vim.ui.select = orig end
  end
  local function title_is(t) return function(it) return it.action.title == t end end
  -- the notebook's rows with every cell fixed the way --fixall fixes it: `import re` taken away, NAME=VALUE written
  -- NAME = VALUE
  local function z_fixed(rows)
    local out = {}
    for _, r in ipairs(rows) do
      if r ~= "import re" and r ~= "import os" then
        out[#out + 1] = r == "x=1" and "x = 1" or r == "y=2" and "y = 2" or r
      end
    end
    return out
  end
  local function z_insert_before(rows, row0, text)
    local out = vim.list_slice(rows, 1, row0)
    out[#out + 1] = text
    for i = row0 + 1, #rows do out[#out + 1] = rows[i] end
    return out
  end
  local function type_in_print(buf)
    vim.bo[buf].modifiable = true
    local r = buf_row(buf, "print(y)")
    vim.api.nvim_buf_set_text(buf, r, 0, r, 0, { "x" })
  end

  for _, form in ipairs({ "changes", "dc" }) do
    local name = z_server()
    local title = form == "dc" and "fake: fix all cells dc" or "fake: fix all cells"
    for _, shape in ipairs({ "plain", "md_first", "magic" }) do
      for _, mode in ipairs({ "command", "edit" }) do
        for _, variant in ipairs({ "arrive", "lag", "none", "edit" }) do
          if (variant ~= "edit" or (mode == "edit" and shape == "plain")) and (shape == "plain" or variant == "arrive") then
            local label = ("Z3 %s picked after the menu (%s) [%s, %s, %s]"):format(title, form == "dc" and "documentChanges" or "changes", mode, shape,
                variant == "arrive" and "outputs drawn during the menu" or variant == "none" and "control: no outputs"
                or variant == "lag" and "four output rows drawn before the ask, outputs drawn during the menu"
                or "control: a character typed into c3")
            local buf, ci = z_open(ZNB[shape], name, mode, "print(y)")
            if variant == "lag" then
              -- (the server holds the notebook as it was before these rows)
              O.arrive_now(buf, ci, "lag a\nlag b\nlag c\nlag d\n")
              vim.wait(500)
            end
            printed, zmsgs = {}, {}
            local st, restore = z_menu(title_is(title))
            vim.lsp.buf.code_action()
            chk(label .. ": the menu is shown and holds the action (precondition)", poll_for(function() return st.shown end, 4000) and st.chosen ~= nil)
            local rows0 = vim.api.nvim_buf_line_count(buf)
            if variant == "arrive" or variant == "lag" then
              vim.wait(300)
              O.arrive_now(buf, ci, OUT40)
              chk(label .. ": the outputs added rows while the menu was open (precondition)", vim.api.nvim_buf_line_count(buf) > rows0 + 30)
            elseif variant == "edit" then
              type_in_print(buf)
            end
            local mid = lines_of(buf)
            poll_for(function() return st.picked end, MENU_MS + 3000)
            vim.wait(500)
            restore()
            local now = lines_of(buf)
            if variant == "edit" and form == "dc" then
              chk(label .. ": Neovim refuses the edit (`newer than edits`) and nothing is applied",
                  printed_has("newer than edits") and vim.deep_equal(now, mid), dump(printed) .. " " .. dump(now))
            else
              local want = z_fixed(mid)
              chk(label .. ": c1 and c3 are fixed on their rows now and every other row is as it is now",
                  vim.deep_equal(now, want), dump(now) .. " wanted " .. dump(want))
              chk(label .. ": nothing printed", #printed == 0, dump(printed))
            end
            chk(label .. ": no warning", #z_warns() == 0, dump(z_warns()))
            z_close(buf)
          end
        end
      end
    end
    z_stop(name)
  end

  -- ═══ Z2n: a completion's additionalTextEdits accepted after the menu showed ═══
  -- (the server's auto-import goes between c3's first two rows: row 1 of the cell; a row that was moved by the output
  -- rows drawn above would be one of the blank rows of the code view and the import would land above c3)
  io.write("-- Z2n completion, accepted after the menu, notebook mode\n")
  do
    local name = z_server({ "--autoimport-after", "1" })
    for _, variant in ipairs({ "arrive", "none" }) do
      local label = ("Z2n completion `os`, its auto-import at row 1 of c3 [edit mode, %s]"):format(
          variant == "arrive" and "outputs drawn while the menu is open" or "control: no outputs")
      local buf, ci, c = z_open(ZNB.comp, name, "edit", "o")
      vim.api.nvim_win_set_cursor(0, { buf_row(buf, "o") + 1, 1 })
      vim.lsp.completion.enable(true, c.id, buf, { autotrigger = false })
      local got = {}
      _G.__z_comp = function()
        got.mode = vim.api.nvim_get_mode().mode
        vim.lsp.completion.get()
        vim.wait(1800, function() return #(vim.fn.complete_info({ "items" }).items or {}) > 0 end, 20)
        got.items = vim.tbl_map(function(i) return i.word end, vim.fn.complete_info({ "items" }).items or {})
        local r0 = vim.api.nvim_buf_line_count(buf)
        if variant == "arrive" then
          vim.wait(300)
          O.arrive_now(buf, ci, OUT40)
        end
        got.added = vim.api.nvim_buf_line_count(buf) - r0
        vim.wait(500)
        got.before = lines_of(buf)
        -- the item is accepted as <C-y> accepts it (O.accept: a headless Neovim has no popup menu to select from with
        -- <C-n>; Neovim's completion applies the item's additionalTextEdits at CompleteDone)
        local pick
        for _, it in ipairs(vim.fn.complete_info({ "items" }).items or {}) do
          if it.word == "os" then pick = it end
        end
        got.picked = pick ~= nil
        O.accept(buf, pick)
        vim.wait(300)
      end
      printed, zmsgs = {}, {}
      vim.api.nvim_feedkeys(vim.keycode("A<Cmd>lua __z_comp()<CR><Esc>"), "nx", false)
      _G.__z_comp = nil
      vim.wait(300)
      chk(label .. ": the completion was asked in insert mode and offers `os` (precondition)",
          (got.mode == "i" or got.mode == "ic") and vim.tbl_contains(got.items or {}, "os"), dump(got))
      if variant == "arrive" then
        chk(label .. ": the outputs added rows while the menu was open (precondition)", (got.added or 0) > 30, dump(got.added))
      end
      local before = got.before or {}
      local crow
      for i, l in ipairs(before) do
        if l == "c = a * 2" then crow = i - 1 end
      end
      local want = crow and z_insert_before(before, crow, "import os")
      chk(label .. ": the item was accepted (precondition)", got.picked == true, dump(got))
      chk(label .. ": `import os` is the row above c3's `c = a * 2` now and no other row moved",
          want ~= nil and vim.deep_equal(lines_of(buf), want), dump(lines_of(buf)) .. " wanted " .. dump(want))
      chk(label .. ": no warning", #z_warns() == 0, dump(z_warns()))
      z_close(buf)
    end
    z_stop(name)
  end

  -- ═══ Z2r: a resolved item's additionalTextEdits (a completion plugin resolves the selected item and applies its edits
  -- when it is accepted, long after the answer) ═══
  io.write("-- Z2r completion, the resolved item's edits applied after the menu, notebook mode\n")
  do
    -- (the completion answer carries no edit; the import is the resolve's, as pyright's is)
    local name = z_server({ "--autoimport-after", "1", "--autoimport-resolve" }, true)
    for _, variant in ipairs({ "arrive", "none" }) do
      local label = ("Z2r resolved completion item, the import at row 1 of c3 [edit mode, %s]"):format(
          variant == "arrive" and "outputs drawn before the edits are applied" or "control: no outputs")
      local buf, ci, c = z_open(ZNB.comp, name, "edit", "o")
      vim.api.nvim_win_set_cursor(0, { buf_row(buf, "o") + 1, 1 })
      local res = c:request_sync("textDocument/completion", vim.lsp.util.make_position_params(0, c.offset_encoding), 5000, buf)
      local item
      for _, it in ipairs(res and res.result and (res.result.items or res.result) or {}) do
        if it.label == "os" then item = it end
      end
      local rres = item and c:request_sync("completionItem/resolve", item, 5000, buf)
      local resolved = rres and rres.result
      chk(label .. ": the item `os` has no edit until it is resolved, and then carries it (precondition)",
          item ~= nil and item.additionalTextEdits == nil and resolved ~= nil and type(resolved.additionalTextEdits) == "table"
          and #resolved.additionalTextEdits == 1, dump({ item, resolved }))
      if variant == "arrive" then
        O.arrive_now(buf, ci, OUT40)
        vim.wait(300)
      end
      local mid = lines_of(buf)
      printed, zmsgs = {}, {}
      if resolved then vim.lsp.util.apply_text_edits(resolved.additionalTextEdits, buf, c.offset_encoding) end
      local want = z_insert_before(mid, (function() for i, l in ipairs(mid) do if l == "c = a * 2" then return i - 1 end end end)(), "import os")
      chk(label .. ": `import os` is the row above c3's `c = a * 2` now and no other row moved",
          vim.deep_equal(lines_of(buf), want), dump(lines_of(buf)) .. " wanted " .. dump(want))
      chk(label .. ": no warning", #z_warns() == 0, dump(z_warns()))
      z_close(buf)
    end
    z_stop(name)
  end

  -- ═══ Z4r: a resolved action applied later (a picker that resolves an action to preview its edit and applies it when
  -- the person confirms) ═══
  io.write("-- Z4r a resolved action applied later, notebook mode\n")
  do
    for _, form in ipairs({ "changes", "documentChanges" }) do
      local name = z_server(form == "documentChanges" and { "--action-dc" } or nil)
      for _, variant in ipairs({ "arrive", "none" }) do
        local label = ("Z4r resolved code action (%s) applied after outputs were drawn [edit mode, %s]"):format(form,
            variant == "arrive" and "outputs drawn before the edit is applied" or "control: no outputs")
        local buf, ci, c = z_open(ZNB.plain, name, "edit", "print(y)")
        local acts = c:request_sync("textDocument/codeAction", vim.tbl_extend("force", vim.lsp.util.make_range_params(0, c.offset_encoding),
            { context = { diagnostics = {} } }), 5000, buf)
        local action
        for _, a in ipairs(acts and acts.result or {}) do
          if a.title == "fake: resolve" then action = a end
        end
        local res = action and c:request_sync("codeAction/resolve", action, 5000, buf)
        local resolved = res and res.result
        chk(label .. ": the action has no edit until it is resolved, and then carries it (precondition)",
            action ~= nil and action.edit == nil and resolved ~= nil and resolved.edit ~= nil, dump({ action, resolved }))
        if variant == "arrive" then
          O.arrive_now(buf, ci, OUT40)
          vim.wait(300)
        end
        local mid = lines_of(buf)
        printed, zmsgs = {}, {}
        if resolved then vim.lsp.util.apply_workspace_edit(resolved.edit, c.offset_encoding) end
        local want = z_insert_before(mid, (function() for i, l in ipairs(mid) do if l == "print(y)" then return i - 1 end end end)(), "# fixed")
        chk(label .. ": `# fixed` is the row above c3's `print(y)` now and no other row moved, nothing printed",
            vim.deep_equal(lines_of(buf), want) and #printed == 0 and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
        z_close(buf)
      end
      z_stop(name)
    end
  end

  -- ═══ Z4n: a rename answer applied later (a rename that previews as the person types asks the server and applies its
  -- last answer when the person confirms) ═══
  io.write("-- Z4n a rename answer applied later, notebook mode\n")
  do
    local name = z_server()
    for _, new in ipairs({ "zz", "dc_zz" }) do
      for _, variant in ipairs({ "arrive", "none" }) do
        local label = ("Z4n rename to %s (%s), the answer applied after outputs were drawn [edit mode, %s]"):format(new,
            new == "zz" and "changes" or "documentChanges", variant == "arrive" and "outputs drawn before the edit is applied" or "control: no outputs")
        local buf, ci, c = z_open(ZNB.plain, name, "edit", "print(y)")
        vim.api.nvim_win_set_cursor(0, { buf_row(buf, "print(y)") + 1, 6 })
        local res = c:request_sync("textDocument/rename", vim.tbl_extend("force", vim.lsp.util.make_position_params(0, c.offset_encoding),
            { newName = new }), 5000, buf)
        local edit = res and res.result
        chk(label .. ": the server answered with an edit (precondition)", edit ~= nil, dump(res))
        if variant == "arrive" then
          O.arrive_now(buf, ci, OUT40)
          vim.wait(300)
        end
        local mid = lines_of(buf)
        printed, zmsgs = {}, {}
        if edit then vim.lsp.util.apply_workspace_edit(edit, c.offset_encoding) end
        local renamed = { ["y=2"] = new .. "=2", ["print(y)"] = "print(" .. new .. ")" }
        local want = {}
        for i, l in ipairs(mid) do want[i] = renamed[l] or l end
        chk(label .. ": every `y` is renamed on the rows now and nothing else changed, nothing printed",
            vim.deep_equal(lines_of(buf), want) and #printed == 0 and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
        z_close(buf)
      end
    end
    z_stop(name)
  end

  -- ═══ Z4: controls ═══
  io.write("-- Z4 controls, notebook mode\n")
  do
    local name = z_server({ "--answer-delay", "300" })
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z4 code action with apply = true, outputs drawn during the answer [%s]"):format(mode)
      local buf, ci = z_open(ZNB.plain, name, mode, "print(y)")
      printed, zmsgs = {}, {}
      vim.lsp.buf.code_action({ apply = true, filter = function(a) return a.title == "fake: fix all cells" end })
      vim.wait(100)
      O.arrive_now(buf, ci, OUT40)
      local mid = lines_of(buf)
      poll_for(function() return buf_row(buf, "x = 1") ~= nil end, 3000)
      vim.wait(300)
      chk(label .. ": c1 and c3 are fixed on the rows now, nothing printed", vim.deep_equal(lines_of(buf), z_fixed(mid))
          and #printed == 0 and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
      z_close(buf)
    end
    for _, cmd in ipairs({ "fake.fixall", "fake.fixalldc" }) do
      for _, mode in ipairs({ "command", "edit" }) do
        local label = ("Z4 %s sent 1 s after the command, outputs drawn meanwhile [%s]"):format(cmd, mode)
        local buf, ci, c = z_open(ZNB.plain, name, mode, "print(y)")
        printed, zmsgs = {}, {}
        vim.defer_fn(function()
          c:exec_cmd({ title = "fix all", command = cmd, arguments = { vim.uri_from_bufnr(buf) } }, { bufnr = buf })
        end, 1000)
        vim.wait(500)
        O.arrive_now(buf, ci, OUT40)
        local mid = lines_of(buf)
        poll_for(function() return buf_row(buf, "x = 1") ~= nil end, 4000)
        vim.wait(300)
        chk(label .. ": c1 and c3 are fixed on the rows now, no `newer than edits`", vim.deep_equal(lines_of(buf), z_fixed(mid))
            and not printed_has("newer than edits") and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
        z_close(buf)
      end
    end
    -- rename after its prompt (vim.ui.input answers 1 s after it is shown, outputs drawn meanwhile): the request is made
    -- after the prompt, so the answer is on the rows then
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z4 rename after the prompt, outputs drawn meanwhile [%s]"):format(mode)
      local buf, ci = z_open(ZNB.plain, name, mode, "print(y)")
      vim.api.nvim_win_set_cursor(0, { buf_row(buf, "print(y)") + 1, 6 })
      printed, zmsgs = {}, {}
      local input0 = vim.ui.input
      local asked = false
      vim.ui.input = function(_, on_confirm)
        asked = true
        vim.defer_fn(function() on_confirm("zz") end, 1000)
      end
      vim.lsp.buf.rename(nil, { name = name })
      poll_for(function() return asked end, 3000)
      vim.wait(300)
      O.arrive_now(buf, ci, OUT40)
      local mid = lines_of(buf)
      poll_for(function() return buf_row(buf, "print(zz)") ~= nil end, 4000)
      vim.wait(300)
      vim.ui.input = input0
      local renamed = { ["y=2"] = "zz=2", ["print(y)"] = "print(zz)" }
      local want = {}
      for i, l in ipairs(mid) do want[i] = renamed[l] or l end
      chk(label .. ": every `y` is renamed on the rows now, nothing printed", vim.deep_equal(lines_of(buf), want)
          and #printed == 0 and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed) .. dump(z_warns()))
      z_close(buf)
    end
    -- formatting after outputs were drawn (the request is made then, the answer is on the rows then)
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z4 formatting after outputs were drawn [%s]"):format(mode)
      local buf, ci = z_open(ZNB.plain, name, mode, "print(y)")
      O.arrive_now(buf, ci, OUT40)
      local mid = lines_of(buf)
      printed, zmsgs = {}, {}
      vim.lsp.buf.format({ name = name, async = false })
      vim.wait(300)
      local want = {}
      for _, l in ipairs(mid) do
        if l == "x=1" or l == "import re" then want[#want + 1] = "# formatted" end
        want[#want + 1] = l
      end
      chk(label .. ": the row `# formatted` is above the first row of c1 and of c3, every other row as it is, nothing printed",
          vim.deep_equal(lines_of(buf), want) and #z_warns() == 0, dump(lines_of(buf)) .. dump(z_warns()))
      z_close(buf)
    end
    z_stop(name)
  end

  -- ═══ Z5n: a round of two notebook-mode servers, the first answer kept while outputs arrive ═══
  -- (ruff and ty both answer a code action on a notebook: the answer of the one that is quicker is kept in Neovim's
  -- round until the other has answered, and the menu comes after that)
  io.write("-- Z5n a round of two servers, notebook mode\n")
  do
    local a_name = z_server()
    local b_name = z_server({ "--answer-delay", "600" })
    -- (with documentChanges the outputs arrive only while A's answer is kept, so the version the edit carries is the
    -- changedtick of the moment the round was read, and Neovim must not find the buffer newer than it)
    for _, form in ipairs({ "changes", "documentChanges" }) do
      local title = form == "changes" and "fake: fix all cells" or "fake: fix all cells dc"
      for _, mode in ipairs({ "command", "edit" }) do
        local label = ("Z5n round of two servers, A's answer (%s) kept while outputs arrive, picked after the menu [%s]"):format(form, mode)
        local buf, ci, ca = z_open(ZNB.plain, a_name, mode, "print(y)")
        settle(buf, b_name)
        printed, zmsgs = {}, {}
        local st, restore = z_menu(function(it) return it.action.title == title and it.ctx.client_id == ca.id end)
        vim.lsp.buf.code_action()
        vim.wait(250)
        O.arrive_now(buf, ci, "lag a\nlag b\nlag c\nlag d\n")
        chk(label .. ": the menu is not shown yet when A's answer is kept (precondition)", not st.shown)
        chk(label .. ": the menu is shown after B's answer and holds A's action (precondition)",
            poll_for(function() return st.shown end, 4000) and st.chosen ~= nil)
        if form == "changes" then
          vim.wait(300)
          O.arrive_now(buf, ci, OUT40)
        end
        local mid = lines_of(buf)
        poll_for(function() return st.picked end, MENU_MS + 3000)
        vim.wait(500)
        restore()
        chk(label .. ": c1 and c3 are fixed on the rows now, every other row is as it is now", vim.deep_equal(lines_of(buf), z_fixed(mid)),
            dump(lines_of(buf)) .. " wanted " .. dump(z_fixed(mid)))
        chk(label .. ": nothing printed and no warning", #printed == 0 and #z_warns() == 0, dump(printed) .. dump(z_warns()))
        z_close(buf)
      end
    end
    z_stop(a_name)
    z_stop(b_name)
  end
  vim.notify = notify_before_z
  print = print0
end

pcall(function() vim.fn.delete(tmp, "rf") end)

if fails == 0 then
  io.write("\nALL BRIDGE-NOTEBOOK CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nBRIDGE-NOTEBOOK: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
