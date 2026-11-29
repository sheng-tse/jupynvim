-- Requests and edits across the cells of a notebook (notebook mode).
--
-- A server that holds a notebook as cell documents knows (cell, row in the
-- cell); Neovim knows rows of the one buffer. Every request Neovim sends for
-- the buffer must reach the server for the cell(s) it concerns with cell
-- positions, and every position, range, location and edit in the answer that
-- names a cell must land on the buffer row it came from; a name of another
-- file is left alone (lua/jupynvim/lsp/translate.lua, lsp/bridge.lua).
--
-- The servers are tests/lib/lsp/fake_server.py processes (never in-process).
-- Its answers about a cell are deterministic and name the cell and position
-- it was asked for (the header of the fake lists them), so each case reads
-- what the server GOT from the server's own message log and what Neovim got
-- from the request's result, or from the buffer's text after the edit has
-- been applied. The expectations come from an oracle written here from the
-- buffer's separator rows, never from the module under test.
--
--   T1  the helpers on their own: every code row and column maps to its cell
--       and back, a row that is no code row maps to nothing, semantic tokens
--       merge back to the expected absolute tokens
--   T2  hover, completion (textEdit, insert/replace, itemDefaults.editRange,
--       additionalTextEdits), completionItem/resolve, signatureHelp
--   T3  definition, declaration, typeDefinition, implementation, references
--       (Location, LocationLink, originSelectionRange), documentHighlight (a
--       cell's own answer, and the notebook-wide answer of ty: every
--       highlight on its own cell's row, placed by a references request)
--   T4  prepareRename, rename (changes and documentChanges), codeAction over
--       one cell and over several cells with their diagnostics,
--       codeAction/resolve; the buffer's text after each edit is applied
--   T5  documentSymbol (both shapes, and the notebook-wide answer of ty:
--       every symbol once on its own cell's row), semanticTokens full,
--       full/delta and range, inlayHint over three cells, inlayHint/resolve
--   T6  the server's workspace/applyEdit (changes, documentChanges) and
--       window/showDocument
--   T7  a position on a markdown cell, an output row or a separator, and a
--       method with no translation: nil, no server request, logged once
--   T8  the request wrapper: one handler call, the context, cancelling every
--       part, the server's cells in step with a change Neovim has not sent
--       yet, a foreign client
--   T9  Neovim's own features end to end: go to definition, references,
--       rename, document symbols, semantic tokens, inlay hints
--   T10 budgets B3
--
--
-- Beside other sections of a parallel suite (JNV_SECTION_QUIET names a
-- file, given by tests/lib/suite/sections.sh) the host is never quiet: a
-- timed check over its limit is not judged there but deferred, and when no
-- check failed the spec names the deferred checks in that file and ends 0,
-- so the suite runs it again alone, where the load rule decides (a run over
-- its limit fails only when the 1-minute load average before and after it
-- was at most the CPU count, else it is measured again and then reported
-- UNDECIDED and passed, unless JNV_COALESCE_DECIDE=1, which makes it a
-- failure). JNV_COALESCE_FORCE_OVER=1 makes every timed run read as over its
-- limit (the tests of this rule only: tests/spec/suite/timed_beside_spec.sh).
--
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/translate_spec.lua" -c 'cquit 3'
-- from the repository root, inside tests/lib/suite/test_env.sh.

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local QUIET = vim.env.JNV_SECTION_QUIET or ""
local FORCE_OVER = vim.env.JNV_COALESCE_FORCE_OVER == "1"
local DECIDE = vim.env.JNV_COALESCE_DECIDE == "1"
local deferred = {}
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
local have_cv, CV = pcall(require, "jupynvim.lsp.codeview")
if not have_cv then CV = nil end
local Log = require("jupynvim.log")
-- nil on a tree that has no translation: the checks then fail on their own
local have_tr, TR = pcall(require, "jupynvim.lsp.translate")
if not have_tr then TR = nil end
J.setup({ log_level = "info" })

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

-- what the plugin logged at info level (a method with no translation is
-- logged once)
local logged = {}
do
  local orig = Log.info
  Log.info = function(...)
    logged[#logged + 1] = table.concat({ ... }, " ")
    return orig(...)
  end
end

-- ── the fake server ─────────────────────────────────────────────────────────
local SEL_PY = { { notebook = { notebookType = "jupyter-notebook", scheme = "file" }, cells = { { language = "python" } } } }

-- the capabilities of a server with every provider the requests below need
-- (semantic tokens and inlay hints are T9's own server: Neovim asks for
-- those by itself, which would add requests to every count here)
local function t4_caps()
  return {
    textDocumentSync = { openClose = true, change = 2 },
    notebookDocumentSync = { notebookSelector = SEL_PY, save = false },
    hoverProvider = true,
    completionProvider = { resolveProvider = true, triggerCharacters = { "." } },
    signatureHelpProvider = { triggerCharacters = { "(" } },
    definitionProvider = true, declarationProvider = true, typeDefinitionProvider = true,
    implementationProvider = true, referencesProvider = true, documentHighlightProvider = true,
    renameProvider = { prepareProvider = true },
    codeActionProvider = { resolveProvider = true },
    documentSymbolProvider = true,
    executeCommandProvider = { commands = { "fake.apply", "fake.applydc", "fake.show" } },
  }
end

local function fake_cmd(name, caps)
  return { "python3", "-I", FAKE, "--log", tmp .. "/" .. name .. ".log", "--caps", vim.json.encode(caps), "--name", name }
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

-- the requests and notifications the server received, in order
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

local function last_seq(name)
  local recs = log_records(name)
  return recs[#recs] and recs[#recs].seq or 0
end

-- the messages of `method` the server received after sequence number `s0`
local function after(name, s0, method)
  local out = {}
  for _, m in ipairs(received(name)) do
    if m.seq > s0 and m.method == method then out[#out + 1] = m end
  end
  return out
end

local function count(name, method)
  local n = 0
  for _, m in ipairs(received(name)) do if m.method == method then n = n + 1 end end
  return n
end

-- the responses the server got to its own requests (applyEdit, showDocument)
local function responses(name)
  local out = {}
  for _, r in ipairs(log_records(name)) do
    local m = r.msg
    if r.dir == "in" and m and m.method == nil and type(m.id) == "string" then out[#out + 1] = m end
  end
  return out
end

vim.lsp.config("tfake", { cmd = fake_cmd("tfake", t4_caps()), filetypes = { "python" } })
vim.lsp.enable({ "tfake" })

local function client_of(buf, name) return vim.lsp.get_clients({ bufnr = buf, name = name or "tfake" })[1] end

local function fake_state(client, buf)
  local res = client:request_sync("fake/state", {}, 5000, buf)
  return res and res.result or nil
end

-- ── notebooks ───────────────────────────────────────────────────────────────
local OUT = { { output_type = "stream", name = "stdout", text = { "out1\n" } } }

local function write_nb(name, cells)
  local p = tmp .. "/" .. name .. ".ipynb"
  local cs = {}
  for i, c in ipairs(cells) do
    local cc = { cell_type = c[1], id = c.id or ("c" .. i), metadata = vim.empty_dict(), source = c[2] }
    if c[1] == "code" then cc.execution_count = vim.NIL; cc.outputs = c.outputs or {} end
    cs[#cs + 1] = cc
  end
  local f = io.open(p, "w")
  f:write(vim.json.encode({
    cells = cs, nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = "python", language = "python", name = "python3" },
                 language_info = { name = "python" } },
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
  name = name or "tfake"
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

local function enc(id)
  return (id:gsub("[^%w%-%._~]", function(ch) return ("%%%02x"):format(ch:byte()) end))
end
local function cell_uri(buf, id) return "vscode-notebook-cell:" .. vim.uri_from_bufnr(buf):sub(6) .. "#" .. enc(id) end

-- the source rows of each cell of `buf` from its separator rows alone:
-- { [id] = { start, stop, type } } (0-based, stop exclusive), and the list
local function cell_rows(buf)
  local nb = NB.get(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local list, cur = {}, { start = 0 }
  for r0 = 0, #lines - 1 do
    local l = lines[r0 + 1]
    if l == NB.CELL_SEP then
      cur.stop = cur.stop or r0
      list[#list + 1] = cur
      cur = { start = r0 + 1 }
    elseif l == NB.OUT_SEP then
      cur.stop = cur.stop or r0
    end
  end
  cur.stop = cur.stop or #lines
  list[#list + 1] = cur
  local by = {}
  for i, c in ipairs(list) do
    local m = nb.cells[i]
    c.id, c.type = m and m.id or ("cell" .. i), m and m.cell_type or "code"
    by[c.id] = c
  end
  return by, list
end

local function get_lines(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end
local function set_modifiable(buf) vim.bo[buf].modifiable = true end

local function row_of_line(buf, text)
  for i, l in ipairs(get_lines(buf)) do if l == text then return i - 1 end end
end

-- the notebook the cases ask about
local SRC = {
  { "code", "import numpy as np\ndef helper():\n    return 1", id = "c1", outputs = OUT },
  { "markdown", "# Title\nhelper np words", id = "m2" },
  { "code", "x = np.arange(3)\ny = helper()\nx", id = "c3" },
  { "code", "z = np.zeros(2)\nw = helper() + np.ones(1)", id = "c4" },
  { "code", "def second():\n    pass", id = "c5" },
}
local nbn = 0
-- a new notebook of SRC open on the client: buf, client, uri, R (cell rows by id)
local function fresh(cells)
  nbn = nbn + 1
  local p = write_nb("t" .. nbn, cells or SRC)
  local buf = edit(p)
  vim.cmd("buffer " .. buf)
  local c = settle(buf)
  local R = cell_rows(buf)
  return buf, c, vim.uri_from_bufnr(buf), R
end

local function drop(buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.wait(150)
end

local function rng(r0, c0, r1, c1)
  return { start = { line = r0, character = c0 }, ["end"] = { line = r1, character = c1 } }
end
local function eq(a, b) return vim.deep_equal(a, b) end

-- Neovim's answer to a request about the buffer
local function ask(c, buf, method, params)
  local r, why = c:request_sync(method, params, 5000, buf)
  if not r then return nil, nil, why end
  return r.result, r.err
end

-- a request about row `row` and column `col` of the buffer
local function at(uri, row, col, extra)
  local p = { textDocument = { uri = uri }, position = { line = row, character = col } }
  for k, v in pairs(extra or {}) do p[k] = v end
  return p
end

local function apply_edit_to(buf, edit_)
  vim.api.nvim_set_current_buf(buf)
  set_modifiable(buf)
  vim.lsp.util.apply_workspace_edit(edit_, "utf-16")
end

-- `lines` with row `row` (0-based) of `rows` replaced by `new` (a list)
local function splice(lines, row, count_, new)
  local out = {}
  for i = 1, row do out[#out + 1] = lines[i] end
  for _, x in ipairs(new) do out[#out + 1] = x end
  for i = row + 1 + count_, #lines do out[#out + 1] = lines[i] end
  return out
end

-- a section that dies with a Lua error is one failed check, and the others still run
local function section(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name .. " ran to the end", false, tostring(err)) end
end

-- ═══ T1: the helpers on their own ═══════════════════════════════════════════
io.write("-- T1 helpers\n")
section("T1 helpers", function()
  local buf, c, uri, R = fresh()
  chk("T1 the translation module is there", TR ~= nil and type(TR.methods) == "table")
  local lay = CV and CV.layout(buf)
  local code_row = {}
  for _, cell in pairs(R) do
    if cell.type == "code" then for r = cell.start, cell.stop - 1 do code_row[r] = cell end end
  end
  local lines = get_lines(buf)
  local bad, nrows = {}, 0
  if TR then
    for r = 0, #lines - 1 do
      local cell, cpos = TR.to_cell(lay, { line = r, character = 3 })
      local want = code_row[r]
      if want then
        nrows = nrows + 1
        local back = cell and TR.pos_to_buffer(cell, cpos)
        if not (cell and cell.start == want.start and cell.stop == want.stop and cpos.line == r - want.start
            and cpos.character == 3 and back.line == r and back.character == 3) then
          bad[#bad + 1] = r
        end
      elseif cell ~= nil then
        bad[#bad + 1] = r
      end
    end
  end
  chk("T1 every code row maps to its cell and back, every other row to nothing", TR ~= nil and #bad == 0 and nrows > 0,
      dump(bad))
  -- a range of a cell on the buffer, and a position past the cell's last row
  local c3 = R.c3
  local mapped = TR and lay and TR.range_to_buffer(
    { start = c3.start, stop = c3.stop, idx = 3, type = "code" }, rng(1, 2, 2, 4))
  chk("T1 range_to_buffer shifts a cell range by the cell's start",
      eq(mapped, rng(c3.start + 1, 2, c3.start + 2, 4)), dump(mapped))
  local past = TR and TR.range_to_buffer({ start = c3.start, stop = c3.stop, idx = 3, type = "code" }, rng(1, 0, 3, 0))
  chk("T1 a position past the cell's last row is the end of its last row",
      past ~= nil and past["end"].line == c3.stop - 1 and past["end"].character >= 1000, dump(past))
  -- tokens: three cells' tokens decode back to the expected absolute tokens
  local function decode(data)
    local out, line, col = {}, 0, 0
    for i = 1, #data - 4, 5 do
      line = line + data[i]
      col = data[i] == 0 and col + data[i + 1] or data[i + 1]
      out[#out + 1] = { line, col, data[i + 2], data[i + 3], data[i + 4] }
    end
    return out
  end
  local parts = {
    { base = 4, data = { 0, 3, 2, 0, 0, 2, 1, 2, 1, 1 } },     -- (4,3) and (6,1)
    { base = 10, data = { 1, 0, 3, 2, 0 } },                    -- (11,0)
    { base = 20, data = { 0, 7, 2, 0, 0, 0, 4, 2, 0, 2 } },     -- (20,7), (20,11)
  }
  local merged = TR and TR.tokens_merge(parts) or {}
  local want = { { 4, 3, 2, 0, 0 }, { 6, 1, 2, 1, 1 }, { 11, 0, 3, 2, 0 }, { 20, 7, 2, 0, 0 }, { 20, 11, 2, 0, 2 } }
  chk("T1 tokens_merge of three cells decodes to the absolute tokens", eq(decode(merged), want), dump(decode(merged)))
  chk("T1 and no cell: no tokens", TR ~= nil and #TR.tokens_merge({}) == 0)
  drop(buf)
end)

-- ═══ T2: hover, completion, resolve, signature help ═════════════════════════
io.write("-- T2 hover, completion, signatureHelp\n")
section("T2 hover, completion, signatureHelp", function()
  local buf, c, uri, R = fresh()
  local u3, u4 = cell_uri(buf, "c3"), cell_uri(buf, "c4")
  -- hover on `np` of c3 row 0 (columns 4 to 6)
  local s0 = last_seq("tfake")
  local res, err = ask(c, buf, "textDocument/hover", at(uri, R.c3.start, 5))
  local got = after("tfake", s0, "textDocument/hover")
  chk("T2 hover: the server was asked once", #got == 1, #got .. " requests")
  chk("T2 hover: about the cell's document, at the cell's row", got[1] and got[1].params.textDocument.uri == u3
      and eq(got[1].params.position, { line = 0, character = 5 }), dump(got[1] and got[1].params))
  chk("T2 hover: the answer names the cell and its position", res ~= nil and res.contents.value:find(u3, 1, true) ~= nil
      and res.contents.value:find("asked at 0:5", 1, true) ~= nil, dump(res) .. tostring(err))
  chk("T2 hover: the range is on the buffer's row", res ~= nil and eq(res.range, rng(R.c3.start, 4, R.c3.start, 6)), dump(res))
  -- a hover in the last cell, whose rows sit after other cells' rows and outputs
  s0 = last_seq("tfake")
  res = ask(c, buf, "textDocument/hover", at(uri, R.c5.start + 1, 5))
  got = after("tfake", s0, "textDocument/hover")
  chk("T2 hover: the cell after the markdown cell, the output and three code cells", got[1] ~= nil
      and got[1].params.textDocument.uri == cell_uri(buf, "c5") and got[1].params.position.line == 1, dump(got[1] and got[1].params))

  -- completion at `helper` of c4 row 1 (columns 4 to 10), the cursor after `hel`
  local crow, ccol = R.c4.start + 1, 7
  local forms = {}
  for _, form in ipairs({ "edit", "insertreplace", "defaults", "defaults_ir" }) do
    s0 = last_seq("tfake")
    local r = ask(c, buf, "textDocument/completion", at(uri, crow, ccol, { fakeForm = form }))
    got = after("tfake", s0, "textDocument/completion")
    chk("T2 completion " .. form .. ": the server got the cell and its row", #got == 1
        and got[1].params.textDocument.uri == u4 and eq(got[1].params.position, { line = 1, character = ccol }),
        dump(got[1] and got[1].params))
    forms[form] = r
    local items = r and (r.items or r) or {}
    chk("T2 completion " .. form .. ": two items from the cell", #items == 2 and items[1].label == "z", dump(r))
    local ate = items[1] and items[1].additionalTextEdits
    chk("T2 completion " .. form .. ": additionalTextEdits are on the cell's first buffer row",
        ate ~= nil and eq(ate[1].range, rng(R.c4.start, 0, R.c4.start, 0)), dump(ate))
    if form == "edit" then
      chk("T2 completion edit: textEdit.range is on the buffer's row", items[1] and eq(items[1].textEdit.range, rng(crow, 4, crow, ccol)),
          dump(items[1]))
    elseif form == "insertreplace" then
      local te = items[1] and items[1].textEdit
      chk("T2 completion insert/replace: both ranges are on the buffer's row", te ~= nil
          and eq(te.insert, rng(crow, 4, crow, ccol)) and eq(te.replace, rng(crow, 4, crow, 10)) and te.range == nil, dump(te))
    elseif form == "defaults" then
      chk("T2 completion itemDefaults.editRange is on the buffer's row", r and eq(r.itemDefaults.editRange, rng(crow, 4, crow, 10)),
          dump(r and r.itemDefaults))
    else
      local er = r and r.itemDefaults and r.itemDefaults.editRange
      chk("T2 completion itemDefaults.editRange {insert, replace} is on the buffer's row", er ~= nil
          and eq(er.insert, rng(crow, 4, crow, ccol)) and eq(er.replace, rng(crow, 4, crow, 10)), dump(er))
    end
  end

  -- completionItem/resolve of an item of the latest completion: sent with the cell's rows, answered on the buffer's
  local comp = ask(c, buf, "textDocument/completion", at(uri, crow, ccol))
  local item = comp.items[2]
  s0 = last_seq("tfake")
  local rr = ask(c, buf, "completionItem/resolve", vim.deepcopy(item))
  got = after("tfake", s0, "completionItem/resolve")
  chk("T2 resolve: sent once, with the textEdit and the additional edits on the cell's rows", #got == 1
      and eq(got[1].params.textEdit.range, rng(1, 4, 1, ccol))
      and eq(got[1].params.additionalTextEdits[1].range, rng(0, 0, 0, 0)), dump(got[1] and got[1].params))
  chk("T2 resolve: the server's data came back to it as it made it", got[1] and got[1].params.data.uri == u4
      and got[1].params.data.note == "from " .. u4)
  chk("T2 resolve: answered with the edits on the buffer's rows", rr ~= nil
      and eq(rr.additionalTextEdits[1].range, rng(R.c4.start, 0, R.c4.start, 0)) and rr.detail:find("got textEdit row 1", 1, true) ~= nil,
      dump(rr))
  chk("T2 resolve: the resolved text edit is on the buffer's row", rr ~= nil and eq(rr.textEdit.range, rng(crow, 4, crow, ccol)), dump(rr))
  -- the same with an InsertReplaceEdit
  local compir = ask(c, buf, "textDocument/completion", at(uri, crow, ccol, { fakeForm = "insertreplace" }))
  s0 = last_seq("tfake")
  local rir = ask(c, buf, "completionItem/resolve", vim.deepcopy(compir.items[1]))
  got = after("tfake", s0, "completionItem/resolve")
  local gte = got[1] and got[1].params.textEdit
  chk("T2 resolve (insert/replace): the server gets both ranges on the cell's rows", gte ~= nil
      and eq(gte.insert, rng(1, 4, 1, ccol)) and eq(gte.replace, rng(1, 4, 1, 10)), dump(gte))
  chk("T2 resolve (insert/replace): answered with both ranges on the buffer's row", rir ~= nil and rir.textEdit ~= nil
      and eq(rir.textEdit.insert, rng(crow, 4, crow, ccol)) and eq(rir.textEdit.replace, rng(crow, 4, crow, 10)), dump(rir))

  -- signatureHelp
  s0 = last_seq("tfake")
  local sh = ask(c, buf, "textDocument/signatureHelp", at(uri, R.c3.start + 1, 5))
  got = after("tfake", s0, "textDocument/signatureHelp")
  chk("T2 signatureHelp: the server got the cell and its row", #got == 1 and got[1].params.textDocument.uri == u3
      and eq(got[1].params.position, { line = 1, character = 5 }), dump(got[1] and got[1].params))
  chk("T2 signatureHelp: the answer is the server's", sh ~= nil and sh.signatures[1].label:find(u3, 1, true) ~= nil
      and sh.activeSignature == 0, dump(sh))
  drop(buf)
end)

-- ═══ T3: locations ══════════════════════════════════════════════════════════
io.write("-- T3 definition, declaration, typeDefinition, implementation, references, documentHighlight\n")
section("T3 a cell of another notebook of the same client", function()
  local bufA, c, uriA, RA = fresh()
  local bufB, cB, uriB, RB = fresh({ { "code", "p = 1", id = "b1" }, { "code", "q = 2\nr = 3", id = "b2" } })
  chk("T3 both notebooks are on one client", c ~= nil and cB == c)
  vim.api.nvim_set_current_buf(bufA)
  local jnv = c and c._jnv
  local ctx = TR and jnv and TR.context(jnv, bufA, jnv.bufs[bufA])
  if ctx then
    local u_b2 = cell_uri(bufB, "b2")
    local loc = TR.location_to_buffer(ctx, { uri = u_b2, range = rng(1, 0, 1, 1) })
    chk("T3 a location in a cell of the other notebook is that notebook's, on its own rows", loc ~= nil and loc.uri == uriB
        and eq(loc.range, rng(RB.b2.start + 1, 0, RB.b2.start + 1, 1)), dump(loc))
    local ws = TR.edit_to_buffer(ctx, { changes = {
      [cell_uri(bufA, "c3")] = { { range = rng(0, 4, 0, 6), newText = "A" } },
      [u_b2] = { { range = rng(0, 0, 0, 1), newText = "B" } },
      [cell_uri(bufB, "b1")] = { { range = rng(0, 0, 0, 1), newText = "C" } },
    } })
    local ea, eb = ws.changes[uriA], ws.changes[uriB]
    chk("T3 an edit over cells of two notebooks becomes one list per notebook, each on its own rows, in cell order",
        vim.tbl_count(ws.changes) == 2 and ea ~= nil and #ea == 1 and eq(ea[1].range, rng(RA.c3.start, 4, RA.c3.start, 6))
        and eb ~= nil and #eb == 2 and eb[1].newText == "C" and eq(eb[1].range, rng(RB.b1.start, 0, RB.b1.start, 1))
        and eb[2].newText == "B" and eq(eb[2].range, rng(RB.b2.start, 0, RB.b2.start, 1)), dump(ws))
  else
    chk("T3 the translation module and the client's bridge are there", false)
  end
  drop(bufB)
  drop(bufA)
end)

section("T3 locations", function()
  local buf, c, uri, R = fresh()
  local u3 = cell_uri(buf, "c3")
  local row, col = R.c3.start, 5   -- `np` in c3 row 0
  local OTHER = "file:///elsewhere/other.py"
  local function server_got(method)
    local s0 = last_seq("tfake")
    local res = ask(c, buf, method, at(uri, row, col, method == "textDocument/references" and { context = { includeDeclaration = true } } or nil))
    local got = after("tfake", s0, method)
    chk("T3 " .. method .. ": the server got the cell's document and row", #got == 1 and got[1].params.textDocument.uri == u3
        and eq(got[1].params.position, { line = 0, character = col }), dump(got[1] and got[1].params))
    return res
  end
  local first_row = R.c1.start
  local d = server_got("textDocument/definition")
  chk("T3 definition: Locations of the cell and of the first cell are on the notebook's rows, the other file is untouched",
      d and #d == 3 and eq(d[1], { uri = uri, range = rng(row, 4, row, 6) })
      and eq(d[2], { uri = uri, range = rng(first_row, 0, first_row, 1) }) and eq(d[3], { uri = OTHER, range = rng(3, 0, 3, 5) }),
      dump(d))
  local dl = server_got("textDocument/declaration")
  chk("T3 declaration: LocationLinks, targets and originSelectionRange on the notebook's rows, the other file untouched",
      dl and #dl == 3 and dl[1].targetUri == uri and eq(dl[1].targetRange, rng(row, 4, row, 6))
      and eq(dl[1].originSelectionRange, rng(row, 4, row, 6)) and dl[2].targetUri == uri
      and eq(dl[2].targetSelectionRange, rng(first_row, 0, first_row, 1)) and eq(dl[2].originSelectionRange, rng(row, 4, row, 6))
      and dl[3].targetUri == OTHER and eq(dl[3].targetRange, rng(3, 0, 3, 5)), dump(dl))
  local td = server_got("textDocument/typeDefinition")
  chk("T3 typeDefinition: one Location (not a list) on the notebook's row", td and td.uri == uri and td[1] == nil
      and eq(td.range, rng(row, 4, row, 6)), dump(td))
  local im = server_got("textDocument/implementation")
  chk("T3 implementation: LocationLinks on the notebook's rows", im and #im == 2 and im[1].targetUri == uri
      and eq(im[1].originSelectionRange, rng(row, 4, row, 6)) and im[2].targetUri == uri
      and eq(im[2].targetRange, rng(first_row, 0, first_row, 1)), dump(im))
  local rf = server_got("textDocument/references")
  chk("T3 references: the occurrences in the cell, the first cell and the other file", rf and #rf == 3
      and eq(rf[1], { uri = uri, range = rng(row, 4, row, 6) }) and rf[2].uri == uri
      and eq(rf[2].range, rng(first_row, 0, first_row, 1)) and rf[3].uri == OTHER, dump(rf))
  chk("T3 references: no cell URI in an answer", rf and not dump(rf):find("vscode-notebook-cell", 1, true), dump(rf))
  -- documentHighlight of a server that answers for the cell alone: a name that other cells hold too is told
  -- apart by a references request at the same place (its Locations name the cells); the answer stays on the
  -- cell's rows
  local s_dh = last_seq("tfake")
  local dh = server_got("textDocument/documentHighlight")
  chk("T3 documentHighlight: the word on the cell's row, with its kind", dh and #dh == 1
      and eq(dh[1].range, rng(row, 4, row, 6)) and dh[1].kind == 2, dump(dh))
  local rq = after("tfake", s_dh, "textDocument/references")
  chk("T3 documentHighlight: one references request about the same cell and place, with the declaration", #rq == 1
      and rq[1].params.textDocument.uri == u3 and eq(rq[1].params.position, { line = 0, character = col })
      and type(rq[1].params.context) == "table" and rq[1].params.context.includeDeclaration == true,
      dump(vim.tbl_map(function(m) return m.params end, rq)))
  -- a name no other cell holds: the answer is the cell's own with no request more, each range on its own row
  s_dh = last_seq("tfake")
  local dx = ask(c, buf, "textDocument/documentHighlight", at(uri, row, 0))
  chk("T3 documentHighlight of a name only this cell holds: each range on its row of the cell, with its kind", dx
      and #dx == 2 and eq(dx[1].range, rng(row, 0, row, 1)) and dx[1].kind == 3 and eq(dx[2].range, rng(row + 2, 0, row + 2, 1))
      and dx[2].kind == 2, dump(dx))
  chk("T3 documentHighlight of a name only this cell holds: no references request",
      #after("tfake", s_dh, "textDocument/references") == 0, dump(after("tfake", s_dh, "textDocument/references")))
  -- a location in a cell that the notebook no longer has is dropped, never put on another cell's rows
  if TR then
    local jctx = TR.context(c._jnv, buf, c._jnv.bufs[buf])
    local gone = cell_uri(buf, "deleted")
    local kept = TR.location_to_buffer(jctx, { uri = gone, range = rng(0, 0, 0, 1) })
    chk("T3 a location in a cell that is not there is dropped", kept == nil, dump(kept))
    chk("T3 a location in another file is returned as it is", eq(TR.location_to_buffer(jctx, { uri = OTHER, range = rng(1, 2, 3, 4) }),
        { uri = OTHER, range = rng(1, 2, 3, 4) }))
  end
  drop(buf)
end)

-- ═══ T4: rename and code actions, the buffer's text after each edit ═════════
io.write("-- T4 prepareRename, rename, codeAction, codeAction/resolve\n")
section("T4 prepareRename", function()
  local buf, c, uri, R = fresh()
  local u3, u1 = cell_uri(buf, "c3"), cell_uri(buf, "c1")
  local row = R.c3.start
  local s0 = last_seq("tfake")
  local pr = ask(c, buf, "textDocument/prepareRename", at(uri, row, 5))
  local got = after("tfake", s0, "textDocument/prepareRename")
  chk("T4 prepareRename: the server got the cell and its row", #got == 1 and got[1].params.textDocument.uri == u3
      and eq(got[1].params.position, { line = 0, character = 5 }), dump(got[1] and got[1].params))
  chk("T4 prepareRename: the range is on the buffer's row, the placeholder kept", pr ~= nil
      and eq(pr.range, rng(row, 4, row, 6)) and pr.placeholder == "np", dump(pr))
  drop(buf)
end)

-- every edit case on a notebook of its own (the edit changes the buffer)
section("T4 rename", function()
  local buf, c, uri, R = fresh()
  local u3, u1 = cell_uri(buf, "c3"), cell_uri(buf, "c1")
  local before = get_lines(buf)
  local row = R.c3.start
  local s0 = last_seq("tfake")
  local ed = ask(c, buf, "textDocument/rename", at(uri, row, 5, { newName = "npx" }))
  local got = after("tfake", s0, "textDocument/rename")
  chk("T4 rename: the server got the cell, its row and the new name", #got == 1 and got[1].params.textDocument.uri == u3
      and eq(got[1].params.position, { line = 0, character = 5 }) and got[1].params.newName == "npx", dump(got[1] and got[1].params))
  local keys = ed and ed.changes and vim.tbl_keys(ed.changes) or {}
  chk("T4 rename: the edits of both cells are the notebook's, under its own URI", #keys == 1 and keys[1] == uri
      and #ed.changes[uri] == 2, dump(ed))
  chk("T4 rename: no cell URI in the edit", ed ~= nil and not dump(ed):find("vscode-notebook-cell", 1, true), dump(ed))
  if ed then apply_edit_to(buf, ed) end
  local want = vim.deepcopy(before)
  want[R.c3.start + 1] = "x = npx.arange(3)"
  want[R.c1.start + 1] = "npxmport numpy as np"
  chk("T4 rename: the buffer's text after the edit is applied", eq(get_lines(buf), want),
      dump(vim.tbl_filter(function(l) return l:find("np", 1, true) end, get_lines(buf))))
  drop(buf)
end)

section("T4 rename documentChanges", function()
  local buf, c, uri, R = fresh()
  local before = get_lines(buf)
  local row = R.c3.start
  local ed = ask(c, buf, "textDocument/rename", at(uri, row, 5, { newName = "dc_np" }))
  local dc = ed and ed.documentChanges
  chk("T4 rename documentChanges: one TextDocumentEdit for the notebook, with both cells' edits, at the buffer's version",
      dc ~= nil and #dc == 2 and dc[1].textDocument.uri == uri and dc[1].textDocument.version == vim.lsp.util.buf_versions[buf]
      and #dc[1].edits == 2, dump(ed))
  chk("T4 rename documentChanges: a file operation is passed through untouched", dc ~= nil and eq(dc[2], { kind = "create", uri = "file:///elsewhere/other.py" }),
      dump(dc))
  if ed then
    -- the create is the server's business, not this test's: only the text edits are applied
    ed.documentChanges = { dc[1] }
    apply_edit_to(buf, ed)
  end
  local want = vim.deepcopy(before)
  want[R.c3.start + 1] = "x = dc_np.arange(3)"
  want[R.c1.start + 1] = "dc_npmport numpy as np"
  chk("T4 rename documentChanges: the buffer's text after the edit is applied", eq(get_lines(buf), want),
      dump(vim.tbl_filter(function(l) return l:find("np", 1, true) end, get_lines(buf))))
  drop(buf)
end)

section("T4 completion additionalTextEdits", function()
  -- completion's additionalTextEdits applied
  local buf, c, uri, R = fresh()
  local before = get_lines(buf)
  local comp = ask(c, buf, "textDocument/completion", at(uri, R.c4.start + 1, 7))
  local item = comp and comp.items[1]
  if item then
    apply_edit_to(buf, { changes = { [uri] = item.additionalTextEdits } })
  end
  local want = splice(before, R.c4.start, 0, { "# via z" })
  chk("T4 completion: the buffer's text after additionalTextEdits are applied", eq(get_lines(buf), want),
      dump(vim.list_slice(get_lines(buf), R.c4.start, R.c4.start + 3)))
  drop(buf)
end)

section("T4 codeAction over two cells", function()
  local buf, c, uri, R = fresh()
  local u3, u4, u1 = cell_uri(buf, "c3"), cell_uri(buf, "c4"), cell_uri(buf, "c1")
  local before = get_lines(buf)
  local d3 = { range = rng(R.c3.start + 1, 0, R.c3.start + 1, 1), message = "d3", severity = 1, source = "x", code = "k3" }
  local d4 = { range = rng(R.c4.start, 4, R.c4.start, 6), message = "d4", severity = 2, source = "x", code = "k4" }
  -- a range over c3 and c4 (the output of c1 and the markdown cell are not in it)
  local s0 = last_seq("tfake")
  local acts = ask(c, buf, "textDocument/codeAction", {
    textDocument = { uri = uri }, range = rng(R.c3.start, 0, R.c4.start + 1, 3),
    context = { diagnostics = { d3, d4 } },
  })
  local got = after("tfake", s0, "textDocument/codeAction")
  chk("T4 codeAction over two cells: one request per cell", #got == 2 and got[1].params.textDocument.uri == u3
      and got[2].params.textDocument.uri == u4, dump(got))
  chk("T4 codeAction: the range is cut to each cell, in the cell's rows",
      got[1] and eq(got[1].params.range, rng(0, 0, 2, 2147483647)) and got[2] and eq(got[2].params.range, rng(0, 0, 1, 3)),
      dump(got[1] and got[1].params.range) .. dump(got[2] and got[2].params.range))
  chk("T4 codeAction: context.diagnostics are each cell's own, on its rows", got[1] and got[2]
      and #got[1].params.context.diagnostics == 1 and eq(got[1].params.context.diagnostics[1].range, rng(1, 0, 1, 1))
      and #got[2].params.context.diagnostics == 1 and eq(got[2].params.context.diagnostics[1].range, rng(0, 4, 0, 6)),
      dump(got[1] and got[1].params.context) .. dump(got[2] and got[2].params.context))
  chk("T4 codeAction: the answers of the cells are one list, in cell order", acts ~= nil and #acts == 6
      and acts[1].title:find("fix R0:C0-R2:C2147483647 diags=1", 1, true) ~= nil and acts[4].title:find("fix R0:C0-R1:C3 diags=1", 1, true) ~= nil,
      dump(acts and vim.tbl_map(function(a) return a.title end, acts)))
  chk("T4 codeAction: an action's diagnostics are back on the buffer's rows", acts ~= nil
      and eq(acts[1].diagnostics[1].range, d3.range) and eq(acts[4].diagnostics[1].range, d4.range), dump(acts and acts[1].diagnostics))
  chk("T4 codeAction: edits are the notebook's, a command is passed through", acts ~= nil and acts[1].edit.changes[uri] ~= nil
      and acts[3].command.command == "fake.apply" and acts[3].command.arguments[1] == u3, dump(acts and acts[1].edit))
  chk("T4 codeAction: no cell URI in an edit or a diagnostic", acts ~= nil and not dump({ acts[1].edit, acts[1].diagnostics }):find("vscode-notebook-cell", 1, true),
      dump(acts and acts[1]))
  if acts then apply_edit_to(buf, acts[1].edit) end
  local want = splice(before, R.c3.start, 0, { "# fix" })
  want = splice(want, R.c1.start, 0, { "# fix" })
  chk("T4 codeAction: the buffer's text after the action's edit is applied", eq(get_lines(buf), want),
      dump(vim.list_slice(get_lines(buf), 1, 3)))
  drop(buf)
end)

section("T4 codeAction inside one cell", function()
  -- a range inside one cell asks that cell only
  local buf, c, uri, R = fresh()
  local s0 = last_seq("tfake")
  local acts = ask(c, buf, "textDocument/codeAction", {
    textDocument = { uri = uri }, range = rng(R.c3.start + 1, 2, R.c3.start + 1, 5), context = { diagnostics = {} },
  })
  local got = after("tfake", s0, "textDocument/codeAction")
  chk("T4 codeAction inside one cell: one request, the range in the cell's rows", #got == 1
      and got[1].params.textDocument.uri == cell_uri(buf, "c3") and eq(got[1].params.range, rng(1, 2, 1, 5)), dump(got))
  chk("T4 codeAction inside one cell: its three actions", acts ~= nil and #acts == 3, dump(acts))
  -- a range that is all markdown asks nobody
  s0 = last_seq("tfake")
  acts = ask(c, buf, "textDocument/codeAction", {
    textDocument = { uri = uri }, range = rng(R.m2.start, 0, R.m2.start, 3), context = { diagnostics = {} },
  })
  chk("T4 codeAction over a markdown cell: nil, the server is not asked", acts == nil
      and #after("tfake", s0, "textDocument/codeAction") == 0, dump(acts))
  drop(buf)
end)

section("T4 codeAction/resolve", function()
  -- codeAction/resolve
  local buf, c, uri, R = fresh()
  local u3, u1 = cell_uri(buf, "c3"), cell_uri(buf, "c1")
  local before = get_lines(buf)
  local d3 = { range = rng(R.c3.start + 1, 0, R.c3.start + 1, 1), message = "d3", severity = 1, source = "x", code = "k3" }
  local acts = ask(c, buf, "textDocument/codeAction", {
    textDocument = { uri = uri }, range = rng(R.c3.start, 0, R.c3.start, 1), context = { diagnostics = { d3 } },
  })
  local later = acts and acts[2]
  if later then later.diagnostics = { d3 } end
  local s0 = last_seq("tfake")
  local rs = later and ask(c, buf, "codeAction/resolve", later)
  local got = after("tfake", s0, "codeAction/resolve")
  chk("T4 resolve action: sent once with its diagnostics on the cell's rows", #got == 1
      and #got[1].params.diagnostics == 1 and eq(got[1].params.diagnostics[1].range, rng(1, 0, 1, 1)), dump(got[1] and got[1].params))
  chk("T4 resolve action: the data came back as the server made it", got[1] ~= nil and got[1].params.data.uri == u3
      and got[1].params.data.n == 2)
  chk("T4 resolve action: the title shows it got the diagnostic", rs ~= nil and rs.title:find("(resolved diags=1)", 1, true) ~= nil, dump(rs))
  chk("T4 resolve action: the edits are the notebook's, in both cells", rs ~= nil and rs.edit.changes[uri] ~= nil
      and #rs.edit.changes[uri] == 2 and not dump(rs.edit):find("vscode-notebook-cell", 1, true), dump(rs and rs.edit))
  if rs then apply_edit_to(buf, rs.edit) end
  local want = vim.deepcopy(before)
  want[R.c3.start + 2] = "# fixed = helper()"
  want[R.c1.start + 1] = "# fixedmport numpy as np"
  chk("T4 resolve action: the buffer's text after the edit is applied", eq(get_lines(buf), want),
      dump(vim.tbl_filter(function(l) return l:find("fixed", 1, true) end, get_lines(buf))))
  -- an action that comes back with the edit it was given (mapped on the buffer's rows): sent as the cell's own
  acts = ask(c, buf, "textDocument/codeAction", {
    textDocument = { uri = uri }, range = rng(R.c3.start, 0, R.c3.start, 1), context = { diagnostics = {} },
  })
  local withedit = acts and acts[1]
  s0 = last_seq("tfake")
  if withedit then ask(c, buf, "codeAction/resolve", withedit) end
  got = after("tfake", s0, "codeAction/resolve")
  local ch = got[1] and got[1].params.edit and got[1].params.edit.changes
  chk("T4 resolve action with an edit: the server gets the edits under the cells' URIs on the cells' rows",
      ch ~= nil and ch[u3] ~= nil and ch[u1] ~= nil and ch[uri] == nil and ch[u3][1].range.start.line == 0
      and ch[u1][1].range.start.line == 0, dump(ch))
  -- the same with the edit as documentChanges (a TextDocumentEdit of the notebook)
  local dcedit = ask(c, buf, "textDocument/rename", at(uri, R.c3.start, 5, { newName = "dc_np" }))
  if dcedit then dcedit.documentChanges = { dcedit.documentChanges[1] } end
  local act2 = { title = "dc", data = { uri = u3, n = 3 }, edit = dcedit }
  s0 = last_seq("tfake")
  ask(c, buf, "codeAction/resolve", act2)
  got = after("tfake", s0, "codeAction/resolve")
  local dc = got[1] and got[1].params.edit and got[1].params.edit.documentChanges
  local by = {}
  for _, d in ipairs(dc or {}) do by[d.textDocument.uri] = d end
  chk("T4 resolve action with documentChanges: one TextDocumentEdit per cell, on the cell's URI and rows", dc ~= nil
      and #dc == 2 and by[u1] ~= nil and by[u3] ~= nil and by[u1].edits[1].range.start.line == 0
      and by[u3].edits[1].range.start.line == 0 and by[uri] == nil, dump(dc))
  -- an action whose edits all start on no code row (a markdown row): none is sent, and `changes` is still a map (a server
  -- reads `[]` as a list and refuses the request: ruff, "invalid type: sequence, expected a map")
  local act3 = { title = "nowhere", data = { uri = u3, n = 4 },
                 edit = { changes = { [uri] = { { range = rng(R.m2.start, 0, R.m2.start, 0), newText = "x" } } } } }
  s0 = last_seq("tfake")
  ask(c, buf, "codeAction/resolve", act3)
  got = after("tfake", s0, "codeAction/resolve")
  local raw
  for line in io.lines(tmp .. "/tfake.log") do
    if line:find('"method": "codeAction/resolve"', 1, true) and line:find('"nowhere"', 1, true) then raw = line end
  end
  chk("T4 resolve action whose edits start on no code row: sent with an empty `changes` map ({}, not [])", #got == 1
      and raw ~= nil and raw:find('"changes": {}', 1, true) ~= nil, tostring(raw))
  drop(buf)
end)

-- ═══ T5: document requests ══════════════════════════════════════════════════
io.write("-- T5 documentSymbol, semanticTokens, inlayHint\n")
section("T5 document requests", function()
  local buf, c, uri, R = fresh()
  local code_ids = { "c1", "c3", "c4", "c5" }
  local s0 = last_seq("tfake")
  local syms = ask(c, buf, "textDocument/documentSymbol", { textDocument = { uri = uri } })
  local got = after("tfake", s0, "textDocument/documentSymbol")
  local uris = {}
  for _, g in ipairs(got) do uris[#uris + 1] = g.params.textDocument.uri end
  local want_uris = vim.tbl_map(function(id) return cell_uri(buf, id) end, code_ids)
  chk("T5 documentSymbol: one request per code cell, in order, never the markdown cell", eq(uris, want_uris), dump(uris))
  chk("T5 documentSymbol: the symbols of the cells are one list in cell order", syms ~= nil and #syms == 2
      and syms[1].name == "helper" and syms[2].name == "second", dump(syms))
  chk("T5 documentSymbol: ranges, selection ranges and children are on the buffer's rows", syms ~= nil
      and eq(syms[1].range, rng(R.c1.start + 1, 0, R.c1.start + 1, 13))
      and eq(syms[1].selectionRange, rng(R.c1.start + 1, 4, R.c1.start + 1, 10))
      and eq(syms[1].children[1].range, rng(R.c1.start + 1, 0, R.c1.start + 1, 13))
      and eq(syms[2].range, rng(R.c5.start, 0, R.c5.start, 13)), dump(syms))
  local info = ask(c, buf, "textDocument/documentSymbol", { textDocument = { uri = uri }, fakeForm = "info" })
  chk("T5 documentSymbol SymbolInformation: the location is the notebook's, on the buffer's row", info ~= nil and #info == 2
      and info[1].location.uri == uri and eq(info[1].location.range, rng(R.c1.start + 1, 0, R.c1.start + 1, 13))
      and eq(info[2].location.range, rng(R.c5.start, 0, R.c5.start, 13)), dump(info))

  -- semantic tokens: the expected absolute tokens from the buffer's code rows
  local lines = get_lines(buf)
  local want_tokens = {}
  for _, cell in ipairs(select(2, cell_rows(buf))) do
    if cell.type == "code" then
      for r = cell.start, cell.stop - 1 do
        local l = lines[r + 1]
        local from = 1
        while true do
          local a, b = l:find("np", from, true)
          if not a then break end
          local before_c, after_c = l:sub(a - 1, a - 1), l:sub(b + 1, b + 1)
          if not before_c:match("[%w_]") and not after_c:match("[%w_]") then
            want_tokens[#want_tokens + 1] = { r, a - 1, 2, 0, 0 }
          end
          from = b + 1
        end
      end
    end
  end
  local function decode(data)
    local out, line, col = {}, 0, 0
    for i = 1, #data - 4, 5 do
      line = line + data[i]
      col = data[i] == 0 and col + data[i + 1] or data[i + 1]
      out[#out + 1] = { line, col, data[i + 2], data[i + 3], data[i + 4] }
    end
    return out
  end
  s0 = last_seq("tfake")
  local full = ask(c, buf, "textDocument/semanticTokens/full", { textDocument = { uri = uri } })
  got = after("tfake", s0, "textDocument/semanticTokens/full")
  chk("T5 semanticTokens/full: one request per code cell", #got == 4, #got .. " requests")
  chk("T5 semanticTokens/full: the merged tokens decode to the expected absolute tokens, in buffer order",
      full ~= nil and eq(decode(full.data), want_tokens) and #want_tokens == 4, dump(full and decode(full.data)) .. " wanted " .. dump(want_tokens))
  s0 = last_seq("tfake")
  local delta = ask(c, buf, "textDocument/semanticTokens/full/delta", { textDocument = { uri = uri }, previousResultId = "t1" })
  chk("T5 semanticTokens/full/delta: never reaches the server as a delta, asked as full per cell",
      #after("tfake", s0, "textDocument/semanticTokens/full/delta") == 0 and #after("tfake", s0, "textDocument/semanticTokens/full") == 4)
  chk("T5 semanticTokens/full/delta: answered as the full tokens", delta ~= nil and delta.edits == nil
      and eq(decode(delta.data), want_tokens), dump(delta))
  -- range: c3 row 0 to c4 row 0 touches c3 and c4
  s0 = last_seq("tfake")
  local part = ask(c, buf, "textDocument/semanticTokens/range", { textDocument = { uri = uri }, range = rng(R.c3.start, 0, R.c4.start, 4) })
  got = after("tfake", s0, "textDocument/semanticTokens/range")
  chk("T5 semanticTokens/range: the cells the range touches, the range cut to each", #got == 2
      and got[1].params.textDocument.uri == cell_uri(buf, "c3") and eq(got[1].params.range, rng(0, 0, 2, 2147483647))
      and got[2].params.textDocument.uri == cell_uri(buf, "c4") and eq(got[2].params.range, rng(0, 0, 0, 4)), dump(got))
  local want_part = vim.tbl_filter(function(t) return t[1] >= R.c3.start and t[1] <= R.c4.start end, want_tokens)
  chk("T5 semanticTokens/range: the tokens of those rows, absolute", part ~= nil and eq(decode(part.data), want_part),
      dump(part and decode(part.data)) .. " wanted " .. dump(want_part))

  -- inlay hints over a window of three cells: three requests
  s0 = last_seq("tfake")
  local win = rng(R.c1.start + 1, 0, R.c4.start + 1, 5)
  local hints = ask(c, buf, "textDocument/inlayHint", { textDocument = { uri = uri }, range = win })
  got = after("tfake", s0, "textDocument/inlayHint")
  chk("T5 inlayHint: a window over three cells is three requests", #got == 3, #got .. " requests")
  chk("T5 inlayHint: each for its cell, the window cut to the cell", #got == 3
      and got[1].params.textDocument.uri == cell_uri(buf, "c1") and eq(got[1].params.range, rng(1, 0, 2, 2147483647))
      and got[2].params.textDocument.uri == cell_uri(buf, "c3") and eq(got[2].params.range, rng(0, 0, 2, 2147483647))
      and got[3].params.textDocument.uri == cell_uri(buf, "c4") and eq(got[3].params.range, rng(0, 0, 1, 5)), dump(got))
  local rows_want = { R.c3.start, R.c3.start + 1, R.c4.start, R.c4.start + 1 }
  local rows_got = {}
  for _, h in ipairs(hints or {}) do rows_got[#rows_got + 1] = h.position.line end
  chk("T5 inlayHint: a hint per row holding `=`, on the buffer's rows, in order", eq(rows_got, rows_want), dump(rows_got))
  local h1 = hints and hints[1]
  chk("T5 inlayHint: position, textEdits and label locations are on the buffer's rows", h1 ~= nil
      and eq(h1.position, { line = R.c3.start, character = #"x = np.arange(3)" })
      and eq(h1.textEdits[1].range, rng(R.c3.start, #"x = np.arange(3)", R.c3.start, #"x = np.arange(3)"))
      and h1.label[1].location.uri == uri and eq(h1.label[1].location.range, rng(R.c3.start, 0, R.c3.start, 1)), dump(h1))
  -- a window over the whole notebook asks every code cell
  s0 = last_seq("tfake")
  ask(c, buf, "textDocument/inlayHint", { textDocument = { uri = uri }, range = rng(0, 0, #get_lines(buf) - 1, 0) })
  chk("T5 inlayHint: the whole notebook asks the four code cells", #after("tfake", s0, "textDocument/inlayHint") == 4)
  -- inlayHint/resolve of a hint of c4 row 1
  local target
  for _, h in ipairs(hints or {}) do if h.position.line == R.c4.start + 1 then target = h end end
  s0 = last_seq("tfake")
  local rh = target and ask(c, buf, "inlayHint/resolve", vim.deepcopy(target))
  got = after("tfake", s0, "inlayHint/resolve")
  chk("T5 inlayHint/resolve: the server gets the hint on the cell's rows", #got == 1 and got[1].params.position.line == 1
      and got[1].params.textEdits[1].range.start.line == 1 and got[1].params.label[1].location.uri == cell_uri(buf, "c4")
      and got[1].params.label[1].location.range.start.line == 1, dump(got[1] and got[1].params))
  chk("T5 inlayHint/resolve: the answer is on the buffer's rows again", rh ~= nil and rh.tooltip == "resolved row 1"
      and rh.position.line == R.c4.start + 1 and rh.label[1].location.uri == uri
      and rh.label[1].location.range.start.line == R.c4.start + 1, dump(rh))
  drop(buf)
end)

-- A server may answer a cell's documentSymbol with the symbols of the whole
-- notebook (ty does), each range in the rows of the cell that defines it.
section("T5 documentSymbol of a notebook-wide answer", function()
  local plain = {
    { "code", "def alpha():\n    return 1", id = "w1" },
    { "code", "v = 1\nw = 2", id = "w2" },
    { "code", "def beta():\n    pass", id = "w3" },
  }
  local buf, c, uri, R = fresh(plain)
  local per_cell = ask(c, buf, "textDocument/documentSymbol", { textDocument = { uri = uri } })
  local s0 = last_seq("tfake")
  local wide = ask(c, buf, "textDocument/documentSymbol", { textDocument = { uri = uri }, fakeForm = "wide" })
  chk("T5 wide: asked once per code cell, as for any answer", #after("tfake", s0, "textDocument/documentSymbol") == 3)
  chk("T5 wide: the notebook's symbols once each, on their own cells' rows, as when each cell answers for itself",
      wide ~= nil and #wide == 2 and eq(wide, per_cell) and wide[1].name == "alpha" and wide[2].name == "beta"
      and eq(wide[1].range, rng(R.w1.start, 0, R.w1.start, 12)) and eq(wide[2].range, rng(R.w3.start, 0, R.w3.start, 11)),
      dump(wide) .. " per cell: " .. dump(per_cell))
  drop(buf)

  -- the name used at the same row and columns in another cell (c3 row 1 `y = helper()` under c1's `def helper():`) is no
  -- second place for it: the def's range does not fit that row
  local b1, c1, uri1, R1 = fresh({ SRC[1], SRC[2], SRC[3], SRC[5] })
  local both = ask(c1, b1, "textDocument/documentSymbol", { textDocument = { uri = uri1 }, fakeForm = "wide" })
  chk("T5 wide: a use of the name at the same columns of an earlier or later cell does not hide the definition",
      both ~= nil and #both == 2 and both[1].name == "helper" and eq(both[1].range, rng(R1.c1.start + 1, 0, R1.c1.start + 1, 13))
      and both[2].name == "second" and eq(both[2].range, rng(R1.c5.start, 0, R1.c5.start, 13)), dump(both))
  drop(b1)

  -- a symbol that two cells could hold (`f` is at the same place, with room for the same range, in the first cell
  -- too): this server's definition names any place as itself, so both stay possible; f is listed once, on one of
  -- those rows (ty's own answers tell the cells apart: the section after this one), never left out
  local cells = {
    { "code", "x = f + 123", id = "a1" },
    { "code", "def f():\n    pass", id = "a2" },
    { "code", "def zeta():\n    pass", id = "a3" },
  }
  local b2, c2, uri2, R2 = fresh(cells)
  local w2 = ask(c2, b2, "textDocument/documentSymbol", { textDocument = { uri = uri2 }, fakeForm = "wide" })
  chk("T5 wide: a symbol that fits two cells is listed once, on a row that holds its name, never left out",
      w2 ~= nil and #w2 == 2 and w2[1].name == "f"
      and (w2[1].selectionRange.start.line == R2.a1.start or w2[1].selectionRange.start.line == R2.a2.start)
      and w2[2].name == "zeta" and eq(w2[2].range, rng(R2.a3.start, 0, R2.a3.start, 11)), dump(w2))
  drop(b2)

  -- two cells with the same symbols, each answering for itself: both stay
  local same = {
    { "code", "def f():\n    pass\nx = 1", id = "s1" },
    { "code", "def f():\n    pass\nx = 2", id = "s2" },
  }
  local b3, c3, uri3, R3 = fresh(same)
  local w3 = ask(c3, b3, "textDocument/documentSymbol", { textDocument = { uri = uri3 } })
  chk("T5 two cells that answer the same list for themselves each keep their symbol", w3 ~= nil and #w3 == 2
      and w3[1].range.start.line == R3.s1.start and w3[2].range.start.line == R3.s2.start, dump(w3))
  drop(b3)
end)

-- A server that answers documentSymbol, definition, documentHighlight and
-- references of a cell the way ty 0.0.104 does (the fake's --ty: the whole
-- notebook's symbols and highlights for any cell, every binding of a name as a
-- LocationLink naming its cell, every reference as a Location naming its
-- cell), started on
-- `buf` under its own name (a client of that name is reused for the next
-- notebook).
local function ty_client(buf, uri, name, caps)
  name = name or "tty"
  local cmd = fake_cmd(name, caps or t4_caps())
  cmd[#cmd + 1] = "--ty"
  local id = vim.lsp.start({ name = name, cmd = cmd, root_dir = tmp }, { bufnr = buf })
  local tc
  poll_for(function()
    tc = vim.lsp.get_client_by_id(id or -1)
    if not (tc and tc.initialized) then return false end
    local st = fake_state(tc, buf)
    return st and st.nb[uri] ~= nil
  end, 8000)
  return tc
end

-- `syms` as "name@row:col" of each selection start, and every range start on
-- the same buffer row as its selection's cell (children too)
local function sym_places(syms)
  local out = {}
  for _, s in ipairs(syms or {}) do
    local r = s.selectionRange or (s.location and s.location.range)
    out[#out + 1] = ("%s@%d:%d"):format(s.name, r.start.line, r.start.character)
    for _, k in ipairs(s.children or {}) do
      out[#out + 1] = ("  %s@%d:%d"):format(k.name, k.selectionRange.start.line, k.selectionRange.start.character)
    end
  end
  return out
end

-- Neovim's outline (vim.lsp.buf.document_symbol, gO) of `buf` from one
-- client: the other clients are detached first
local function outline_of(buf, keep)
  for _, cl in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    if cl.id ~= keep.id then vim.lsp.buf_detach_client(buf, cl.id) end
  end
  vim.api.nvim_set_current_buf(buf)
  local items
  vim.lsp.buf.document_symbol({ on_list = function(o) items = o.items end })
  poll_for(function() return items ~= nil end, 5000)
  local out = {}
  for _, it in ipairs(items or {}) do out[#out + 1] = ("%s@%d:%d"):format(it.text, it.lnum - 1, it.col - 1) end
  return out
end

-- ty answers documentSymbol of any cell with the whole notebook's symbols,
-- ranges in the rows of each symbol's own cell and nothing naming the cell.
-- Every symbol is in the outline once, on its own cell's row: names bound
-- again at the same place in later cells (the order of the list places
-- them, no request more), a name used at the same place in another cell
-- (definition requests tell the cells apart), and cells whose text could
-- each be the whole list's.
section("T5 documentSymbol of ty's notebook-wide answer", function()
  local cases = {
    {
      what = "df read, then dropna, then shown (the second df fits two cells)",
      cells = {
        { "code", "import pandas as pd", id = "p1" },
        { "code", 'df = pd.read_csv("data.csv")', id = "p2" },
        { "code", "df = df.dropna()", id = "p3" },
        { "code", "df.head()", id = "p4" },
      },
      want = { { "df", "p2", 0, 0 }, { "df", "p3", 0, 0 } }, defs = 0,
    },
    {
      what = "seven cells: df made, dropna, a markdown cell, def clean, result, df again",
      cells = {
        { "code", "import pandas as pd", id = "q1" },
        { "code", 'df = pd.DataFrame({"a": [1, 2]})', id = "q2" },
        { "code", "df = df.dropna()", id = "q3" },
        { "markdown", "## Cleaning", id = "q4" },
        { "code", "def clean(frame):\n    return frame", id = "q5" },
        { "code", "result = clean(df)", id = "q6" },
        { "code", "df = clean(df)", id = "q7" },
      },
      want = { { "df", "q2", 0, 0 }, { "df", "q3", 0, 0 }, { "clean", "q5", 0, 4 }, { "result", "q6", 0, 0 },
               { "df", "q7", 0, 0 } }, defs = 0,
    },
    {
      what = "every code cell starts with df",
      cells = {
        { "code", "df = load()", id = "d1" },
        { "markdown", "Drop the empty rows", id = "d2" },
        { "code", "df = df.dropna()", id = "d3" },
      },
      want = { { "df", "d1", 0, 0 }, { "df", "d3", 0, 0 } }, defs = 0,
    },
    {
      what = "df twice with the same shape, a use, f defined twice with the same shape",
      cells = {
        { "code", "df = 1", id = "a1" },
        { "code", "df = 2", id = "a2" },
        { "code", "df", id = "a3" },
        { "markdown", "# notes", id = "a4" },
        { "code", "def f():\n    return 1", id = "a5" },
        { "code", "def f():\n    return 1", id = "a6" },
      },
      want = { { "df", "a1", 0, 0 }, { "df", "a2", 0, 0 }, { "f", "a5", 0, 4 }, { "f", "a6", 0, 4 } }, defs = 0,
    },
    {
      what = "f used at the place of its def in an earlier cell, with room for its range",
      cells = {
        { "code", "x = f + 123\ny = 12345", id = "h1" },
        { "code", "def f():\n    pass", id = "h2" },
      },
      want = { { "x", "h1", 0, 0 }, { "y", "h1", 1, 0 }, { "f", "h2", 0, 4 } }, defs = 2,
    },
    {
      what = "a later cell shows the variable at the place it is bound (the list fits each cell)",
      cells = {
        { "code", "x = 5", id = "r1" },
        { "code", "x * 2", id = "r2" },
      },
      want = { { "x", "r1", 0, 0 } }, defs = 2,
    },
    {
      what = "a class defined again in a later cell, its method on its own cell's row",
      cells = {
        { "code", "class A:\n    def m(self):\n        return 1", id = "k1" },
        { "code", "class A:\n    def m(self):\n        return 2", id = "k2" },
      },
      want = { { "A", "k1", 0, 6, kids = { { "m", 1, 8 } } }, { "A", "k2", 0, 6, kids = { { "m", 1, 8 } } } }, defs = 0,
    },
  }
  for _, case in ipairs(cases) do
    local buf, _, uri, R = fresh(case.cells)
    local tc = ty_client(buf, uri)
    local want = {}
    for _, w in ipairs(case.want) do
      want[#want + 1] = ("%s@%d:%d"):format(w[1], R[w[2]].start + w[3], w[4])
      for _, k in ipairs(w.kids or {}) do
        want[#want + 1] = ("  %s@%d:%d"):format(k[1], R[w[2]].start + k[2], k[3])
      end
    end
    local s0 = last_seq("tty")
    local syms = tc and ask(tc, buf, "textDocument/documentSymbol", { textDocument = { uri = uri } })
    local got = sym_places(syms)
    chk("T5 ty wide (" .. case.what .. "): every symbol once, on its own cell's row", eq(got, want),
        dump(got) .. " want " .. dump(want))
    local ranges_ok = syms ~= nil
    for i, s in ipairs(syms or {}) do
      local w = case.want[i]
      local cell = w and R[w[2]]
      if not cell or s.range.start.line < cell.start or s.range["end"].line >= cell.stop then ranges_ok = false end
    end
    chk("T5 ty wide (" .. case.what .. "): each whole range on its cell's rows", ranges_ok, dump(syms))
    local defs = after("tty", s0, "textDocument/definition")
    chk("T5 ty wide (" .. case.what .. "): " .. case.defs .. " definition request(s), about cells", #defs == case.defs
        and #vim.tbl_filter(function(m) return TR ~= nil and TR.is_cell_uri(m.params.textDocument.uri) end, defs) == #defs,
        #defs .. " " .. dump(vim.tbl_map(function(m) return m.params end, defs)))
    drop(buf)
  end

  -- what Neovim's own outline (gO) shows, for the shape of the 7-cell notebook
  local buf, _, uri, R = fresh(cases[2].cells)
  local tc = ty_client(buf, uri)
  local items = tc and outline_of(buf, tc) or {}
  local want = {}
  for _, w in ipairs(cases[2].want) do
    want[#want + 1] = ("[%s] %s@%d:%d"):format(w[1] == "clean" and "Function" or "Variable", w[1], R[w[2]].start + w[3], w[4])
  end
  chk("T5 ty wide: Neovim's outline (gO) lists each symbol once on its row", eq(items, want),
      dump(items) .. " want " .. dump(want))
  drop(buf)

  -- the definition requests are cancelled with the request
  local hc = cases[5].cells
  buf, _, uri, R = fresh(hc)
  tc = ty_client(buf, uri)
  local s0 = last_seq("tty")
  if tc then tc:request_sync("fake/delay", { ms = 1500, method = "textDocument/definition" }, 3000, buf) end
  local calls = 0
  local ok, id = false, nil
  if tc then ok, id = tc:request("textDocument/documentSymbol", { textDocument = { uri = uri } }, function() calls = calls + 1 end, buf) end
  -- the first definition request is read (the server then waits), the second is still out
  poll_for(function() return #after("tty", s0, "textDocument/definition") >= 1 end, 4000)
  if tc and ok then tc:cancel_request(id) end
  poll_for(function()
    return #after("tty", s0, "textDocument/definition") >= 2 and #after("tty", s0, "$/cancelRequest") >= 2
  end, 6000)
  local def_ids = vim.tbl_map(function(m) return m.id end, after("tty", s0, "textDocument/definition"))
  local cancelled = vim.tbl_map(function(m) return m.params.id end, after("tty", s0, "$/cancelRequest"))
  table.sort(def_ids); table.sort(cancelled)
  chk("T5 ty wide: cancelling the request cancels its definition requests still out", ok == true and #def_ids == 2
      and eq(def_ids, cancelled), dump(def_ids) .. dump(cancelled))
  poll_for(function() return calls > 0 end, 4000)
  vim.wait(200)
  chk("T5 ty wide: and the handler is called once", calls == 1, calls .. " calls")
  drop(buf)

  -- a server with no definitions: the symbol two cells could hold is still listed once, on one of their rows
  local caps = t4_caps()
  caps.definitionProvider = nil
  buf, _, uri, R = fresh(hc)
  tc = ty_client(buf, uri, "ttynodef", caps)
  s0 = last_seq("ttynodef")
  local syms = tc and ask(tc, buf, "textDocument/documentSymbol", { textDocument = { uri = uri } })
  local got = sym_places(syms)
  chk("T5 ty wide, no definitions: every symbol once, the open one on a row that holds its name",
      #got == 3 and got[1] == ("x@%d:0"):format(R.h1.start) and got[2] == ("y@%d:0"):format(R.h1.start + 1)
      and (got[3] == ("f@%d:4"):format(R.h1.start) or got[3] == ("f@%d:4"):format(R.h2.start)), dump(got))
  chk("T5 ty wide, no definitions: no definition request", #after("ttynodef", s0, "textDocument/definition") == 0)
  drop(buf)

  -- SymbolInformation that names each symbol's own cell, the same list from every cell: each once
  local b4, c4, uri4, R4 = fresh()
  local info = ask(c4, b4, "textDocument/documentSymbol", { textDocument = { uri = uri4 }, fakeForm = "wideinfo" })
  chk("T5 wide SymbolInformation (every cell names every cell): each symbol once, on its cell's row", info ~= nil
      and #info == 2 and info[1].name == "helper" and info[1].location.uri == uri4
      and eq(info[1].location.range, rng(R4.c1.start + 1, 0, R4.c1.start + 1, 13))
      and info[2].name == "second" and eq(info[2].location.range, rng(R4.c5.start, 0, R4.c5.start, 13)), dump(info))
  drop(b4)
end)

-- ty answers documentHighlight about a cell with every occurrence in the notebook, each range in its own cell's
-- rows and nothing naming the cell. Every highlight is shown on its own cell's row, on the text it names: a
-- references request at the same place (its Locations name the cells) places them; a name no other cell holds
-- needs no request; a server without references keeps only the ranges that hold the word in the asked cell.
section("T3 documentHighlight of ty's notebook-wide answer", function()
  local cells = {
    { "code", "df = load()", id = "g1" },
    { "code", "df = df.dropna()\nn = len(df)", id = "g2" },
    { "code", "print(df, n)", id = "g3" },
  }
  -- a highlight as "row:c0-c1/kind" on the buffer, and the buffer text of its range
  local function places(list)
    local out = {}
    for _, h in ipairs(list or {}) do
      local r = h.range
      out[#out + 1] = ("%d:%d-%d:%d/%s"):format(r.start.line, r.start.character, r["end"].line, r["end"].character,
        tostring(h.kind))
    end
    return out
  end
  local function texts(buf, list)
    local out = {}
    for _, h in ipairs(list or {}) do
      local r = h.range
      local ok, t = pcall(vim.api.nvim_buf_get_text, buf, r.start.line, r.start.character, r["end"].line,
        r["end"].character, {})
      out[#out + 1] = ok and table.concat(t, "\n") or "?"
    end
    return out
  end
  local function want_of(R, list)
    local out = {}
    for _, w in ipairs(list) do
      local row = R[w[1]].start + w[2]
      out[#out + 1] = ("%d:%d-%d:%d/%d"):format(row, w[3], row, w[4], w[5])
    end
    return out
  end
  local function sent(name, s0, method)
    return vim.tbl_map(function(m) return m.params end, after(name, s0, method))
  end

  local buf, _, uri, R = fresh(cells)
  local tc = ty_client(buf, uri)
  local all_df = want_of(R, { { "g1", 0, 0, 2, 3 }, { "g2", 0, 0, 2, 3 }, { "g2", 0, 5, 7, 2 }, { "g2", 1, 8, 10, 2 },
                              { "g3", 0, 6, 8, 2 } })
  local asks = {
    { what = "df in the last cell", cell = "g3", row = 0, col = 6, want = all_df, word = "df" },
    { what = "df in the first cell", cell = "g1", row = 0, col = 0, want = all_df, word = "df" },
    { what = "n in the last cell, bound in the cell before", cell = "g3", row = 0, col = 10,
      want = want_of(R, { { "g2", 1, 0, 1, 3 }, { "g3", 0, 10, 11, 2 } }), word = "n" },
  }
  for _, q in ipairs(asks) do
    local s0 = last_seq("tty")
    local hl = tc and ask(tc, buf, "textDocument/documentHighlight", at(uri, R[q.cell].start + q.row, q.col))
    chk("T3 ty wide highlight (" .. q.what .. "): every occurrence on its own cell's row, with its kind",
        eq(places(hl), q.want), dump(places(hl)) .. " want " .. dump(q.want))
    local tx = texts(buf, hl)
    chk("T3 ty wide highlight (" .. q.what .. "): each range holds the name in the buffer", #tx == #q.want
        and #vim.tbl_filter(function(t) return t == q.word end, tx) == #tx, dump(tx))
    local u = cell_uri(buf, q.cell)
    local dh, rq = sent("tty", s0, "textDocument/documentHighlight"), sent("tty", s0, "textDocument/references")
    chk("T3 ty wide highlight (" .. q.what .. "): the server got one documentHighlight and one references request "
        .. "about the cell and place, with the declaration", #dh == 1 and dh[1].textDocument.uri == u
        and eq(dh[1].position, { line = q.row, character = q.col }) and #rq == 1 and rq[1].textDocument.uri == u
        and eq(rq[1].position, { line = q.row, character = q.col }) and rq[1].context.includeDeclaration == true,
        dump(dh) .. dump(rq))
  end
  -- the highlight on a row the asked cell does not have (g3 has one row) is on that row of its own cell
  local hl = tc and ask(tc, buf, "textDocument/documentHighlight", at(uri, R.g3.start, 6))
  local on_row = vim.tbl_filter(function(h) return h.range.start.line == R.g2.start + 1 end, hl or {})
  chk("T3 ty wide highlight: the range on a row the asked cell lacks is on that row of its own cell, not clamped",
      #on_row == 1 and eq(on_row[1].range, rng(R.g2.start + 1, 8, R.g2.start + 1, 10))
      and #vim.tbl_filter(function(h) return h.range["end"].character > 100 end, hl or {}) == 0, dump(hl))

  -- Neovim's own document_highlight (what a CursorHold autocmd and snacks.words run): the reference
  -- highlights are on every df of the notebook, on the df text
  for _, cl in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    if tc and cl.id ~= tc.id then vim.lsp.buf_detach_client(buf, cl.id) end
  end
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { R.g3.start + 1, 6 })
  local ns = vim.api.nvim_create_namespace("nvim.lsp.references")
  vim.lsp.util.buf_clear_references(buf)
  vim.lsp.buf.document_highlight()
  local marks = {}
  poll_for(function()
    marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
    return #marks >= 5
  end, 4000)
  vim.wait(100)
  marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  local got = {}
  for _, m in ipairs(marks) do
    local d = m[4]
    local t = vim.api.nvim_buf_get_text(buf, m[2], m[3], d.end_row, d.end_col, {})
    got[#got + 1] = ("%d:%d %s %s"):format(m[2], m[3], table.concat(t, "\n"), tostring(d.hl_group))
  end
  local wmarks = {}
  for _, w in ipairs({ { "g1", 0, 0, "LspReferenceWrite" }, { "g2", 0, 0, "LspReferenceWrite" },
                       { "g2", 0, 5, "LspReferenceRead" }, { "g2", 1, 8, "LspReferenceRead" },
                       { "g3", 0, 6, "LspReferenceRead" } }) do
    wmarks[#wmarks + 1] = ("%d:%d df %s"):format(R[w[1]].start + w[2], w[3], w[4])
  end
  chk("T3 ty wide highlight: Neovim's document_highlight marks every df of the notebook, on the df text",
      eq(got, wmarks), dump(got) .. " want " .. dump(wmarks))
  vim.lsp.util.buf_clear_references(buf)

  -- cancelling the request cancels its references request still out, and the handler is called once
  local s0 = last_seq("tty")
  if tc then tc:request_sync("fake/delay", { ms = 1500, method = "textDocument/references" }, 3000, buf) end
  local calls = 0
  local ok, id = false, nil
  if tc then
    ok, id = tc:request("textDocument/documentHighlight", at(uri, R.g3.start, 6), function() calls = calls + 1 end, buf)
  end
  poll_for(function() return #after("tty", s0, "textDocument/references") >= 1 end, 4000)
  if tc and ok then tc:cancel_request(id) end
  poll_for(function() return #after("tty", s0, "$/cancelRequest") >= 1 end, 4000)
  local ref_ids = vim.tbl_map(function(m) return m.id end, after("tty", s0, "textDocument/references"))
  local cancelled = vim.tbl_map(function(m) return m.params.id end, after("tty", s0, "$/cancelRequest"))
  chk("T3 ty wide highlight: cancelling the request cancels its references request still out", ok == true
      and #ref_ids == 1 and eq(cancelled, ref_ids), dump(ref_ids) .. dump(cancelled))
  poll_for(function() return calls > 0 end, 4000)
  vim.wait(200)
  chk("T3 ty wide highlight: and the handler is called once", calls == 1, calls .. " calls")
  drop(buf)

  -- the same name at the same place in three cells, a markdown cell between: each on its own cell's row
  buf, _, uri, R = fresh({
    { "code", "df = 1", id = "s1" },
    { "markdown", "# notes", id = "s2" },
    { "code", "df = 2", id = "s3" },
    { "code", "df", id = "s4" },
  })
  tc = ty_client(buf, uri)
  hl = tc and ask(tc, buf, "textDocument/documentHighlight", at(uri, R.s4.start, 0))
  local want = want_of(R, { { "s1", 0, 0, 2, 3 }, { "s3", 0, 0, 2, 3 }, { "s4", 0, 0, 2, 2 } })
  chk("T3 ty wide highlight (df at the same place in three cells): one on each cell's row, with its kind",
      eq(places(hl), want), dump(places(hl)) .. " want " .. dump(want))
  drop(buf)

  -- a name only the asked cell holds: its own answer, no references request
  buf, _, uri, R = fresh({
    { "code", "x = 1", id = "o1" },
    { "code", "def f(a):\n    b = a + 1\n    return b", id = "o2" },
  })
  tc = ty_client(buf, uri)
  s0 = last_seq("tty")
  hl = tc and ask(tc, buf, "textDocument/documentHighlight", at(uri, R.o2.start + 1, 4))
  want = want_of(R, { { "o2", 1, 4, 5, 3 }, { "o2", 2, 11, 12, 2 } })
  chk("T3 ty highlight of a name only the asked cell holds: on the cell's rows", eq(places(hl), want),
      dump(places(hl)) .. " want " .. dump(want))
  chk("T3 ty highlight of a name only the asked cell holds: no references request",
      #after("tty", s0, "textDocument/references") == 0, dump(sent("tty", s0, "textDocument/references")))
  drop(buf)

  -- a server without references: only the ranges that hold the word in the asked cell, never other text
  local caps = t4_caps()
  caps.referencesProvider = nil
  buf, _, uri, R = fresh(cells)
  tc = ty_client(buf, uri, "ttynoref", caps)
  s0 = last_seq("ttynoref")
  hl = tc and ask(tc, buf, "textDocument/documentHighlight", at(uri, R.g3.start, 6))
  want = want_of(R, { { "g3", 0, 6, 8, 2 } })
  chk("T3 ty wide highlight, no references: only the asked cell's ranges that hold the word", eq(places(hl), want),
      dump(places(hl)) .. " want " .. dump(want))
  chk("T3 ty wide highlight, no references: no references request",
      #after("ttynoref", s0, "textDocument/references") == 0)
  drop(buf)
end)

-- The documentHighlight join on its own (answers made here, no server): the references request it asks for,
-- references out of notebook order or naming another file, and a range the answer gives more often than the
-- references do
section("T3 the documentHighlight join on its own", function()
  local buf, c, uri, R = fresh({
    { "code", "df = 1", id = "e1" },
    { "code", "df = df + 1", id = "e2" },
    { "code", "print(df)", id = "e3" },
  })
  local st = c and c._jnv and c._jnv.bufs[buf]
  local spec = TR and TR.methods["textDocument/documentHighlight"]
  if not (st and spec) then
    chk("T3 highlight join: the bridge state and the method are there", false)
    drop(buf)
    return
  end
  local ctx = TR.context(c._jnv, buf, st, "utf-16")
  ctx.supports = function() return true end
  local cells = {}
  for _, cell in ipairs(ctx.layout.cells) do cells[#cells + 1] = { cell = cell, uri = ctx.idx.uris[cell.idx] } end
  local asked = cells[3]
  local pos = { line = 0, character = 6 }
  local function hl(r, kind) return { range = r, kind = kind } end
  local wide = { hl(rng(0, 0, 0, 2), 3), hl(rng(0, 0, 0, 2), 3), hl(rng(0, 5, 0, 7), 2), hl(rng(0, 6, 0, 8), 2) }
  local function answers_of(list)
    return { { cell = asked.cell, uri = asked.uri, params = { textDocument = { uri = asked.uri }, position = pos },
               result = vim.deepcopy(list) } }
  end
  local more = spec.join(ctx, answers_of(wide))
  local parts = TR.is_more(more) and more.parts or {}
  chk("T3 highlight join: asks one references request at the same cell and place, with the declaration", #parts == 1
      and parts[1].method == "textDocument/references" and parts[1].uri == asked.uri
      and parts[1].params.textDocument.uri == asked.uri and eq(parts[1].params.position, pos)
      and parts[1].params.context.includeDeclaration == true and parts[1].key ~= nil,
      dump(vim.tbl_map(function(p) return { p.method, p.uri, p.params } end, parts)))
  local function places(list)
    local out = {}
    for _, h in ipairs(type(list) == "table" and list or {}) do
      out[#out + 1] = ("%d:%d-%d/%s"):format(h.range.start.line, h.range.start.character, h.range["end"].character,
        tostring(h.kind))
    end
    return out
  end
  local key = parts[1] and parts[1].key
  -- references in reverse order, one naming another file: each highlight still goes to its cell in notebook order
  local refs = {
    { uri = asked.uri, range = rng(0, 6, 0, 8) },
    { uri = cells[2].uri, range = rng(0, 5, 0, 7) },
    { uri = "file:///elsewhere/other.py", range = rng(0, 0, 0, 2) },
    { uri = cells[2].uri, range = rng(0, 0, 0, 2) },
    { uri = cells[1].uri, range = rng(0, 0, 0, 2) },
  }
  local got = spec.join(ctx, answers_of(wide), { { cell = asked.cell, uri = asked.uri, key = key, result = refs } })
  local want = { ("%d:0-2/3"):format(R.e1.start), ("%d:0-2/3"):format(R.e2.start), ("%d:5-7/2"):format(R.e2.start),
                 ("%d:6-8/2"):format(R.e3.start) }
  chk("T3 highlight join: references out of notebook order place each highlight on its own cell's row",
      eq(places(got), want), dump(places(got)) .. " want " .. dump(want))
  -- the asked cell's own range given twice, a reference of it once: shown once
  local twice = { hl(rng(0, 6, 0, 8), 2), hl(rng(0, 6, 0, 8), 2) }
  got = spec.join(ctx, answers_of(twice), { { cell = asked.cell, uri = asked.uri, key = key,
    result = { { uri = asked.uri, range = rng(0, 6, 0, 8) } } } })
  chk("T3 highlight join: a range the answer gives twice is shown once", eq(places(got), { ("%d:6-8/2"):format(R.e3.start) }),
      dump(places(got)))
  -- references that name no range of the answer: only the asked cell's ranges that hold the word
  got = spec.join(ctx, answers_of(wide), { { cell = asked.cell, uri = asked.uri, key = key,
    result = { { uri = cells[1].uri, range = rng(3, 0, 3, 2) } } } })
  chk("T3 highlight join: references that place nothing keep only the asked cell's ranges that hold the word",
      eq(places(got), { ("%d:6-8/2"):format(R.e3.start) }), dump(places(got)))
  -- a cell's own answer (a server that answers for the cell alone), one range of which an earlier cell's
  -- reference has too: every highlight stays on the asked cell
  asked, pos = cells[2], { line = 0, character = 0 }
  local own = { hl(rng(0, 0, 0, 2), 3), hl(rng(0, 5, 0, 7), 2) }
  got = spec.join(ctx, answers_of(own), { { cell = asked.cell, uri = asked.uri, key = key, result = {
    { uri = cells[1].uri, range = rng(0, 0, 0, 2) }, { uri = cells[2].uri, range = rng(0, 0, 0, 2) },
    { uri = cells[2].uri, range = rng(0, 5, 0, 7) }, { uri = cells[3].uri, range = rng(0, 6, 0, 8) } } } })
  chk("T3 highlight join: a cell's own answer stays on its rows when an earlier cell has a reference at the same place",
      eq(places(got), { ("%d:0-2/3"):format(R.e2.start), ("%d:5-7/2"):format(R.e2.start) }), dump(places(got)))
  drop(buf)

  -- every range holds the word in the asked cell, one of them only as comment text, and another cell has the
  -- word: the references request still places them (the comment is not highlighted, the other cell is)
  local tc
  buf, c, uri, R = fresh({ { "code", "x = df", id = "w1" }, { "code", "df #df", id = "w2" } })
  tc = ty_client(buf, uri)
  local s0 = last_seq("tty")
  got = tc and ask(tc, buf, "textDocument/documentHighlight", at(uri, R.w2.start, 0))
  chk("T3 ty wide highlight (the word in a comment of the asked cell, at the place of another cell's use): each "
      .. "on its own cell", eq(places(got), { ("%d:4-6/2"):format(R.w1.start), ("%d:0-2/2"):format(R.w2.start) }),
      dump(places(got)))
  chk("T3 ty wide highlight (the word in a comment ...): one references request",
      #after("tty", s0, "textDocument/references") == 1)
  drop(buf)
end)

-- The join of a notebook-wide documentSymbol answer on its own (answers made here, no server): the requests it
-- asks for, a Location that names the binding by its whole range, a symbol no cell holds, one whose range is wider
-- than its cell, and a list out of notebook order
section("T5 the notebook-wide documentSymbol join on its own", function()
  local buf, c, uri, R = fresh({
    { "code", "x = f + 123\ny = 12345", id = "j1" },
    { "code", "def f():\n    pass", id = "j2" },
    { "code", "df = 1", id = "j3" },
    { "code", "df = df + 1", id = "j4" },
  })
  local st = c and c._jnv and c._jnv.bufs[buf]
  local spec = TR and TR.methods["textDocument/documentSymbol"]
  if not (st and spec) then
    chk("T5 wide join: the bridge state and the method are there", false)
    drop(buf)
    return
  end
  local ctx = TR.context(c._jnv, buf, st, "utf-16")
  ctx.supports = function() return true end
  local cells = {}
  for _, cell in ipairs(ctx.layout.cells) do
    if cell.type == "code" then cells[#cells + 1] = { cell = cell, uri = ctx.idx.uris[cell.idx] } end
  end
  local function sym(name, kind, r, sel) return { name = name, kind = kind, range = r, selectionRange = sel } end
  local function answers_of(list)
    local out = {}
    for i, x in ipairs(cells) do out[i] = { cell = x.cell, uri = x.uri, result = vim.deepcopy(list) } end
    return out
  end
  local F = sym("f", 12, rng(0, 0, 1, 8), rng(0, 4, 0, 5))
  local hlist = { sym("x", 13, rng(0, 0, 0, 11), rng(0, 0, 0, 1)), sym("y", 13, rng(1, 0, 1, 9), rng(1, 0, 1, 1)), F }
  local more = spec.join(ctx, answers_of(hlist))
  local parts = TR.is_more(more) and more.parts or {}
  local asked = vim.tbl_map(function(p) return { p.method, p.uri, p.params.textDocument.uri, p.params.position } end, parts)
  chk("T5 wide join: f, possible in j1 and j2, asks one definition at its place in each", #parts == 2
      and eq(asked[1], { "textDocument/definition", cells[1].uri, cells[1].uri, { line = 0, character = 4 } })
      and eq(asked[2], { "textDocument/definition", cells[2].uri, cells[2].uri, { line = 0, character = 4 } })
      and parts[1].key ~= nil and parts[1].key ~= parts[2].key, dump(asked))
  -- j1's answer names the binding in j2; j2's answer is a Location of the whole def
  local extra = {
    { cell = cells[1].cell, uri = cells[1].uri, key = parts[1] and parts[1].key, result = { { uri = cells[2].uri, range = rng(0, 4, 0, 5) } } },
    { cell = cells[2].cell, uri = cells[2].uri, key = parts[2] and parts[2].key, result = { { uri = cells[2].uri, range = rng(0, 0, 1, 8) } } },
  }
  local placed = spec.join(ctx, answers_of(hlist), extra)
  chk("T5 wide join: a Location of the binding's whole range names its cell: f on j2's row", type(placed) == "table"
      and not TR.is_more(placed) and #placed == 3 and placed[3].name == "f" and placed[3].selectionRange.start.line == R.j2.start,
      dump(placed))
  -- a symbol no cell holds (the cell changed while the server answered) is left out; one whose range is wider than
  -- every cell is placed by its selection, after the df before it at that place
  local stale = {
    sym("df", 13, rng(0, 0, 0, 6), rng(0, 0, 0, 2)),
    sym("zz", 13, rng(0, 0, 0, 5), rng(0, 0, 0, 2)),
    sym("df", 13, rng(0, 0, 5, 0), rng(0, 0, 0, 2)),
  }
  local got = spec.join(ctx, answers_of(stale))
  local places = vim.tbl_map(function(x) return ("%s@%d"):format(x.name, x.selectionRange.start.line) end, type(got) == "table" and got or {})
  chk("T5 wide join: a symbol in no cell is left out, one wider than its cell is placed by its name, each once",
      eq(places, { ("df@%d"):format(R.j3.start), ("df@%d"):format(R.j4.start) }), dump(places))
  -- a list out of notebook order: no order fits, every symbol still once, on a cell that holds it whole
  local reversed = { sym("df", 13, rng(0, 0, 0, 11), rng(0, 0, 0, 2)), sym("df", 13, rng(0, 0, 0, 6), rng(0, 0, 0, 2)) }
  got = spec.join(ctx, answers_of(reversed))
  places = vim.tbl_map(function(x) return ("%s@%d-%d"):format(x.name, x.selectionRange.start.line, x.range["end"].character) end,
    type(got) == "table" and got or {})
  chk("T5 wide join: a list out of order still has each symbol once, on a cell that holds it",
      eq(places, { ("df@%d-6"):format(R.j3.start), ("df@%d-11"):format(R.j4.start) }), dump(places))
  drop(buf)
end)

-- ═══ T6: what the server asks of the client ═════════════════════════════════
io.write("-- T6 workspace/applyEdit, window/showDocument\n")
for _, form in ipairs({ "fake.apply", "fake.applydc" }) do section("T6 applyEdit " .. form, function()
  local buf, c, uri, R = fresh()
  local before = get_lines(buf)
  vim.api.nvim_set_current_buf(buf)
  set_modifiable(buf)
  local nresp = #responses("tfake")
  local text = form == "fake.apply" and "# applied" or "# applied dc"
  c:request_sync("workspace/executeCommand", { command = form, arguments = { cell_uri(buf, "c3") } }, 5000, buf)
  local changed = poll_for(function() return not eq(get_lines(buf), before) end, 4000)
  local want = splice(before, R.c3.start, 0, { text })
  want = splice(want, R.c1.start, 0, { text })
  chk("T6 applyEdit (" .. form .. "): the edits of two cells are applied to the buffer's rows", changed and eq(get_lines(buf), want),
      dump(vim.list_slice(get_lines(buf), 1, 3)))
  poll_for(function() return #responses("tfake") > nresp end, 3000)
  local resp = responses("tfake")[#responses("tfake")]
  chk("T6 applyEdit (" .. form .. "): the server is told it was applied", resp ~= nil and resp.result ~= nil and resp.result.applied == true,
      dump(resp))
  local stray = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b):find("vscode%-notebook%-cell") then stray[#stray + 1] = vim.api.nvim_buf_get_name(b) end
  end
  chk("T6 applyEdit (" .. form .. "): no buffer was made for a cell URI", #stray == 0, dump(stray))
  drop(buf)
end) end

section("T6 showDocument", function()
  local buf, c, uri, R = fresh()
  vim.cmd("enew")
  local other = vim.api.nvim_get_current_buf()
  local nresp = #responses("tfake")
  c:request_sync("workspace/executeCommand", { command = "fake.show", arguments = { cell_uri(buf, "c3") } }, 5000, buf)
  local shown = poll_for(function() return vim.api.nvim_get_current_buf() == buf end, 4000)
  chk("T6 showDocument: a cell URI shows the notebook", shown, "current buffer " .. vim.api.nvim_get_current_buf())
  local cur = vim.api.nvim_win_get_cursor(0)
  chk("T6 showDocument: at the buffer's row of the cell's selection", shown and cur[1] == R.c3.start + 1 + 1 and cur[2] == 0, dump(cur))
  poll_for(function() return #responses("tfake") > nresp end, 3000)
  local resp = responses("tfake")[#responses("tfake")]
  chk("T6 showDocument: the server is told it worked", resp ~= nil and resp.result ~= nil and resp.result.success == true, dump(resp))
  local stray = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b):find("vscode%-notebook%-cell") then stray[#stray + 1] = vim.api.nvim_buf_get_name(b) end
  end
  chk("T6 showDocument: no buffer was made for a cell URI", #stray == 0, dump(stray))
  drop(buf)
  pcall(vim.api.nvim_buf_delete, other, { force = true })
end)

-- ═══ T7: nil without a request, and what has no translation ═════════════════
io.write("-- T7 non-code rows, methods with no translation\n")
section("T7 non-code rows and untranslated methods", function()
  local buf, c, uri, R = fresh()
  local out_row = row_of_line(buf, "  out1") or -1
  local sep_row = row_of_line(buf, NB.CELL_SEP) or -1
  local function silent(label, row, method)
    local s0 = last_seq("tfake")
    local res, err = ask(c, buf, method or "textDocument/hover", at(uri, row, 1))
    chk("T7 " .. label .. ": nil", res == nil and err == nil, dump(res) .. dump(err))
    chk("T7 " .. label .. ": the server was not asked", #after("tfake", s0, method or "textDocument/hover") == 0)
  end
  silent("hover on a markdown row", R.m2.start, "textDocument/hover")
  silent("hover on an output row", out_row, "textDocument/hover")
  silent("hover on a separator row", sep_row, "textDocument/hover")
  silent("definition on a markdown row", R.m2.start + 1, "textDocument/definition")
  silent("completion on a markdown row", R.m2.start, "textDocument/completion")
  silent("rename on a markdown row", R.m2.start, "textDocument/rename")
  chk("T7 the rows are there to test (an output row and a separator)", out_row >= 0 and sep_row >= 0, out_row .. " " .. sep_row)
  -- the same request on a code row is asked (the markdown answer is not a blanket nil)
  local s0 = last_seq("tfake")
  local res = ask(c, buf, "textDocument/hover", at(uri, R.c3.start, 5))
  chk("T7 hover on a code row is asked", res ~= nil and #after("tfake", s0, "textDocument/hover") == 1)

  -- RARE methods: nil, no request, one log line per method
  local rare = {
    "textDocument/codeLens", "textDocument/documentLink", "textDocument/documentColor", "textDocument/foldingRange",
    "textDocument/selectionRange", "textDocument/moniker", "textDocument/onTypeFormatting", "textDocument/inlineCompletion",
    "textDocument/prepareCallHierarchy", "textDocument/prepareTypeHierarchy", "textDocument/linkedEditingRange",
  }
  local function untranslated(pred)
    return vim.tbl_filter(function(l) return l:find("has no translation", 1, true) ~= nil and pred(l) end, logged)
  end
  local n0 = #untranslated(function() return true end)
  for _, m in ipairs(rare) do
    s0 = last_seq("tfake")
    local r1, e1 = ask(c, buf, m, { textDocument = { uri = uri }, position = { line = R.c3.start, character = 1 },
                                    range = rng(R.c3.start, 0, R.c3.start, 1), options = { tabSize = 4, insertSpaces = true } })
    local r2 = ask(c, buf, m, { textDocument = { uri = uri }, position = { line = R.c3.start, character = 1 },
                                range = rng(R.c3.start, 0, R.c3.start, 1), options = { tabSize = 4, insertSpaces = true } })
    chk("T7 " .. m .. " (no translation): nil, the server is not asked", r1 == nil and e1 == nil and r2 == nil
        and #after("tfake", s0, m) == 0, dump(r1) .. dump(e1))
    local lines_for = untranslated(function(l) return l:find(m, 1, true) ~= nil end)
    chk("T7 " .. m .. ": logged once", #lines_for == 1, dump(lines_for))
  end
  local n1 = #untranslated(function() return true end)
  chk("T7 one log line per method and no more", n1 - n0 == #rare, (n1 - n0) .. " lines for " .. #rare)
  -- a resolve that has no document: a completion item with no completion before it, a hint that is on no code row
  s0 = last_seq("tfake")
  local rres = ask(c, buf, "completionItem/resolve", { label = "x", data = { uri = "x", note = "y" } })
  chk("T7 completionItem/resolve with no completion before it: nil, the server is not asked", rres == nil
      and #after("tfake", s0, "completionItem/resolve") == 0, dump(rres))
  local hres = ask(c, buf, "inlayHint/resolve", { position = { line = R.m2.start, character = 1 }, label = ": int" })
  chk("T7 inlayHint/resolve of a hint on a markdown row: nil, the server is not asked", hres == nil
      and #after("tfake", s0, "inlayHint/resolve") == 0, dump(hres))
  -- a method that has a translation is not logged
  chk("T7 a translated method is never logged as untranslated",
      #untranslated(function(l) return l:find("textDocument/hover", 1, true) ~= nil end) == 0)
  drop(buf)
end)

-- ═══ T8: the request wrapper ════════════════════════════════════════════════
io.write("-- T8 the wrapper\n")
section("T8 the wrapper", function()
  local buf, c, uri, R = fresh()
  -- one handler call for a request sent as four, with the context Neovim's handlers read
  local calls = {}
  local params = { textDocument = { uri = uri } }
  local ok, id = c:request("textDocument/documentSymbol", params, function(err, result, ctx)
    calls[#calls + 1] = { err = err, result = result, ctx = ctx }
  end, buf)
  poll_for(function() return #calls > 0 end, 4000)
  vim.wait(300)
  chk("T8 a request sent as four parts calls the handler once", ok == true and #calls == 1, #calls .. " calls")
  local ctx = calls[1] and calls[1].ctx
  chk("T8 the handler's context: method, client, buffer, the params Neovim made", ctx ~= nil and ctx.method == "textDocument/documentSymbol"
      and ctx.client_id == c.id and ctx.bufnr == buf and ctx.params == params and ctx.version == vim.lsp.util.buf_versions[buf]
      and ctx.request_id == id, dump(ctx and { ctx.method, ctx.client_id, ctx.bufnr, ctx.version, ctx.request_id }))

  -- cancelling the id cancels every part
  local s0 = last_seq("tfake")
  local ok2, id2 = c:request("textDocument/documentSymbol", params, function() end, buf)
  c:cancel_request(id2)
  poll_for(function() return #after("tfake", s0, "$/cancelRequest") >= 4 end, 3000)
  local cancels = after("tfake", s0, "$/cancelRequest")
  local ids_asked = vim.tbl_map(function(m) return m.id end, after("tfake", s0, "textDocument/documentSymbol"))
  local ids_cancelled = vim.tbl_map(function(m) return m.params.id end, cancels)
  table.sort(ids_asked); table.sort(ids_cancelled)
  chk("T8 cancelling a request sent as four cancels all four", ok2 == true and #ids_asked == 4 and eq(ids_asked, ids_cancelled),
      dump(ids_asked) .. dump(ids_cancelled))
  vim.wait(200)

  -- a change Neovim has not sent yet (its debounce is running) is on the server before the request
  set_modifiable(buf)
  vim.api.nvim_buf_set_lines(buf, R.c1.start + 1, R.c1.start + 1, false, { "a1 = 1", "a2 = 2" })
  s0 = last_seq("tfake")
  local res = ask(c, buf, "textDocument/hover", at(uri, R.c3.start + 2 + 1, 0))
  local seq_hover = after("tfake", s0, "textDocument/hover")[1]
  local changes = after("tfake", s0, "notebookDocument/didChange")
  chk("T8 a change that was not sent yet reaches the server before the request", seq_hover ~= nil and #changes >= 1
      and changes[1].seq < seq_hover.seq, dump(seq_hover and seq_hover.seq) .. dump(vim.tbl_map(function(m) return m.seq end, changes)))
  chk("T8 and the request names the cell's row after the change (c3 row 1)", seq_hover ~= nil
      and seq_hover.params.textDocument.uri == cell_uri(buf, "c3") and seq_hover.params.position.line == 1
      and res ~= nil and res.contents.value:find("asked at 1:0", 1, true) ~= nil, dump(seq_hover and seq_hover.params))
  local R2 = cell_rows(buf)
  chk("T8 the answer is on the buffer's row after the change", res ~= nil and res.range ~= nil
      and eq(res.range, rng(R2.c3.start + 1, 0, R2.c3.start + 1, 1)), dump(res))
  drop(buf)
end)

section("T8 the buffer changes while the server answers", function()
  local buf, c, uri, R = fresh()
  set_modifiable(buf)
  -- the server answers a hover on c3 row 1 after 400 ms; meanwhile two rows are typed into c1, which moves c3 down
  c:request_sync("fake/delay", { ms = 400 }, 3000, buf)
  local got
  c:request("textDocument/hover", at(uri, R.c3.start + 1, 6), function(err, res) got = { err = err, res = res } end, buf)
  vim.wait(80)
  vim.api.nvim_buf_set_lines(buf, R.c1.start + 1, R.c1.start + 1, false, { "a1 = 1", "a2 = 2" })
  poll_for(function() return got ~= nil end, 4000)
  local R2 = cell_rows(buf)
  chk("T8 an answer that comes after a cell moved is on the cell's row now", got ~= nil and got.res ~= nil
      and eq(got.res.range, rng(R2.c3.start + 1, 4, R2.c3.start + 1, 10)) and R2.c3.start == R.c3.start + 2, dump(got))
  drop(buf)

  -- columns are the server's own units, passed through: CJK, emoji and combining marks before the position
  local text = { { "code", 'name = "\xF0\x9F\x98\x80\xE6\x97\xA5\xE6\x9C\xACe\xCC\x81" + np', id = "u1" } }
  local b2, c2, uri2, R3 = fresh(text)
  local line = vim.api.nvim_buf_get_lines(b2, R3.u1.start, R3.u1.start + 1, false)[1]
  local byte_col = line:find("np", 1, true) - 1
  local u16 = vim.str_utfindex(line:sub(1, byte_col), "utf-16")
  local s0 = last_seq("tfake")
  local res = ask(c2, b2, "textDocument/hover", at(uri2, R3.u1.start, u16 + 1))
  local g = after("tfake", s0, "textDocument/hover")[1]
  chk("T8 a position after CJK and emoji reaches the server as it was, on the cell's row", g ~= nil
      and eq(g.params.position, { line = 0, character = u16 + 1 }), dump(g and g.params))
  chk("T8 and the range of the answer comes back with the same columns, on the buffer's row", res ~= nil
      and eq(res.range, rng(R3.u1.start, u16, R3.u1.start, u16 + 2)), dump(res))
  drop(b2)
end)

section("T8 a foreign client", function()
  -- a foreign client (started by the user, not by the plugin) is translated the same way
  local buf, c, uri, R = fresh()
  local id = vim.lsp.start({ name = "tforeign", cmd = fake_cmd("tforeign", t4_caps()), root_dir = tmp }, { bufnr = buf })
  local fc
  poll_for(function()
    fc = vim.lsp.get_client_by_id(id or -1)
    if not (fc and fc.initialized) then return false end
    local st = fake_state(fc, buf)
    return st and st.nb[uri] ~= nil
  end, 8000)
  local res = fc and ask(fc, buf, "textDocument/hover", at(uri, R.c3.start, 5))
  local got = received("tforeign")
  local req
  for _, m in ipairs(got) do if m.method == "textDocument/hover" then req = m end end
  chk("T8 a foreign client: the server got the cell and its row", req ~= nil and req.params.textDocument.uri == cell_uri(buf, "c3")
      and eq(req.params.position, { line = 0, character = 5 }), dump(req and req.params))
  chk("T8 a foreign client: the answer is on the buffer's row", res ~= nil and eq(res.range, rng(R.c3.start, 4, R.c3.start, 6)), dump(res))
  if fc then fc:stop(true) end
  drop(buf)
end)

-- ═══ T9: Neovim's own features, end to end ══════════════════════════════════
io.write("-- T9 Neovim's features\n")
section("T9 Neovim's features", function()
  local buf, c, uri, R = fresh()
  vim.api.nvim_set_current_buf(buf)
  set_modifiable(buf)
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_cursor(win, { R.c3.start + 1, 5 })
  -- go to definition
  local items
  vim.lsp.buf.definition({ on_list = function(o) items = o.items end })
  poll_for(function() return items ~= nil end, 4000)
  -- Neovim groups the items by file (the other file first) and sorts each file's rows
  local nbpath = vim.api.nvim_buf_get_name(buf)
  local function split_items(list)
    local mine, others = {}, {}
    for _, it in ipairs(list or {}) do
      if it.filename == nbpath then mine[#mine + 1] = it.lnum - 1 else others[#others + 1] = it.filename end
    end
    return mine, others
  end
  local mine, others = split_items(items)
  chk("T9 go to definition: items on the notebook's rows, the other file's own", items ~= nil and #items == 3
      and eq(mine, { R.c1.start, R.c3.start }) and eq(others, { "/elsewhere/other.py" }), dump(items))
  local refs
  vim.lsp.buf.references(nil, { on_list = function(o) refs = o.items end })
  poll_for(function() return refs ~= nil end, 4000)
  mine, others = split_items(refs)
  chk("T9 references: items on the notebook's rows", refs ~= nil and #refs == 3
      and eq(mine, { R.c1.start, R.c3.start }) and eq(others, { "/elsewhere/other.py" }), dump(refs))
  local syms
  vim.lsp.buf.document_symbol({ on_list = function(o) syms = o.items end })
  poll_for(function() return syms ~= nil end, 4000)
  local srows = {}
  for _, s in ipairs(syms or {}) do srows[#srows + 1] = s.lnum - 1 end
  chk("T9 document symbols: the def rows of the cells, on the buffer's rows", syms ~= nil and #syms >= 2
      and vim.tbl_contains(srows, R.c1.start + 1) and vim.tbl_contains(srows, R.c5.start), dump(srows))
  -- rename through Neovim's own flow (prepareRename, rename, apply)
  local before = get_lines(buf)
  vim.lsp.buf.rename("npy")
  local renamed = poll_for(function() return not eq(get_lines(buf), before) end, 5000)
  local want = vim.deepcopy(before)
  want[R.c3.start + 1] = "x = npy.arange(3)"
  want[R.c1.start + 1] = "npymport numpy as np"
  chk("T9 rename: Neovim's own flow changes the buffer's rows the server named", renamed and eq(get_lines(buf), want),
      dump(vim.tbl_filter(function(l) return l:find("np", 1, true) end, get_lines(buf))))
  drop(buf)
end)

section("T9 semantic tokens and inlay hints", function()
  -- semantic tokens and inlay hints: a server that announces them, asked by Neovim itself
  local caps = t4_caps()
  caps.semanticTokensProvider = { legend = { tokenTypes = { "variable" }, tokenModifiers = {} }, full = { delta = true }, range = true }
  caps.inlayHintProvider = { resolveProvider = true }
  vim.lsp.config("tsem", { cmd = fake_cmd("tsem", caps), filetypes = { "python" } })
  vim.lsp.enable({ "tsem" })
  local buf, _, uri, R = fresh()
  local c = settle(buf, "tsem")
  vim.api.nvim_set_current_buf(buf)
  vim.lsp.inlay_hint.enable(true, { bufnr = buf })
  local hint_rows
  poll_for(function()
    local hs = vim.lsp.inlay_hint.get({ bufnr = buf })
    if #hs >= 4 then
      hint_rows = {}
      for _, h in ipairs(hs) do hint_rows[#hint_rows + 1] = h.inlay_hint.position.line end
      table.sort(hint_rows)
      return true
    end
  end, 6000)
  chk("T9 inlay hints: Neovim's own request gives a hint per `=` row, on the buffer's rows",
      hint_rows ~= nil and eq(hint_rows, { R.c3.start, R.c3.start + 1, R.c4.start, R.c4.start + 1 }), dump(hint_rows))
  local tok
  poll_for(function()
    local t = vim.lsp.semantic_tokens.get_at_pos(buf, R.c3.start, 4)
    if t and #t > 0 then tok = t; return true end
  end, 6000)
  chk("T9 semantic tokens: Neovim highlights `np` on c3's buffer row", tok ~= nil, dump(tok))
  local c1tok
  poll_for(function()
    local t = vim.lsp.semantic_tokens.get_at_pos(buf, R.c1.start, 16)
    if t and #t > 0 then c1tok = t; return true end
  end, 4000)
  chk("T9 semantic tokens: and on c1's", c1tok ~= nil, dump(c1tok))
  local none = vim.lsp.semantic_tokens.get_at_pos(buf, R.c3.start, 0)
  chk("T9 semantic tokens: and not where the server named none", none == nil or #none == 0, dump(none))
  vim.lsp.inlay_hint.enable(false, { bufnr = buf })
  drop(buf)
  vim.lsp.enable("tsem", false)
  for _, cl in ipairs(vim.lsp.get_clients({ name = "tsem" })) do cl:stop(true) end
end)

-- ═══ T10: budgets ═══════════════════════════════════════════════════════════
io.write("-- T10 budgets B3\n")
section("T10 budgets B3", function()
  local cpus = vim.uv.available_parallelism()
  local function load1() return (vim.uv.loadavg()) end
  local function median(t)
    table.sort(t)
    return t[math.ceil(#t / 2)]
  end
  -- run `measure` (returns a median in ms) up to four times while the load is over the CPU count;
  -- beside other sections (JNV_SECTION_QUIET) a run over its limit is deferred, not judged
  local function budgeted(label, limit, measure)
    -- the limit held at this machine's speed: times the run's machine factor (tests/lib/suite/machine_factor.lua)
    limit = (package.loaded.jnv_machine_factor or dofile((vim.env.JNV_REPO or vim.fn.getcwd())
      .. "/tests/lib/suite/machine_factor.lua")).limit(limit)
    local last
    for _ = 1, 4 do
      local before = load1()
      local v = measure()
      local after_ = load1()
      last = v
      local over = v > limit or FORCE_OVER
      if not over then
        chk(("T10 %s: %.4f ms <= %.2f ms"):format(label, v, limit), true)
        return
      end
      if QUIET ~= "" then
        io.write(("  DEFERRED beside other sections (run again alone): T10 %s: %.4f ms > %.2f ms%s (load %.1f/%.1f on %d CPUs)\n")
          :format(label, v, limit, FORCE_OVER and " (JNV_COALESCE_FORCE_OVER=1)" or "", before, after_, cpus))
        deferred[#deferred + 1] = label
        return
      end
      if before <= cpus and after_ <= cpus then
        chk(("T10 %s: %.4f ms <= %.2f ms"):format(label, v, limit), false, ("load %.1f/%.1f on %d CPUs"):format(before, after_, cpus))
        return
      end
    end
    if DECIDE then
      chk(("T10 %s"):format(label), false, ("UNDECIDED (JNV_COALESCE_DECIDE=1): load %.1f on %d CPUs, last %.4f ms"):format(load1(), cpus, last))
    else
      io.write(("  ok T10 %s UNDECIDED (load %.1f on %d CPUs), last %.4f ms\n"):format(label, load1(), cpus, last))
    end
  end

  local cells = {}
  for i = 1, 100 do
    cells[i] = { "code", ("a%d = np.arange(%d)\nb%d = a%d + 1\nprint(b%d)"):format(i, i, i, i, i), id = "k" .. i }
  end
  local buf, c, uri, R = fresh(cells)
  local u50 = cell_uri(buf, "k50")
  local row = R.k50.start + 1
  local Client = getmetatable(c)
  local plain_request = Client and Client.request
  local params = at(uri, row, 5)
  local cparams = at(u50, 1, 5)
  local canned = { contents = { kind = "markdown", value = "x" }, range = rng(1, 4, 1, 6) }
  local rpc_request = c.rpc.request
  -- the server answers on the spot: what is measured is the client's work and the bridge's, never a server
  c.rpc.request = function(_, _, cb, done)
    cb(nil, vim.deepcopy(canned), 1)
    done(1)
    return true, 1
  end
  local N = 300
  local function bench(fn)
    local t = {}
    for i = 1, N do
      local t0 = vim.uv.hrtime()
      fn()
      t[i] = (vim.uv.hrtime() - t0) / 1e6
    end
    return median(t)
  end
  local sink = function() end
  budgeted("B3 a translated hover adds (100 cells)", 0.3, function()
    for _ = 1, 20 do c:request("textDocument/hover", params, sink, buf) end
    local wrapped = bench(function() c:request("textDocument/hover", params, sink, buf) end)
    local plain = plain_request and bench(function() plain_request(c, "textDocument/hover", cparams, sink, buf) end) or 0
    io.write(("    translated hover %.4f ms, the same request with no translation %.4f ms\n"):format(wrapped, plain))
    return wrapped - plain
  end)
  c.rpc.request = rpc_request

  local TOK_CELLS, PER = 100, 20
  local parts = {}
  for i = 1, TOK_CELLS do
    local d = {}
    for t = 1, PER do
      d[#d + 1] = t == 1 and 0 or 1
      d[#d + 1] = t % 5
      d[#d + 1] = 2
      d[#d + 1] = 0
      d[#d + 1] = 0
    end
    parts[i] = { base = (i - 1) * 4, data = d }
  end
  -- a figure with no budget: the whole request, every cell asked, against the fake server
  do
    local t = {}
    for i = 1, 5 do
      local t0 = vim.uv.hrtime()
      c:request_sync("textDocument/semanticTokens/full", { textDocument = { uri = uri } }, 10000, buf)
      t[i] = (vim.uv.hrtime() - t0) / 1e6
    end
    io.write(("  ok T10 (figure, no budget) semanticTokens/full over 100 cells, one request per cell, real server process: %.1f ms median\n"):format(median(t)))
  end
  budgeted("B3 merging semantic tokens of 100 cells", 3, function()
    return median((function()
      local t = {}
      for i = 1, 40 do
        local t0 = vim.uv.hrtime()
        TR.tokens_merge(parts)
        t[i] = (vim.uv.hrtime() - t0) / 1e6
      end
      return t
    end)())
  end)
  drop(buf)

  -- a figure with no budget: the join of ty's notebook-wide documentSymbol answer over 100 cells, each binding
  -- df again at the same place (placed by the order alone) and a name of its own, against the same answers
  -- taken as each cell's own
  local dcells = {}
  for i = 1, 100 do dcells[i] = { "code", ("df = step%d(df)\nv%d = %d"):format(i, i, i), id = "s" .. i } end
  local db, dc = fresh(dcells)
  local st = dc and dc._jnv and dc._jnv.bufs[db]
  local spec = TR and TR.methods["textDocument/documentSymbol"]
  if st and spec then
    local ctx = TR.context(dc._jnv, db, st, "utf-16")
    local wide, own = {}, {}
    for _, cell in ipairs(ctx.layout.cells) do
      if cell.type == "code" then
        local i = #own + 1
        local l0 = ("df = step%d(df)"):format(i)
        local function var(name, row, len)
          return { name = name, kind = 13, range = rng(row, 0, row, len), selectionRange = rng(row, 0, row, #name) }
        end
        own[i] = { cell = cell, uri = ctx.idx.uris[cell.idx], list = { var("df", 0, #l0), var("v" .. i, 1, #("v" .. i .. " = " .. i)) } }
        vim.list_extend(wide, vim.deepcopy(own[i].list))
      end
    end
    local function run(per_cell)
      local answers = {}
      for i, o in ipairs(own) do
        answers[i] = { cell = o.cell, uri = o.uri, result = per_cell and vim.deepcopy(o.list) or vim.deepcopy(wide) }
      end
      local t0 = vim.uv.hrtime()
      local r = spec.join(ctx, answers)
      return (vim.uv.hrtime() - t0) / 1e6, r
    end
    local tw, to = {}, {}
    local placed
    for i = 1, 9 do
      tw[i], placed = run(false)
      to[i] = run(true)
    end
    io.write(("  ok T10 (figure, no budget) documentSymbol join of a notebook-wide answer over 100 cells (200 symbols):"
      .. " %.2f ms median, the same symbols as each cell's own answer %.2f ms\n"):format(median(tw), median(to)))
    chk("T10 the notebook-wide answer over 100 cells is placed whole: 200 symbols, each on its cell's rows",
        type(placed) == "table" and #placed == 200 and placed[199].name == "df"
        and placed[199].range.start.line == ctx.layout.cells[#ctx.layout.cells].start, dump(placed and #placed))
  else
    chk("T10 the notebook-wide answer over 100 cells is placed whole: 200 symbols, each on its cell's rows", false, "no state")
  end
  -- a figure with no budget: the documentHighlight join of ty's notebook-wide answer over the same 100 cells
  -- (df twice in each, 200 highlights) with the references that place them, asked from the last cell
  local hspec = TR and TR.methods["textDocument/documentHighlight"]
  if st and hspec then
    local ctx = TR.context(dc._jnv, db, st, "utf-16")
    ctx.supports = function() return true end
    local hl, refs, last = {}, {}, nil
    for _, cell in ipairs(ctx.layout.cells) do
      if cell.type == "code" then
        local u = ctx.idx.uris[cell.idx]
        local i = #hl / 2 + 1
        local c0 = #("df = step" .. i .. "(")
        hl[#hl + 1] = { range = rng(0, 0, 0, 2), kind = 3 }
        hl[#hl + 1] = { range = rng(0, c0, 0, c0 + 2), kind = 2 }
        refs[#refs + 1] = { uri = u, range = rng(0, 0, 0, 2) }
        refs[#refs + 1] = { uri = u, range = rng(0, c0, 0, c0 + 2) }
        last = { cell = cell, uri = u }
      end
    end
    local function hrun()
      local answers = { { cell = last.cell, uri = last.uri, result = vim.deepcopy(hl),
        params = { textDocument = { uri = last.uri }, position = { line = 0, character = 0 } } } }
      local t0 = vim.uv.hrtime()
      local more = hspec.join(ctx, answers)
      local r = hspec.join(ctx, answers, { { cell = last.cell, uri = last.uri, key = TR.is_more(more) and more.parts[1].key,
        result = vim.deepcopy(refs) } })
      return (vim.uv.hrtime() - t0) / 1e6, r
    end
    local th, hplaced = {}, nil
    for i = 1, 9 do th[i], hplaced = hrun() end
    io.write(("  ok T10 (figure, no budget) documentHighlight join of a notebook-wide answer over 100 cells (200 highlights,"
      .. " both rounds): %.2f ms median\n"):format(median(th)))
    local first_cell = ctx.layout.cells[1]
    chk("T10 the notebook-wide highlights over 100 cells are placed whole: 200, the first on the first cell's row",
        type(hplaced) == "table" and #hplaced == 200 and hplaced[1].range.start.line == first_cell.start
        and hplaced[200].range.start.line == last.cell.start, dump(hplaced and #hplaced))
  else
    chk("T10 the notebook-wide highlights over 100 cells are placed whole", false, "no state")
  end
  drop(db)
end)

pcall(function() vim.fn.delete(tmp, "rf") end)

if fails == 0 and #deferred > 0 then
  local f = assert(io.open(QUIET, "w"))
  f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred,
    table.concat(deferred, "; ")))
  f:close()
  io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
  vim.cmd("qa!")
elseif fails == 0 then
  io.write("\nALL TRANSLATE CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nTRANSLATE: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
