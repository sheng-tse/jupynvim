-- The code view and the owned text sync (a server without notebook support
-- sees a notebook as one program in document order).
--
-- A language server on a notebook buffer used to get the buffer's own rows:
-- markdown cells, separator rows and rendered outputs, so pyright reported a
-- syntax error on every `%matplotlib inline`, an unused expression on every
-- cell's last value, and Julia and R servers parsed raw markdown. What a
-- server holds is now `CV.text(buf)` (lua/jupynvim/lsp/codeview.lua): the
-- code cells' rows in their own rows, every other row blank, IPython and
-- Julia REPL syntax blanked, trailing blank rows dropped; the bridge
-- (lua/jupynvim/lsp/bridge.lua) keeps each client's copy equal to it.
--
-- The servers are tests/lib/lsp/fake_server.py processes (never in-process),
-- so the sync kind, capabilities and framing are the real client's:
-- `fullfake` syncs in full (change 1), `incfake` incrementally (change 2).
-- What a server holds is read back with its own fake/state request, and the
-- expectations come from an oracle written in this spec from the buffer and
-- the cell types alone, never from the module under test (which is only
-- compared with it).
--
--   S1  what didOpen carries equals the code view, on both servers and on a
--       client reused for a second notebook
--   S2  the server's text equals the code view after every buffer change,
--       with Neovim's versions and (incremental) minimal ranges
--   S3  a Julia notebook: the rows a run writes never reach the server
--   S4  a cell type change with no text change refreshes the server's text
--   S5  a foreign client (not started by jupynvim) is resynced at attach
--   S6  the diagnostics that exist only because of the code view are dropped (S6c: the names IPython defines and
--       an await or async at a cell's top level, in the shapes pyright, basedpyright and pyflakes report them)
--   S7  budgets B1 and B2
--   S8  the diagnostic filter at show time reads the layout
--   S9  the bridge's other paths: a late client, sync kind None, didSave
--       without text, a client's own handler, a fault in the bridge, a kernel
--       of another language
--   S10 notifications without a buffer number (Neovim 0.11): open, edits,
--       :e!, a rename, :bdelete and reopen
--   S11 a server that reads a document only by its extension (julials):
--       the code view as <notebook>.ipynb.jl, every name translated back in
--       answers, diagnostics, edits and server requests
--   F2  the code view rules, one case per member of the family
--   F18 (X1 to X8 and the budgets B18, B19): a server holds the code as of its last change and every row between
--       it and the notebook goes through the layout it holds; the fakes answer after 300 ms (--answer-delay) with
--       the row of `# MARK` (--rows) while outputs arrive (tests/lib/lsp/outputs.lua)
--   F19 (Y1 to Y4 and the budgets B20, B21): an answer, a server's edit or a formatter's result that was in flight
--       while only the plugin's drawing changed the notebook is treated as on a file whose text did not change:
--       the handler gets the changedtick and the rows now, an edit carries the changedtick; when the code changed
--       meanwhile nothing is refreshed (hover, signatureHelp, inlayHint, documentHighlight, codeLens, completion,
--       a rename and a workspace/applyEdit with a version), whichever client answers last: the plugin's own kernel
--       client too, which a kernel running a cell keeps waiting (played by a late backend, and by a real kernel);
--       an answer Neovim keeps until every client answered (a hover's range, the locations, a code action) is on the
--       rows now when it is read; and in a session whose main loop turns (a child Neovim, tests/lib/lsp/
--       mainloop.lua) a float opened on the notebook (hover, signature, diagnostic) stays while frames move the
--       cursor, beside its text, and a real move, typing or a frame after a code change closes it
--   F22 and F25 (Z1 to Z5 and the budget B23): an edit the bridge handed Neovim is applied after a menu, an input or
--       any delay on the rows as they are then, when only the plugin's drawing changed the notebook since: a code
--       action picked from the menu (documentChanges with the server's version, changes; a whole-document edit
--       made on the rows the server holds, also after outputs were drawn before the ask), a completion's auto-import
--       accepted after its menu, a round of two servers whose first answer is kept; the controls are the edit
--       applied at once, a command whose answer is a workspace/applyEdit, a resolved action, rename after its
--       prompt and formatting, and a character typed meanwhile (Neovim's own rule, compared with the same steps
--       on a file)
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
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/bridge_text_spec.lua" -c 'cquit 3'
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
local CellMode = require("jupynvim.notebook.cellmode")
local have_cv, CV = pcall(require, "jupynvim.lsp.codeview")
if not have_cv then CV = nil end
-- the bridge module (nil on a tree that has none: its checks then fail on their own)
local have_br, BRm = pcall(require, "jupynvim.lsp.bridge")
if not have_br then BRm = nil end
local function bridge_call(name, ...)
  if BRm and BRm[name] then return BRm[name](...) end
end
local function lsp_refresh(buf)
  local m = require("jupynvim.lsp")
  if m.refresh then return m.refresh(buf) end
end

local full_text_before = vim.lsp._buf_get_full_text
-- what the diagnostic "signs" handler is handed (S8): a recorder under the
-- filter jupynvim puts around the handlers at setup
local shown = {}
vim.diagnostic.handlers.signs = {
  show = function(_, bufnr, diags) shown[#shown + 1] = { bufnr = bufnr, diags = diags } end,
  hide = function() end,
}
J.setup({ log_level = "warn" })

local function wait_for(fn, ms)
  return vim.wait(ms or 5000, fn, 10)
end

-- Like wait_for, for a condition that itself asks a server (held, request_sync):
-- polled from here, never from inside vim.wait's predicate (a wait inside a
-- wait spun on a tree whose requests never answer).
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

-- ── the fake servers ───────────────────────────────────────────────────────
local function fake_cmd(name, change)
  return { "python3", "-I", FAKE, "--log", tmp .. "/" .. name .. ".log", "--caps",
           vim.json.encode({ textDocumentSync = { openClose = true, change = change } }), "--name", name }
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

-- the last textDocument/didChange the server logged for `uri`
local function last_change(name, uri)
  local last
  for _, r in ipairs(log_records(name)) do
    local m = r.msg
    if r.dir == "in" and m and m.method == "textDocument/didChange" and m.params.textDocument.uri == uri then
      last = m.params
    end
  end
  return last
end

local function change_count(name, uri)
  local n = 0
  for _, r in ipairs(log_records(name)) do
    local m = r.msg
    if r.dir == "in" and m and m.method == "textDocument/didChange" and m.params.textDocument.uri == uri then n = n + 1 end
  end
  return n
end

-- the publishDiagnostics the server sent for `uri`
local function publish_count(name, uri)
  local n = 0
  for _, r in ipairs(log_records(name)) do
    local m = r.msg
    if r.dir == "out" and m and m.method == "textDocument/publishDiagnostics" and m.params.uri == uri then n = n + 1 end
  end
  return n
end

local function message_count(name, method, uri)
  local n = 0
  for _, r in ipairs(log_records(name)) do
    local m = r.msg
    if r.dir == "in" and m and m.method == method
        and (not uri or (m.params.textDocument and m.params.textDocument.uri == uri)) then
      n = n + 1
    end
  end
  return n
end

vim.lsp.config("fullfake", { cmd = fake_cmd("fullfake", 1), filetypes = { "python", "julia" } })
vim.lsp.config("incfake", { cmd = fake_cmd("incfake", 2), filetypes = { "python", "julia" } })
vim.lsp.enable({ "fullfake", "incfake" })

local function client_of(buf, name)
  return vim.lsp.get_clients({ bufnr = buf, name = name })[1]
end

-- what the server holds of the buffer's document: { text, version } or nil
local function held(client, buf)
  local res = client:request_sync("fake/state", {}, 5000, buf)
  if not res or not res.result then return nil end
  return res.result.documents[vim.uri_from_bufnr(buf)]
end

-- ── notebooks ───────────────────────────────────────────────────────────────
local function cell(id, ty, src, outputs)
  return { cell_type = ty, id = id, metadata = vim.empty_dict(), source = src,
           execution_count = vim.NIL, outputs = outputs or {} }
end

local function write_nb(name, cells, lang)
  lang = lang or "python"
  local p = tmp .. "/" .. name .. ".ipynb"
  local cs = {}
  for _, c in ipairs(cells) do
    local ty, src = c[1], c[2]
    local cc = cell(c.id or ("c" .. (#cs + 1)), ty, src, c.outputs)
    if ty ~= "code" then cc.outputs = nil; cc.execution_count = nil end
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

-- open `path`; the kernel start after the open is held back (no kernel is
-- needed, and one starting mid-check would change the notebook)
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

-- the clients and their documents are there (the fake has the didOpen)
local function settle(buf, names)
  for _, n in ipairs(names or { "fullfake", "incfake" }) do
    wait_for(function() local c = client_of(buf, n); return c ~= nil and c.initialized end, 8000)
    local c = client_of(buf, n)
    if c then poll_for(function() return held(c, buf) ~= nil end, 4000) end
  end
end

-- ── the oracle: what a server must hold, from the buffer and the cell types ──
local PY_BODY = { time = true, timeit = true, capture = true, prun = true, debug = true,
                  python = true, python3 = true, pypy = true }

local function oracle(buf, lang)
  local nb = NB.get(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local cells, cur = {}, { rows = {} }
  for _, l in ipairs(lines) do
    if l == NB.CELL_SEP then
      cells[#cells + 1] = cur
      cur = { rows = {} }
    elseif l == NB.OUT_SEP and not cur.out then
      cur.out = true
      cur.rows[#cur.rows + 1] = { text = "" }
    else
      cur.rows[#cur.rows + 1] = cur.out and { text = "" } or { text = l, src = true }
    end
  end
  cells[#cells + 1] = cur
  local out = {}
  for i, c in ipairs(cells) do
    local ty = nb.cells[i] and nb.cells[i].cell_type or "code"
    local blank_cell = false
    if ty == "code" then
      -- the first non-blank source row decides the cell magics
      local first
      for _, r in ipairs(c.rows) do
        if r.src and r.text:find("%S") then first = r; break end
      end
      if lang == "python" and first and first.text:sub(1, 2) == "%%" then
        local name = first.text:match("^%%%%%s*([%w_]+)")
        if PY_BODY[name] then first.text = "" else blank_cell = true end
      end
      if lang == "julia" and first and first.text:find("^%s*[?;%]]") then blank_cell = true end
    end
    for _, r in ipairs(c.rows) do
      local t = r.text
      if ty ~= "code" or not r.src or blank_cell then
        t = ""
      elseif lang == "python" then
        if t:find("^%s*[%%!?]") or t:find("^%s*[%w_%.]+%?%??%s*$") then t = "" end
      end
      out[#out + 1] = t
    end
    out[#out + 1] = "" -- the separator row
  end
  out[#out] = nil -- no separator after the last cell
  local last = 0
  for i, t in ipairs(out) do if t:find("%S") then last = i end end
  for i = #out, last + 1, -1 do out[i] = nil end
  if #out == 0 then return "" end
  return table.concat(out, "\n") .. "\n"
end

local function cv_text(buf)
  if not CV then return nil end
  return CV.text(buf)
end

-- the non-blank rows of a text: the code, whatever blank rows the layout puts between it
local function nonblank(text)
  local out = {}
  for _, l in ipairs(vim.split(text, "\n", { plain = true })) do
    if l:find("%S") then out[#out + 1] = l end
  end
  return out
end

-- both servers hold the code view of the notebook (F18: the code view now, or, when only the plugin's drawing changed
-- since the check before (a run's output, a markdown cell, a separator), the text they held then, whose code rows are
-- the notebook's code rows cell by cell). A server is sent a change only when the code changed, and that change
-- carries Neovim's version of then: when its text changed since the check before its version moved on (to at most
-- Neovim's now), and when it did not, nothing was sent and it keeps the version it had.
local last_held, last_ver, last_code = {}, {}, {}
-- the code of `buf` by the oracle: each code cell's id, row count and rows, in order (what changes when the code does)
local function oracle_code(buf, lang)
  local rows = vim.split(oracle(buf, lang or "python"), "\n", { plain = true })
  local nb = NB.get(buf)
  local parts = {}
  for i, r in ipairs(CellMode.ranges(buf)) do
    local c = nb and nb.cells[i]
    if c and c.cell_type == "code" then
      local t = {}
      for k = r.start + 1, r.stop do t[#t + 1] = rows[k] or "" end
      parts[#parts + 1] = tostring(c.id or i) .. "\1" .. (r.stop - r.start) .. "\1" .. table.concat(t, "\n")
    end
  end
  return table.concat(parts, "\2")
end
local function check_sync(label, buf, lang, names)
  local want = oracle(buf, lang or "python")
  local cvt = cv_text(buf)
  local ver = vim.lsp.util.buf_versions[buf]
  local code = oracle_code(buf, lang)
  for _, n in ipairs(names or { "fullfake", "incfake" }) do
    local c = client_of(buf, n)
    local d = c and held(c, buf)
    local prev = last_held[n .. ":" .. buf]
    local function follows(text)
      return d ~= nil and (d.text == text or (prev ~= nil and d.text == prev and vim.deep_equal(nonblank(d.text), nonblank(want))))
    end
    chk(label .. ": " .. n .. " holds the code view",
        follows(want),
        d and ("server %q, wanted %q"):format(d.text, want) or "no document")
    if CV then
      chk(label .. ": " .. n .. " equals CV.text", follows(cvt),
          d and ("server %q, CV %q"):format(d.text, tostring(cvt)) or "no document")
    end
    local pv = last_ver[n .. ":" .. buf]
    -- (a document opened again, at :e! or a rename, starts at Neovim's version of then)
    if prev == nil or code ~= last_code[n .. ":" .. buf] then
      chk(label .. ": " .. n .. " got the change of code at a version of Neovim's", d ~= nil and type(d.version) == "number"
          and (d.version == ver or (d.version < ver and (pv == nil or d.version > pv))),
          ("server %s, before %s, nvim %s"):format(tostring(d and d.version), tostring(pv), tostring(ver)))
    else
      -- (a cell operation rewrites the buffer through rows of other code on its way, which are sent as for a file: the
      -- server then holds the code view now at Neovim's version; a step that changes no code at any point, the output
      -- and markdown steps of check_held, X4 and S2's markdown edit, is held to nothing sent at all)
      chk(label .. ": " .. n .. " keeps the version of its last change of code, or holds the code view now at Neovim's",
          d ~= nil and (d.version == pv or (ver < pv and d.version == ver) or (d.version == ver and d.text == want)),
          ("server %s, before %s, nvim %s"):format(tostring(d and d.version), tostring(pv), tostring(ver)))
    end
    last_held[n .. ":" .. buf] = d and d.text
    last_ver[n .. ":" .. buf] = d and d.version
    last_code[n .. ":" .. buf] = code
  end
end

local function set_modifiable(buf) vim.bo[buf].modifiable = true end

chk("S0 setup leaves Neovim's own text function alone (no patch of vim.lsp._buf_get_full_text)",
    vim.lsp._buf_get_full_text == full_text_before)

-- ═══ S1: what didOpen carries ═══════════════════════════════════════════════
io.write("-- S1 didOpen\n")
local nbA = write_nb("nb_a", {
  { "code", "import numpy as np\ndef helper():\n    return 1",
    outputs = { { output_type = "execute_result", execution_count = 1, metadata = vim.empty_dict(),
                  data = { ["text/plain"] = "1" } } } },
  { "markdown", "# Title\nfor x in y: words with both side bars" },
  { "code", "x = np.arange(3)\ny = helper()\nx" },
  { "code", "%matplotlib inline\n!ls\nnp.arange?\nobj??\nz = np.zeros(2)" },
  { "code", "%%bash\necho hi" },
  { "code", "%%time\nw = 1\nw" },
  { "markdown", "tail markdown" },
  { "code", "tail = 1\n%timeit tail\n",
    outputs = { { output_type = "stream", name = "stdout", text = "trailing output\n" } } },
  { "code", "" },
})
local bufA = edit(nbA)
settle(bufA)
chk("S1 the notebook opened as python", vim.bo[bufA].filetype == "python", vim.bo[bufA].filetype)
check_sync("S1 didOpen", bufA, "python")
do
  local want = oracle(bufA, "python")
  local rows = vim.split(want, "\n", { plain = true })
  local function row_of(needle)
    local lines = vim.api.nvim_buf_get_lines(bufA, 0, -1, false)
    for i, l in ipairs(lines) do if l == needle then return i end end
  end
  local import_row = row_of("import numpy as np")
  local mpl, ls, help, help2 = row_of("%matplotlib inline"), row_of("!ls"), row_of("np.arange?"), row_of("obj??")
  chk("S1 the import row is where it was and kept", rows[import_row] == "import numpy as np", tostring(rows[import_row]))
  chk("S1 a %matplotlib row is blank", mpl and rows[mpl] == "", tostring(rows[mpl or 0]))
  chk("S1 a !ls row is blank", ls and rows[ls] == "", tostring(rows[ls or 0]))
  chk("S1 np.arange? is blank", help and rows[help] == "", tostring(rows[help or 0]))
  chk("S1 obj?? is blank", help2 and rows[help2] == "", tostring(rows[help2 or 0]))
  chk("S1 the row after them is kept", rows[row_of("z = np.zeros(2)")] == "z = np.zeros(2)")
  chk("S1 a %%bash cell is blank whole", rows[row_of("%%bash")] == "" and rows[row_of("echo hi")] == "")
  chk("S1 a %%time first row is blank, its body kept",
      rows[row_of("%%time")] == "" and rows[row_of("w = 1")] == "w = 1")
  chk("S1 no markdown row reaches the server", not want:find("Title", 1, true) and not want:find("side bars", 1, true))
  chk("S1 the last row is the last code row (no trailing blank rows)", rows[#rows - 1] ~= "" and rows[#rows] == "",
      dump(rows[#rows - 1]))
end
-- a second notebook on the same clients (they are reused)
local nbA2 = write_nb("nb_a2", { { "markdown", "intro" }, { "code", "a = 1\n%time a" }, { "markdown", "outro" } })
local bufA2 = edit(nbA2)
settle(bufA2)
chk("S1 the clients are reused for a second notebook",
    client_of(bufA2, "fullfake") ~= nil and client_of(bufA2, "fullfake") == client_of(bufA, "fullfake")
    and client_of(bufA2, "incfake") == client_of(bufA, "incfake"))
check_sync("S1 second notebook", bufA2, "python")
do
  local d = held(client_of(bufA2, "incfake"), bufA2)
  chk("S1 second notebook text is the code only (the markdown rows and the magic row blank, the tail dropped)",
      d and d.text == "\n\na = 1\n", d and ("%q"):format(d.text))
end
vim.cmd("buffer " .. bufA2)
pcall(vim.api.nvim_buf_delete, bufA2, { force = true })
vim.cmd("buffer " .. bufA)

-- ═══ S1b: the rest of F1's messages and attach paths ═════════════════════════
io.write("-- S1b messages\n")
do
  local uriA = vim.uri_from_bufnr(bufA)
  -- the very first didOpen a server gets already carries the code view (the
  -- bridge is installed before any message), and the client is bridged
  for _, n in ipairs({ "fullfake", "incfake" }) do
    local first
    for _, r in ipairs(log_records(n)) do
      local m = r.msg
      if r.dir == "in" and m and m.method == "textDocument/didOpen" and m.params.textDocument.uri == uriA then
        first = m.params.textDocument; break
      end
    end
    chk("S1b " .. n .. ": the first didOpen on the wire carries the code view",
        first and first.text == oracle(bufA, "python"), first and ("%q"):format(first.text))
    chk("S1b " .. n .. ": the client is bridged", client_of(bufA, n)._jnv ~= nil)
    chk("S1b " .. n .. ": a Full or Incremental client keeps the sync kind it announces",
        client_of(bufA, n).flags.allow_incremental_sync ~= false)
  end

  -- a request past the code view's last row is answered nil without the server
  local c = client_of(bufA, "incfake")
  local rows = #vim.split(oracle(bufA, "python"), "\n", { plain = true }) - 1 -- the code view's rows, by the oracle
  local nbuf = vim.api.nvim_buf_line_count(bufA)
  chk("S1b the notebook has rows below its last code row (precondition)", nbuf > rows, ("%d buffer rows, %d code view rows"):format(nbuf, rows))
  local function hover(line)
    return c:request_sync("textDocument/hover", { textDocument = { uri = uriA }, position = { line = line, character = 0 } }, 3000, bufA)
  end
  local n_hover = message_count("incfake", "textDocument/hover", uriA)
  local res = hover(nbuf - 1)
  chk("S1b a request below the code view answers nil", res ~= nil and res.err == nil and res.result == nil, dump(res))
  chk("S1b and never reached the server", message_count("incfake", "textDocument/hover", uriA) == n_hover)
  res = hover(rows - 1)
  chk("S1b a request on the last code row reaches the server", res ~= nil and message_count("incfake", "textDocument/hover", uriA) == n_hover + 1, dump(res))
  res = hover(0)
  chk("S1b a request on the first row reaches the server", res ~= nil and message_count("incfake", "textDocument/hover", uriA) == n_hover + 2)
  -- a non-position request is not touched
  local st = c:request_sync("fake/state", {}, 3000, bufA)
  chk("S1b a request with no position passes", st ~= nil and st.result ~= nil)

  -- didSave carries the code view when the server wants the text
  local savecaps = { textDocumentSync = { openClose = true, change = 2, save = { includeText = true } } }
  vim.lsp.config("savefake", { cmd = { "python3", "-I", FAKE, "--log", tmp .. "/savefake.log", "--caps",
    vim.json.encode(savecaps), "--name", "savefake" }, filetypes = { "python" } })
  vim.lsp.enable("savefake")
  local nbS = write_nb("nb_s", { { "markdown", "m" }, { "code", "%time a = 1\nb = 2" }, { "markdown", "n" } })
  local bufS = edit(nbS)
  settle(bufS, { "savefake" })
  local cs = client_of(bufS, "savefake")
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = bufS, modeline = false })
  local saved
  poll_for(function()
    local r = cs:request_sync("fake/state", {}, 3000, bufS)
    local d = r and r.result and r.result.documents[vim.uri_from_bufnr(bufS)]
    saved = d and d.saved
    return saved ~= nil
  end, 4000)
  chk("S1b didSave with includeText carries the code view", saved == oracle(bufS, "python"),
      ("%q wanted %q"):format(tostring(saved), oracle(bufS, "python")))
  vim.lsp.enable("savefake", false)

  -- didClose drops the document and the bridge's state; a reopen starts again
  local uriS = vim.uri_from_bufnr(bufS)
  local cl_inc = client_of(bufA, "incfake")
  chk("S1b the notebook is open on the server and in the bridge (precondition)",
      held(cl_inc, bufS) ~= nil and cl_inc._jnv ~= nil and cl_inc._jnv.bufs[bufS] ~= nil)
  vim.cmd("buffer " .. bufS)
  vim.cmd("bdelete " .. bufS)
  vim.wait(300)
  local gone = cl_inc:request_sync("fake/state", {}, 3000, bufA)
  chk("S1b a closed notebook is closed on the server", gone and gone.result and gone.result.documents[uriS] == nil)
  chk("S1b and the bridge dropped its state for it", cl_inc._jnv ~= nil and cl_inc._jnv.bufs[bufS] == nil)
  local before = message_count("incfake", "textDocument/didOpen")
  vim.cmd("buffer " .. bufA)
  local bufR = edit(nbA2)
  settle(bufR)
  check_sync("S1b reopened notebook", bufR, "python")
  pcall(vim.api.nvim_buf_delete, bufR, { force = true })
  vim.cmd("buffer " .. bufA)

  -- reopening the same notebook after :bdelete
  local nbRe = write_nb("nb_re", { { "markdown", "x" }, { "code", "!ls\nre = 1" } })
  local bufRe = edit(nbRe)
  settle(bufRe)
  check_sync("S1b before :bdelete", bufRe, "python")
  vim.cmd("bdelete " .. bufRe)
  vim.wait(300)
  bufRe = edit(nbRe)
  settle(bufRe)
  check_sync("S1b after :bdelete and reopen", bufRe, "python")
  pcall(vim.api.nvim_buf_delete, bufRe, { force = true })
  vim.cmd("buffer " .. bufA)

  -- the clients jupynvim runs for itself are never bridged
  for _, name in ipairs({ "jupynvim_kernel", "jupynvim:fake@host" }) do
    local id = vim.lsp.start({ name = name, cmd = fake_cmd("own_" .. name:gsub("[^%w]", "_"), 2), root_dir = tmp }, { bufnr = bufA })
    local own
    poll_for(function() own = vim.lsp.get_client_by_id(id or -1); return own and own.initialized and held(own, bufA) ~= nil end, 8000)
    vim.wait(100)
    local d = own and held(own, bufA)
    chk("S1b " .. name .. " is left alone: not bridged", own ~= nil and own._jnv == nil)
    chk("S1b " .. name .. " is left alone: it holds the buffer's own rows",
        d and d.text == table.concat(vim.api.nvim_buf_get_lines(bufA, 0, -1, false), "\n") .. "\n", d and ("%q"):format(d.text:sub(1, 60)))
    if own then own:stop(true) end
  end

  -- the config's own on_init runs after the bridge is installed, as a
  -- function and as a list
  local seen = {}
  vim.lsp.config("initfn", { cmd = fake_cmd("initfn", 2), filetypes = { "python" },
    on_init = function(client) seen.fn = client._jnv ~= nil end })
  vim.lsp.config("initlist", { cmd = fake_cmd("initlist", 2), filetypes = { "python" },
    on_init = { function(client) seen.l1 = client._jnv ~= nil end, function(client) seen.l2 = client._jnv ~= nil end } })
  vim.lsp.enable({ "initfn", "initlist" })
  local nbI = write_nb("nb_i", { { "code", "init = 1" } })
  local bufI = edit(nbI)
  settle(bufI, { "initfn", "initlist" })
  chk("S1b the user's on_init (function) runs, after the bridge", seen.fn == true, dump(seen))
  chk("S1b the user's on_init (list) runs, after the bridge", seen.l1 == true and seen.l2 == true, dump(seen))
  vim.lsp.enable({ "initfn", "initlist" }, false)
  pcall(vim.api.nvim_buf_delete, bufI, { force = true })
  vim.cmd("buffer " .. bufA)
end

-- ═══ S2: after every change of F1 ═══════════════════════════════════════════
io.write("-- S2 changes\n")
local nbB = write_nb("nb_b", {
  { "code", "import os\nvalue = 1\nvalue" },
  { "markdown", "# heading\nsome words" },
  { "code", "def f(a):\n    return a\n\nf(2)" },
  { "code", "tail = 3" },
})
local bufB = edit(nbB)
settle(bufB)
local nB = NB.get(bufB)
check_sync("S2 open", bufB)

-- the lines of `buf` the next change is expected to span, from the server's log
local function incfake_span(buf)
  local lc = last_change("incfake", vim.uri_from_bufnr(buf))
  local ch = lc and lc.contentChanges[#lc.contentChanges]
  return lc, ch
end

local function row_of_text(buf, needle)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if l:find(needle, 1, true) then return i - 1 end
  end
end

-- F18's rule for a change that is not a change of code (a run's output rows written, cleared, undone or redone):
-- the server holds the text of its last code change, so its text is what it held, its code rows are the buffer's code
-- rows cell by cell, and it was sent nothing: its version is the one it had before the change
local function check_held(label, buf, text_before, lang, names, ver_before)
  local want = oracle(buf, lang or "python")
  local ver = vim.lsp.util.buf_versions[buf]
  for _, n in ipairs(names or { "fullfake", "incfake" }) do
    local c = client_of(buf, n)
    local d = c and held(c, buf)
    chk(label .. ": " .. n .. " holds the text of its last code change", d ~= nil and d.text == text_before[n],
        d and ("server %q, it held %q"):format(d.text, tostring(text_before[n])) or "no document")
    chk(label .. ": " .. n .. " holds the buffer's code rows cell by cell",
        d ~= nil and vim.deep_equal(nonblank(d.text), nonblank(want)),
        d and ("server %s, code %s"):format(dump(nonblank(d.text)), dump(nonblank(want))) or "no document")
    chk(label .. ": " .. n .. " keeps the version it had (nothing was sent)", d ~= nil and d.version == ver_before[n]
        and d.version ~= ver, ("server %s, before %s, nvim %s"):format(tostring(d and d.version), tostring(ver_before[n]), tostring(ver)))
    last_held[n .. ":" .. buf] = d and d.text
    last_ver[n .. ":" .. buf] = d and d.version
    last_code[n .. ":" .. buf] = oracle_code(buf, lang)
  end
end

local function step(label, fn, lang, opts)
  opts = opts or {}
  local before = change_count("incfake", vim.uri_from_bufnr(bufB))
  local tick = vim.api.nvim_buf_get_changedtick(bufB)
  local text_before, ver_before = {}, {}
  for _, n in ipairs({ "fullfake", "incfake" }) do
    local d = held(client_of(bufB, n), bufB)
    text_before[n] = d and d.text
    ver_before[n] = d and d.version
  end
  set_modifiable(bufB)
  fn()
  vim.wait(60)
  -- the step really did something (a step that changed nothing proves nothing)
  chk(label .. ": the buffer changed", vim.api.nvim_buf_get_changedtick(bufB) ~= tick)
  if opts.held then
    check_held(label, bufB, text_before, lang, nil, ver_before)
  else
    check_sync(label, bufB, lang)
  end
  return before
end

-- typing in a code row: the incremental change spans only that row
do
  local r = row_of_text(bufB, "value = 1")
  step("S2 typing in a code row", function()
    vim.api.nvim_buf_set_text(bufB, r, 9, r, 9, { "0" })
  end)
  local lc, ch = incfake_span(bufB)
  chk("S2 the code row change is one range on that row",
      lc and #lc.contentChanges == 1 and ch.range and ch.range.start.line == r and ch.range["end"].line == r,
      dump(ch))
  chk("S2 the change carries Neovim's version", lc and lc.textDocument.version == vim.lsp.util.buf_versions[bufB],
      ("%s vs %s"):format(tostring(lc and lc.textDocument.version), tostring(vim.lsp.util.buf_versions[bufB])))
  local full = last_change("fullfake", vim.uri_from_bufnr(bufB))
  chk("S2 a full-sync server gets the whole code view, never a range",
      full and #full.contentChanges == 1 and full.contentChanges[1].range == nil
      and full.contentChanges[1].text == oracle(bufB, "python"), dump(full and full.contentChanges[1]))
end

-- typing in a markdown row: the code view does not change, and nothing is sent (a server that waits for its document
-- to be quiet before it checks it is not kept from checking it by what is not its document)
do
  local r = row_of_text(bufB, "some words")
  local uri = vim.uri_from_bufnr(bufB)
  local n0, f0 = change_count("incfake", uri), change_count("fullfake", uri)
  step("S2 typing in a markdown row", function()
    vim.api.nvim_buf_set_text(bufB, r, 4, r, 4, { "more " })
  end)
  chk("S2 a markdown edit sends neither server anything", change_count("incfake", uri) == n0
      and change_count("fullfake", uri) == f0, dump({ n0, change_count("incfake", uri), f0, change_count("fullfake", uri) }))
end

-- a new row, a deleted row
do
  local r = row_of_text(bufB, "return a")
  step("S2 a row added in a code cell", function()
    vim.api.nvim_buf_set_lines(bufB, r + 1, r + 1, false, { "    # added" })
  end)
  step("S2 a row removed from a code cell", function()
    vim.api.nvim_buf_set_lines(bufB, r + 1, r + 2, false, {})
  end)
  step("S2 the last code row emptied", function()
    local t = row_of_text(bufB, "tail = 3")
    vim.api.nvim_buf_set_lines(bufB, t, t + 1, false, { "" })
  end)
end

-- output rows written by a run, and cleared (F18: the text of the server stays the text of its last change of code;
-- the last cell has code again, so these rows move it)
do
  local c3 = nB.cells[3]
  step("S2 the last cell typed again", function()
    local r4 = CellMode.ranges(bufB)[4]
    vim.api.nvim_buf_set_lines(bufB, r4.start, r4.start + 1, false, { "tail = 3" })
  end)
  step("S2 output rows written", function()
    c3.outputs = { { output_type = "stream", name = "stdout", text = "out one\nout two\n" } }
    J._apply_output_sync(nB, { [c3.id] = true })
  end, nil, { held = true })
  step("S2 output rows written to the last cell", function()
    local c4 = nB.cells[4]
    c4.outputs = { { output_type = "stream", name = "stdout", text = "last out\n" } }
    J._apply_output_sync(nB, { [c4.id] = true })
  end, nil, { held = true })
  local has = false
  for _, l in ipairs(vim.api.nvim_buf_get_lines(bufB, 0, -1, false)) do
    if l:find("last out", 1, true) then has = true end
  end
  chk("S2 the output rows are in the buffer (precondition)", has)
  -- (an undo of the output rows also takes back the code typed before them, which they share a step with: the code
  -- changed, so the server holds the code view now; check_sync asks for either, by what changed)
  step("S2 output rows undone", function() vim.api.nvim_buf_call(bufB, function() vim.cmd("silent undo") end) end)
  step("S2 output rows redone", function() vim.api.nvim_buf_call(bufB, function() vim.cmd("silent redo") end) end)
  step("S2 outputs cleared", function() J.clear_outputs(bufB) end, nil, { held = true })
  step("S2 outputs cleared, then undone", function() vim.api.nvim_buf_call(bufB, function() vim.cmd("silent undo") end) end, nil, { held = true })
  step("S2 outputs cleared, then undone and redone", function() vim.api.nvim_buf_call(bufB, function() vim.cmd("silent redo") end) end, nil, { held = true })
end

-- cell add, delete, move (each is a backend round trip) and their undo and redo
local function cell_op(fn)
  fn()
  wait_for(function() return (J._cellops[bufB] or 0) == 0 end, 5000)
  vim.wait(200)
end
local function cursor_to_cell(idx)
  local r = CellMode.ranges(bufB)[idx]
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
end

local function ids() return vim.tbl_map(function(c) return c.id end, NB.get(bufB).cells) end
do
  cursor_to_cell(1)
  local n0 = #NB.get(bufB).cells
  step("S2 a cell added", function() cell_op(function() J.add_cell(bufB, "below") end) end)
  chk("S2 the cell was added (precondition)", #NB.get(bufB).cells == n0 + 1, #NB.get(bufB).cells .. " cells, was " .. n0)
  step("S2 text typed into the new cell", function()
    local r = CellMode.ranges(bufB)[2]
    vim.api.nvim_buf_set_lines(bufB, r.start, r.stop, false, { "new = 1", "new" })
  end)
  cursor_to_cell(2)
  local order0 = table.concat(ids(), ",")
  step("S2 a cell moved", function() cell_op(function() J.move_cell(bufB, 1) end) end)
  local order1 = table.concat(ids(), ",")
  chk("S2 the cell was moved (precondition)", order1 ~= order0, order0 .. " -> " .. order1)
  step("S2 that move undone", function() cell_op(function() CellMode.undo_cell(bufB, J) end) end)
  chk("S2 the move was undone (precondition)", table.concat(ids(), ",") == order0, table.concat(ids(), ","))
  step("S2 that move redone", function() cell_op(function() CellMode.redo_cell(bufB, J) end) end)
  chk("S2 the move was redone (precondition)", table.concat(ids(), ",") == order1, table.concat(ids(), ","))
  cursor_to_cell(2)
  local n1 = #NB.get(bufB).cells
  step("S2 a cell deleted", function() cell_op(function() J.delete_cell(bufB) end) end)
  chk("S2 the cell was deleted (precondition)", #NB.get(bufB).cells == n1 - 1, #NB.get(bufB).cells .. " cells, was " .. n1)
  step("S2 that delete undone", function() cell_op(function() CellMode.undo_cell(bufB, J) end) end)
  chk("S2 the delete was undone (precondition)", #NB.get(bufB).cells == n1, #NB.get(bufB).cells .. " cells, was " .. n1)
  step("S2 that delete redone", function() cell_op(function() CellMode.redo_cell(bufB, J) end) end)
  -- the history is now: add, move, delete. Undo takes them back one by one.
  step("S2 the delete undone again", function() cell_op(function() CellMode.undo_cell(bufB, J) end) end)
  chk("S2 the cell is back (precondition)", #NB.get(bufB).cells == n1, #NB.get(bufB).cells .. " cells, was " .. n1)
  step("S2 the move undone again", function() cell_op(function() CellMode.undo_cell(bufB, J) end) end)
  step("S2 the add undone", function() cell_op(function() CellMode.undo_cell(bufB, J) end) end)
  chk("S2 the added cell is gone (precondition)", #NB.get(bufB).cells == n0, #NB.get(bufB).cells .. " cells, was " .. n0)
  step("S2 the add redone", function() cell_op(function() CellMode.redo_cell(bufB, J) end) end)
  wait_for(function() return #NB.get(bufB).cells == n0 + 1 end, 3000)
  chk("S2 the add was redone (precondition)", #NB.get(bufB).cells == n0 + 1, #NB.get(bufB).cells .. " cells, was " .. n0)
  vim.wait(200)
  check_sync("S2 after the add redone settled", bufB)
end

-- undo and redo of text edits
do
  local r = row_of_text(bufB, "import os")
  step("S2 a row typed", function() vim.api.nvim_buf_set_text(bufB, r, 0, r, 0, { "# " }) end)
  step("S2 that edit undone", function() vim.api.nvim_buf_call(bufB, function() vim.cmd("silent undo") end) end)
  step("S2 that edit redone", function() vim.api.nvim_buf_call(bufB, function() vim.cmd("silent redo") end) end)
  local m = row_of_text(bufB, "heading")
  step("S2 a markdown row typed", function() vim.api.nvim_buf_set_text(bufB, m, 0, m, 0, { "x " }) end)
  step("S2 that edit undone (markdown)", function() vim.api.nvim_buf_call(bufB, function() vim.cmd("silent undo") end) end)
  step("S2 that edit redone (markdown)", function() vim.api.nvim_buf_call(bufB, function() vim.cmd("silent redo") end) end)
end

-- a repopulate of the buffer from the model
do
  step("S2 M._populate_buffer", function() J._populate_buffer(nB) end)
  step("S2 M._populate_buffer with edit", function() J._populate_buffer(nB, { edit = true }) end)
end

-- a pasted data: URI repopulates the buffer (a markdown cell's image)
do
  local m = row_of_text(bufB, "heading")
  local b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg=="
  step("S2 a pasted data: URI replaced by its placeholder", function()
    vim.api.nvim_buf_set_lines(bufB, m + 1, m + 1, false, { "![i](data:image/png;base64," .. b64 .. ")" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufB })
  end)
  local still = false
  for _, l in ipairs(vim.api.nvim_buf_get_lines(bufB, 0, -1, false)) do
    if l:find("data:image", 1, true) then still = true end
  end
  chk("S2 the data: URI was replaced by a placeholder, the buffer repopulated (precondition)", not still)
end

-- :e! reload of the buffer
do
  local start_kernel = J.start_kernel
  J.start_kernel = function() end
  local tick = vim.api.nvim_buf_get_changedtick(bufB)
  vim.bo[bufB].modified = false
  local ok, err = pcall(function()
    vim.cmd("silent edit!")
    vim.wait(1500)
  end)
  J.start_kernel = start_kernel
  chk("S2 :e! ran", ok, tostring(err))
  chk("S2 :e! reloaded the buffer (precondition)", vim.api.nvim_buf_get_changedtick(bufB) ~= tick)
  check_sync("S2 after :e!", bufB)
end

-- a long run of edits: the document never drifts
do
  math.randomseed(20261119)
  local fine = true
  local detail
  for i = 1, 60 do
    local r = CellMode.ranges(bufB)
    local c = math.random(1, #r)
    local rng = r[c]
    local ty = NB.get(bufB).cells[c] and NB.get(bufB).cells[c].cell_type or "code"
    local row = math.random(rng.start, math.max(rng.start, rng.stop - 1))
    local line = vim.api.nvim_buf_get_lines(bufB, row, row + 1, false)[1] or ""
    local op = math.random(1, 4)
    set_modifiable(bufB)
    if op == 1 and not line:find("[\128-\255]") then
      local c1 = math.random(0, #line)
      local c2 = math.random(c1, #line)
      vim.api.nvim_buf_set_text(bufB, row, c1, row, c2, { "q" .. i })
    elseif op == 2 and rng.stop - rng.start > 1 then
      vim.api.nvim_buf_set_lines(bufB, row, row + 1, false, {})
    elseif op == 3 then
      vim.api.nvim_buf_set_lines(bufB, row, row, false, { "r" .. i .. " = " .. i })
    else
      vim.api.nvim_buf_set_lines(bufB, row, row + 1, false, { "é漢😀 " .. i })
    end
    vim.wait(15)
    if i % 5 == 0 then
      -- (a server holds the code as of its last change of code: rows a markdown edit added or took away after it reach
      -- it with the next change of code, so one is made, and taken back, before the check)
      local cr = CellMode.ranges(bufB)
      for k, rr in ipairs(cr) do
        local cc = NB.get(bufB).cells[k]
        if cc and cc.cell_type == "code" then
          local l0 = vim.api.nvim_buf_get_lines(bufB, rr.start, rr.start + 1, false)[1] or ""
          vim.api.nvim_buf_set_text(bufB, rr.start, #l0, rr.start, #l0, { "x" })
          for _, n in ipairs({ "fullfake", "incfake" }) do held(client_of(bufB, n), bufB) end
          vim.api.nvim_buf_set_text(bufB, rr.start, #l0, rr.start, #l0 + 1, { "" })
          break
        end
      end
      local want = oracle(bufB, "python")
      for _, n in ipairs({ "fullfake", "incfake" }) do
        local d = held(client_of(bufB, n), bufB)
        if not d or d.text ~= want then fine = false; detail = ("step %d %s: server %q wanted %q"):format(i, n, d and d.text or "nil", want) end
      end
    end
  end
  chk("S2 sixty random edits (insert, delete, replace, non-ASCII) keep both servers equal", fine, detail)
end
do
  local errs = 0
  for _, r in ipairs(log_records("incfake")) do
    if r.dir == "note" and r.msg.error then errs = errs + 1 end
  end
  chk("S2 the incremental server never got a range outside its document", errs == 0, errs .. " errors")
end

-- ═══ S3: a Julia notebook ═══════════════════════════════════════════════════
io.write("-- S3 julia output rows\n")
local nbJ = write_nb("nb_j", {
  { "code", "using LinearAlgebra\nv = norm([3, 4])" },
  { "markdown", "## notes" },
  { "code", "w = v + 1\n%not magic in julia" },
  { "code", "]st" },
  { "code", "after = 2" },
}, "julia")
local bufJ = edit(nbJ)
settle(bufJ)
do
  local nJ = NB.get(bufJ)
  chk("S3 the notebook opened as julia", vim.bo[bufJ].filetype == "julia", vim.bo[bufJ].filetype)
  check_sync("S3 didOpen (julia)", bufJ, "julia")
  local d0 = held(client_of(bufJ, "incfake"), bufJ)
  chk("S3 a Pkg-mode cell is blank for the server", d0 and not d0.text:find("]st", 1, true), d0 and d0.text)
  chk("S3 a % row of a julia cell is kept", d0 and d0.text:find("%not magic in julia", 1, true) ~= nil, d0 and d0.text)
  set_modifiable(bufJ)
  nJ.cells[1].outputs = { { output_type = "stream", name = "stdout", text = "OUTPUT-ROW-ONE\nOUTPUT-ROW-TWO\n" } }
  J._apply_output_sync(nJ, { [nJ.cells[1].id] = true })
  vim.wait(80)
  local in_buf = false
  for _, l in ipairs(vim.api.nvim_buf_get_lines(bufJ, 0, -1, false)) do
    if l:find("OUTPUT-ROW-ONE", 1, true) then in_buf = true end
  end
  chk("S3 the run's rows are in the buffer (precondition)", in_buf)
  for _, n in ipairs({ "fullfake", "incfake" }) do
    local d = held(client_of(bufJ, n), bufJ)
    chk("S3 " .. n .. ": the run's output rows never reach the server",
        d and not d.text:find("OUTPUT-ROW", 1, true), d and d.text)
  end
  check_sync("S3 after the run", bufJ, "julia")
  J.clear_outputs(bufJ)
  vim.wait(80)
  check_sync("S3 after clearing", bufJ, "julia")
end
pcall(vim.api.nvim_buf_delete, bufJ, { force = true })

-- ═══ S4: a cell type change with no text change ═════════════════════════════
io.write("-- S4 type change\n")
do
  local nbT = write_nb("nb_t", {
    { "code", "alpha = 1" },
    { "code", "beta = 2\nbeta" },
    { "code", "gamma = 3" },
  })
  local buf = edit(nbT)
  settle(buf)
  vim.cmd("buffer " .. buf)
  local n = NB.get(buf)
  check_sync("S4 open", buf)
  vim.api.nvim_win_set_cursor(0, { CellMode.ranges(buf)[2].start + 1, 0 })
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local v0 = vim.lsp.util.buf_versions[buf]
  J.set_cell_type(buf, "markdown")
  vim.wait(150)
  chk("S4 a type change does not change the buffer text", vim.api.nvim_buf_get_changedtick(buf) == tick)
  chk("S4 the cell is markdown now", n.cells[2].cell_type == "markdown")
  check_sync("S4 code made markdown", buf)
  for _, name in ipairs({ "fullfake", "incfake" }) do
    local d = held(client_of(buf, name), buf)
    chk("S4 " .. name .. ": the cell is blank in the server's text",
        d and not d.text:find("beta", 1, true) and d.text:find("alpha", 1, true) and d.text:find("gamma", 1, true), d and d.text)
    chk("S4 " .. name .. ": and the version did not move", d and d.version == v0,
        ("%s vs %s"):format(tostring(d and d.version), tostring(v0)))
  end
  J.set_cell_type(buf, "code")
  vim.wait(150)
  check_sync("S4 markdown made code again", buf)
  local d = held(client_of(buf, "incfake"), buf)
  chk("S4 the cell is back in the server's text", d and d.text:find("beta = 2", 1, true) ~= nil, d and d.text)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ═══ S5: a foreign client ═══════════════════════════════════════════════════
io.write("-- S5 foreign client\n")
do
  local nbF = write_nb("nb_f", {
    { "markdown", "# foreign" },
    { "code", "%matplotlib inline\nfx = 1\nfx" },
    { "markdown", "end" },
  })
  local buf = edit(nbF)
  settle(buf)
  vim.cmd("buffer " .. buf)
  for _, kind in ipairs({ { "foreignfull", 1 }, { "foreigninc", 2 } }) do
    local name, change = kind[1], kind[2]
    local id = vim.lsp.start({ name = name, cmd = fake_cmd(name, change), root_dir = tmp }, { bufnr = buf })
    local c
    poll_for(function() c = vim.lsp.get_client_by_id(id or -1); return c and c.initialized and held(c, buf) ~= nil end, 8000)
    chk("S5 " .. name .. " started and attached", c ~= nil and held(c, buf) ~= nil)
    poll_for(function() local d = c and held(c, buf); return d and d.text == oracle(buf, "python") end, 3000)
    local d = c and held(c, buf)
    chk("S5 " .. name .. " (attached by someone else) holds the code view after LspAttach",
        d and d.text == oracle(buf, "python"), d and ("%q wanted %q"):format(d.text, oracle(buf, "python")))
    chk("S5 " .. name .. " is bridged", c and c._jnv ~= nil)
    if CV then chk("S5 " .. name .. " equals CV.text", d and d.text == cv_text(buf)) end
    -- and it follows edits afterwards
    set_modifiable(buf)
    local r = row_of_text(buf, "fx = 1")
    vim.api.nvim_buf_set_text(buf, r, 6, r, 6, { "2" })
    vim.wait(60)
    d = c and held(c, buf)
    chk("S5 " .. name .. " follows an edit", d and d.text == oracle(buf, "python"),
        d and ("%q wanted %q"):format(d.text, oracle(buf, "python")))
    chk("S5 " .. name .. " is at Neovim's version", d and d.version == vim.lsp.util.buf_versions[buf],
        ("%s vs %s"):format(tostring(d and d.version), tostring(vim.lsp.util.buf_versions[buf])))
    vim.api.nvim_buf_set_text(buf, r, 6, r, 7, { "" })
  end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ═══ S6: diagnostics that exist because of the code view ═════════════════════
io.write("-- S6 diagnostics\n")
do
  -- an output under c3, so there are output rows between code cells (the server is opened with them: the rows it
  -- names are the rows of the layout it holds)
  local nbD = write_nb("nb_d", {
    { "code", "import numpy as np" },
    { "markdown", "# prose" },
    { "code", "\nx = np.arange(3)\nmid = ERR_here\nx",
      outputs = { { output_type = "stream", name = "stdout", text = "an output row\n" } } },
    { "code", "y = 1\n\n\n\nz = 2" },
  })
  local buf = edit(nbD)
  settle(buf)
  vim.cmd("buffer " .. buf)
  local uri = vim.uri_from_bufnr(buf)
  local rows = CellMode.ranges(buf)
  local c3, c4 = rows[3], rows[4]
  -- c3 source rows: start = blank row, start+1 = x = ..., start+2 = mid = ..., start+3 = x
  local first_row, mid_row, last_row = c3.start + 1, c3.start + 2, c3.start + 3
  local md_row = rows[2].start
  local function diag(row, col_from, row_to, col_to, extra)
    return vim.tbl_extend("force", { range = { start = { line = row, character = col_from },
      ["end"] = { line = row_to or row, character = col_to or (col_from + 1) } },
      severity = 2, message = "m" }, extra or {})
  end
  local sent = {
    diag(last_row, 0, last_row, 1, { code = "reportUnusedExpression", source = "Pyright", message = "unused-last" }),
    diag(first_row, 0, first_row, 1, { code = "E303", source = "pycodestyle", message = "e303-first" }),
    diag(mid_row, 0, mid_row, 3, { code = "fakeERR", source = "fake", message = "keep-mid" }),
    diag(md_row, 0, md_row, 1, { code = "fakeERR", source = "fake", message = "markdown-row" }),
    diag(first_row, 4, first_row, 5, { code = "reportUnusedExpression", source = "Pyright", message = "unused-not-last" }),
    diag(last_row, 2, last_row, 3, { code = "reportUnusedExpression", source = "Pyright", message = "unused-col2" }),
    diag(mid_row, 0, mid_row, 1, { code = "E303", source = "pycodestyle", message = "e303-not-first" }),
    diag(last_row, 0, last_row, 1, { code = "E501", source = "pycodestyle", message = "e501-keep" }),
    diag(c4.start, 0, c4.start, 1, { code = "E305", source = "pycodestyle", message = "e305-first-of-c4" }),
    diag(c4.start + 4, 0, c4.start + 4, 1, { code = "E302", source = "pycodestyle", message = "e302-not-first-c4" }),
    diag(mid_row, 0, mid_row, 1, { code = "W391", source = "pycodestyle", message = "w391-anywhere" }),
    diag(c3.out_sep + 1, 0, c3.out_sep + 1, 1, { code = "fakeERR", source = "fake", message = "output-row" }),
    diag(c3.out_sep, 0, c3.out_sep, 1, { code = "fakeERR", source = "fake", message = "out-marker-row" }),
    diag(c3.out_stop, 0, c3.out_stop, 1, { code = "fakeERR", source = "fake", message = "separator-row" }),
  }
  for _, name in ipairs({ "fullfake", "incfake" }) do
    local c = client_of(buf, name)
    c:request_sync("fake/publish", { uri = uri, diagnostics = sent }, 3000, buf)
    local ns = vim.lsp.diagnostic.get_namespace(c.id)
    local ok = wait_for(function()
      for _, d in ipairs(vim.diagnostic.get(buf, { namespace = ns })) do
        if d.message == "keep-mid" then return true end
      end
      return false
    end, 3000)
    vim.wait(80)
    local got = {}
    for _, d in ipairs(vim.diagnostic.get(buf, { namespace = ns })) do got[d.message] = true end
    chk("S6 " .. name .. ": diagnostics arrived", ok, dump(got))
    local function dropped(msg) return not got[msg] end
    chk("S6 " .. name .. ": the unused value of a cell's last row is dropped", dropped("unused-last"), dump(got))
    chk("S6 " .. name .. ": E303 on a cell's first code row is dropped", dropped("e303-first"), dump(got))
    chk("S6 " .. name .. ": a fakeERR mid-cell is kept", got["keep-mid"] == true, dump(got))
    chk("S6 " .. name .. ": a diagnostic on a markdown row is dropped", dropped("markdown-row"), dump(got))
    chk("S6 " .. name .. ": one on an output row is dropped", dropped("output-row"), dump(got))
    chk("S6 " .. name .. ": one on the output marker row is dropped", dropped("out-marker-row"), dump(got))
    chk("S6 " .. name .. ": one on a separator row is dropped", dropped("separator-row"), dump(got))
    chk("S6 " .. name .. ": an unused expression not starting at column 0 is kept", got["unused-col2"] == true, dump(got))
    chk("S6 " .. name .. ": an unused expression on another row is kept", got["unused-not-last"] == true, dump(got))
    chk("S6 " .. name .. ": E303 on another row is kept", got["e303-not-first"] == true, dump(got))
    chk("S6 " .. name .. ": another pycodestyle code on the last row is kept", got["e501-keep"] == true, dump(got))
    chk("S6 " .. name .. ": E305 on the first code row of a cell is dropped", dropped("e305-first-of-c4"), dump(got))
    chk("S6 " .. name .. ": E302 on a row that is not a cell's first is kept", got["e302-not-first-c4"] == true, dump(got))
    chk("S6 " .. name .. ": W391 is dropped wherever it is", dropped("w391-anywhere"), dump(got))
    local n = 0
    for _ in pairs(got) do n = n + 1 end
    chk("S6 " .. name .. ": exactly the six kept ones are stored", n == 6, dump(got))
  end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- the pull answer is filtered the same way (a server with diagnosticProvider)
do
  local pullcaps = { textDocumentSync = { openClose = true, change = 1 }, diagnosticProvider = {
    interFileDependencies = false, workspaceDiagnostics = false } }
  local cmd = { "python3", "-I", FAKE, "--log", tmp .. "/pullfake.log", "--caps", vim.json.encode(pullcaps), "--name", "pullfake" }
  local nbP = write_nb("nb_p", {
    { "code", "p = 1" },
    { "markdown", "text" },
    { "code", "q = 2\nq" },
  })
  local buf = edit(nbP)
  settle(buf)
  vim.cmd("buffer " .. buf)
  local id = vim.lsp.start({ name = "pullfake", cmd = cmd, root_dir = tmp }, { bufnr = buf })
  local c
  poll_for(function() c = vim.lsp.get_client_by_id(id or -1); return c and c.initialized and held(c, buf) ~= nil end, 8000)
  local rows = CellMode.ranges(buf)
  local uri = vim.uri_from_bufnr(buf)
  local function d(row, col, code, source, msg)
    return { range = { start = { line = row, character = col }, ["end"] = { line = row, character = col + 1 } },
             severity = 2, message = msg, code = code, source = source }
  end
  c:request_sync("fake/setpull", { items = {
    d(rows[3].start + 1, 0, "reportUnusedExpression", "Pyright", "pull-unused-last"),
    d(rows[2].start, 0, "fakeERR", "fake", "pull-markdown-row"),
    d(rows[3].start, 0, "fakeERR", "fake", "pull-keep"),
    d(rows[3].start, 0, "E303", "pycodestyle", "pull-e303-first"),
  } }, 3000, buf)
  local res = c:request_sync("textDocument/diagnostic", { textDocument = { uri = uri } }, 4000, buf)
  local got = {}
  for _, it in ipairs(res and res.result and res.result.items or {}) do got[it.message] = true end
  chk("S6 a pull answer drops the code view's own diagnostics", got["pull-keep"] and not got["pull-unused-last"]
      and not got["pull-markdown-row"] and not got["pull-e303-first"], dump(got))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- S6c: what an IPython kernel runs and a module lacks (M1 of the spec review of 2026-11-27). The reports are the ones
-- the real servers send for this code (pyright, basedpyright, pylsp's pyflakes: the probe of
-- run/w4-lsp/logs/fix-r1/probe/ipy.out), with their codes, sources and ranges: the ones about the names IPython defines
-- and about an await or async at a cell's top level are dropped, the same reports about anything else are kept.
do
  local nbI = write_nb("nb_ipy", {
    { "code", "import asyncio\n\nasync def fetch():\n    return 1" },
    { "code", "x = await fetch()\ndisplay(x)\nip = get_ipython()\nprint(In, _i3, _3)" },
    { "markdown", "await display(x) in prose" },
    { "code", "async with lock:\n    z = await fetch()\nfor i in range(2):\n    y = await fetch()" },
    { "code", "def sync_f():\n    return await fetch()\nclass K:\n    k = await fetch()\nlam = lambda: await fetch()\n"
      .. "def one(): return await fetch()" },
    { "code", "q = foo(\n    await fetch())\nr = [w async for w in agen()]\nprint(zz_undefined)" },
    { "code", 's = "\195\169\195\168"; t = await fetch()\nawait asyncio.sleep(0)' },
  })
  local buf = edit(nbI)
  settle(buf)
  vim.cmd("buffer " .. buf)
  local uri = vim.uri_from_bufnr(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  -- the position of the `nth` `word` on the row that holds `row_text` (UTF-16 characters, as a server counts)
  local function pos(row_text, word, nth)
    for i, l in ipairs(lines) do
      if l == row_text then
        local b, k = 0, 0
        repeat
          b = l:find(word, b + 1, true)
          k = k + 1
        until not b or k == (nth or 1)
        return { line = i - 1, character = vim.str_utfindex(l, "utf-16", b - 1) }, { line = i - 1,
          character = vim.str_utfindex(l, "utf-16", b - 1 + #word) }, l
      end
    end
    error("no row " .. row_text)
  end
  local function rep(row_text, word, extra, nth, to_end)
    local s, e, l = pos(row_text, word, nth)
    if to_end then e = { line = s.line, character = vim.str_utfindex(l, "utf-16") } end
    return vim.tbl_extend("force", { range = { start = s, ["end"] = e }, severity = 1 }, extra)
  end
  local AWAIT = '"await" allowed only within async function'
  local ASYNC = 'Use of "async" not allowed outside of async function'
  local sent = {
    -- the names: pyright's rule, basedpyright's second report on the same name, pyflakes' message (its range runs to
    -- the row's end)
    rep("display(x)", "display", { code = "reportUndefinedVariable", source = "Pyright", message = "drop-display" }),
    rep("ip = get_ipython()", "get_ipython", { source = "pyflakes", message = "undefined name 'get_ipython'" }, nil, true),
    rep("print(In, _i3, _3)", "In", { code = "reportUndefinedVariable", source = "basedpyright", message = "drop-In" }),
    rep("print(In, _i3, _3)", "In", { code = "reportUnknownArgumentType", source = "basedpyright", severity = 2,
      message = "drop-In-unknown" }),
    rep("print(In, _i3, _3)", "_i3", { code = "reportUndefinedVariable", source = "Pyright", message = "drop-_i3" }),
    rep("print(In, _i3, _3)", "_3", { code = "F821", source = "flake8", message = "drop-_3" }),
    -- the forms at a cell's top level: pyright's and pyflakes' reports, at the keyword
    rep("x = await fetch()", "await", { source = "Pyright", message = AWAIT }),
    rep("async with lock:", "async", { source = "Pyright", message = ASYNC }),
    rep("    z = await fetch()", "await", { source = "pyflakes", message = "'yield' outside function" }, nil, true),
    rep("    y = await fetch()", "await", { source = "basedpyright", message = AWAIT }),
    rep("    await fetch())", "await", { source = "pyflakes", message = "'yield' outside function" }, nil, true),
    rep("r = [w async for w in agen()]", "async", { source = "Pyright", message = ASYNC }),
    rep('s = "\195\169\195\168"; t = await fetch()', "await", { source = "Pyright", message = AWAIT }),
    rep("await asyncio.sleep(0)", "await", { source = "Pyright", message = AWAIT }),
    -- kept: an await inside a def, a class body and a lambda (an error in IPython too), other undefined names, a
    -- report with a code at an await, and the same report as a dropped one on a name IPython does not define
    rep("    return await fetch()", "await", { source = "Pyright", message = "keep-in-def" }),
    rep("    k = await fetch()", "await", { source = "pyflakes", message = "keep-in-class" }),
    rep("lam = lambda: await fetch()", "await", { source = "Pyright", message = "keep-in-lambda" }),
    rep("def one(): return await fetch()", "await", { source = "Pyright", message = "keep-in-one-line-def" }),
    rep("q = foo(", "foo", { code = "reportUndefinedVariable", source = "Pyright", message = "keep-foo" }),
    rep("r = [w async for w in agen()]", "agen", { code = "reportUndefinedVariable", source = "Pyright", message = "keep-agen" }),
    rep("print(zz_undefined)", "zz_undefined", { source = "pyflakes", message = "undefined name 'zz_undefined'" }, nil, true),
    rep("x = await fetch()", "await", { code = "reportGeneralTypeIssues", source = "Pyright", message = "keep-coded" }),
    rep("ip = get_ipython()", "ip", { code = "reportUnknownVariableType", source = "basedpyright", severity = 2,
      message = "keep-ip-unknown" }),
  }
  for _, name in ipairs({ "fullfake", "incfake" }) do
    local c = client_of(buf, name)
    c:request_sync("fake/publish", { uri = uri, diagnostics = sent }, 3000, buf)
    local ns = vim.lsp.diagnostic.get_namespace(c.id)
    wait_for(function()
      for _, d in ipairs(vim.diagnostic.get(buf, { namespace = ns })) do
        if d.message == "keep-in-def" then return true end
      end
      return false
    end, 3000)
    vim.wait(80)
    local got = {}
    for _, d in ipairs(vim.diagnostic.get(buf, { namespace = ns })) do got[d.message] = (got[d.message] or 0) + 1 end
    local L = "S6c " .. name .. ": "
    chk(L .. "pyright's report that display is not defined is dropped", got["drop-display"] == nil, dump(got))
    chk(L .. "pyflakes' undefined name 'get_ipython' is dropped", got["undefined name 'get_ipython'"] == nil, dump(got))
    chk(L .. "In, _i3 and _3 (the history) not defined are dropped, F821 too", got["drop-In"] == nil
        and got["drop-_i3"] == nil and got["drop-_3"] == nil, dump(got))
    chk(L .. "basedpyright's other report on In (the same name) is dropped", got["drop-In-unknown"] == nil, dump(got))
    chk(L .. "a top-level await, async with, an await in a block of the top level and one in a continued statement are dropped",
        (got[AWAIT] or 0) == 0 and (got["'yield' outside function"] or 0) == 0, dump(got))
    chk(L .. "async with and an async comprehension at the top level are dropped", (got[ASYNC] or 0) == 0, dump(got))
    chk(L .. "an await inside a def, a class body or a lambda is kept", got["keep-in-def"] == 1 and got["keep-in-class"] == 1
        and got["keep-in-lambda"] == 1, dump(got))
    chk(L .. "an await inside a def written on one row is kept", got["keep-in-one-line-def"] == 1, dump(got))
    chk(L .. "a name IPython does not define is reported", got["keep-foo"] == 1 and got["keep-agen"] == 1
        and got["undefined name 'zz_undefined'"] == 1, dump(got))
    chk(L .. "a report with a code at an await and another report about a variable are kept", got["keep-coded"] == 1
        and got["keep-ip-unknown"] == 1, dump(got))
    local n = 0
    for _, k in pairs(got) do n = n + k end
    chk(L .. "exactly the nine kept ones are stored", n == 9, dump(got))
  end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ═══ S9: the rest of the bridge's own paths ══════════════════════════════════
io.write("-- S9 bridge paths\n")
do
  local function start_foreign(name, change, buf, extra)
    local cfg = vim.tbl_extend("force", { name = name, cmd = fake_cmd(name, change), root_dir = tmp }, extra or {})
    local id = vim.lsp.start(cfg, { bufnr = buf })
    local c
    poll_for(function() c = vim.lsp.get_client_by_id(id or -1); return c and c.initialized and held(c, buf) ~= nil end, 8000)
    return c, cfg
  end
  local nbX = write_nb("nb_x", {
    { "markdown", "# x" },
    { "code", "%matplotlib inline\nxa = 1\nxb = 2" },
    { "markdown", "tail" },
  })
  local buf = edit(nbX)
  settle(buf)
  vim.cmd("buffer " .. buf)
  local uri = vim.uri_from_bufnr(buf)

  -- a client the bridge first meets at a didChange (it never saw the didOpen
  -- and no LspAttach ran): the whole code view goes out then
  local attach_acs = vim.api.nvim_get_autocmds({ event = "LspAttach", buffer = buf })
  chk("S9 the notebook has its LspAttach autocmd (precondition)", #attach_acs >= 1)
  for _, ac in ipairs(attach_acs) do vim.api.nvim_del_autocmd(ac.id) end
  local late = start_foreign("latefake", 2, buf)
  chk("S9 a client nobody bridged holds the buffer's own rows (precondition)",
      late and held(late, buf).text ~= oracle(buf, "python"))
  chk("S9 it is not bridged yet (precondition)", late and late._jnv == nil)
  if late then bridge_call("install", late) end
  set_modifiable(buf)
  local r = row_of_text(buf, "xa = 1")
  vim.api.nvim_buf_set_text(buf, r, 5, r, 6, { "5" })
  local d = late and held(late, buf)
  chk("S9 its first didChange puts the code view there", d and d.text == oracle(buf, "python"),
      d and ("%q wanted %q"):format(d.text, oracle(buf, "python")))
  -- a didChange sent without a buffer number is the code view as well
  if late then
    late:notify("textDocument/didChange", { textDocument = { uri = uri, version = vim.lsp.util.buf_versions[buf] },
      contentChanges = { { text = "junk\n" } } })
  end
  d = late and held(late, buf)
  chk("S9 a didChange sent without a buffer number carries the code view", d and d.text == oracle(buf, "python"),
      d and ("%q"):format(d.text))

  -- a server that wants no changes (sync kind None) is sent none
  local nonec = start_foreign("nonefake", 0, buf)
  local nmsgs = message_count("nonefake", "textDocument/didChange", uri)
  if nonec then bridge_call("on_attach", buf, nonec) end
  vim.api.nvim_buf_set_text(buf, r, 5, r, 6, { "6" })
  if nonec then lsp_refresh(buf) end
  held(nonec, buf)
  chk("S9 a server with sync kind None is sent no didChange", message_count("nonefake", "textDocument/didChange", uri) == nmsgs,
      message_count("nonefake", "textDocument/didChange", uri) .. " didChange")

  -- didSave on a server that wants it without the text
  do
    local caps = { textDocumentSync = { openClose = true, change = 2, save = true } }
    vim.lsp.config("savefake2", { cmd = { "python3", "-I", FAKE, "--log", tmp .. "/savefake2.log", "--caps",
      vim.json.encode(caps), "--name", "savefake2" }, filetypes = { "python" } })
    vim.lsp.enable("savefake2")
    local nbS2 = write_nb("nb_s2", { { "code", "%time s2 = 1\ns3 = 2" } })
    local bufS2 = edit(nbS2)
    settle(bufS2, { "savefake2" })
    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = bufS2, modeline = false })
    local c2 = client_of(bufS2, "savefake2")
    held(c2, bufS2)
    chk("S9 didSave without includeText is sent, without text",
        message_count("savefake2", "textDocument/didSave", vim.uri_from_bufnr(bufS2)) == 1 and (function()
          for _, rec in ipairs(log_records("savefake2")) do
            local m = rec.msg
            if rec.dir == "in" and m and m.method == "textDocument/didSave" then return m.params.text == nil end
          end
        end)())
    vim.lsp.enable("savefake2", false)
    pcall(vim.api.nvim_buf_delete, bufS2, { force = true })
    vim.cmd("buffer " .. buf)
  end

  -- a handler the config gave its client still runs, on the filtered result
  do
    local seen
    local mine = function(err, result, ctx, config)
      seen = result
      return vim.lsp.handlers["textDocument/publishDiagnostics"](err, result, ctx, config)
    end
    local handlers = { ["textDocument/publishDiagnostics"] = mine }
    local hc = start_foreign("handlerfake", 1, buf, { handlers = handlers })
    if hc then bridge_call("on_attach", buf, hc) end
    local rows = CellMode.ranges(buf)
    local function dd(row, msg)
      return { range = { start = { line = row, character = 0 }, ["end"] = { line = row, character = 1 } }, severity = 2,
               message = msg, code = "c" }
    end
    hc:request_sync("fake/publish", { uri = uri, diagnostics = { dd(rows[1].start, "md-row"), dd(rows[2].start + 1, "code-row") } }, 3000, buf)
    wait_for(function() return seen ~= nil and #seen.diagnostics >= 0 and seen.diagnostics[1] ~= nil end, 3000)
    local msgs = {}
    for _, x in ipairs(seen and seen.diagnostics or {}) do msgs[#msgs + 1] = x.message end
    chk("S9 a client's own publishDiagnostics handler runs, on the filtered diagnostics", table.concat(msgs, ",") == "code-row",
        table.concat(msgs, ","))
    chk("S9 and the handlers table the config gave is not changed", handlers["textDocument/publishDiagnostics"] == mine
        and next(handlers, "textDocument/publishDiagnostics") == nil)
  end

  -- a fault inside the bridge never breaks the client: it is logged and the
  -- message goes out as Neovim made it
  if not CV then
    chk("S9 a fault inside the bridge does not break the client", false, "no code view module")
  else
    local real = CV.text_lines
    CV.text_lines = function() error("injected fault") end
    local c = client_of(buf, "incfake")
    local before = change_count("incfake", uri)
    local ok_edit = pcall(function()
      vim.api.nvim_buf_set_text(buf, r, 5, r, 6, { "7" })
      c:request_sync("fake/state", {}, 3000, buf)
    end)
    CV.text_lines = real
    chk("S9 a fault inside the bridge does not raise out of the client", ok_edit)
    chk("S9 and the change still reached the server as Neovim made it", change_count("incfake", uri) > before)
    local logged = false
    local lf = io.open(require("jupynvim.log").path(), "r")
    if lf then
      local text = lf:read("*a"); lf:close()
      logged = text:find("lsp bridge", 1, true) ~= nil and text:find("injected fault", 1, true) ~= nil
    end
    chk("S9 and the fault is in the plugin log", logged, tostring(require("jupynvim.log").path()))
    -- the bridge recovers: the next change is the code view again
    vim.api.nvim_buf_set_text(buf, r, 5, r, 6, { "8" })
    c:request_sync("fake/state", {}, 3000, buf)
    chk("S9 and it carries on: the code view is back after the next change", held(c, buf).text ~= nil)
    lsp_refresh(buf)
    check_sync("S9 after the fault", buf, "python")
  end

  -- a kernel of another language than the file's changes the code view, at
  -- each place that says a kernel is up (M._kernel_up): the start's reply, the
  -- restart's reply and the note the backend sends when a kernel started
  -- (which the kernel API passes on)
  for _, site in ipairs({ "start_kernel", "restart_kernel", "the kernel note" }) do
    local nbL = write_nb("nb_l_" .. site:gsub("%W", "_"), { { "markdown", "intro" }, { "code", "%matplotlib inline\nla = 1\n?help" } })
    local bufL = edit(nbL)
    settle(bufL)
    vim.cmd("buffer " .. bufL)
    local nb = NB.get(bufL)
    check_sync("S9 " .. site .. ": a python notebook", bufL, "python")
    local info = { kernel_name = "julia-1.12", language = "julia", argv = { "/opt/julia/bin/julia" } }
    local fake_client = { job = 1, call = function(_, method, _, cb)
      if (method == "start_kernel" or method == "restart_kernel") and cb then cb(nil, info) end
    end }
    -- a plain start asks the client for a call that carries a check; nothing is held here
    fake_client.call_checked = function(self, method, params, cb) return self.call(self, method, params, cb) end
    local real = J._ensure_client
    nb.kernel_started = false
    J._ensure_client = function() return fake_client end
    if site == "start_kernel" then J.start_kernel(bufL)
    elseif site == "restart_kernel" then J.restart_kernel(bufL)
    else J._kernel_up(nb, info) end
    vim.wait(200)
    J._ensure_client = real
    chk("S9 " .. site .. ": the kernel that is up is a julia one (precondition)", nb.kernel_language == "julia", tostring(nb.kernel_language))
    for _, n in ipairs({ "fullfake", "incfake" }) do
      local dd = held(client_of(bufL, n), bufL)
      chk("S9 " .. site .. ", " .. n .. ": a kernel of another language changes what the server holds",
          dd and dd.text == oracle(bufL, "julia") and dd.text:find("%matplotlib inline", 1, true) ~= nil,
          dd and ("%q"):format(dd.text))
    end
    pcall(vim.api.nvim_buf_delete, bufL, { force = true })
  end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ═══ S10: notifications without a buffer number (Neovim 0.11) ═══════════════
io.write("-- S10 no buffer number\n")

-- what server client `c` holds, keyed by its own document names: fake/state
-- with hex keys, so a bridge that translates names in answers cannot touch
-- them
local function raw_docs(c, buf)
  local res = c and c:request_sync("fake/state", { hex = true }, 5000, buf)
  if not (res and res.result and res.result.documents) then return nil end
  local out = {}
  for k, v in pairs(res.result.documents) do
    out[(k:gsub("..", function(h) return string.char(tonumber(h, 16)) end))] = v
  end
  return out
end

-- every didOpen server `name` logged for `uri`, in order
local function opens_of(name, uri)
  local out = {}
  for _, r in ipairs(log_records(name)) do
    local m = r.msg
    if r.dir == "in" and m and m.method == "textDocument/didOpen" and m.params.textDocument.uri == uri then
      out[#out + 1] = m.params.textDocument
    end
  end
  return out
end

-- whether string `s` is a value or a key anywhere in `t`
local function has_string(t, s)
  if t == s then return true end
  if type(t) ~= "table" then return false end
  for k, v in pairs(t) do
    if k == s or has_string(v, s) then return true end
  end
  return false
end

-- Neovim 0.11's Client:notify(method, params) takes no buffer number, and
-- none of its callers (the didOpen, the change tracking, a reload, a
-- rename's close and open) passes one. These clients drop it before the
-- bridge sees it, on any Neovim, so the bridge's 0.11 path runs here on
-- every version.
local NOBUF = { nobuffull = 1, nobufinc = 2, nobufjl = 2 }
if BRm and BRm.install then
  local install = BRm.install
  BRm.install = function(client)
    local jnv = install(client)
    if jnv and NOBUF[client.name] and not client._spec_nobuf then
      client._spec_nobuf = true
      local bridged = client.notify
      client.notify = function(self, method, params) return bridged(self, method, params, nil) end
    end
    return jnv
  end
end

do
  -- An R notebook, so each of these clients is alone in its sync group
  -- (fullfake and incfake take python and julia): Neovim 0.11 tells only the
  -- first client of a group that a buffer was saved under another name.
  local names = { "nobuffull", "nobufinc" }
  for _, n in ipairs(names) do
    vim.lsp.config(n, { cmd = fake_cmd(n, NOBUF[n]), filetypes = { "r" } })
  end
  vim.lsp.enable(names)
  local nbN = write_nb("nb_nobuf", {
    { "markdown", "# for x in y: words" },
    { "code", "%matplotlib inline\nna = 1", outputs = { { output_type = "stream", name = "stdout", text = "OUT-N\n" } } },
    { "markdown", "middle" },
    { "code", "nb2 = na + 1" },
  }, "r")
  local buf = edit(nbN)
  settle(buf, names)
  local uri = vim.uri_from_bufnr(buf)
  for _, n in ipairs(names) do
    local c = client_of(buf, n)
    chk("S10 " .. n .. " gets no buffer number from notify (precondition)", c and c._spec_nobuf == true)
    local first = opens_of(n, uri)[1]
    chk("S10 " .. n .. ": the first didOpen on the wire carries the code view",
        first and first.text == oracle(buf, "r"), first and ("%q"):format(first.text))
    chk("S10 " .. n .. ": the bridge has a state for the notebook", c and c._jnv and c._jnv.bufs[buf] ~= nil)
  end
  check_sync("S10 open", buf, "r", names)
  vim.cmd("buffer " .. buf)
  set_modifiable(buf)
  local r = row_of_text(buf, "na = 1")
  vim.api.nvim_buf_set_text(buf, r, 5, r, 6, { "7" })
  check_sync("S10 a code edit", buf, "r", names)
  r = row_of_text(buf, "middle")
  vim.api.nvim_buf_set_text(buf, r, 0, r, 0, { "more " })
  check_sync("S10 a markdown edit", buf, "r", names)

  -- :e! (Neovim closes and reopens the document)
  local start_kernel = J.start_kernel
  J.start_kernel = function() end
  vim.bo[buf].modified = false
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local ok, err = pcall(function() vim.cmd("silent edit!"); vim.wait(1500) end)
  J.start_kernel = start_kernel
  chk("S10 :e! reloaded the buffer (precondition)", ok and vim.api.nvim_buf_get_changedtick(buf) ~= tick, tostring(err))
  check_sync("S10 after :e!", buf, "r", names)
  set_modifiable(buf)
  r = row_of_text(buf, "nb2 = na + 1")
  vim.api.nvim_buf_set_text(buf, r, 0, r, 0, { "x_" })
  check_sync("S10 after :e! then an edit", buf, "r", names)

  -- a save under another name: the old name closes, the new one opens
  local newpath = tmp .. "/nb_nobuf_renamed.ipynb"
  vim.fn.writefile(vim.fn.readfile(nbN, "b"), newpath, "b") -- the file the reopen below reads
  local olduri = uri
  vim.cmd("file " .. vim.fn.fnameescape(newpath))
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = buf, modeline = false })
  vim.wait(300)
  local newuri = vim.uri_from_bufnr(buf)
  chk("S10 the notebook has a new name (precondition)", newuri ~= olduri, newuri)
  for _, n in ipairs(names) do
    local c = client_of(buf, n)
    local docs
    poll_for(function() docs = raw_docs(c, buf); return docs and docs[newuri] ~= nil end, 3000)
    chk("S10 " .. n .. ": after a rename the old name is closed on the server", docs and docs[olduri] == nil)
    chk("S10 " .. n .. ": and the bridge's state follows the new name",
        c and c._jnv and c._jnv.bufs[buf] and c._jnv.bufs[buf].uri == newuri)
  end
  check_sync("S10 after a rename", buf, "r", names)
  set_modifiable(buf)
  r = row_of_text(buf, "x_nb2")
  vim.api.nvim_buf_set_text(buf, r, 0, r, 0, { "y_" })
  check_sync("S10 after a rename then an edit", buf, "r", names)

  -- :bdelete, and the notebook opened again
  local clients = {}
  for _, n in ipairs(names) do clients[n] = client_of(buf, n) end
  vim.cmd("bdelete! " .. buf)
  vim.wait(300)
  for _, n in ipairs(names) do
    local c = clients[n]
    local docs = raw_docs(c, bufA)
    chk("S10 " .. n .. ": a :bdelete closes the document on the server", docs and docs[newuri] == nil)
    chk("S10 " .. n .. ": and the bridge drops its state", c and c._jnv and c._jnv.bufs[buf] == nil)
  end
  local bufR = edit(newpath)
  settle(bufR, names)
  for _, n in ipairs(names) do
    local o = opens_of(n, vim.uri_from_bufnr(bufR))
    local last = o[#o]
    chk("S10 " .. n .. ": the reopen's didOpen carries the code view",
        last and last.text == oracle(bufR, "r"), last and ("%q"):format(last.text))
  end
  check_sync("S10 after :bdelete and reopen", bufR, "r", names)
  vim.cmd("buffer " .. bufR)
  set_modifiable(bufR)
  r = row_of_text(bufR, "na = 1")
  vim.api.nvim_buf_set_text(bufR, r, 0, r, 0, { "z_" })
  check_sync("S10 after the reopen then an edit", bufR, "r", names)
  vim.lsp.enable(names, false)
  for _, c in pairs(clients) do c:stop(true) end
  pcall(vim.api.nvim_buf_delete, bufR, { force = true })
  vim.cmd("buffer " .. bufA)
end

-- ═══ S11: a server that reads a document only by its extension ══════════════
io.write("-- S11 a server that reads documents by extension\n")
do
  -- LanguageServer.jl ignores a document whose file name does not end in
  -- .jl. The fakes here do the same (--exts .jl): they answer nothing and
  -- publish nothing for the notebook's own URI.
  local JLCAPS = {
    textDocumentSync = { openClose = true, change = 2, save = { includeText = true }, willSave = true },
    hoverProvider = true, definitionProvider = true, declarationProvider = true,
    referencesProvider = true, renameProvider = true, completionProvider = { resolveProvider = true },
  }
  local function jl_cmd(name, change, extra)
    local caps = vim.deepcopy(JLCAPS)
    caps.textDocumentSync.change = change
    local cmd = { "python3", "-I", FAKE, "--log", tmp .. "/" .. name .. ".log", "--caps",
                  vim.json.encode(caps), "--name", name, "--exts", ".jl" }
    if extra then vim.list_extend(cmd, extra) end
    return cmd
  end
  -- the julials config of nvim-lspconfig by its name; another name that runs
  -- the package; and one whose notify gets no buffer number (S10)
  local names = { "julials", "jlserver", "nobufjl" }
  vim.lsp.config("julials", { cmd = jl_cmd("julials", 2), filetypes = { "julia" } })
  vim.lsp.config("jlserver", { cmd = jl_cmd("jlserver", 1, { "-e", "using LanguageServer; runserver()" }), filetypes = { "julia" } })
  vim.lsp.config("nobufjl", { cmd = jl_cmd("nobufjl", 2, { "-e", "using LanguageServer; runserver()" }), filetypes = { "julia" } })
  vim.lsp.enable(names)
  -- lsp/init.lua points a `julials` config at Mason's wrapper when it finds
  -- ~/.julia/environments: none here
  local home = vim.env.HOME
  vim.env.HOME = tmp .. "/home"
  local nbL = write_nb("nb_jl", {
    { "code", "function helper(x)\n    x + 1\nend" },
    { "markdown", "## helper is used below" },
    { "code", "y = helper(2)\nERR = 3", outputs = { { output_type = "stream", name = "stdout", text = "OUT-JL\n" } } },
    { "code", "]st" },
    { "code", "z = helper(y)" },
  }, "julia")
  local buf = edit(nbL)
  vim.cmd("buffer " .. buf)
  local uri = vim.uri_from_bufnr(buf)
  local suri = uri .. ".jl"
  local function stray()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b):find("%.ipynb%.jl$") then return vim.api.nvim_buf_get_name(b) end
    end
    return nil
  end
  -- the server holds the code view under the .jl name: after a change of code at Neovim's version, after any other
  -- change at the version it had (nothing is sent for it)
  local jl_last = {}
  local function check_jl(label, b, list)
    b = b or buf
    local want = oracle(b, "julia")
    local u = vim.uri_from_bufnr(b)
    for _, n in ipairs(list or names) do
      local c = client_of(b, n)
      local docs
      poll_for(function()
        docs = raw_docs(c, b)
        local d = docs and docs[u .. ".jl"]
        return d and d.text == want
      end, 3000)
      local d = docs and docs[u .. ".jl"]
      local ver = vim.lsp.util.buf_versions[b]
      chk(label .. ": " .. n .. " holds the code view as <notebook>.ipynb.jl", d ~= nil and d.text == want,
          d and ("%q wanted %q"):format(d.text, want) or ("documents " .. dump(vim.tbl_keys(docs or {}))))
      local last = jl_last[n .. ":" .. b]
      local code = oracle_code(b, "julia")
      if last == nil or code ~= last.code then
        chk(label .. ": " .. n .. " got the change of code at a version of Neovim's", d ~= nil and type(d.version) == "number"
            and (d.version == ver or (d.version < ver and (last == nil or d.version > last.version))),
            ("%s vs %s, before %s"):format(tostring(d and d.version), tostring(ver), tostring(last and last.version)))
      else
        chk(label .. ": " .. n .. " keeps the version of its last change of code (nothing was sent)", d ~= nil
            and (d.version == last.version or (ver < last.version and d.version == ver)),
            ("%s vs %s, before %s"):format(tostring(d and d.version), tostring(ver), tostring(last.version)))
      end
      jl_last[n .. ":" .. b] = d and { code = code, version = d.version } or nil
      chk(label .. ": " .. n .. " holds nothing under the notebook's own name", docs ~= nil and docs[u] == nil)
    end
  end
  for _, n in ipairs(names) do
    wait_for(function() local c = client_of(buf, n); return c ~= nil and c.initialized end, 8000)
  end
  check_jl("S11 open")
  for _, n in ipairs(names) do
    local c = client_of(buf, n)
    local first = opens_of(n, suri)[1]
    chk("S11 " .. n .. ": the first didOpen names <notebook>.ipynb.jl and carries the code view",
        first and first.text == oracle(buf, "julia") and first.languageId == "julia", first and dump(first))
    chk("S11 " .. n .. ": is not run under Mason's wrapper (precondition)", c and c.config.cmd[1] == "python3")
  end
  -- a server that reads any name keeps the notebook's own (fullfake and
  -- incfake are on this notebook too)
  for _, n in ipairs({ "fullfake", "incfake" }) do
    local docs = raw_docs(client_of(buf, n), buf)
    chk("S11 " .. n .. " (reads any name) keeps the notebook's own URI", docs and docs[uri] ~= nil and docs[suri] == nil)
  end

  -- every change of the buffer
  set_modifiable(buf)
  local r = row_of_text(buf, "y = helper(2)")
  vim.api.nvim_buf_set_text(buf, r, 12, r, 12, { "0" })
  check_jl("S11 a code edit")
  r = row_of_text(buf, "## helper is used below")
  vim.api.nvim_buf_set_text(buf, r, 0, r, 0, { "for x in y: " })
  check_jl("S11 a markdown edit")
  local nL = NB.get(buf)
  nL.cells[5].outputs = { { output_type = "stream", name = "stdout", text = "RUN-ROW-1\nRUN-ROW-2\n" } }
  J._apply_output_sync(nL, { [nL.cells[5].id] = true })
  vim.wait(80)
  check_jl("S11 output rows written")

  -- answers name the notebook, never <notebook>.ipynb.jl
  local hr = row_of_text(buf, "y = helper(20)")
  local pos = { line = hr, character = 5 }
  local function ask(method, extra)
    local p = vim.tbl_extend("force", { textDocument = { uri = uri }, position = pos }, extra or {})
    return vim.lsp.buf_request_sync(buf, method, p, 3000) or {}
  end
  local hov = ask("textDocument/hover")
  for _, n in ipairs(names) do
    local c = client_of(buf, n)
    local res = c and hov[c.id] and hov[c.id].result
    local v = res and res.contents and res.contents.value or ""
    chk("S11 " .. n .. ": hover on a name from an earlier cell answers", v:find("`helper` defined on row 0", 1, true) ~= nil, dump(res))
    chk("S11 " .. n .. ": the hover's text names the notebook (URI and file path)", v:find(uri, 1, true) ~= nil
        and v:find("(file " .. vim.uri_to_fname(uri) .. ")", 1, true) ~= nil and not v:find(".ipynb.jl", 1, true), v)
  end
  local def, decl, refs = ask("textDocument/definition"), ask("textDocument/declaration"),
    ask("textDocument/references", { context = { includeDeclaration = true } })
  for _, n in ipairs(names) do
    local id = client_of(buf, n).id
    local d = def[id] and def[id].result
    chk("S11 " .. n .. ": definition is c1's row in the notebook", d and d[1] and d[1].uri == uri and d[1].range.start.line == 0, dump(d))
    local dl = decl[id] and decl[id].result
    chk("S11 " .. n .. ": a LocationLink's targetUri is the notebook", dl and dl[1] and dl[1].targetUri == uri, dump(dl))
    local rf = refs[id] and refs[id].result or {}
    local rows, all_nb = {}, #rf > 0
    for _, loc in ipairs(rf) do
      rows[loc.range.start.line] = true
      if loc.uri ~= uri then all_nb = false end
    end
    chk("S11 " .. n .. ": references are in the notebook, in every cell that uses the name",
        all_nb and rows[0] and rows[hr] and rows[row_of_text(buf, "z = helper(y)")], dump(rf))
  end
  -- go to definition, the way a user does it
  local items
  vim.api.nvim_win_set_cursor(0, { hr + 1, 5 })
  vim.lsp.buf.definition({ on_list = function(o) items = o.items end })
  wait_for(function() return items ~= nil end, 3000)
  local to_nb = items ~= nil and #items > 0
  for _, it in ipairs(items or {}) do
    if (it.filename or vim.api.nvim_buf_get_name(it.bufnr or -1)) ~= vim.api.nvim_buf_get_name(buf) then to_nb = false end
  end
  chk("S11 go to definition lands in the notebook", to_nb, dump(items))
  -- the handler sees the params Neovim made (the notebook's URI)
  local seen
  client_of(buf, "julials"):request("textDocument/hover", { textDocument = { uri = uri }, position = pos },
    function(_, _, ctx) seen = ctx and ctx.params and ctx.params.textDocument.uri end, buf)
  wait_for(function() return seen ~= nil end, 3000)
  chk("S11 a handler's ctx.params names the notebook", seen == uri, tostring(seen))

  -- diagnostics the server publishes for <notebook>.ipynb.jl land on the notebook
  for _, n in ipairs(names) do
    local c = client_of(buf, n)
    local ns = vim.lsp.diagnostic.get_namespace(c.id)
    local got
    wait_for(function()
      got = vim.diagnostic.get(buf, { namespace = ns })
      return #got > 0
    end, 3000)
    local d = got and got[1]
    chk("S11 " .. n .. ": its diagnostic lands on the notebook's row", d and d.lnum == row_of_text(buf, "ERR = 3"), dump(got))
    local rel = d and d.user_data and d.user_data.lsp and d.user_data.lsp.relatedInformation
    chk("S11 " .. n .. ": its relatedInformation names the notebook", rel and rel[1] and rel[1].location.uri == uri, dump(rel))
  end
  chk("S11 no buffer named <notebook>.ipynb.jl was made", stray() == nil, tostring(stray()))

  -- completion, and a resolve that gets the item's data back as the server made it
  local jc = client_of(buf, "julials")
  local comp = jc:request_sync("textDocument/completion", { textDocument = { uri = uri }, position = pos }, 3000, buf)
  local items_c = comp and comp.result and comp.result.items or {}
  local item = items_c[1]
  chk("S11 completion offers the names of every cell", #items_c >= 2, dump(comp))
  chk("S11 a completion item's data names the notebook (a whole URI)", item and item.data and item.data.uri == uri, dump(item))
  chk("S11 and text inside data is left as the server made it", item and item.data and item.data.note == "from " .. suri, dump(item))
  if item then jc:request_sync("completionItem/resolve", item, 3000, buf) end
  local resolved
  for _, rec in ipairs(log_records("julials")) do
    if rec.dir == "in" and rec.msg and rec.msg.method == "completionItem/resolve" then resolved = rec.msg.params end
  end
  chk("S11 the resolve reaches the server with the data it made", resolved and resolved.data
      and resolved.data.uri == suri and resolved.data.note == "from " .. suri, dump(resolved))
  -- a request that names the notebook anywhere in its params
  jc:request_sync("workspace/executeCommand", { command = "fake.cmd", arguments = { uri, { target = uri } } }, 3000, buf)
  local exec
  for _, rec in ipairs(log_records("julials")) do
    if rec.dir == "in" and rec.msg and rec.msg.method == "workspace/executeCommand" then exec = rec.msg.params end
  end
  chk("S11 a request's nested URIs reach the server as <notebook>.ipynb.jl",
      exec and exec.arguments[1] == suri and exec.arguments[2].target == suri, dump(exec))
  -- nothing the server got names the notebook's own URI
  local leaked
  for _, n in ipairs(names) do
    for _, rec in ipairs(log_records(n)) do
      if rec.dir == "in" and rec.msg and has_string(rec.msg, uri) then leaked = n .. " " .. dump(rec.msg):sub(1, 160) end
    end
  end
  chk("S11 no message to these servers names the notebook's own URI", leaked == nil, tostring(leaked))

  -- rename: both forms of a WorkspaceEdit apply to the notebook
  vim.api.nvim_win_set_cursor(0, { hr + 1, 5 })
  set_modifiable(buf)
  vim.lsp.buf.rename("helper2", { name = "julials" })
  wait_for(function() return row_of_text(buf, "function helper2(x)") ~= nil end, 3000)
  chk("S11 rename (changes) edits every cell of the notebook", row_of_text(buf, "function helper2(x)") ~= nil
      and row_of_text(buf, "y = helper2(20)") ~= nil and row_of_text(buf, "z = helper2(y)") ~= nil,
      table.concat(vim.api.nvim_buf_get_lines(buf, 0, 12, false), " | "))
  check_jl("S11 after a rename")
  vim.api.nvim_win_set_cursor(0, { (row_of_text(buf, "y = helper2(20)") or 0) + 1, 5 })
  set_modifiable(buf)
  vim.lsp.buf.rename("dc_helper", { name = "julials" })
  wait_for(function() return row_of_text(buf, "function dc_helper(x)") ~= nil end, 3000)
  chk("S11 rename (documentChanges, versioned) edits the notebook", row_of_text(buf, "function dc_helper(x)") ~= nil
      and row_of_text(buf, "z = dc_helper(y)") ~= nil,
      table.concat(vim.api.nvim_buf_get_lines(buf, 0, 12, false), " | "))
  chk("S11 no buffer named <notebook>.ipynb.jl after the edits", stray() == nil, tostring(stray()))
  -- an edit the server asks for (workspace/applyEdit)
  set_modifiable(buf)
  jc:request_sync("fake/applyedit", { uri = uri, text = "#= applied =# " }, 3000, buf)
  wait_for(function() return (vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""):find("#= applied =#", 1, true) ~= nil end, 3000)
  chk("S11 an edit the server sends applies to the notebook",
      (vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""):find("^#= applied =# function dc_helper") ~= nil,
      vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1])
  check_jl("S11 after the server's edit")

  -- a cell type change with no text change reaches the server's document
  vim.api.nvim_win_set_cursor(0, { CellMode.ranges(buf)[5].start + 1, 0 })
  J.set_cell_type(buf, "markdown")
  vim.wait(150)
  chk("S11 the last cell is markdown now (precondition)", NB.get(buf).cells[5].cell_type == "markdown")
  check_jl("S11 after a cell type change")

  -- a save carries the code view under the server's name (willSave first)
  vim.api.nvim_exec_autocmds("BufWritePre", { buffer = buf, modeline = false })
  -- willSave is a notification: the server logs it when it reads it, which a slow machine does after the
  -- autocmd has returned. A request after it is answered once the server has read (and logged) it.
  held(jc, buf)
  local will
  for _, rec in ipairs(log_records("julials")) do
    if rec.dir == "in" and rec.msg and rec.msg.method == "textDocument/willSave" then will = rec.msg.params end
  end
  chk("S11 willSave names <notebook>.ipynb.jl", will and will.textDocument.uri == suri, dump(will))
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = buf, modeline = false })
  for _, n in ipairs(names) do
    local c = client_of(buf, n)
    local saved
    poll_for(function()
      local docs = raw_docs(c, buf)
      saved = docs and docs[suri] and docs[suri].saved
      return saved ~= nil and saved ~= vim.NIL
    end, 3000)
    chk("S11 " .. n .. ": didSave names <notebook>.ipynb.jl and carries the code view", saved == oracle(buf, "julia"), tostring(saved))
  end

  -- :e!
  local start_kernel = J.start_kernel
  J.start_kernel = function() end
  vim.bo[buf].modified = false
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  pcall(function() vim.cmd("silent edit!"); vim.wait(1500) end)
  J.start_kernel = start_kernel
  chk("S11 :e! reloaded the buffer (precondition)", vim.api.nvim_buf_get_changedtick(buf) ~= tick)
  check_jl("S11 after :e!")

  -- a foreign client (somebody else started it, after the open)
  local fid = vim.lsp.start({ name = "jlforeign", cmd = jl_cmd("jlforeign", 2, { "-e", "using LanguageServer" }), root_dir = tmp }, { bufnr = buf })
  local fc
  poll_for(function()
    fc = vim.lsp.get_client_by_id(fid or -1)
    local docs = fc and fc.initialized and raw_docs(fc, buf)
    return docs and docs[suri] ~= nil
  end, 8000)
  local fdocs = raw_docs(fc, buf)
  chk("S11 a foreign client is shown the code view as <notebook>.ipynb.jl", fdocs and fdocs[suri]
      and fdocs[suri].text == oracle(buf, "julia"), dump(fdocs))
  chk("S11 and the buffer's own document is closed on it", fdocs and fdocs[uri] == nil)
  set_modifiable(buf)
  r = row_of_text(buf, "z = helper(y)") -- :e! read the file again
  vim.api.nvim_buf_set_text(buf, r, 0, r, 0, { "w_" })
  check_jl("S11 a foreign client after an edit", buf, { "julials", "jlforeign" })
  local fhov = fc and fc:request_sync("textDocument/hover", { textDocument = { uri = uri }, position = { line = r, character = 8 } }, 3000, buf)
  chk("S11 the foreign client answers about a name from an earlier cell",
      fhov and fhov.result and fhov.result.contents.value:find("defined on row", 1, true) ~= nil, dump(fhov))

  -- :bdelete closes the server's document; a reopen opens it again
  local keep = {}
  for _, n in ipairs(names) do keep[n] = client_of(buf, n) end
  keep.jlforeign = fc
  vim.cmd("bdelete! " .. buf)
  vim.wait(400)
  for n, c in pairs(keep) do
    local docs = raw_docs(c, bufA)
    chk("S11 " .. n .. ": :bdelete closes <notebook>.ipynb.jl on the server", docs and docs[suri] == nil, dump(docs and vim.tbl_keys(docs)))
  end
  chk("S11 no buffer named <notebook>.ipynb.jl after the close", stray() == nil, tostring(stray()))
  local bufR = edit(nbL)
  for _, n in ipairs(names) do
    wait_for(function() local c = client_of(bufR, n); return c ~= nil and c.initialized end, 8000)
  end
  check_jl("S11 after :bdelete and reopen", bufR)
  vim.cmd("buffer " .. bufR)
  set_modifiable(bufR)
  r = row_of_text(bufR, "z = helper(y)")
  vim.api.nvim_buf_set_text(bufR, r, 0, r, 0, { "v_" })
  check_jl("S11 after the reopen then an edit", bufR)
  pcall(vim.api.nvim_buf_delete, bufR, { force = true })

  -- a client the bridge first meets at a didChange (no LspAttach ran): it
  -- holds the buffer's own rows under the notebook's URI, so that document
  -- closes and the code view opens under the .jl name
  local nbLate = write_nb("nb_jl_late", { { "markdown", "# late" }, { "code", "late_x = 1\nlate_y = late_x" } }, "julia")
  local bufLate = edit(nbLate)
  vim.cmd("buffer " .. bufLate)
  local uLate = vim.uri_from_bufnr(bufLate)
  for _, ac in ipairs(vim.api.nvim_get_autocmds({ event = "LspAttach", buffer = bufLate })) do vim.api.nvim_del_autocmd(ac.id) end
  local lid = vim.lsp.start({ name = "jllate", cmd = jl_cmd("jllate", 2, { "-e", "using LanguageServer" }), root_dir = tmp }, { bufnr = bufLate })
  local lc
  poll_for(function()
    lc = vim.lsp.get_client_by_id(lid or -1)
    local docs = lc and lc.initialized and raw_docs(lc, bufLate)
    return docs and docs[uLate] ~= nil
  end, 8000)
  chk("S11 a late client is not bridged yet and holds the buffer's own rows (precondition)",
      lc and lc._jnv == nil and raw_docs(lc, bufLate)[uLate] ~= nil)
  if lc then bridge_call("install", lc) end
  set_modifiable(bufLate)
  r = row_of_text(bufLate, "late_x = 1")
  vim.api.nvim_buf_set_text(bufLate, r, 9, r, 10, { "2" })
  check_jl("S11 a late client's first didChange", bufLate, { "jllate" })
  set_modifiable(bufLate)
  vim.api.nvim_buf_set_text(bufLate, r, 0, r, 0, { "q_" })
  check_jl("S11 a late client after another edit", bufLate, { "jllate" })
  if lc then lc:stop(true) end
  pcall(vim.api.nvim_buf_delete, bufLate, { force = true })

  vim.env.HOME = home
  vim.lsp.enable(names, false)
  for _, c in pairs(keep) do c:stop(true) end
  vim.cmd("buffer " .. bufA)
end

-- ═══ S8: the diagnostic filter at show time ══════════════════════════════════
-- notebook/diag.lua hides what Neovim is about to show outside the code cells
-- (what a notebook-mode server maps onto a markdown row, a stale diagnostic
-- after a type change). It reads the layout the text sync uses and never
-- rebuilds the document with nb:to_lines() per show.
io.write("-- S8 diag filter\n")
do
  local nbG = write_nb("nb_g", {
    { "code", "g1 = 1" },
    { "markdown", "prose" },
    { "code", "g3 = 3", outputs = { { output_type = "stream", name = "stdout", text = "out\n" } } },
  })
  local buf = edit(nbG)
  settle(buf)
  vim.cmd("buffer " .. buf)
  local nb = NB.get(buf)
  local rows = CellMode.ranges(buf)
  local ns = vim.api.nvim_create_namespace("jnv-spec-diag")
  local function d(row, msg)
    return { lnum = row, col = 0, end_lnum = row, end_col = 1, severity = 2, message = msg, source = "spec" }
  end
  local cls = getmetatable(nb).__index
  local orig_to_lines, calls = cls.to_lines, 0
  cls.to_lines = function(...) calls = calls + 1; return orig_to_lines(...) end
  local n0 = #shown
  vim.diagnostic.set(ns, buf, {
    d(rows[1].start, "code-1"), d(rows[2].start, "markdown"), d(rows[3].start, "code-3"),
    d(rows[3].out_sep, "out-marker"), d(rows[3].out_sep + 1, "out-row"), d(rows[2].stop, "sep-row"),
  })
  cls.to_lines = orig_to_lines
  local last
  for i = #shown, n0 + 1, -1 do if shown[i].bufnr == buf then last = shown[i]; break end end
  local msgs = {}
  for _, x in ipairs(last and last.diags or {}) do msgs[#msgs + 1] = x.message end
  table.sort(msgs)
  chk("S8 only the diagnostics on code rows are shown", table.concat(msgs, ",") == "code-1,code-3", table.concat(msgs, ","))
  chk("S8 the filter never rebuilds the document (no nb:to_lines per show)", calls == 0, calls .. " calls")
  vim.diagnostic.reset(ns, buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- ═══ F18: a text-mode server holds the code as of its last change, and every row between it and the notebook
-- goes through the layout it holds ═══════════════════════════════════════════
--
-- The fake servers answer after 300 ms (--answer-delay) on the text they hold when the request is read, and every
-- answer names the row of `# MARK` in that text (--rows); outputs arrive in the notebook's first cell while the
-- answer is on its way (O.arrive_now), so the rows the answer names are not the rows of the buffer any more. Every
-- check runs on a notebook that gets outputs and on a control that gets none.
--   X1  rename (changes), edit and command mode: every `a` renamed, no row added (p3's fault)
--   X1w a server that answers like pylsp (one edit that replaces the whole document, in the layout it holds)
--   X1b rename_more's own requests (the server's rename leaves the notebook out), outputs arriving while they are out
--   X1c rename_more when a notebook's layout moves between two of its answers (answered by hand)
--   X2  every method of F18's list: the handler gets the row of `# MARK` now, the server was asked its own row
--   X2b a cross answer naming the notebook, to a request about mod.py of the same client
--   X3  publishDiagnostics: the list published is handed to Neovim again on the rows now when outputs arrive (what
--       Neovim stores, a quickfix list, a toggle), a push with the version of an earlier text
--   X3b a pull answered `unchanged` after outputs moved the rows
--   X4  the server's text after outputs arrive (unchanged, nothing sent, its version kept), after a code edit, didSave
--   X5  workspace/applyEdit and window/showDocument
--   X6  semantic tokens: full, delta (full data to Neovim), range, and Neovim's own highlights
--   X7  the R twin and a Julia notebook
--   X7b a client attached after outputs were drawn (the late attach, and the re-open of a client shown <notebook>.ipynb.jl)
--   X8  (in S2) the rule's own checks for the output steps
--   X9  a code edit made while a cell prints every 50 ms reaches a server that checks a quiet document, from the open
--       and after a change, and its diagnostic stays on its row while the cell goes on printing
--   Y3v0 an edit of a server still at the version of the open (0) after a code edit: refused
io.write("-- F18 held code, mapped rows\n")
do
  local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
  local CM = CellMode
  local notes = {}
  local notify0 = vim.notify
  vim.notify = function(msg) notes[#notes + 1] = tostring(msg) end

  local function f18_caps(change, tokens)
    local caps = {
      textDocumentSync = { openClose = true, change = change, save = { includeText = true } },
      renameProvider = true, referencesProvider = true, definitionProvider = true,
    }
    if tokens then
      caps.semanticTokensProvider = { legend = { tokenTypes = { "variable" }, tokenModifiers = {} },
                                      full = { delta = true }, range = true }
    end
    return caps
  end
  local function f18_cmd(name, change, extra, tokens)
    local cmd = { "python3", "-I", FAKE, "--log", tmp .. "/" .. name .. ".log", "--caps",
                  vim.json.encode(f18_caps(change, tokens)), "--name", name, "--answer-delay", "300", "--edits", "--rows" }
    if extra then vim.list_extend(cmd, extra) end
    return cmd
  end
  vim.lsp.config("rowsinc", { cmd = f18_cmd("rowsinc", 2), filetypes = { "python" } })
  vim.lsp.config("rowsfull", { cmd = f18_cmd("rowsfull", 1), filetypes = { "python" } })
  vim.lsp.config("rowsplain", { cmd = f18_cmd("rowsplain", 2, { "--rows-plain" }), filetypes = { "python" } })
  vim.lsp.config("rowstok", { cmd = f18_cmd("rowstok", 2, nil, true), filetypes = { "python" } })
  local ALL = { "rowsinc", "rowsfull", "rowsplain" }
  vim.lsp.enable(ALL)

  local LINES3 = "one\ntwo\nthree\n"
  local function f18_path(tag)
    return write_nb("f18_" .. tag, {
      { "code", "a = 1\nprint(a)", id = "c1",
        outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2\n# MARK", id = "c3" },
      { "markdown", "tail", id = "c4" },
    })
  end
  -- the notebook open with its clients settled; `mode` "edit" or "command"
  local function f18_open(tag, mode, names)
    local buf = edit(f18_path(tag))
    vim.cmd("buffer " .. buf)
    settle(buf, names or ALL)
    if mode == "edit" then CM.enter_edit(buf) end
    return buf
  end
  local function f18_close(buf)
    vim.cmd("buffer " .. bufA)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  local function lines_of(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end
  -- the code of `buf` changed and changed back (a space put at the end of its first code row and taken away), and
  -- every server of `names` sent both changes: each then holds the code as before, at Neovim's version (above 0)
  local function change_code_once(buf, names)
    local lay = CV.layout(buf)
    local r = lay.code[1].start
    local modifiable = vim.bo[buf].modifiable
    vim.bo[buf].modifiable = true
    local len = #vim.api.nvim_buf_get_lines(buf, r, r + 1, false)[1]
    vim.api.nvim_buf_set_text(buf, r, len, r, len, { " " })
    for _, n in ipairs(names) do held(client_of(buf, n), buf) end
    vim.api.nvim_buf_set_text(buf, r, len, r, len + 1, { "" })
    vim.bo[buf].modifiable = modifiable
    for _, n in ipairs(names) do
      local c = client_of(buf, n)
      poll_for(function()
        local d = held(c, buf)
        return d ~= nil and d.version == vim.lsp.util.buf_versions[buf]
      end, 3000)
    end
  end
  local function buf_row(buf, text, nth)
    local n = 0
    for i, l in ipairs(lines_of(buf)) do
      if l == text then
        n = n + 1
        if n == (nth or 1) then return i - 1 end
      end
    end
  end
  local function mark_buf(buf) return buf_row(buf, "# MARK") end
  local function server_text(c, buf)
    local d = held(c, buf)
    return d and d.text
  end
  local function mark_server(c, buf)
    local t = server_text(c, buf)
    if not t then return nil end
    for i, l in ipairs(vim.split(t, "\n", { plain = true })) do
      if l == "# MARK" then return i - 1 end
    end
  end
  -- every row a table names: the numbers under line, startLine and endLine (not inside `data` or a command's
  -- `arguments`, which are the server's own)
  local function rows_of(t, out)
    out = out or {}
    if type(t) ~= "table" then return out end
    for k, v in pairs(t) do
      if k ~= "data" and k ~= "arguments" then
        if (k == "line" or k == "startLine" or k == "endLine") and type(v) == "number" then out[#out + 1] = v
        elseif type(v) == "table" then rows_of(v, out) end
      end
    end
    return out
  end
  local function same_rows(rows, want)
    if #rows == 0 then return false end
    for _, r in ipairs(rows) do if r ~= want then return false end end
    return true
  end
  -- the params the server logged for the last `method` after record `since`
  local function logged_params(name, method, since)
    local last
    local recs = log_records(name)
    for i = since + 1, #recs do
      local r = recs[i]
      if r.dir == "in" and r.msg and r.msg.method == method then last = r.msg.params end
    end
    return last
  end
  -- ask `method` of client `c` about `buf`; `arrive` outputs arrive in cell 1 while the answer is on its way
  local arrivals = 0
  local function ask(c, buf, method, params, arrive)
    local got
    local since = #log_records(c.name)
    local ok = c:request(method, params, function(err, result, ctx) got = { err = err, result = result, ctx = ctx } end, buf)
    if not ok then return nil, since end
    if arrive then
      arrivals = arrivals + 1
      O.arrive_now(buf, 1, ("x\n"):rep(arrivals + 2))
    end
    wait_for(function() return got ~= nil end, 6000)
    return got, since
  end
  local function R(r) return { start = { line = r, character = 0 }, ["end"] = { line = r, character = 6 } } end
  local function P(r, c) return { line = r, character = c or 2 } end
  local function item(u, r)
    return { name = "mark", kind = 12, uri = u, range = R(r), selectionRange = R(r), data = { uri = u } }
  end
  local XM = {
    { "textDocument/definition", function(u, r) return { textDocument = { uri = u }, position = P(r) } end },
    { "textDocument/declaration", function(u, r) return { textDocument = { uri = u }, position = P(r) } end },
    { "textDocument/typeDefinition", function(u, r) return { textDocument = { uri = u }, position = P(r) } end },
    { "textDocument/implementation", function(u, r) return { textDocument = { uri = u }, position = P(r) } end },
    { "textDocument/references", function(u, r)
      return { textDocument = { uri = u }, position = P(r), context = { includeDeclaration = true } } end },
    { "textDocument/rename", function(u, r) return { textDocument = { uri = u }, position = P(r, 3), newName = "Renamed" } end },
    { "textDocument/prepareRename", function(u, r) return { textDocument = { uri = u }, position = P(r, 3) } end },
    { "textDocument/formatting", function(u) return { textDocument = { uri = u }, options = { tabSize = 4, insertSpaces = true } } end },
    { "textDocument/rangeFormatting", function(u, r)
      return { textDocument = { uri = u }, range = R(r), options = { tabSize = 4, insertSpaces = true } } end },
    { "textDocument/rangesFormatting", function(u, r)
      return { textDocument = { uri = u }, ranges = { R(r) }, options = { tabSize = 4, insertSpaces = true } } end },
    { "textDocument/onTypeFormatting", function(u, r)
      return { textDocument = { uri = u }, position = P(r), ch = ":", options = { tabSize = 4, insertSpaces = true } } end },
    { "textDocument/codeAction", function(u, r)
      return { textDocument = { uri = u }, range = R(r), context = { diagnostics = { { range = R(r), message = "m", source = "x" } } } } end },
    { "codeAction/resolve", function(u, r)
      return { title = "fake: rows", data = { uri = u }, diagnostics = { { range = R(r), message = "m" } },
               edit = { changes = { [u] = { { range = R(r), newText = "x" } } } } } end },
    { "textDocument/completion", function(u, r) return { textDocument = { uri = u }, position = P(r) } end },
    { "completionItem/resolve", function(u, r)
      return { label = "m_range", data = { uri = u }, textEdit = { range = R(r), newText = "m" },
               additionalTextEdits = { { range = R(r), newText = "x" } } } end },
    { "textDocument/hover", function(u, r) return { textDocument = { uri = u }, position = P(r) } end },
    { "textDocument/documentHighlight", function(u, r) return { textDocument = { uri = u }, position = P(r) } end },
    { "workspaceSymbol/resolve", function(u, r)
      return { name = "mark", kind = 12, location = { uri = u, range = R(r) }, data = { uri = u } } end },
    { "textDocument/documentSymbol", function(u) return { textDocument = { uri = u } } end },
    { "workspace/symbol", function() return { query = "mark" } end },
    { "textDocument/foldingRange", function(u) return { textDocument = { uri = u } } end },
    { "textDocument/selectionRange", function(u, r) return { textDocument = { uri = u }, positions = { P(r) } } end },
    { "textDocument/documentLink", function(u) return { textDocument = { uri = u } } end },
    { "documentLink/resolve", function(u, r) return { range = R(r), target = "file:///x", data = { uri = u } } end },
    { "textDocument/documentColor", function(u) return { textDocument = { uri = u } } end },
    { "textDocument/colorPresentation", function(u, r)
      return { textDocument = { uri = u }, color = { red = 1, green = 0, blue = 0, alpha = 1 }, range = R(r) } end },
    { "textDocument/inlayHint", function(u, r) return { textDocument = { uri = u }, range = R(r) } end },
    { "inlayHint/resolve", function(u, r)
      return { position = P(r, 3), label = { { value = "h", location = { uri = u, range = R(r) } } },
               textEdits = { { range = R(r), newText = "x" } }, data = { uri = u } } end },
    { "textDocument/codeLens", function(u) return { textDocument = { uri = u } } end },
    { "codeLens/resolve", function(u, r) return { range = R(r), data = { uri = u } } end },
    { "textDocument/linkedEditingRange", function(u, r) return { textDocument = { uri = u }, position = P(r) } end },
    { "textDocument/prepareCallHierarchy", function(u, r) return { textDocument = { uri = u }, position = P(r) } end },
    { "callHierarchy/incomingCalls", function(u, r) return { item = item(u, r) } end },
    { "callHierarchy/outgoingCalls", function(u, r) return { item = item(u, r) } end },
    { "textDocument/prepareTypeHierarchy", function(u, r) return { textDocument = { uri = u }, position = P(r) } end },
    { "typeHierarchy/supertypes", function(u, r) return { item = item(u, r) } end },
    { "typeHierarchy/subtypes", function(u, r) return { item = item(u, r) } end },
  }
  -- the pull, asked of a client started with vim.lsp.start (it keeps the capability to pull; the ones jupynvim starts
  -- are not told, and their pull is answered nil)
  local PULL = { "textDocument/diagnostic", function(u) return { textDocument = { uri = u } } end }
  local pull_caps = vim.tbl_deep_extend("force", vim.lsp.protocol.make_client_capabilities(),
    { textDocument = { diagnostic = { dynamicRegistration = false } } })

  -- ═══ X2: every method of the answer list ═══
  io.write("-- X2 every method\n")
  local TEXT_FORMAT = { ["textDocument/formatting"] = true, ["textDocument/rangeFormatting"] = true, ["textDocument/rangesFormatting"] = true }
  -- one request of `m` ({ method, params }) to client `c` about `buf`, with outputs arriving while it is out or not
  local function x2_one(c, buf, m, arrive, variant)
    local method, mk = m[1], m[2]
    local u = vim.uri_from_bufnr(buf)
    local r = mark_buf(buf)
    local rs = mark_server(c, buf)
    local got, since = ask(c, buf, method, mk(u, r), arrive)
    local label = ("X2 %s [%s]"):format(method, variant)
    local now = mark_buf(buf)
    chk(label .. ": answered", got ~= nil and got.err == nil and got.result ~= nil, dump(got))
    if got and got.result ~= nil then
      local rows = rows_of(got.result)
      if TEXT_FORMAT[method] then
        -- (a text-mode server's formatting is placed by lsp/textformat.lua: its edit is the edit of whole rows, here the
        -- row of # MARK, from its start to the start of the next row)
        local lo, hi = math.huge, -1
        for _, r in ipairs(rows) do lo, hi = math.min(lo, r), math.max(hi, r) end
        chk(label .. ": the handler's edit replaces the row of # MARK now (" .. tostring(now) .. ")", lo == now and hi <= now + 1,
            dump(rows) .. " " .. dump(got.result))
      else
        chk(label .. ": the handler's rows are the row of # MARK now (" .. tostring(now) .. ")", same_rows(rows, now),
            dump(rows) .. " " .. dump(got.result))
      end
      -- (what the handler is given about the request is what Neovim asked, its rows moved to where they are now when
      -- only the plugin drew meanwhile (F19); an item sent back to a resolve request is as Neovim made it)
      local ctx_rows = rows_of(got.ctx and got.ctx.params or {})
      local about_doc = type(mk(u, r).textDocument) == "table"
      local want_row = about_doc and now or r
      chk(label .. ": ctx.params are the params Neovim made" .. (about_doc and ", on the rows now" or ""),
          #ctx_rows == 0 or same_rows(ctx_rows, want_row), dump(ctx_rows) .. " vs " .. want_row)
    end
    if TEXT_FORMAT[method] then
      local sentf = logged_params(c.name, method, since)
      local fu = type(sentf) == "table" and type(sentf.textDocument) == "table" and sentf.textDocument.uri or nil
      chk(label .. ": the server was asked about a format document of the notebook, not the notebook",
          type(fu) == "string" and fu ~= u and fu:sub(1, #u) == u and fu:find(".jnvfmt-", #u, true) ~= nil, tostring(fu) .. " vs " .. u)
    end
    if #rows_of(mk(u, r)) > 0 then
      local sent = logged_params(c.name, method, since)
      local srows = rows_of(sent or {})
      -- (a text-mode server's formatting is asked about a format document made when the request is sent, from the rows
      -- then: its row of # MARK is `r`, the row the notebook had when the request was made)
      local want_rs = TEXT_FORMAT[method] and r or rs
      chk(label .. ": the server was asked its own row of # MARK (" .. tostring(want_rs) .. ")",
          sent ~= nil and same_rows(srows, want_rs), dump(srows))
    end
  end
  for _, variant in ipairs({ "outputs arrive", "control: no outputs" }) do
    local arrive = variant == "outputs arrive"
    local buf = f18_open("x2" .. (arrive and "a" or "c"), "command")
    local c = client_of(buf, "rowsinc")
    local rows0 = vim.api.nvim_buf_line_count(buf)
    for _, m in ipairs(XM) do x2_one(c, buf, m, arrive, variant) end
    local id = vim.lsp.start({ name = "rowspull", cmd = f18_cmd("rowspull", 2), root_dir = tmp, capabilities = pull_caps },
      { bufnr = buf })
    local pc
    poll_for(function() pc = vim.lsp.get_client_by_id(id or -1); return pc and pc.initialized and held(pc, buf) ~= nil end, 8000)
    chk("X2 the client that pulls is bridged and announces the pull (precondition)", pc ~= nil and pc._jnv ~= nil
        and pc.capabilities.textDocument.diagnostic ~= nil)
    if pc then x2_one(pc, buf, PULL, arrive, variant) end
    if arrive then
      chk("X2 the outputs really added rows (precondition)", vim.api.nvim_buf_line_count(buf) > rows0 + #XM - 1,
          ("%d rows, %d before"):format(vim.api.nvim_buf_line_count(buf), rows0))
    else
      chk("X2 the control added no row (precondition)", vim.api.nvim_buf_line_count(buf) == rows0)
    end
    if pc then pc:stop(true) end
    f18_close(buf)
  end
  -- a Location list (definition, declaration, typeDefinition, implementation) when the client's linkSupport is not met
  do
    local buf = f18_open("x2p", "command")
    local c = client_of(buf, "rowsplain")
    local u = vim.uri_from_bufnr(buf)
    for _, method in ipairs({ "textDocument/definition", "textDocument/declaration", "textDocument/typeDefinition",
                              "textDocument/implementation" }) do
      local got = ask(c, buf, method, { textDocument = { uri = u }, position = P(mark_buf(buf)) }, true)
      local res = got and got.result
      chk("X2 " .. method .. " as a Location list: the row of # MARK now",
          res ~= nil and res[1] ~= nil and res[1].uri == u and res[1].range ~= nil and same_rows(rows_of(res), mark_buf(buf)),
          dump(res))
    end
    f18_close(buf)
  end

  -- ═══ X1: a rename while outputs arrive ═══
  io.write("-- X1 rename\n")
  for _, mode in ipairs({ "command", "edit" }) do
    for _, arrive in ipairs({ true, false }) do
      local tag = ("%s, %s"):format(mode, arrive and "outputs arrive" or "control")
      local buf = f18_open("x1" .. mode:sub(1, 1) .. (arrive and "a" or "c"), mode)
      local c = client_of(buf, "rowsinc")
      local before = lines_of(buf)
      local crow = buf_row(buf, "c = a * 2")
      vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
      vim.lsp.buf.rename("aa", { name = "rowsinc" })
      if arrive then O.arrive_now(buf, 1, LINES3) end
      -- the buffer as the answer finds it: the arrival's rows are in, `a` is not renamed yet
      local mid = lines_of(buf)
      chk("X1 [" .. tag .. "] the outputs " .. (arrive and "added rows" or "added none") .. " (precondition)",
          (#mid > #before) == arrive, ("%d rows, %d before"):format(#mid, #before))
      wait_for(function() return buf_row(buf, "aa = 1") ~= nil end, 6000)
      vim.wait(300)
      local after = lines_of(buf)
      local want = {}
      for _, l in ipairs(mid) do want[#want + 1] = l end
      for i, l in ipairs(want) do
        if l == "a = 1" then want[i] = "aa = 1"
        elseif l == "print(a)" then want[i] = "print(aa)"
        elseif l == "b = a + 1" then want[i] = "b = aa + 1"
        elseif l == "c = a * 2" then want[i] = "c = aa * 2" end
      end
      chk("X1 [" .. tag .. "] every row is as expected (a renamed in c1 and c3, nothing else changed)", vim.deep_equal(after, want),
          dump(after) .. " wanted " .. dump(want))
      chk("X1 [" .. tag .. "] no row was added", #after == #mid, ("%d rows, %d before"):format(#after, #mid))
      f18_close(buf)
    end
  end

  -- ═══ X1w: a server that answers like pylsp (one edit that replaces the whole document, in the layout it holds)
  -- while outputs arrive ═══
  io.write("-- X1w whole-document edit\n")
  vim.lsp.config("rowswhole", { cmd = f18_cmd("rowswhole", 2, { "--whole-doc" }), filetypes = { "python" } })
  vim.lsp.enable("rowswhole")
  for _, mode in ipairs({ "command", "edit" }) do
    for _, arrive in ipairs({ true, false }) do
      local tag = ("%s, %s"):format(mode, arrive and "outputs arrive" or "control")
      local buf = f18_open("x1w" .. mode:sub(1, 1) .. (arrive and "a" or "c"), mode, { "rowswhole" })
      local crow = buf_row(buf, "c = a * 2")
      vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
      vim.lsp.buf.rename("aa", { name = "rowswhole" })
      if arrive then O.arrive_now(buf, 1, LINES3) end
      local mid = lines_of(buf)
      wait_for(function() return buf_row(buf, "aa = 1") ~= nil end, 6000)
      vim.wait(300)
      local after = lines_of(buf)
      local want = {}
      for _, l in ipairs(mid) do want[#want + 1] = l end
      for i, l in ipairs(want) do
        if l == "a = 1" then want[i] = "aa = 1"
        elseif l == "print(a)" then want[i] = "print(aa)"
        elseif l == "b = a + 1" then want[i] = "b = aa + 1"
        elseif l == "c = a * 2" then want[i] = "c = aa * 2" end
      end
      chk("X1w [" .. tag .. "] the whole-document edit renames every `a` and changes no other row", vim.deep_equal(after, want),
          dump(after) .. " wanted " .. dump(want))
      f18_close(buf)
    end
  end
  vim.lsp.enable("rowswhole", false)
  for _, cl in ipairs(vim.lsp.get_clients({ name = "rowswhole" })) do cl:stop(true) end

  -- ═══ X1b: rename_more's own requests, with outputs arriving while the rename and its references are out ═══
  io.write("-- X1b rename_more\n")
  vim.lsp.config("rowsnorename", { cmd = f18_cmd("rowsnorename", 2, { "--norename-nb" }), filetypes = { "python" } })
  vim.lsp.enable("rowsnorename")
  for _, arrive in ipairs({ true, false }) do
    local tag = arrive and "outputs arrive" or "control"
    local buf = f18_open("x1b" .. (arrive and "a" or "c"), "command", { "rowsnorename" })
    local crow = buf_row(buf, "c = a * 2")
    vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
    local mid
    vim.lsp.buf.rename("aa", { name = "rowsnorename" })
    if arrive then
      O.arrive_now(buf, 1, LINES3)
      -- the references rename_more asks for go out when the rename's answer is in (300 ms) and are out until 600 ms
      vim.defer_fn(function() O.arrive_now(buf, 1, ("y\n"):rep(6)) end, 450)
    end
    vim.defer_fn(function() mid = lines_of(buf) end, 480)
    wait_for(function() return buf_row(buf, "aa = 1") ~= nil end, 8000)
    vim.wait(300)
    local after = lines_of(buf)
    local seen = {}
    for _, r in ipairs(log_records("rowsnorename")) do
      local m = r.msg
      if m and (m.method == "textDocument/rename" or m.method == "textDocument/references" or (m.result ~= nil and r.dir == "out" and m.id)) and r.dir ~= "note" then
        seen[#seen + 1] = (r.dir .. " " .. (m.method or "answer") .. " " .. (m.result ~= nil and dump(m.result):sub(1, 200) or dump(m.params and m.params.position)))
      end
    end
    chk("X1b [" .. tag .. "] the rename waited for rename_more (the edit came after the second arrival)", mid ~= nil and buf_row(buf, "a = 1") == nil,
        table.concat(seen, " | ", math.max(1, #seen - 8)))
    local want = {}
    for _, l in ipairs(mid or {}) do want[#want + 1] = l end
    for i, l in ipairs(want) do
      if l == "a = 1" then want[i] = "aa = 1"
      elseif l == "print(a)" then want[i] = "print(aa)"
      elseif l == "b = a + 1" then want[i] = "b = aa + 1"
      elseif l == "c = a * 2" then want[i] = "c = aa * 2" end
    end
    chk("X1b [" .. tag .. "] every occurrence is renamed from rename_more's references, no row added or changed else",
        vim.deep_equal(after, want), dump(after) .. " wanted " .. dump(want))
    f18_close(buf)
  end
  vim.lsp.enable("rowsnorename", false)
  for _, cl in ipairs(vim.lsp.get_clients({ name = "rowsnorename" })) do cl:stop(true) end

  -- ═══ X1c: rename_more when a notebook's layout moves between its answers (a client whose requests are answered by
  -- hand, so that outputs can arrive between two answers) ═══
  io.write("-- X1c rename_more by hand\n")
  do
    local function nbuf(tag)
      local b = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(b, tmp .. "/x1c_" .. tag .. ".ipynb")
      local snap = { cells = {
        { id = tag .. "1", cell_type = "code", source = "x = 1", outputs = {} },
        { id = tag .. "2", cell_type = "code", source = "y = helper(2)\nz = helper(y)", outputs = {} } } }
      local nb = NB.create(b, tmp .. "/x1c_" .. tag .. ".ipynb", "x1c-" .. tag, snap)
      nb.notebook_meta = { label = "Python" }
      vim.api.nvim_buf_set_lines(b, 0, -1, false, (nb:to_lines()))
      return b
    end
    local bA, bB = nbuf("a"), nbuf("b")
    local bm = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(bm, tmp .. "/x1c_mod.py")
    vim.api.nvim_buf_set_lines(bm, 0, -1, false, { "def helper(x):", "    return x" })
    local jnv = { bufs = {} }
    for _, b in ipairs({ bA, bB }) do jnv.bufs[b] = { mode = "text", uri = vim.uri_from_bufnr(b), closed = false } end
    local reqs = {}
    local client = { offset_encoding = "utf-16", supports_method = function() return true end,
      request = function(_, method, p, cb, b) reqs[#reqs + 1] = { method = method, p = p, cb = cb, buf = b }; return true, #reqs end }
    local params = { textDocument = { uri = vim.uri_from_bufnr(bm) }, position = { line = 0, character = 4 }, newName = "helper2" }
    local finished
    chk("X1c rename_more is exposed to the spec", type(BRm) == "table" and type(BRm._rename_more) == "function")
    if type(BRm) == "table" and type(BRm._rename_more) == "function" then
      local took = BRm._rename_more(client, jnv, params, bm, { changes = vim.empty_dict() }, function(res) finished = res end, nil)
      chk("X1c it asked for the definition of every occurrence and of the place of the rename (5 requests)", took == true and #reqs == 5, tostring(#reqs))
      local function rows_with(b, needle)
        local out = {}
        for i, l in ipairs(lines_of(b)) do if l:find(needle, 1, true) then out[#out + 1] = i - 1 end end
        return out
      end
      local a_rows = rows_with(bA, "helper")
      local answer = { { uri = vim.uri_from_bufnr(bm), range = R(0) } }
      -- answers: the origin and every place of A and the first of B come in; then B draws output rows above its
      -- places; then the last answer of B comes in
      local last
      for i, r in ipairs(reqs) do
        if r.buf == bB then last = i end
      end
      local late
      for i, r in ipairs(reqs) do
        if i == last then late = r
        else r.cb(nil, vim.deepcopy(answer)) end
      end
      local c1 = CV.layout(bB).cells[1]
      vim.api.nvim_buf_set_lines(bB, c1.stop, c1.stop, false, { NB.OUT_SEP, " o1", " o2", " o3" })
      local b_rows = rows_with(bB, "helper")
      chk("X1c the outputs moved B's places down (precondition)", b_rows[1] ~= nil and b_rows[1] > a_rows[1], dump({ a_rows, b_rows }))
      late.cb(nil, vim.deepcopy(answer))
      local ch = finished and finished.changes
      local function edit_rows(uri)
        local out = {}
        for _, e in ipairs(ch and ch[uri] or {}) do out[#out + 1] = e.range.start.line end
        table.sort(out)
        return out
      end
      chk("X1c A: every occurrence is renamed, on its rows", vim.deep_equal(edit_rows(vim.uri_from_bufnr(bA)), a_rows),
          dump({ edit_rows(vim.uri_from_bufnr(bA)), a_rows }))
      chk("X1c B: every occurrence is renamed, on the rows it has now (the answers came in before and after the outputs)",
          vim.deep_equal(edit_rows(vim.uri_from_bufnr(bB)), b_rows), dump({ edit_rows(vim.uri_from_bufnr(bB)), b_rows }))
    end
    for _, b in ipairs({ bA, bB, bm }) do pcall(vim.api.nvim_buf_delete, b, { force = true }) end
  end

  -- ═══ X2b: a cross answer, naming the notebook, to a request about another buffer of the same client ═══
  io.write("-- X2b cross answer\n")
  for _, arrive in ipairs({ true, false }) do
    local tag = arrive and "outputs arrive" or "control"
    local buf = f18_open("x2b" .. (arrive and "a" or "c"), "command", { "rowsinc" })
    local c = client_of(buf, "rowsinc")
    local modpath = tmp .. "/f18_mod" .. (arrive and "a" or "c") .. ".py"
    local f = io.open(modpath, "w")
    f:write("def helper(x):\n    return x + 1\n")
    f:close()
    vim.cmd("edit " .. vim.fn.fnameescape(modpath))
    local mbuf = vim.api.nvim_get_current_buf()
    -- (the notebook's own client is attached to mod.py too: one client holds both documents)
    vim.lsp.buf_attach_client(mbuf, c.id)
    local holds = poll_for(function() return held(c, mbuf) ~= nil end, 4000)
    chk("X2b [" .. tag .. "] one client holds the notebook and mod.py (precondition)", client_of(mbuf, "rowsinc") == c and holds,
        dump({ client_of(mbuf, "rowsinc") == c, holds }))
    -- (the request is about mod.py; the outputs arrive in the notebook while it is out)
    local got
    local sent_ok = c:request("textDocument/references", { textDocument = { uri = vim.uri_from_bufnr(mbuf) },
      position = { line = 0, character = 4 }, context = { includeDeclaration = true } },
      function(err, result, ctx) got = { err = err, result = result, ctx = ctx } end, mbuf)
    if arrive then O.arrive_now(buf, 1, LINES3) end
    wait_for(function() return got ~= nil end, 6000)
    local nburi = vim.uri_from_bufnr(buf)
    chk("X2b [" .. tag .. "] a request about mod.py is answered with a place of the notebook", got and got.result
        and got.result[1] and got.result[1].uri == nburi, dump({ sent_ok, got }))
    chk("X2b [" .. tag .. "] and the place is the row of # MARK now", got and same_rows(rows_of(got.result), mark_buf(buf)),
        dump(got and got.result) .. " MARK at " .. tostring(mark_buf(buf)))
    vim.cmd("buffer " .. buf)
    pcall(vim.api.nvim_buf_delete, mbuf, { force = true })
    f18_close(buf)
  end

  -- ═══ X4: the server's text ═══
  io.write("-- X4 the server's text\n")
  do
    local buf = f18_open("x4", "command", { "rowsinc", "rowsfull" })
    local ci, cf = client_of(buf, "rowsinc"), client_of(buf, "rowsfull")
    local uri = vim.uri_from_bufnr(buf)
    local ti0, tf0 = held(ci, buf), held(cf, buf)
    chk("X4 both servers hold the notebook (precondition)", ti0 ~= nil and tf0 ~= nil)
    local ni0, nf0 = change_count("rowsinc", uri), change_count("rowsfull", uri)
    O.arrive_now(buf, 1, LINES3)
    -- (a request sends what Neovim's change tracking holds first: the state a server answers follows every change)
    local function stepped(c) return held(c, buf) end
    vim.wait(400)
    local ti1, tf1 = held(ci, buf), held(cf, buf)
    chk("X4 the incremental server's text is unchanged", ti1 and ti1.text == ti0.text, ti1 and ("%q vs %q"):format(ti1.text, ti0.text))
    chk("X4 the full server's text is unchanged", tf1 and tf1.text == tf0.text, tf1 and ("%q vs %q"):format(tf1.text, tf0.text))
    chk("X4 neither server is sent anything for the outputs", change_count("rowsinc", uri) == ni0
        and change_count("rowsfull", uri) == nf0, dump({ ni0, change_count("rowsinc", uri), nf0, change_count("rowsfull", uri) }))
    chk("X4 both keep the version of their last change of code, while Neovim's moved on", ti1 and tf1
        and ti1.version == ti0.version and tf1.version == tf0.version
        and vim.lsp.util.buf_versions[buf] > ti0.version, dump({ ti0.version, ti1 and ti1.version, tf1 and tf1.version,
          vim.lsp.util.buf_versions[buf] }))
    -- didSave with includeText carries the text the server holds, not the code view of the layout now
    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = buf, modeline = false })
    local saved
    poll_for(function() local d = held(ci, buf); saved = d and d.saved; return saved ~= nil end, 4000)
    chk("X4 didSave with includeText carries the text the server holds", saved == ti0.text, ("%q vs %q"):format(tostring(saved), ti0.text))
    -- a markdown edit and a separator-only change: still no new text
    set_modifiable(buf)
    local mr = buf_row(buf, "notes")
    vim.api.nvim_buf_set_text(buf, mr, 5, mr, 5, { " more" })
    stepped(ci)
    chk("X4 a markdown edit leaves the text as it is", held(ci, buf).text == ti0.text)
    -- a code edit: the code view now
    local er = buf_row(buf, "print(a)")
    vim.api.nvim_buf_set_lines(buf, er + 1, er + 1, false, { "extra = 3" })
    stepped(ci)
    stepped(cf)
    chk("X4 after a code edit the incremental server holds the code view now",
        held(ci, buf).text == CV.text(buf) and held(ci, buf).text:find("extra = 3", 1, true) ~= nil, held(ci, buf).text)
    chk("X4 and the edit carried Neovim's version", held(ci, buf).version == vim.lsp.util.buf_versions[buf]
        and held(cf, buf).version == vim.lsp.util.buf_versions[buf], dump({ held(ci, buf).version, vim.lsp.util.buf_versions[buf] }))
    chk("X4 after a code edit the full server holds the code view now", held(cf, buf).text == CV.text(buf), held(cf, buf).text)
    chk("X4 after a code edit the server holds the oracle's text", held(ci, buf).text == oracle(buf, "python"))
    -- a request below the last code row is answered nil without asking the server, as before the outputs came, and
    -- one on the last code row is asked
    local tail_row = buf_row(buf, "tail")
    local asked0 = message_count("rowsinc", "textDocument/hover", uri)
    local below = ask(ci, buf, "textDocument/hover", { textDocument = { uri = uri }, position = P(tail_row, 1) }, false)
    chk("X4 a request on the markdown row below the last code row answers nil", below ~= nil and below.err == nil and below.result == nil, dump(below))
    chk("X4 and never reached the server", message_count("rowsinc", "textDocument/hover", uri) == asked0)
    local above = ask(ci, buf, "textDocument/hover", { textDocument = { uri = uri }, position = P(mark_buf(buf)) }, false)
    chk("X4 a request on the last code row is asked of the server", above ~= nil and above.result ~= nil
        and message_count("rowsinc", "textDocument/hover", uri) == asked0 + 1)
    -- a code edit and, with no wait, a request: Neovim sends the pending change first, so the layout the server holds
    -- when the request arrives is the one of the edit, and the request is asked with its rows
    local er2 = buf_row(buf, "extra = 3")
    vim.api.nvim_buf_set_lines(buf, er2, er2, false, { "extra_two = 4" })
    local imm, since_imm = ask(ci, buf, "textDocument/hover", { textDocument = { uri = uri }, position = P(mark_buf(buf)) }, false)
    stepped(ci)
    chk("X4 a request made right after a code edit is asked the server's own row of # MARK (the edit is sent first)",
        imm and same_rows(rows_of(imm.result), mark_buf(buf))
        and same_rows(rows_of(logged_params("rowsinc", "textDocument/hover", since_imm) or {}), mark_server(ci, buf)),
        dump(logged_params("rowsinc", "textDocument/hover", since_imm)) .. " server row " .. tostring(mark_server(ci, buf)))
    -- a request now is asked with the rows of the layout the server holds (the code view of the edit)
    local rowsnow = mark_buf(buf)
    local got, since = ask(ci, buf, "textDocument/hover", { textDocument = { uri = uri }, position = P(rowsnow) }, false)
    chk("X4 a request after the edit names the row of # MARK now, the server's own", got and same_rows(rows_of(got.result), rowsnow)
        and same_rows(rows_of(logged_params("rowsinc", "textDocument/hover", since) or {}), mark_server(ci, buf)))
    f18_close(buf)
  end

  -- ═══ X3: publishDiagnostics ═══
  io.write("-- X3 publishDiagnostics\n")
  do
    local buf = f18_open("x3", "command", { "rowsinc" })
    local c = client_of(buf, "rowsinc")
    local uri = vim.uri_from_bufnr(buf)
    local function diag_rows()
      local out = {}
      for _, d in ipairs(vim.diagnostic.get(buf)) do
        if d.source == "rowsinc" then out[#out + 1] = d.lnum end
      end
      table.sort(out)
      return out
    end
    poll_for(function() return #diag_rows() > 0 end, 4000)
    chk("X3 the first push is on the row of # MARK (precondition)", #diag_rows() == 1 and diag_rows()[1] == mark_buf(buf), dump(diag_rows()))
    local d0 = held(c, buf)
    local v0 = d0.version
    local row0 = mark_server(c, buf)
    -- outputs arrive: nothing is sent to the server, so it publishes nothing, and the list it published is handed to
    -- Neovim again on the rows now (M2 of the review of 2026-11-27: what Neovim stores, a quickfix list made from it,
    -- the list shown again after a toggle)
    local pubs0, changes0 = publish_count("rowsinc", uri), change_count("rowsinc", uri)
    O.arrive_now(buf, 1, LINES3)
    vim.wait(500)
    held(c, buf)
    chk("X3 the arrival sends the server nothing and it publishes nothing (precondition)",
        change_count("rowsinc", uri) == changes0 and publish_count("rowsinc", uri) == pubs0,
        dump({ changes0, change_count("rowsinc", uri), pubs0, publish_count("rowsinc", uri) }))
    chk("X3 the published diagnostic is on the row of # MARK now (vim.diagnostic.get)", #diag_rows() == 1
        and diag_rows()[1] == mark_buf(buf), dump(diag_rows()) .. " MARK at " .. tostring(mark_buf(buf)))
    chk("X3 and that row is not the server's own row (precondition)", mark_buf(buf) ~= mark_server(c, buf))
    vim.diagnostic.setqflist({ namespace = vim.lsp.diagnostic.get_namespace(c.id), open = false })
    local qrows = {}
    for _, it in ipairs(vim.fn.getqflist()) do
      if it.bufnr == buf then qrows[#qrows + 1] = it.lnum - 1 end
    end
    chk("X3 a quickfix list made from it names the row of # MARK now", #qrows == 1 and qrows[1] == mark_buf(buf),
        dump(qrows) .. " MARK at " .. tostring(mark_buf(buf)))
    vim.fn.setqflist({}, "r")
    local n_shown = #shown
    -- (the rows rowsinc's diagnostics are shown on by the last show of them since the toggle)
    local function shown_rows()
      for i = #shown, n_shown + 1, -1 do
        if shown[i].bufnr == buf then
          local rows = {}
          for _, x in ipairs(shown[i].diags) do
            if x.source == "rowsinc" then rows[#rows + 1] = x.lnum end
          end
          if rows[1] ~= nil then return rows end
        end
      end
      return {}
    end
    vim.diagnostic.enable(false, { bufnr = buf })
    vim.diagnostic.enable(true, { bufnr = buf })
    chk("X3 diagnostics turned off and on again show it on the row of # MARK now", #shown > n_shown
        and #shown_rows() == 1 and shown_rows()[1] == mark_buf(buf), dump(shown_rows()) .. " MARK at " .. tostring(mark_buf(buf)))
    -- more outputs, while the first are still there: placed again
    O.arrive_now(buf, 1, ("more\n"):rep(5))
    vim.wait(500)
    chk("X3 after more outputs it is on the row of # MARK now again", #diag_rows() == 1 and diag_rows()[1] == mark_buf(buf),
        dump(diag_rows()) .. " MARK at " .. tostring(mark_buf(buf)))
    -- a code edit above the cell: the text changes (a new layout), and outputs arrive again
    set_modifiable(buf)
    local er = buf_row(buf, "print(a)")
    vim.api.nvim_buf_set_lines(buf, er + 1, er + 1, false, { "extra = 3" })
    poll_for(function() local d = held(c, buf); return d and d.text:find("extra = 3", 1, true) ~= nil end, 4000)
    O.arrive_now(buf, 1, ("x\n"):rep(6))
    vim.wait(300)
    held(c, buf)
    -- the server pushes on the text of the version it had at the open: its row of # MARK then
    c:request_sync("fake/publish", { uri = uri, version = v0, diagnostics = { {
      range = R(row0), severity = 2, source = "rowsinc", message = "from the first text" } } }, 3000, buf)
    vim.wait(300)
    local found
    for _, d in ipairs(vim.diagnostic.get(buf)) do
      if d.message == "from the first text" then found = d.lnum end
    end
    chk("X3 a push with the version of an earlier text lands on that text's row mapped (# MARK now)",
        found == mark_buf(buf), tostring(found) .. " MARK at " .. tostring(mark_buf(buf)))
    -- no version: the text the server holds now
    c:request_sync("fake/publish", { uri = uri, diagnostics = { {
      range = R(mark_server(c, buf)), severity = 2, source = "rowsinc", message = "no version" } } }, 3000, buf)
    vim.wait(300)
    found = nil
    for _, d in ipairs(vim.diagnostic.get(buf)) do
      if d.message == "no version" then found = d.lnum end
    end
    chk("X3 a push with no version is placed with the text the server holds", found == mark_buf(buf),
        tostring(found) .. " MARK at " .. tostring(mark_buf(buf)))
    f18_close(buf)
  end

  -- ═══ X3b: a pull answered `unchanged` after outputs moved the rows ═══
  -- A client somebody else started pulls (Neovim's default); the fake answers a pull with a result id, and
  -- `unchanged` when its items did not change (--pull-ids). Outputs drawn above # MARK send the server nothing, so
  -- Neovim's next pull is answered `unchanged`: what Neovim keeps is then on the row of # MARK now, not the row it had.
  io.write("-- X3b a pull answered unchanged\n")
  do
    local buf = f18_open("x3b", "command", ALL)
    local caps = f18_caps(2)
    caps.diagnosticProvider = { interFileDependencies = false, workspaceDiagnostics = false }
    local cmd = { "python3", "-I", FAKE, "--log", tmp .. "/pullids.log", "--caps", vim.json.encode(caps), "--name", "pullids",
                  "--rows", "--pull-ids" }
    local id = vim.lsp.start({ name = "pullids", cmd = cmd, root_dir = tmp }, { bufnr = buf })
    local c
    poll_for(function() c = vim.lsp.get_client_by_id(id or -1); return c and c.initialized and held(c, buf) ~= nil end, 8000)
    local function pulled_rows()
      local out = {}
      for _, d in ipairs(vim.diagnostic.get(buf, { namespace = vim.lsp.diagnostic.get_namespace(c.id, true) })) do
        if d.source == "pullids" then out[#out + 1] = d.lnum end
      end
      return out
    end
    poll_for(function() return #pulled_rows() == 1 end, 4000)
    chk("X3b the first pull is on the row of # MARK (precondition)", #pulled_rows() == 1 and pulled_rows()[1] == mark_buf(buf),
        dump(pulled_rows()))
    local function pulls(kind)
      local n = 0
      for _, r in ipairs(log_records("pullids")) do
        if r.dir == "out" and r.msg and type(r.msg.result) == "table" and r.msg.result.kind == kind then n = n + 1 end
      end
      return n
    end
    -- (Neovim 0.12 sends the result id it was given, which the server answers `unchanged`; 0.11 sends none, and the server
    -- answers the full report, which the bridge places as any answer)
    local sends_ids = vim.fn.has("nvim-0.12") == 1
    local kind = sends_ids and "unchanged" or "full"
    local u0 = pulls(kind)
    O.arrive_now(buf, 1, LINES3)
    poll_for(function() return pulls(kind) > u0 end, 4000)
    vim.wait(300)
    chk("X3b Neovim pulled again after the outputs and the server answered " .. kind .. " (precondition)", pulls(kind) > u0,
        tostring(pulls(kind)))
    chk("X3b what Neovim keeps is on the row of # MARK now", #pulled_rows() == 1 and pulled_rows()[1] == mark_buf(buf)
        and mark_buf(buf) ~= mark_server(c, buf), dump(pulled_rows()) .. " MARK at " .. tostring(mark_buf(buf)))
    c:stop(true)
    f18_close(buf)
  end

  -- ═══ X9: a code edit while a cell streams output reaches a server that checks a quiet document ═══
  -- (M1 of the test review of 2026-11-27) The fake publishes a document only once it had no change for 500 ms
  -- (--publish-debounce, as pylsp lints 0.5 s after the last change and pyright starts its check again with each
  -- change). A timer draws one more output row in c1 every 50 ms, faster than Neovim's own 150 ms wait before it
  -- sends a buffer's changes, while `zz = ERR_typed` is added to c3: the server is sent that edit and nothing for the
  -- outputs, so it publishes, and the diagnostic it publishes stays on that row while the rows keep moving. "open":
  -- nothing was sent to the server since the open (Neovim's wait starts again with every frame); "changed": a change
  -- of code went before (Neovim sends at most every 150 ms). Controls: the same edit with no output drawn.
  io.write("-- X9 a code edit while a cell streams\n")
  do
    vim.lsp.config("quietfake", { cmd = f18_cmd("quietfake", 2, { "--publish-debounce", "500" }), filetypes = { "python" } })
    vim.lsp.enable("quietfake")
    for _, case in ipairs({ { "open", true }, { "changed", true }, { "open", false }, { "changed", false } }) do
      local start, stream = case[1], case[2]
      local label = ("X9 [%s, %s]"):format(start == "open" and "nothing sent since the open" or "a change of code sent before",
        stream and "a cell prints every 50 ms" or "control: no output")
      local buf = f18_open("x9" .. start .. (stream and "s" or "c"), "command", { "quietfake" })
      local c = client_of(buf, "quietfake")
      local uri = vim.uri_from_bufnr(buf)
      if start == "changed" then change_code_once(buf, { "quietfake" }) end
      local ns = vim.lsp.diagnostic.get_namespace(c.id)
      local function err_rows()
        local out = {}
        for _, d in ipairs(vim.diagnostic.get(buf, { namespace = ns })) do
          if d.message:find("ERR_typed", 1, true) or (lines_of(buf)[d.lnum + 1] or ""):find("ERR_typed", 1, true) then
            out[#out + 1] = d.lnum
          end
        end
        return out
      end
      local n, timer = 0, nil
      if stream then
        timer = vim.uv.new_timer()
        timer:start(0, 50, vim.schedule_wrap(function()
          n = n + 1
          if vim.api.nvim_buf_is_valid(buf) then O.arrive(buf, 1, ("line\n"):rep(n)) end
        end))
        wait_for(function() return n >= 20 end, 5000)
      end
      local changes0 = change_count("quietfake", uri)
      local n0 = n
      vim.bo[buf].modifiable = true
      local r = buf_row(buf, "# MARK")
      vim.api.nvim_buf_set_lines(buf, r + 1, r + 1, false, { "zz = ERR_typed" })
      vim.bo[buf].modifiable = false
      local t0 = vim.uv.hrtime()
      -- (nothing here asks the server anything: a request would send Neovim's pending changes first)
      local got = wait_for(function()
        local rows = err_rows()
        return #rows == 1 and rows[1] == buf_row(buf, "zz = ERR_typed")
      end, 4000)
      local ms = (vim.uv.hrtime() - t0) / 1e6
      chk(label .. ": the diagnostic of the row typed is shown on that row within 4 s", got,
          dump({ err_rows(), buf_row(buf, "zz = ERR_typed"), ms, n - n0 }))
      if stream then
        chk(label .. ": the cell printed all along (precondition: " .. (n - n0) .. " rows drawn meanwhile)", n - n0 >= 5)
        -- while it goes on printing, the diagnostic stays on its row (what Neovim stores is handed on again)
        local n1 = n
        wait_for(function() return n >= n1 + 10 end, 3000)
        chk(label .. ": after 10 more rows the diagnostic is on the row typed still", #err_rows() == 1
            and err_rows()[1] == buf_row(buf, "zz = ERR_typed"), dump({ err_rows(), buf_row(buf, "zz = ERR_typed") }))
        timer:stop()
        timer:close()
        O.settled(buf, 4000)
      end
      chk(label .. ": the server got the edit and nothing for the outputs (one change of code)",
          change_count("quietfake", uri) == changes0 + 1, dump({ changes0, change_count("quietfake", uri) }))
      f18_close(buf)
    end
    vim.lsp.enable("quietfake", false)
    for _, cl in ipairs(vim.lsp.get_clients({ name = "quietfake" })) do cl:stop(true) end
  end

  -- ═══ X5: what the server asks ═══
  io.write("-- X5 applyEdit and showDocument\n")
  do
    local buf = f18_open("x5", "command", { "rowsinc" })
    local c = client_of(buf, "rowsinc")
    local uri = vim.uri_from_bufnr(buf)
    O.arrive_now(buf, 1, LINES3)
    held(c, buf)
    -- (the first two change no code, so the server still holds the layout of before the outputs; the third is an
    -- edit of code, after which it holds the one now)
    -- window/showDocument: the selection on the mapped row
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    c:request("workspace/executeCommand", { command = "fake.show", arguments = { uri } }, function() end, buf)
    poll_for(function() return vim.api.nvim_win_get_cursor(0)[1] > 1 end, 4000)
    chk("X5 window/showDocument: the selection is on the row of # MARK now", vim.api.nvim_win_get_cursor(0)[1] - 1 == mark_buf(buf),
        ("cursor row %d, MARK at %s"):format(vim.api.nvim_win_get_cursor(0)[1] - 1, tostring(mark_buf(buf))))
    -- documentChanges with the version of the text the server holds: the rows of that text, mapped (the handler is a
    -- recorder: Neovim itself refuses an edit of a version older than the buffer's)
    local seen
    local h0 = vim.lsp.handlers["workspace/applyEdit"]
    vim.lsp.handlers["workspace/applyEdit"] = function(_, params) seen = params; return { applied = true } end
    local v_now = held(c, buf).version
    c:request_sync("fake/applyedit", { uri = uri, text = "# x\n", row = mark_server(c, buf), version = v_now }, 3000, buf)
    poll_for(function() return seen ~= nil end, 3000)
    vim.lsp.handlers["workspace/applyEdit"] = h0
    local dc = seen and seen.edit and seen.edit.documentChanges and seen.edit.documentChanges[1]
    chk("X5 a versioned TextDocumentEdit names the row of # MARK now",
        dc ~= nil and dc.edits and dc.edits[1] and dc.edits[1].range.start.line == mark_buf(buf), dump(seen))
    -- workspace/applyEdit (changes): # fixed above the asked row of c3
    local srv_rows = vim.split(held(c, buf).text, "\n", { plain = true })
    local crow_srv
    for i, l in ipairs(srv_rows) do if l == "c = a * 2" then crow_srv = i - 1 end end
    local before = lines_of(buf)
    c:request("workspace/executeCommand", { command = "fake.apply", arguments = { uri, crow_srv } }, function() end, buf)
    local fixed
    poll_for(function()
      fixed = buf_row(buf, "# fixed")
      return fixed ~= nil
    end, 4000)
    local after = lines_of(buf)
    chk("X5 workspace/applyEdit: # fixed is inserted above the asked row of c3 (c = a * 2)",
        fixed ~= nil and after[fixed + 2] == "c = a * 2" and #after == #before + 1, dump(after) .. " fixed at " .. tostring(fixed))
    chk("X5 and no other row changed", fixed ~= nil and vim.deep_equal(vim.list_slice(after, 1, fixed), vim.list_slice(before, 1, fixed))
        and vim.deep_equal(vim.list_slice(after, fixed + 2), vim.list_slice(before, fixed + 1)))
    f18_close(buf)
  end

  -- ═══ X6: semantic tokens ═══
  io.write("-- X6 semantic tokens\n")
  do
    local buf = f18_open("x6", "command", { "rowsinc" })
    local c = client_of(buf, "rowsinc")
    local uri = vim.uri_from_bufnr(buf)
    -- full, then delta, then range, asked directly: Neovim gets full data on the row of # MARK now
    local got1 = ask(c, buf, "textDocument/semanticTokens/full", { textDocument = { uri = uri } }, true)
    local now = mark_buf(buf)
    chk("X6 full: the data's first token is on the row of # MARK now", got1 and got1.result and got1.result.data
        and got1.result.data[1] == now and got1.result.data[2] == 0, dump(got1 and got1.result))
    local id1 = got1 and got1.result and got1.result.resultId
    local got2, since2 = ask(c, buf, "textDocument/semanticTokens/full/delta",
      { textDocument = { uri = uri }, previousResultId = id1 }, true)
    now = mark_buf(buf)
    chk("X6 delta: Neovim gets the full data, on the row of # MARK now, with no edits", got2 and got2.result
        and got2.result.edits == nil and got2.result.data and got2.result.data[1] == now, dump(got2 and got2.result))
    chk("X6 delta: the server was asked a delta of the result it made", (logged_params("rowsinc", "textDocument/semanticTokens/full/delta", since2) or {}).previousResultId == id1)
    local id2 = got2 and got2.result and got2.result.resultId
    local got3, since3 = ask(c, buf, "textDocument/semanticTokens/full/delta",
      { textDocument = { uri = uri }, previousResultId = "not-a-result-of-the-bridge" }, true)
    now = mark_buf(buf)
    chk("X6 a delta of a result the bridge does not hold is answered with full data on the row now",
        got3 and got3.result and got3.result.data and got3.result.data[1] == now and got3.result.edits == nil, dump(got3 and got3.result))
    chk("X6 and asked of the server as a full request", logged_params("rowsinc", "textDocument/semanticTokens/full", since3) ~= nil
        and logged_params("rowsinc", "textDocument/semanticTokens/full/delta", since3) == nil)
    local got4, since4 = ask(c, buf, "textDocument/semanticTokens/range", { textDocument = { uri = uri }, range = R(mark_buf(buf)) }, true)
    now = mark_buf(buf)
    chk("X6 range: the data is on the row of # MARK now", got4 and got4.result and got4.result.data and got4.result.data[1] == now, dump(got4 and got4.result))
    chk("X6 range: the server was asked its own rows", same_rows(rows_of(logged_params("rowsinc", "textDocument/semanticTokens/range", since4) or {}), mark_server(c, buf)))
    f18_close(buf)
    -- Neovim's own highlights: its extmark rows
    vim.lsp.enable("rowstok")
    local b2 = f18_open("x6n", "command", { "rowstok" })
    local ct = client_of(b2, "rowstok")
    local ST = vim.lsp.semantic_tokens.__STHighlighter
    local function highlight_rows()
      local h = ST and ST.active[b2]
      local st = h and h.client_state[ct.id]
      local out = {}
      for _, hl in ipairs(st and st.current_result and st.current_result.highlights or {}) do out[#out + 1] = hl.line end
      return out
    end
    local function on_row(want)
      local h = highlight_rows()
      if #h == 0 then return false end
      for _, r in ipairs(h) do if r ~= want then return false end end
      return true
    end
    poll_for(function() return #highlight_rows() > 0 end, 6000)
    chk("X6 Neovim's first highlight is on the row of # MARK (precondition)", on_row(mark_buf(b2)), dump(highlight_rows()))
    O.arrive_now(b2, 1, LINES3)
    local want = mark_buf(b2)
    -- (the highlight of the first text is on the old row until the next full or delta result is in)
    local ok = poll_for(function() return on_row(want) and #highlight_rows() > 0 end, 8000)
    vim.wait(800)
    chk("X6 after outputs arrive Neovim's highlight is on the row of # MARK now", ok and on_row(mark_buf(b2)),
        dump(highlight_rows()) .. " MARK at " .. mark_buf(b2))
    f18_close(b2)
    vim.lsp.enable("rowstok", false)
    for _, cl in ipairs(vim.lsp.get_clients({ name = "rowstok" })) do cl:stop(true) end
  end

  -- ═══ X7b: a client attached after outputs were drawn (the code view as it is then is what it holds), a Julia one
  -- shown the notebook as <notebook>.ipynb.jl (the re-open) ═══
  io.write("-- X7b late clients\n")
  for _, spec in ipairs({ { "rowslate", "", nil }, { "julials", ".jl", "julia" } }) do
    local name, ext, lang = spec[1], spec[2], spec[3]
    local home = vim.env.HOME
    vim.env.HOME = tmp .. "/home"
    local path = lang and write_nb("f18_x7b" .. name, {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2\n# MARK", id = "c3" },
    }, lang) or f18_path("x7b")
    local buf = edit(path)
    vim.cmd("buffer " .. buf)
    local u = vim.uri_from_bufnr(buf)
    O.arrive_now(buf, 1, LINES3)
    local id = vim.lsp.start({ name = name, cmd = f18_cmd(name, 2, ext ~= "" and { "--exts", ext } or nil), root_dir = tmp },
      { bufnr = buf })
    local c
    poll_for(function() c = vim.lsp.get_client_by_id(id or -1); return c and c.initialized and c._jnv ~= nil end, 8000)
    local sname = u .. ext
    poll_for(function() local docs = raw_docs(c, buf); return docs and docs[sname] ~= nil end, 4000)
    local label = "X7b " .. name .. " attached after outputs were drawn"
    chk(label .. ": the client is bridged and holds the notebook as " .. (ext ~= "" and "<notebook>.ipynb.jl" or "the notebook"),
        c ~= nil and c._jnv ~= nil and (raw_docs(c, buf) or {})[sname] ~= nil)
    local text0 = (raw_docs(c, buf) or {})[sname]
    chk(label .. ": what it holds is the code view as it was then", text0 and text0.text == oracle(buf, lang or "python"), text0 and text0.text)
    local got, since = ask(c, buf, "textDocument/hover", { textDocument = { uri = u }, position = P(mark_buf(buf)) }, true)
    local docs = raw_docs(c, buf)
    local srow
    for i, l in ipairs(vim.split(docs[sname].text, "\n", { plain = true })) do if l == "# MARK" then srow = i - 1 end end
    chk(label .. ": and a request after more outputs names the server's own row, its answer the row of # MARK now",
        got and got.result and same_rows(rows_of(got.result), mark_buf(buf)) and srow ~= nil
        and same_rows(rows_of(logged_params(name, "textDocument/hover", since) or {}), srow),
        dump(got and got.result) .. " server row " .. tostring(srow))
    if c then c:stop(true) end
    f18_close(buf)
    vim.env.HOME = home
  end

  -- ═══ X7: the R twin and a Julia notebook ═══
  io.write("-- X7 the R twin and julia\n")
  for _, spec in ipairs({ { "r_language_server", "r", ".r", "twin" }, { "julials", "julia", ".jl", "jl" } }) do
    local name, lang, ext, tag = spec[1], spec[2], spec[3], spec[4]
    local home = vim.env.HOME
    vim.env.HOME = tmp .. "/home"
    vim.lsp.config(name, { cmd = f18_cmd(name, 2, { "--exts", ext }), filetypes = { lang }, root_dir = tmp })
    vim.lsp.enable(name)
    local path = write_nb("f18_x7" .. tag, {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2\n# MARK", id = "c3" },
    }, lang)
    for _, arrive in ipairs({ true, false }) do
      local buf = edit(path)
      vim.cmd("buffer " .. buf)
      local u = vim.uri_from_bufnr(buf)
      local sname = u .. (lang == "julia" and ".jl" or ".R")
      wait_for(function() local c = client_of(buf, name); return c ~= nil and c.initialized end, 8000)
      local c = client_of(buf, name)
      poll_for(function() local docs = raw_docs(c, buf); return docs and docs[sname] ~= nil end, 4000)
      local label = ("X7 %s [%s]"):format(name, arrive and "outputs arrive" or "control")
      local before = lines_of(buf)
      local crow = buf_row(buf, "c = a * 2")
      vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
      vim.lsp.buf.rename("aa", { name = name })
      if arrive then O.arrive_now(buf, 1, LINES3) end
      local mid = lines_of(buf)
      wait_for(function() return buf_row(buf, "aa = 1") ~= nil end, 6000)
      vim.wait(300)
      local after = lines_of(buf)
      local want = {}
      for _, l in ipairs(mid) do want[#want + 1] = l end
      for i, l in ipairs(want) do
        if l == "a = 1" then want[i] = "aa = 1"
        elseif l == "print(a)" then want[i] = "print(aa)"
        elseif l == "b = a + 1" then want[i] = "b = aa + 1"
        elseif l == "c = a * 2" then want[i] = "c = aa * 2" end
      end
      chk(label .. ": the code rows are renamed, no row added, nothing else changed", vim.deep_equal(after, want),
          dump(after) .. " wanted " .. dump(want))
      chk(label .. ": the outputs " .. (arrive and "added rows" or "added none") .. " (precondition)", (#mid > #before) == arrive)
      -- a hover names the server's own row for the row of # MARK, and its answer is on the row of # MARK now
      local got, since = ask(c, buf, "textDocument/hover", { textDocument = { uri = u }, position = P(mark_buf(buf)) }, arrive)
      local docs = raw_docs(c, buf)
      local d = docs and docs[sname]
      local srow
      if d then
        for i, l in ipairs(vim.split(d.text, "\n", { plain = true })) do if l == "# MARK" then srow = i - 1 end end
      end
      chk(label .. ": a hover is on the row of # MARK now, and the server was asked its own row",
          got and got.result and same_rows(rows_of(got.result), mark_buf(buf)) and srow ~= nil
          and same_rows(rows_of(logged_params(name, "textDocument/hover", since) or {}), srow),
          dump(got and got.result) .. " server row " .. tostring(srow))
      f18_close(buf)
    end
    vim.lsp.enable(name, false)
    for _, cl in ipairs(vim.lsp.get_clients({ name = name })) do cl:stop(true) end
    vim.env.HOME = home
  end

  -- ═══ F19 (T21): an answer that was in flight while the plugin drew outputs ═══
  -- The rule: when only the plugin's drawing changed the notebook (CV.code_key equal to the key when the request was
  -- sent) Neovim's handler gets the changedtick as ctx.version and ctx.params with their rows moved, and a
  -- TextDocumentEdit of the notebook carries the changedtick; when the code changed meanwhile nothing is refreshed
  -- (Neovim drops or refuses the answer, as on a file).
  --   Y1  hover (a float with the answer's text); the control: a character typed into c3 during the flight
  --   Y2  signatureHelp, inlayHint, documentHighlight, codeLens, completion (vim.lsp.completion)
  --   Y3  rename to dc_aa (documentChanges with the server's version), edit and command mode
  --   Y4  workspace/applyEdit (fake.applydc) with the server's version
  io.write("-- F19 Y an answer in flight while outputs are drawn\n")
  -- Neovim's own rule, which a control expects, is the rule of the version that runs: 0.12 drops a hover or a
  -- signatureHelp whose changedtick or cursor moved; 0.11 drops one only when the buffer is no longer the current one,
  -- so there a character typed during the flight still opens the window
  local OWN_DROPS = vim.fn.has("nvim-0.12") == 1
  local function window_wanted(variant) return variant ~= "edit" or not OWN_DROPS end
  local function window_says(want, variant, what)
    if not want then return ": no window (Neovim's own rule)" end
    return ": a float holds " .. what .. (variant == "edit" and " (Neovim 0.11's own rule)" or "")
  end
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
  local function y_caps()
    return {
      textDocumentSync = { openClose = true, change = 2, save = { includeText = true } },
      renameProvider = true, hoverProvider = true, signatureHelpProvider = { triggerCharacters = { "(" } },
      inlayHintProvider = true, documentHighlightProvider = true, codeLensProvider = { resolveProvider = false },
      completionProvider = { resolveProvider = false },
      executeCommandProvider = { commands = { "fake.applydc" } },
    }
  end
  vim.lsp.config("ywin", {
    cmd = { "python3", "-I", FAKE, "--log", tmp .. "/ywin.log", "--caps", vim.json.encode(y_caps()), "--name", "ywin",
            "--answer-delay", "300", "--edits", "--rows" },
    filetypes = { "python" },
  })
  vim.lsp.config("ycomp", {
    cmd = { "python3", "-I", FAKE, "--log", tmp .. "/ycomp.log", "--caps", vim.json.encode({
      textDocumentSync = { openClose = true, change = 2 }, completionProvider = { resolveProvider = false } }),
            "--name", "ycomp", "--answer-delay", "300" },
    filetypes = { "python" },
  })
  vim.lsp.enable("ywin")
  local YN = { "ywin" }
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
  -- the code edit of the controls: a character typed in front of c3's first row (edit mode)
  local function type_in_c3(buf)
    vim.bo[buf].modifiable = true
    local r
    for i, l in ipairs(lines_of(buf)) do
      if l:find("b = a + 1", 1, true) then r = i - 1 end
    end
    vim.api.nvim_buf_set_text(buf, r, 0, r, 0, { "x" })
  end
  local y_n = 0
  -- one member: the notebook open in `mode` with the cursor on c3's `c = a * 2`; `start(buf, c)` sends the request;
  -- `variant` "arrive" (outputs drawn in c1 while it is out), "edit" (a character typed into c3 while it is out)
  -- or "none" (nothing happens); `observe(buf, c, variant, now)` judges once the answer is in
  -- (`variant` "between": the outputs drawn opts.between ms after the ask, after the server's answer and before the
  -- kernel client's; opts.wait: how long the answers are waited for after the arrival, 700 ms by default; opts.method:
  -- the method of the request `start` sends, whose answer is waited for, however late, before `observe` judges:
  -- "stream" and "typing" keep changing the notebook until it is in, "none" waits for it)
  local function y_run(label, mode, variant, start, observe, opts)
    opts = opts or {}
    y_n = y_n + 1
    local buf = f18_open("y" .. y_n, "command", YN)
    local c = client_of(buf, "ywin")
    -- a notebook whose code has been changed before (Neovim's version of a buffer that was never changed is 0, which
    -- no check reads, and a server is sent nothing for outputs): c1's output is replaced, and its code changed and
    -- changed back, so the server holds a version above 0 (the case of a server still at 0: Y3v0)
    if not opts.at_open then
      O.arrive_now(buf, 1, "uno\n")
      change_code_once(buf, YN)
      chk(label .. ": the server holds a version above 0 (precondition)", (held(c, buf) or {}).version ~= nil and held(c, buf).version > 0)
    else
      chk(label .. ": the server holds the version of the open, 0 (precondition)", (held(c, buf) or {}).version == 0)
    end
    -- the cursor is in c3 when the cell edit mode is entered, so that c3 is the cell being edited
    local crow = buf_row(buf, "c = a * 2")
    vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
    if mode == "edit" then CM.enter_edit(buf) end
    vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
    local rows0 = vim.api.nvim_buf_line_count(buf)
    printed = {}
    start(buf, c)
    -- opts.method: the requests of that method out for this buffer right after the ask (or at the first change), whose
    -- answers the member waits for (still_out)
    local out = {}
    local function note_out()
      for id, r in pairs(c and c.requests or {}) do
        if r.type == "pending" and r.method == opts.method and r.bufnr == buf then out[id] = true end
      end
    end
    local function still_out()
      for id in pairs(out) do
        local r = c.requests[id]
        if r and r.type == "pending" then return true end
      end
      return false
    end
    if opts.method then note_out() end
    local mid
    if variant == "stream" or variant == "typing" then
      -- the notebook changes every 100 ms while the answers are out (a stream of output, or of typing). The answer
      -- comes the server's 300 ms after the ask plus the round trip, which a loaded host stretches past the five
      -- changes (a 3-vCPU CI VM took the codeLens answer of [edit, stream] past them, and the check read no lens
      -- at all): so with opts.method the changes go on, every 100 ms, while a request of that method that was out
      -- when they started is still pending (at most 5 s more), and the last change comes after its answer was read
      local function change(k)
        if variant == "stream" then O.arrive_now(buf, 1, k % 2 == 1 and LINES3 or "uno\ndos\ntres\n") else type_in_c3(buf) end
      end
      for k = 1, 5 do
        change(k)
        if k == 1 then mid = lines_of(buf) end
        if opts.method and next(out) == nil then note_out() end
        if k < 5 then vim.wait(100) end
      end
      local more = 0
      while opts.method and still_out() and more < 50 do
        vim.wait(100)
        more = more + 1
        change(5 + more)
      end
      vim.wait(30)
    else
      if variant == "between" then vim.wait(opts.between or 450) end
      if variant == "arrive" or variant == "between" then O.arrive_now(buf, 1, LINES3) elseif variant == "edit" then type_in_c3(buf) end
      mid = lines_of(buf)
    end
    local rows1 = vim.api.nvim_buf_line_count(buf)
    if variant == "arrive" or variant == "stream" or variant == "between" then
      chk(label .. ": the outputs added rows while the answer was out (precondition)", rows1 > rows0, rows0 .. " then " .. rows1)
      chk(label .. ": and the cursor is on c3's `c = a * 2` still (precondition)",
          vim.api.nvim_win_get_cursor(0)[1] - 1 == buf_row(buf, "c = a * 2"))
    end
    if variant ~= "stream" and variant ~= "typing" then
      vim.wait(opts.wait or 700)
      -- (with opts.method, and the answer still out on a loaded host: until it was read, at most 5 s more)
      if opts.method and still_out() then
        vim.wait(5000, function() return not still_out() end, 20)
        vim.wait(30)
      end
    end
    observe(buf, c, variant, mid)
    close_floats()
    f18_close(buf)
  end

  -- ═══ Y1: hover ═══
  io.write("-- Y1 hover\n")
  for _, mode in ipairs({ "command", "edit" }) do
    for _, variant in ipairs({ "arrive", "none", "edit" }) do
      if variant ~= "edit" or mode == "edit" then
        local label = ("Y1 hover [%s, %s]"):format(mode, variant == "edit" and "control: a character typed into c3" or variant)
        y_run(label, mode, variant, function() vim.lsp.buf.hover() end, function(buf)
          local want = window_wanted(variant)
          chk(label .. window_says(want, variant, "the answer's text"), float_has("mark row") == want, vim.inspect(floats()))
        end)
      end
    end
  end

  -- ═══ Y2: signatureHelp, inlayHint, documentHighlight, codeLens ═══
  io.write("-- Y2 signatureHelp, inlayHint, documentHighlight, codeLens\n")
  local function hl_marks(buf)
    local out = {}
    for name, ns in pairs(vim.api.nvim_get_namespaces()) do
      if name:find("reference", 1, true) then
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})) do out[#out + 1] = m[2] end
      end
    end
    return out
  end
  for _, mode in ipairs({ "command", "edit" }) do
    for _, variant in ipairs({ "arrive", "none", "edit" }) do
      if variant ~= "edit" or mode == "edit" then
        local ctl = variant == "edit" and "control: a character typed into c3" or variant
        local label = ("Y2 signatureHelp [%s, %s]"):format(mode, ctl)
        y_run(label, mode, variant, function() vim.lsp.buf.signature_help() end, function()
          local want = window_wanted(variant)
          chk(label .. window_says(want, variant, "the signature"), float_has("mark(x) row") == want, vim.inspect(floats()))
        end)
      end
    end
    -- inlay hints and code lenses are asked again whenever the buffer is told of a change (LspNotify, a timer), so
    -- while the notebook keeps changing every answer is stale for Neovim: the hint must be there while it streams
    for _, variant in ipairs({ "stream", "none", "typing" }) do
      if variant ~= "typing" or mode == "edit" then
        local ctl = variant == "typing" and "control: a character typed into c3 every 100 ms" or variant
        local label = ("Y2 inlayHint [%s, %s]"):format(mode, ctl)
        y_run(label, mode, variant, function(buf) vim.lsp.inlay_hint.enable(true, { bufnr = buf }) end, function(buf)
          local want = variant ~= "typing"
          local rows = {}
          for _, h in ipairs(vim.lsp.inlay_hint.get({ bufnr = buf })) do rows[#rows + 1] = h.inlay_hint.position.line end
          local mrow = buf_row(buf, "# MARK")
          chk(label .. (want and (": the hint is drawn on the row of # MARK now (" .. tostring(mrow) .. ") before the stream ends")
              or ": no hint while the code changes (Neovim's own rule)"),
              want and (#rows == 1 and rows[1] == mrow) or (not want and #rows == 0), vim.inspect(rows))
          vim.lsp.inlay_hint.enable(false, { bufnr = buf })
        end, { method = "textDocument/inlayHint" })
        -- (Neovim 0.12: vim.lsp.codelens.enable, asked again after every change and judged by its version; 0.11 has
        -- no enable: one vim.lsp.codelens.refresh, drawn with no version check, read where it is drawn)
        label = ("Y2 codeLens [%s, %s]"):format(mode, ctl)
        local lens12 = vim.lsp.codelens.enable ~= nil
        y_run(label, mode, variant, function(buf)
          if lens12 then vim.lsp.codelens.enable(true, { bufnr = buf }) else vim.lsp.codelens.refresh({ bufnr = buf }) end
        end, function(buf)
          local want = variant ~= "typing" or not lens12
          local rows = {}
          if lens12 then
            for _, l in ipairs(vim.lsp.codelens.get({ bufnr = buf })) do rows[#rows + 1] = l.lens.range.start.line end
          else
            for name, ns in pairs(vim.api.nvim_get_namespaces()) do
              if name:find("nvim.lsp.codelens", 1, true) then
                for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})) do rows[#rows + 1] = m[2] end
              end
            end
          end
          local mrow = buf_row(buf, "# MARK")
          chk(label .. (want and (": the lens is on the row of # MARK now (" .. tostring(mrow) .. ") before the stream ends"
              .. (variant == "typing" and " (Neovim 0.11's own rule)" or "")) or ": no lens while the code changes (Neovim's own rule)"),
              want and (#rows == 1 and rows[1] == mrow) or (not want and #rows == 0), vim.inspect(rows))
          if lens12 then vim.lsp.codelens.enable(false, { bufnr = buf }) else vim.lsp.codelens.clear(nil, buf) end
        end, { method = "textDocument/codeLens" })
      end
    end
  end
  -- documentHighlight: Neovim has no staleness check, the rows are the layout's now (the control is the same)
  for _, mode in ipairs({ "command", "edit" }) do
    for _, variant in ipairs({ "arrive", "none" }) do
      local label = ("Y2 documentHighlight [%s, %s]"):format(mode, variant)
      y_run(label, mode, variant, function() vim.lsp.buf.document_highlight() end, function(buf)
        local rows = hl_marks(buf)
        local mrow = mark_buf(buf)
        local ok = #rows > 0
        for _, r in ipairs(rows) do ok = ok and r == mrow end
        chk(label .. ": the highlight is on the row of # MARK now (" .. tostring(mrow) .. ")", ok, vim.inspect(rows))
        vim.lsp.buf.clear_references()
      end)
    end
  end

  -- ═══ Y3: rename to dc_aa (documentChanges with the server's version) ═══
  io.write("-- Y3 rename with documentChanges\n")
  for _, mode in ipairs({ "command", "edit" }) do
    for _, variant in ipairs({ "arrive", "none", "edit" }) do
      if variant ~= "edit" or mode == "edit" then
        local label = ("Y3 rename dc_aa [%s, %s]"):format(mode, variant == "edit" and "control: a character typed into c3" or variant)
        y_run(label, mode, variant, function(buf)
          vim.lsp.buf.rename("dc_aa", { name = "ywin" })
        end, function(buf, _, _, mid)
          local now = lines_of(buf)
          if variant == "edit" then
            chk(label .. ": Neovim refuses the edit (`newer than edits`) and nothing is renamed",
                printed_has("newer than edits") and buf_row(buf, "a = 1") ~= nil and buf_row(buf, "dc_aa = 1") == nil,
                vim.inspect(printed))
          else
            local renamed = { ["a = 1"] = "dc_aa = 1", ["print(a)"] = "print(dc_aa)", ["b = a + 1"] = "b = dc_aa + 1",
                              ["c = a * 2"] = "c = dc_aa * 2" }
            local want = {}
            for i, l in ipairs(mid) do want[i] = renamed[l] or l end
            chk(label .. ": every `a` is renamed on the right rows and nothing else changed", vim.deep_equal(now, want),
                dump(now) .. " wanted " .. dump(want))
            chk(label .. ": no `newer than edits`", not printed_has("newer than edits"), vim.inspect(printed))
          end
        end)
      end
    end
  end
  -- Y3v0: the same with a server that holds the version of the open, 0 (no change of code since it, only outputs,
  -- which are sent nothing): Neovim checks no edit of version 0, so the bridge gives an edit computed on code that is
  -- not the code now a version Neovim refuses, and one computed on the code now the changedtick
  for _, variant in ipairs({ "arrive", "edit" }) do
    local label = ("Y3v0 rename dc_aa, the server at version 0 [edit, %s]"):format(variant == "edit"
      and "control: a character typed into c3" or variant)
    y_run(label, "edit", variant, function()
      vim.lsp.buf.rename("dc_aa", { name = "ywin" })
    end, function(buf, _, _, mid)
      local now = lines_of(buf)
      if variant == "edit" then
        chk(label .. ": Neovim refuses the edit (`newer than edits`) and nothing is renamed",
            printed_has("newer than edits") and buf_row(buf, "a = 1") ~= nil and buf_row(buf, "dc_aa = 1") == nil,
            vim.inspect(printed))
      else
        local renamed = { ["a = 1"] = "dc_aa = 1", ["print(a)"] = "print(dc_aa)", ["b = a + 1"] = "b = dc_aa + 1",
                          ["c = a * 2"] = "c = dc_aa * 2" }
        local want = {}
        for i, l in ipairs(mid) do want[i] = renamed[l] or l end
        chk(label .. ": every `a` is renamed on the right rows and nothing else changed", vim.deep_equal(now, want),
            dump(now) .. " wanted " .. dump(want))
        chk(label .. ": no `newer than edits`", not printed_has("newer than edits"), vim.inspect(printed))
      end
    end, { at_open = true })
  end

  -- ═══ Y4: workspace/applyEdit with a version (fake.applydc) ═══
  io.write("-- Y4 applyEdit with a version\n")
  for _, mode in ipairs({ "command", "edit" }) do
    for _, variant in ipairs({ "arrive", "none", "edit" }) do
      if variant ~= "edit" or mode == "edit" then
        local label = ("Y4 fake.applydc [%s, %s]"):format(mode, variant == "edit" and "control: a character typed into c3" or variant)
        local srow
        y_run(label, mode, variant, function(buf, c)
          srow = buf_row(buf, "c = a * 2")
          c:exec_cmd({ title = "fake.applydc", command = "fake.applydc", arguments = { vim.uri_from_bufnr(buf), srow } }, { bufnr = buf })
        end, function(buf)
          local fixed = buf_row(buf, "# fixed")
          local crow = buf_row(buf, "c = a * 2")
          if variant == "edit" then
            chk(label .. ": Neovim refuses the edit (`newer than edits`), no `# fixed` row", printed_has("newer than edits") and fixed == nil,
                vim.inspect(printed))
          else
            chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now", fixed ~= nil and crow ~= nil and fixed == crow - 1,
                tostring(fixed) .. " above " .. tostring(crow))
            chk(label .. ": and no `newer than edits`", not printed_has("newer than edits"), vim.inspect(printed))
          end
        end)
      end
    end
  end

  -- ═══ Y2 completion (vim.lsp.completion): in the insert mode of the cell being edited, outputs drawn in c1 while the
  -- answer is out. Neovim drops a completion answer whose cursor row is not the row it was asked on; the plugin's
  -- drawing moved it, so the row Neovim keeps is moved with it and the item is offered ═══
  io.write("-- Y2 completion\n")
  vim.lsp.enable("ycomp")
  for _, variant in ipairs({ "arrive", "none" }) do
    local label = ("Y2 completion [edit mode, %s]"):format(variant)
    local path = write_nb("f19_comp" .. variant, {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2\nc", id = "c3" },
    })
    local buf = edit(path)
    vim.cmd("buffer " .. buf)
    settle(buf, { "ycomp" })
    local cc = client_of(buf, "ycomp")
    local crow = buf_row(buf, "c")
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    CM.enter_edit(buf)
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    vim.lsp.completion.enable(true, cc.id, buf, { autotrigger = false })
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
    f18_close(buf)
  end
  -- ═══ Y1 and Y2 when another client answers after the frame. jupynvim's own kernel client (lsp/kernel.lua) is on
  -- every notebook and offers hover and completion, and while the kernel runs a cell its inspect and complete wait
  -- for it, so it answers last. Neovim judges a hover by the context of the client that answered last, and its
  -- completion checks the cursor's row once every client it asked has answered. The busy kernel is played by the
  -- backend the client asks (J._live_client), which answers 800 ms late with an error, as the backend does when a
  -- kernel does not answer in time; the outputs are drawn right after the ask ("arrive"), between the server's
  -- answer (300 ms) and the kernel client's ("between"), or every 100 ms, a row more each time, until the menu shows
  -- ("stream") ═══
  io.write("-- Y1 and Y2 with the kernel client answering last\n")
  local function busy_kernel(buf, delay)
    local live0 = J._live_client
    local nb = NB.get(buf)
    local asked = {}
    J._live_client = function(n)
      if n ~= nil and n == nb then
        return { call = function(_, method, _, cb)
          asked[#asked + 1] = method
          vim.defer_fn(function() cb({ message = "the kernel did not answer in time" }, nil) end, delay)
          return true
        end }
      end
      return live0(n)
    end
    return asked, function() J._live_client = live0 end
  end
  local function kernel_client(buf) return client_of(buf, "jupynvim_kernel") end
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
        local label = ("Y1 hover, the kernel client answering last [%s, %s]"):format(mode,
          variant == "edit" and "control: a character typed into c3" or variant)
        local asked, restore = {}, function() end
        y_run(label, mode, variant, function(buf)
          chk(label .. ": the kernel client is on the notebook (precondition)", kernel_client(buf) ~= nil)
          asked, restore = busy_kernel(buf, 800)
          vim.lsp.buf.hover()
        end, function(buf)
          restore()
          chk(label .. ": the kernel client was asked (precondition)", vim.tbl_contains(asked, "inspect"), dump(asked))
          local want = window_wanted(variant)
          chk(label .. window_says(want, variant, "the server's answer"), float_has("mark row") == want, vim.inspect(floats()))
          -- the server's answer was kept while the kernel client's was out (and the outputs were drawn meanwhile in
          -- "between"): the range Neovim highlights is the server's `# MARK` row as it is now
          if want and HOVER_NS then
            local rows = hover_rows(buf)
            chk(label .. ": the hovered range is highlighted on the rows now (c3's `# MARK`)",
                #rows > 0 and rows[1] == mark_buf(buf) and rows[#rows] == mark_buf(buf),
                ("highlighted rows %s, `# MARK` now on row %s"):format(dump(rows), tostring(mark_buf(buf))))
          end
        end, { wait = variant == "between" and 950 or 1300 })
      end
    end
  end
  -- ═══ Y1 for the other requests Neovim judges once every client answered (vim.lsp.buf_request_all: the locations,
  -- references, code actions, code lenses, folding ranges): two servers answer 300 and 900 ms late, the outputs drawn
  -- in between ("between"), so the earlier answer is kept while the rows move; the rows of both are the rows now when
  -- Neovim reads them. Control: a character typed into c3 and the outputs drawn: the earlier answer keeps the rows the
  -- server gave (Neovim's own rule, as on a file whose text changed). Members: the definition and the references
  -- (their locations, through on_list; the references asked on `# MARK`), a code action of the earlier server picked
  -- and applied. (Neovim 0.12: these go through vim.lsp.buf_request_all there; 0.11 judges them in loops of its own,
  -- in the hardening list) ═══
  io.write("-- Y1 two servers answering apart, the outputs drawn in between\n")
  if vim.fn.has("nvim-0.12") == 1 then
    local two_caps = vim.json.encode({ textDocumentSync = { openClose = true, change = 2 }, definitionProvider = true,
                                       referencesProvider = true, codeActionProvider = true })
    for _, n in ipairs({ { "yearly", "300" }, { "ylate", "900" } }) do
      vim.lsp.config(n[1], {
        cmd = { "python3", "-I", FAKE, "--log", tmp .. "/" .. n[1] .. ".log", "--caps", two_caps, "--name", n[1],
                "--answer-delay", n[2], "--rows" },
        filetypes = { "python" },
      })
    end
    vim.lsp.enable({ "yearly", "ylate" })
    local select0 = vim.ui.select
    for _, member in ipairs({ "definition", "references", "codeAction" }) do
      for _, variant in ipairs({ "between", "none", "edit" }) do
        local label = ("Y1 %s, two servers answering apart [command, %s]"):format(member,
          variant == "edit" and "control: a character typed into c3, outputs drawn" or variant)
        y_n = y_n + 1
        local buf = f18_open("y2s" .. y_n, "command", { "yearly", "ylate" })
        local early, late = client_of(buf, "yearly"), client_of(buf, "ylate")
        chk(label .. ": both servers are on the notebook (precondition)", early ~= nil and late ~= nil)
        O.arrive_now(buf, 1, "uno\n")
        vim.wait(300)
        local crow = buf_row(buf, "c = a * 2")
        if member == "references" then
          vim.api.nvim_win_set_cursor(0, { mark_buf(buf) + 1, 2 })
        else
          vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
        end
        local mark0 = mark_buf(buf)
        local got, picked = nil, nil
        if member == "definition" then
          vim.lsp.buf.definition({ on_list = function(t) got = t end })
        elseif member == "references" then
          vim.lsp.buf.references(nil, { on_list = function(t) got = t end })
        else
          vim.ui.select = function(items, _, on_choice)
            got = items
            for _, it in ipairs(items) do
              if early and it.ctx and it.ctx.client_id == early.id then picked = it end
            end
            on_choice(picked)
          end
          vim.lsp.buf.code_action()
        end
        -- the notebook changes between the two answers: the earlier server's (300 ms) is in and the later one's
        -- (900 ms) is still out. A loaded host stretches the earlier round trip past the 450 ms waited here, and an
        -- answer that reaches Neovim after the typed character is kept in the layout of the typed text, so its rows go
        -- with the outputs drawn after it, which the control cannot tell from Neovim's own rule: so the change waits for
        -- the earlier answer (at most 5 s more), and the later one must still be out (precondition)
        local function out_of(cl)
          for _, r in pairs(cl and cl.requests or {}) do
            if r.type == "pending" and r.bufnr == buf then return true end
          end
          return false
        end
        vim.wait(450)
        if variant ~= "none" then
          vim.wait(5000, function() return not out_of(early) end, 10)
          vim.wait(30)
          chk(label .. ": the earlier server's answer is in and the later one's is out when the notebook changes (precondition)",
              not out_of(early) and out_of(late))
        end
        if variant == "edit" then type_in_c3(buf) end
        if variant ~= "none" then O.arrive_now(buf, 1, LINES3) end
        vim.wait(5000, function() return got ~= nil end, 20)
        vim.wait(100)
        vim.ui.select = select0
        local mark1 = member == "codeAction" and (buf_row(buf, "c = a * 2") + 1) or mark_buf(buf)
        if variant ~= "none" then
          chk(label .. ": the outputs moved `# MARK` while the later answer was out (precondition)", mark1 ~= mark0,
              tostring(mark0) .. " then " .. tostring(mark1))
        end
        if member ~= "codeAction" then
          local rows = {}
          for _, it in ipairs((got or {}).items or {}) do rows[#rows + 1] = it.lnum - 1 end
          -- (the other servers of this spec that answer a definition with --rows are in the round too)
          chk(label .. ": Neovim lists a place from each server (precondition)", #rows >= 2, dump(rows))
          if variant == "edit" then
            local seen = {}
            for _, r in ipairs(rows) do seen[r] = true end
            chk(label .. ": the earlier server's place keeps the row it gave (" .. tostring(mark0) .. ")", seen[mark0] == true
                and seen[mark1] == true, dump(rows))
          else
            chk(label .. ": every place is on the row of `# MARK` now (" .. tostring(mark1) .. ")", same_rows(rows, mark1),
                dump(rows))
          end
        else
          chk(label .. ": Neovim offers an action from each server, and the earlier one's was picked (precondition)",
              type(got) == "table" and #got >= 2 and picked ~= nil, dump(got and #got))
          -- (the edit names the row of `# MARK`: right below c3's `c = a * 2`)
          local lines = lines_of(buf)
          local want = buf_row(buf, "c = a * 2") + 1
          if variant == "edit" then
            chk(label .. ": the earlier server's edit is applied on the row it gave, not moved (`# MARK` stays)",
                lines[want + 1] == "# MARK", dump({ lines[want - 1], lines[want], lines[want + 1] }))
          else
            local marked = {}
            for i, l in ipairs(lines) do
              if l:find("MARKED", 1, true) then marked[#marked + 1] = i - 1 end
            end
            chk(label .. ": the earlier server's edit is applied on the row of `# MARK` now (" .. want .. ")",
                #marked == 1 and marked[1] == want and lines[want + 1] == "# MARKED", dump(marked))
          end
        end
        f18_close(buf)
      end
    end
    vim.ui.select = select0
    vim.lsp.enable({ "yearly", "ylate" }, false)
    for _, n in ipairs({ "yearly", "ylate" }) do
      for _, cl in ipairs(vim.lsp.get_clients({ name = n })) do cl:stop(true) end
    end
  end

  -- the completion asked in insert mode of c3's last row `c` of notebook `buf` (the completion of every client in
  -- `ids` on, as Neovim's docs show it in an LspAttach), with `during()` run while the answers are out; what the menu
  -- offers once it shows (or after `ms`), and the rows the outputs added and the cursor moved meanwhile; `ask` asks
  -- (vim.lsp.completion.get by default)
  local function comp_in_c3(buf, ids, during, ms, ask)
    local crow = buf_row(buf, "c")
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    CM.enter_edit(buf)
    vim.api.nvim_win_set_cursor(0, { crow + 1, 1 })
    for _, id in ipairs(ids) do vim.lsp.completion.enable(true, id, buf, { autotrigger = false }) end
    local got = {}
    local function items() return vim.fn.complete_info({ "items" }).items or {} end
    _G.__y_comp = function()
      got.mode = vim.api.nvim_get_mode().mode
      local r0 = vim.api.nvim_buf_line_count(buf)
      local row0 = vim.api.nvim_win_get_cursor(0)[1]
      if ask then ask() else vim.lsp.completion.get() end
      during(function() return #items() > 0 end)
      vim.wait(ms or 2000, function() return #items() > 0 end, 20)
      got.items = vim.tbl_map(function(i) return i.word end, items())
      got.added = vim.api.nvim_buf_line_count(buf) - r0
      got.moved = vim.api.nvim_win_get_cursor(0)[1] - row0
    end
    vim.api.nvim_feedkeys(vim.keycode("A<Cmd>lua __y_comp()<CR><Esc>"), "nx", false)
    _G.__y_comp = nil
    return got
  end
  -- ("omnifunc": the LSP omnifunc Neovim sets on an LspAttach, i_CTRL-X_CTRL-O, which asks every client attached
  -- that offers completion, the outputs drawn as in "between")
  for _, variant in ipairs({ "arrive", "between", "stream", "omnifunc", "none", "edit" }) do
    local label = ("Y2 completion, the kernel client answering last [edit mode, %s]"):format(
      variant == "edit" and "control: a character typed into c3, outputs drawn" or variant)
    local path = write_nb("f19_kcomp" .. variant, {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2\nc", id = "c3" },
    })
    local buf = edit(path)
    vim.cmd("buffer " .. buf)
    settle(buf, { "ycomp" })
    local cc, kc = client_of(buf, "ycomp"), kernel_client(buf)
    chk(label .. ": the kernel client is on the notebook (precondition)", kc ~= nil)
    local asked, restore = busy_kernel(buf, 800)
    local got = comp_in_c3(buf, { cc.id, kc and kc.id or nil }, function(shown)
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
          if shown() then break end
          -- (the output grows by a row with every frame, as a stream does)
          O.arrive_now(buf, 1, string.rep("line\n", k + 1))
          vim.wait(100)
        end
      end
    end, nil, variant == "omnifunc" and function() vim.lsp.omnifunc(1, "") end or nil)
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
    f18_close(buf)
  end

  -- ═══ Y1 and Y2 with a real kernel: c1 prints a line every 50 ms; K and completion on c3 while it runs, the kernel's
  -- own inspect and complete waiting for the cell (the kernel client answers last) ═══
  io.write("-- Y1 and Y2 with a real kernel running a cell\n")
  do
    local label = "Y1 and Y2 with a real kernel running a cell"
    local path = write_nb("f19_real", {
      { "code", "import time\nfor i in range(300):\n    print('line', i, flush=True)\n    time.sleep(0.05)", id = "c1" },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2\n# MARK\nc", id = "c3" },
    })
    local buf = edit(path)
    vim.cmd("buffer " .. buf)
    settle(buf, { "ywin", "ycomp" })
    local nb = NB.get(buf)
    J.start_kernel(buf)
    local up = vim.wait(60000, function() return nb.kernel_started == true end, 50)
    chk(label .. ": the kernel started (precondition)", up, tostring(nb.kernel_started))
    local kc = kernel_client(buf)
    chk(label .. ": the kernel client is on the notebook (precondition)", kc ~= nil)
    local function busy()
      local st = nb.cell_state and nb.cell_state["c1"]
      return st ~= nil and st.exec_state == "busy"
    end
    -- (c1 runs again once the last run's outputs, its stream and the interrupt's error, are gone)
    local function run_c1()
      CM.enter_command(buf)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      J.run_cell(buf)
      local outs = function() return nb.cells[1].outputs or {} end
      local ok = vim.wait(15000, function() return busy() and #outs() == 1 and outs()[1].output_type == "stream" end, 20)
      vim.wait(300)
      return ok
    end
    local function end_c1()
      pcall(J.interrupt_kernel, buf)
      vim.wait(15000, function() return not busy() end, 50)
      vim.wait(300)
    end
    for _, mode in ipairs({ "command", "edit" }) do
      local lab = ("%s [hover, %s mode]"):format(label, mode)
      chk(lab .. ": c1 runs and prints (precondition)", run_c1())
      local crow = buf_row(buf, "c = a * 2")
      vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
      if mode == "edit" then CM.enter_edit(buf) end
      crow = buf_row(buf, "c = a * 2")
      vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
      local rows0 = vim.api.nvim_buf_line_count(buf)
      vim.lsp.buf.hover()
      local shown = vim.wait(5000, function() return float_has("mark row") end, 20)
      chk(lab .. ": the cell printed while the answers were out (precondition)",
          vim.api.nvim_buf_line_count(buf) > rows0 and busy(), rows0 .. " then " .. vim.api.nvim_buf_line_count(buf))
      chk(lab .. ": a float holds the server's answer while the cell runs", shown, vim.inspect(floats()))
      if shown and HOVER_NS then
        -- (the server answered at once, the kernel client 2 s later, with the cell's rows drawn meanwhile)
        local rows, mk = hover_rows(buf), buf_row(buf, "# MARK")
        chk(lab .. ": the hovered range is highlighted on the rows now (c3's `# MARK`)",
            #rows > 0 and rows[1] == mk and rows[#rows] == mk,
            ("highlighted rows %s, `# MARK` now on row %s"):format(dump(rows), tostring(mk)))
      end
      close_floats()
      end_c1()
    end
    do
      local lab = label .. " [completion]"
      chk(lab .. ": c1 runs and prints (precondition)", run_c1())
      local ids = {}
      for _, n in ipairs({ "ywin", "ycomp", "jupynvim_kernel" }) do
        local cl = client_of(buf, n)
        if cl then ids[#ids + 1] = cl.id end
      end
      local got = comp_in_c3(buf, ids, function() end, 5000)
      chk(lab .. ": the cell printed while the answers were out (precondition)", (got.added or 0) > 0 and got.moved == got.added
          and busy(), dump(got))
      chk(lab .. ": the item `c` is offered while the cell runs", vim.tbl_contains(got.items or {}, "c"), dump(got.items))
      end_c1()
    end
    pcall(J.stop_kernel, buf)
    f18_close(buf)
  end

  -- ═══ Y1 and Y2 in a session, Neovim's main loop turning (a child Neovim, tests/lib/lsp/mainloop.lua). There every
  -- output frame drawn above the cursor moves the cursor's row, and Neovim fires CursorMoved (CursorMovedI in insert
  -- mode) at its next turn, which closes the float it opened (vim.lsp.util.open_floating_preview); vim.wait never
  -- reaches that check. A float opened on a notebook stays while only the plugin's drawing moves the cursor, beside the
  -- text it is about (and a hover's highlighted range on its rows); a real move (j) or typing still closes it, and so
  -- does a frame once the code changed ═══
  io.write("-- Y1 and Y2 in a session whose main loop turns\n")
  do
    local ML = dofile(ROOT .. "/tests/lib/lsp/mainloop.lua")
    local hover = "vim.lsp.buf.hover()"
    local DIAG = [[
      local C = _G.__jnv_ml
      local r = C.row("c = a * 2")
      vim.diagnostic.set(vim.api.nvim_create_namespace("y_mainloop"), C.buf,
        { { lnum = r, col = 4, end_col = 5, message = "mark diagnostic", severity = vim.diagnostic.severity.WARN } })
      vim.diagnostic.open_float()
    ]]
    ML.float_cases(chk, {
      root = ROOT, label = "Y1 and Y2 in a session", path = f18_path, word = "c = a * 2", col = 4, edit_row = "b = a + 1",
      servers = { { "ymain", { "python3", "-I", FAKE, "--log", tmp .. "/ymain.log", "--caps", vim.json.encode(y_caps()),
                               "--name", "ymain", "--edits", "--rows" } } },
      cases = {
        { name = "hover, command mode", mode = "command", ask = hover, text = "mark row", hover_row = "# MARK",
          close = "j", close_says = "j" },
        { name = "hover, cell edit mode", mode = "edit", ask = hover, text = "mark row", hover_row = "# MARK",
          close = "j", close_says = "j" },
        { name = "hover, cell edit mode, typing", mode = "edit", ask = hover, text = "mark row", hover_row = "# MARK",
          close = "ix", close_says = "a character typed" },
        { name = "signatureHelp, cell edit mode, insert mode", mode = "edit", keys = "A",
          ask = "vim.lsp.buf.signature_help()", text = "mark(x) row", close = "x", close_says = "a character typed" },
        { name = "the diagnostic float, command mode", mode = "command", ask = DIAG, text = "mark diagnostic",
          close = "j", close_says = "j" },
        { name = "hover, command mode, control: the code changed, then a frame", mode = "command", ask = hover,
          text = "mark row", code_first = true },
      },
    })
  end
  vim.lsp.enable("ycomp", false)
  for _, cl in ipairs(vim.lsp.get_clients({ name = "ycomp" })) do cl:stop(true) end


  vim.lsp.enable("ywin", false)
  for _, cl in ipairs(vim.lsp.get_clients({ name = "ywin" })) do cl:stop(true) end

  -- ═══ F22 and F25 (T24): an edit applied after a menu, an input or any delay lands on the rows as they are then ═══
  -- The rule: every edit the bridge hands Neovim for a notebook is stamped with the buffer, the changedtick, the layout
  -- and the offset encoding of the moment its rows were put on the buffer; when Neovim applies it and the changedtick
  -- moved since while the code is the stamp's, its rows are moved from that layout to the layout now (a multi-row edit by
  -- its hunks first, F25) and a TextDocumentEdit's version becomes the changedtick now; when the code changed, Neovim's
  -- own rule stands (a versioned edit is refused with `newer than edits`, an unversioned one is applied at its rows, as
  -- on a file). `vim.ui.select` is replaced by a menu that picks 1000 ms after it is shown, and 40 output rows are
  -- drawn into c1 meanwhile (the notebook's rows above c3 move).
  --   Z1  a code action picked from the menu (documentChanges with the server's version; changes), command and edit
  --       mode, a notebook with a markdown cell first as well; controls: no outputs, and a character typed into c3
  --   Z1w a whole-document code action (--whole-doc --whole-doc-keep: one edit that replaces the whole document, made
  --       on the rows the server holds), with and without output rows drawn after the open and before the ask
  --   Z2  a completion's additionalTextEdits (auto-import) accepted after the menu showed (H1216)
  --   Z4  controls: a code action applied at once (apply = true), a resolved action, a command whose server answer is
  --       a workspace/applyEdit, a server's applyEdit 1 s after its command, rename after a prompt, formatting
  --   Z5  a round of two code-action servers whose first answer is kept while outputs arrive (H1400)
  io.write("-- F22 Z an edit applied after a menu, an input or any delay\n")
  vim.lsp.enable(ALL, false)
  for _, n in ipairs(ALL) do
    for _, cl in ipairs(vim.lsp.get_clients({ name = n })) do cl:stop(true) end
  end
  local notify_before_z = vim.notify
  local zmsgs = {}
  vim.notify = function(msg, lvl) zmsgs[#zmsgs + 1] = { tostring(msg), lvl or vim.log.levels.INFO } end
  local function z_warns()
    local out = {}
    for _, m in ipairs(zmsgs) do
      if m[2] >= vim.log.levels.WARN then out[#out + 1] = m[1] end
    end
    return out
  end
  local MENU_MS = 1000
  local OUT40 = {}
  for i = 1, 40 do OUT40[i] = "out " .. i end
  OUT40 = table.concat(OUT40, "\n") .. "\n"
  local OUT4 = "lag a\nlag b\nlag c\nlag d\n"
  local function z_caps(o)
    o = o or {}
    return {
      textDocumentSync = { openClose = true, change = 2, save = { includeText = true } },
      codeActionProvider = o.resolve and { resolveProvider = true } or true, renameProvider = true,
      documentFormattingProvider = true, completionProvider = { resolveProvider = o.comp_resolve == true },
      executeCommandProvider = { commands = { "fake.apply", "fake.applydc" } },
    }
  end
  local z_n = 0
  local function z_server(flags, caps)
    z_n = z_n + 1
    local name = "zfake" .. z_n
    local cmd = { "python3", "-I", FAKE, "--log", tmp .. "/" .. name .. ".log", "--caps", vim.json.encode(caps or z_caps()),
                  "--name", name, "--edits" }
    vim.list_extend(cmd, flags or {})
    vim.lsp.config(name, { cmd = cmd, filetypes = { "python" } })
    vim.lsp.enable(name)
    return name
  end
  local function z_stop(names)
    for _, n in ipairs(names) do
      vim.lsp.enable(n, false)
      for _, cl in ipairs(vim.lsp.get_clients({ name = n })) do cl:stop(true) end
    end
    vim.wait(1500, function()
      for _, n in ipairs(names) do
        if #vim.lsp.get_clients({ name = n }) > 0 then return false end
      end
      return true
    end, 10)
  end
  local ZCELLS = {
    plain = {
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2", id = "c3" },
    },
    md_first = {
      { "markdown", "# Title", id = "c0" },
      { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "notes", id = "c2" },
      { "code", "b = a + 1\nc = a * 2", id = "c3" },
    },
    -- the rows --whole-doc-keep changes: `x=1` and the two-space indent
    whole = {
      { "code", "x=1\ny = x + 1", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
      { "markdown", "# notes", id = "c2" },
      { "code", "z = y * 2\nif z:\n  print(y)", id = "c3" },
    },
  }
  local z_nbn = 0
  -- the notebook `cells` open with the servers `names` settled and changed once (Neovim's version of a buffer that was
  -- never changed is 0, which no check reads), the cursor in c3 on `at`; the index of c1 comes back too
  local function z_open(cells, names, mode, at)
    z_nbn = z_nbn + 1
    local buf = edit(write_nb("zf" .. z_nbn, cells))
    vim.cmd("buffer " .. buf)
    settle(buf, names)
    local ci
    for i, c in ipairs(cells) do
      if c.id == "c1" then ci = i end
    end
    O.arrive_now(buf, ci, "uno\n")
    change_code_once(buf, names)
    local crow = buf_row(buf, at)
    vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
    if mode == "edit" then CM.enter_edit(buf) end
    vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
    return buf, ci
  end
  -- (the servers have been sent what Neovim's change tracking held: a request goes after it)
  local function z_in_step(buf, names)
    for _, n in ipairs(names) do held(client_of(buf, n), buf) end
  end
  local function z_close(buf)
    vim.cmd("buffer " .. bufA)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  local function z_insert_before(rows, row0, text)
    local out = vim.list_slice(rows, 1, row0)
    out[#out + 1] = text
    for i = row0 + 1, #rows do out[#out + 1] = rows[i] end
    return out
  end
  local function z_row_of(rows, text)
    for i, l in ipairs(rows) do
      if l == text then return i - 1 end
    end
  end
  -- vim.ui.select replaced: the menu is "shown" when Neovim calls it and picks the first item `pick(item)` names
  -- MENU_MS later, as a person who read the menu would
  local function z_menu(pick, ms)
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
      end, ms or MENU_MS)
    end
    return st, function() vim.ui.select = orig end
  end
  local function title_is(t) return function(it) return it.action.title == t end end

  -- the same steps on a file of the code view (what the notebook's rows are compared with): the code action picked
  -- after the menu, `variant` "none" or "edit" (a character typed in front of `b = a + 1` meanwhile). Returns what
  -- Neovim did: whether it refused the edit, and the row the `# fixed` row is above
  local function z_file_run(name, rows, title, variant)
    local fname = tmp .. "/zfile" .. z_n .. variant .. ".py"
    vim.fn.writefile(rows, fname)
    vim.cmd("edit " .. vim.fn.fnameescape(fname))
    local fbuf = vim.api.nvim_get_current_buf()
    -- (the notebook's own client is attached to the file too: one client holds both documents)
    local c = vim.lsp.get_clients({ name = name })[1]
    vim.lsp.buf_attach_client(fbuf, c.id)
    poll_for(function() return held(c, fbuf) ~= nil end, 4000)
    -- (a file that was never changed has Neovim's version 0, which no check reads: changed once, as the notebook is)
    vim.api.nvim_buf_set_text(fbuf, 0, 0, 0, 0, { "#" })
    vim.api.nvim_buf_set_text(fbuf, 0, 0, 0, 1, { "" })
    poll_for(function()
      local d = held(c, fbuf)
      return d ~= nil and d.version == vim.lsp.util.buf_versions[fbuf]
    end, 3000)
    local crow = buf_row(fbuf, "c = a * 2")
    vim.api.nvim_win_set_cursor(0, { crow + 1, 4 })
    printed = {}
    local st, restore = z_menu(title_is(title))
    vim.lsp.buf.code_action()
    poll_for(function() return st.shown end, 3000)
    if variant == "edit" then
      local r = buf_row(fbuf, "b = a + 1")
      vim.api.nvim_buf_set_text(fbuf, r, 0, r, 0, { "x" })
    end
    poll_for(function() return st.picked end, MENU_MS + 3000)
    vim.wait(400)
    restore()
    local got = { refused = printed_has("newer than edits") }
    local f = buf_row(fbuf, "# fixed")
    got.fixed_above = f ~= nil and lines_of(fbuf)[f + 2] == "c = a * 2"
    got.rows = lines_of(fbuf)
    vim.cmd("buffer " .. bufA)
    pcall(vim.api.nvim_buf_delete, fbuf, { force = true })
    return got
  end

  -- ═══ Z1: a code action picked from the menu ═══
  io.write("-- Z1 a code action picked from the menu\n")
  for _, form in ipairs({ "dc", "changes" }) do
    local name = z_server(form == "dc" and { "--action-dc" } or nil)
    for _, shape in ipairs({ "plain", "md_first" }) do
      for _, mode in ipairs({ "command", "edit" }) do
        for _, variant in ipairs({ "arrive", "lag", "none", "edit" }) do
          if (variant ~= "edit" or (mode == "edit" and shape == "plain")) and (shape == "plain" or variant == "arrive") then
            local label = ("Z1 code action %s [%s, %s, %s]"):format(form == "dc" and "documentChanges" or "changes", mode, shape,
                variant == "arrive" and "outputs drawn during the menu" or variant == "none" and "control: no outputs"
                or variant == "lag" and "four output rows drawn before the ask, outputs drawn during the menu"
                or "control: a character typed into c3")
            local cells = ZCELLS[shape]
            local buf, ci = z_open(cells, { name }, mode, "c = a * 2")
            if variant == "lag" then
              -- (the server holds the notebook as it was before these rows: the request names its rows, the answer is
              -- moved to the rows now, and the apply moves it again)
              O.arrive_now(buf, ci, OUT4)
              z_in_step(buf, { name })
            end
            local file
            if variant == "edit" then
              -- (the file is opened first: the notebook's state is not touched by it)
              file = z_file_run(name, require("jupynvim.lsp.codeview").text_lines(buf), "fake: edit", "edit")
              vim.cmd("buffer " .. buf)
              vim.api.nvim_win_set_cursor(0, { buf_row(buf, "c = a * 2") + 1, 4 })
            end
            printed, zmsgs = {}, {}
            local st, restore = z_menu(title_is("fake: edit"))
            vim.lsp.buf.code_action()
            chk(label .. ": the menu is shown (precondition)", poll_for(function() return st.shown end, 3000) and st.chosen ~= nil)
            local rows0 = vim.api.nvim_buf_line_count(buf)
            if variant == "arrive" or variant == "lag" then
              vim.wait(300)
              O.arrive_now(buf, ci, OUT40)
              chk(label .. ": the outputs added rows while the menu was open (precondition)", vim.api.nvim_buf_line_count(buf) > rows0 + 30)
            elseif variant == "edit" then
              type_in_c3(buf)
            end
            local mid = lines_of(buf)
            local crow = buf_row(buf, "c = a * 2")
            poll_for(function() return st.picked end, MENU_MS + 3000)
            vim.wait(500)
            restore()
            local now = lines_of(buf)
            if variant == "edit" and form == "dc" then
              chk(label .. ": Neovim refuses the edit (`newer than edits`) and nothing is applied, as on a file",
                  printed_has("newer than edits") and vim.deep_equal(now, mid), dump(printed) .. " " .. dump(now))
              chk(label .. ": the file refuses it the same way", file.refused and buf_row(buf, "# fixed") == nil, dump(file))
            else
              local want = z_insert_before(mid, crow, "# fixed")
              chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now and every other row is as it is now",
                  vim.deep_equal(now, want), dump(now) .. " wanted " .. dump(want))
              chk(label .. ": nothing printed", #printed == 0, dump(printed))
              if variant == "edit" then
                chk(label .. ": the file applies it at its row the same way", file.fixed_above and not file.refused, dump(file))
              end
            end
            chk(label .. ": no warning", #z_warns() == 0, dump(z_warns()))
            z_close(buf)
          end
        end
      end
    end
    z_stop({ name })
  end

  -- ═══ Z1 whole-document: one edit that replaces the whole document, made on the rows the server holds ═══
  io.write("-- Z1 whole-document code action picked from the menu\n")
  for _, form in ipairs({ "changes", "dc" }) do
    local flags = { "--whole-doc", "--whole-doc-keep" }
    if form == "dc" then flags[#flags + 1] = "--action-dc" end
    local name = z_server(flags)
    for _, mode in ipairs({ "command", "edit" }) do
      for _, lag in ipairs({ false, true }) do
        local label = ("Z1 whole-document code action %s [%s, %s]"):format(form == "dc" and "documentChanges" or "changes", mode,
            lag and "four output rows drawn after the open and before the ask" or "outputs drawn during the menu")
        local buf, ci = z_open(ZCELLS.whole, { name }, mode, "z = y * 2")
        if lag then
          O.arrive_now(buf, ci, OUT4)
          z_in_step(buf, { name })
        end
        printed, zmsgs = {}, {}
        local st, restore = z_menu(title_is("fake: edit"))
        vim.lsp.buf.code_action()
        chk(label .. ": the menu is shown (precondition)", poll_for(function() return st.shown end, 3000) and st.chosen ~= nil)
        local rows0 = vim.api.nvim_buf_line_count(buf)
        vim.wait(300)
        O.arrive_now(buf, ci, OUT40)
        chk(label .. ": the outputs added rows while the menu was open (precondition)", vim.api.nvim_buf_line_count(buf) > rows0 + 25)
        local mid = lines_of(buf)
        poll_for(function() return st.picked end, MENU_MS + 3000)
        vim.wait(500)
        restore()
        local want = vim.deepcopy(mid)
        want[z_row_of(mid, "x=1") + 1] = "x = 1"
        want[z_row_of(mid, "  print(y)") + 1] = "    print(y)"
        local now = lines_of(buf)
        chk(label .. ": the code rows are tidied where they are now, every other row (the output rows too) is as it is now",
            vim.deep_equal(now, want), dump(now) .. " wanted " .. dump(want))
        chk(label .. ": nothing printed and no warning", #printed == 0 and #z_warns() == 0, dump(printed) .. dump(z_warns()))
        z_close(buf)
      end
    end
    z_stop({ name })
  end

  -- ═══ Z2: a completion's additionalTextEdits (auto-import) accepted after the menu showed ═══
  io.write("-- Z2 completion with an auto-import, accepted after the menu\n")
  -- (c3 has an import row of its own: the auto-import goes between it and the next row, where a row that was moved by
  -- the output rows drawn above would be one of the blank rows of the code view and the import would land above c3)
  local Z2CELLS = {
    { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
    { "markdown", "notes", id = "c2" },
    { "code", "import sys\nb = a + 1\no", id = "c3" },
  }
  -- the row of c3's second row once c1's output is replaced (what the server is told to put the import at)
  local import_at
  do
    local b0 = edit(write_nb("z2probe", Z2CELLS))
    vim.cmd("buffer " .. b0)
    O.arrive_now(b0, 1, "uno\n")
    import_at = buf_row(b0, "b = a + 1")
    z_close(b0)
  end
  for _, where in ipairs({ "row 0 (c1's first row)", "c3's second row" }) do
    local flags = where == "row 0 (c1's first row)" and { "--autoimport" } or { "--autoimport-after", tostring(import_at) }
    local name = z_server(flags)
    for _, variant in ipairs({ "arrive", "none" }) do
      do
        local label = ("Z2 completion, the import at %s [edit mode, %s]"):format(where,
            variant == "arrive" and "outputs drawn while the menu is open" or "control: no outputs")
        local buf, ci = z_open(Z2CELLS, { name }, "edit", "o")
        local c = client_of(buf, name)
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
          -- the item is accepted as <C-y> accepts it (O.accept: a headless Neovim has no popup menu to select from
          -- with <C-n>; Neovim's completion applies the item's additionalTextEdits at CompleteDone)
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
        local now = lines_of(buf)
        local before = got.before or {}
        local brow
        for i, l in ipairs(before) do
          if l == "b = a + 1" then brow = i - 1 end
        end
        local want = brow and z_insert_before(before, where == "row 0 (c1's first row)" and 0 or brow, "import os")
        chk(label .. ": the item was accepted (precondition)", got.picked == true, dump(got))
        chk(label .. ": `import os` is "
            .. (where == "row 0 (c1's first row)" and "the first row of the notebook (c1's first row)" or "the row above c3's `b = a + 1` now")
            .. ", no other row moved", want ~= nil and vim.deep_equal(now, want), dump(now) .. " wanted " .. dump(want))
        chk(label .. ": no warning", #z_warns() == 0, dump(z_warns()))
        z_close(buf)
      end
    end
    z_stop({ name })
  end

  -- ═══ Z2r: a resolved item's additionalTextEdits (a completion plugin resolves the selected item and applies its edits
  -- when it is accepted, long after the answer) ═══
  io.write("-- Z2r completion, the resolved item's edits applied after the menu\n")
  do
    -- (the completion answer carries no edit; the import is the resolve's, as pyright's is)
    local name = z_server({ "--autoimport-after", tostring(import_at), "--autoimport-resolve" }, z_caps({ comp_resolve = true }))
    for _, variant in ipairs({ "arrive", "none" }) do
      local label = ("Z2r resolved completion item, the import at c3's second row [edit mode, %s]"):format(
          variant == "arrive" and "outputs drawn before the edits are applied" or "control: no outputs")
      local buf, ci = z_open(Z2CELLS, { name }, "edit", "o")
      local c = client_of(buf, name)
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
      local want = z_insert_before(mid, z_row_of(mid, "b = a + 1"), "import os")
      chk(label .. ": `import os` is the row above c3's `b = a + 1` now and no other row moved",
          vim.deep_equal(lines_of(buf), want), dump(lines_of(buf)) .. " wanted " .. dump(want))
      chk(label .. ": no warning", #z_warns() == 0, dump(z_warns()))
      z_close(buf)
    end
    z_stop({ name })
  end

  -- ═══ Z4r: a resolved action applied later (a picker that resolves an action to preview its edit and applies it when
  -- the person confirms) ═══
  io.write("-- Z4r a resolved action applied later\n")
  do
    for _, form in ipairs({ "changes", "documentChanges" }) do
      local name = z_server(form == "documentChanges" and { "--action-dc" } or nil, z_caps({ resolve = true }))
      for _, variant in ipairs({ "arrive", "none" }) do
        local label = ("Z4r resolved code action (%s) applied after outputs were drawn [edit mode, %s]"):format(form,
            variant == "arrive" and "outputs drawn before the edit is applied" or "control: no outputs")
        local buf, ci = z_open(ZCELLS.plain, { name }, "edit", "c = a * 2")
        local c = client_of(buf, name)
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
        local want = z_insert_before(mid, z_row_of(mid, "c = a * 2"), "# fixed")
        chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now and no other row moved, nothing printed",
            vim.deep_equal(lines_of(buf), want) and #printed == 0 and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
        z_close(buf)
      end
      z_stop({ name })
    end
  end

  -- ═══ Z4n: a rename answer applied later (a rename that previews as the person types asks the server and applies its
  -- last answer when the person confirms) ═══
  io.write("-- Z4n a rename answer applied later\n")
  do
    local name = z_server()
    for _, new in ipairs({ "zz", "dc_zz" }) do
      for _, variant in ipairs({ "arrive", "none" }) do
        local label = ("Z4n rename to %s (%s), the answer applied after outputs were drawn [edit mode, %s]"):format(new,
            new == "zz" and "changes" or "documentChanges", variant == "arrive" and "outputs drawn before the edit is applied" or "control: no outputs")
        local buf, ci = z_open(ZCELLS.plain, { name }, "edit", "c = a * 2")
        local c = client_of(buf, name)
        vim.api.nvim_win_set_cursor(0, { buf_row(buf, "c = a * 2") + 1, 4 })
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
        local renamed = { ["a = 1"] = new .. " = 1", ["print(a)"] = "print(" .. new .. ")", ["b = a + 1"] = "b = " .. new .. " + 1",
                          ["c = a * 2"] = "c = " .. new .. " * 2" }
        local want = {}
        for i, l in ipairs(mid) do want[i] = renamed[l] or l end
        chk(label .. ": every `a` is renamed on the rows now and nothing else changed, nothing printed",
            vim.deep_equal(lines_of(buf), want) and #printed == 0 and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
        z_close(buf)
      end
    end
    z_stop({ name })
  end

  -- ═══ Z4: controls ═══
  io.write("-- Z4 controls: an edit applied at once, a command, a prompt\n")
  do
    -- (a) vim.lsp.buf.code_action({ apply = true }) with outputs arriving while the request is out
    local name = z_server({ "--answer-delay", "300" })
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z4 code action with apply = true, outputs drawn during the answer [%s]"):format(mode)
      local buf, ci = z_open(ZCELLS.plain, { name }, mode, "c = a * 2")
      printed, zmsgs = {}, {}
      vim.lsp.buf.code_action({ apply = true, filter = function(a) return a.title == "fake: edit" end })
      vim.wait(100)
      O.arrive_now(buf, ci, OUT40)
      local mid = lines_of(buf)
      poll_for(function() return buf_row(buf, "# fixed") ~= nil end, 3000)
      vim.wait(300)
      local want = z_insert_before(mid, z_row_of(mid, "c = a * 2"), "# fixed")
      chk(label .. ": applied above c3's `c = a * 2` on the rows now, nothing printed", vim.deep_equal(lines_of(buf), want)
          and #printed == 0 and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
      z_close(buf)
    end
    -- (b) a server's workspace/applyEdit sent 1 s after the command, outputs drawn meanwhile (documentChanges with the
    -- version the server holds, and changes)
    for _, form in ipairs({ "documentChanges", "changes" }) do
      for _, mode in ipairs({ "command", "edit" }) do
        local label = ("Z4 workspace/applyEdit %s sent 1 s after the command, outputs drawn meanwhile [%s]"):format(form, mode)
        local buf, ci = z_open(ZCELLS.plain, { name }, mode, "c = a * 2")
        local c = client_of(buf, name)
        local srow = buf_row(buf, "c = a * 2")
        local ver = held(c, buf).version
        printed, zmsgs = {}, {}
        vim.defer_fn(function()
          c:request("fake/applyedit", { uri = vim.uri_from_bufnr(buf), row = srow, text = "# fixed\n",
                                         version = form == "documentChanges" and ver or nil }, function() end, buf)
        end, 1000)
        vim.wait(500)
        O.arrive_now(buf, ci, OUT40)
        local mid = lines_of(buf)
        poll_for(function() return buf_row(buf, "# fixed") ~= nil end, 4000)
        vim.wait(300)
        local want = z_insert_before(mid, z_row_of(mid, "c = a * 2"), "# fixed")
        chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now, no `newer than edits`", vim.deep_equal(lines_of(buf), want)
            and not printed_has("newer than edits") and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
        z_close(buf)
      end
    end
    -- (c) a code action that is a command (the server answers with workspace/applyEdit), picked after the menu
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z4 code action `fake: command` picked after the menu, outputs drawn meanwhile [%s]"):format(mode)
      local buf, ci = z_open(ZCELLS.plain, { name }, mode, "c = a * 2")
      printed, zmsgs = {}, {}
      local st, restore = z_menu(title_is("fake: command"))
      vim.lsp.buf.code_action()
      poll_for(function() return st.shown end, 3000)
      vim.wait(300)
      O.arrive_now(buf, ci, OUT40)
      local mid = lines_of(buf)
      poll_for(function() return st.picked end, MENU_MS + 3000)
      poll_for(function() return buf_row(buf, "# fixed") ~= nil end, 4000)
      vim.wait(300)
      restore()
      local want = z_insert_before(mid, z_row_of(mid, "c = a * 2"), "# fixed")
      chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now, no `newer than edits`", vim.deep_equal(lines_of(buf), want)
          and not printed_has("newer than edits") and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
      z_close(buf)
    end
    -- (d) rename after the prompt (vim.ui.input answers 1 s after it is shown, outputs drawn meanwhile)
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z4 rename after the prompt, outputs drawn meanwhile [%s]"):format(mode)
      local buf, ci = z_open(ZCELLS.plain, { name }, mode, "c = a * 2")
      vim.api.nvim_win_set_cursor(0, { buf_row(buf, "c = a * 2") + 1, 4 })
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
      poll_for(function() return buf_row(buf, "zz = 1") ~= nil end, 4000)
      vim.wait(300)
      vim.ui.input = input0
      local renamed = { ["a = 1"] = "zz = 1", ["print(a)"] = "print(zz)", ["b = a + 1"] = "b = zz + 1", ["c = a * 2"] = "c = zz * 2" }
      local want = {}
      for i, l in ipairs(mid) do want[i] = renamed[l] or l end
      chk(label .. ": every `a` is renamed on the rows now, nothing printed", vim.deep_equal(lines_of(buf), want)
          and #printed == 0 and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
      z_close(buf)
    end
    -- (e) formatting after outputs were drawn (the format document is made from the rows now)
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z4 formatting after outputs were drawn [%s]"):format(mode)
      local buf, ci = z_open(ZCELLS.plain, { name }, mode, "c = a * 2")
      O.arrive_now(buf, ci, OUT40)
      local mid = lines_of(buf)
      printed, zmsgs = {}, {}
      vim.lsp.buf.format({ name = name, async = false })
      vim.wait(300)
      local now = lines_of(buf)
      local want = z_insert_before(mid, z_row_of(mid, "a = 1"), "# formatted")
      chk(label .. ": the row `# formatted` is above c1's first row, every other row as it is, nothing printed",
          vim.deep_equal(now, want) and #z_warns() == 0, dump(now))
      z_close(buf)
    end
    z_stop({ name })
    -- (f) a resolved action picked after the menu (the server resolves it at the pick)
    local rname = z_server(nil, z_caps({ resolve = true }))
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z4 code action `fake: resolve` picked after the menu, outputs drawn meanwhile [%s]"):format(mode)
      local buf, ci = z_open(ZCELLS.plain, { rname }, mode, "c = a * 2")
      printed, zmsgs = {}, {}
      local st, restore = z_menu(title_is("fake: resolve"))
      vim.lsp.buf.code_action()
      poll_for(function() return st.shown end, 3000)
      vim.wait(300)
      O.arrive_now(buf, ci, OUT40)
      local mid = lines_of(buf)
      poll_for(function() return st.picked end, MENU_MS + 3000)
      poll_for(function() return buf_row(buf, "# fixed") ~= nil end, 4000)
      vim.wait(300)
      restore()
      local want = z_insert_before(mid, z_row_of(mid, "c = a * 2"), "# fixed")
      chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now, nothing printed", vim.deep_equal(lines_of(buf), want)
          and #printed == 0 and #z_warns() == 0, dump(lines_of(buf)) .. dump(printed))
      z_close(buf)
    end
    z_stop({ rname })
  end

  -- ═══ Z5: a round of two code-action servers, the first answer kept while outputs arrive ═══
  io.write("-- Z5 a round of two servers\n")
  do
    local a_name = z_server({ "--whole-doc", "--whole-doc-keep" })
    local b_name = z_server({ "--answer-delay", "600" })
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z5 round of two servers, A's answer kept while outputs arrive, picked after the menu [%s]"):format(mode)
      local buf, ci = z_open(ZCELLS.whole, { a_name, b_name }, mode, "z = y * 2")
      local ca = client_of(buf, a_name)
      printed, zmsgs = {}, {}
      local st, restore = z_menu(function(it) return it.action.title == "fake: edit" and it.ctx.client_id == ca.id end)
      vim.lsp.buf.code_action()
      vim.wait(250)
      O.arrive_now(buf, ci, OUT4)
      chk(label .. ": the menu is not shown yet when A's answer is kept (precondition)", not st.shown)
      chk(label .. ": the menu is shown after B's answer (precondition)", poll_for(function() return st.shown end, 3000) and st.chosen ~= nil)
      vim.wait(300)
      O.arrive_now(buf, ci, OUT40)
      local mid = lines_of(buf)
      poll_for(function() return st.picked end, MENU_MS + 3000)
      vim.wait(500)
      restore()
      local want = vim.deepcopy(mid)
      want[z_row_of(mid, "x=1") + 1] = "x = 1"
      want[z_row_of(mid, "  print(y)") + 1] = "    print(y)"
      local now = lines_of(buf)
      chk(label .. ": A's whole-document edit is applied once on the rows now, every other row is as it is now",
          vim.deep_equal(now, want), dump(now) .. " wanted " .. dump(want))
      chk(label .. ": nothing printed and no warning", #printed == 0 and #z_warns() == 0, dump(printed) .. dump(z_warns()))
      z_close(buf)
    end
    z_stop({ a_name, b_name })
    -- the same round with an edit of one row (a code action that inserts a row above c3's `c = a * 2`): its row is moved
    -- to the layout now when the round is read, and from there when it is applied
    local c_name = z_server()
    local d_name = z_server({ "--answer-delay", "600" })
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z5 round of two servers, A's one-row edit kept while outputs arrive, picked after the menu [%s]"):format(mode)
      local buf, ci = z_open(ZCELLS.plain, { c_name, d_name }, mode, "c = a * 2")
      local cc = client_of(buf, c_name)
      printed, zmsgs = {}, {}
      local st, restore = z_menu(function(it) return it.action.title == "fake: edit" and it.ctx.client_id == cc.id end)
      vim.lsp.buf.code_action()
      vim.wait(250)
      O.arrive_now(buf, ci, OUT4)
      chk(label .. ": the menu is shown after B's answer (precondition)", poll_for(function() return st.shown end, 3000) and st.chosen ~= nil)
      vim.wait(300)
      O.arrive_now(buf, ci, OUT40)
      local mid = lines_of(buf)
      poll_for(function() return st.picked end, MENU_MS + 3000)
      vim.wait(500)
      restore()
      local want = z_insert_before(mid, z_row_of(mid, "c = a * 2"), "# fixed")
      chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now, once, and every other row is as it is now",
          vim.deep_equal(lines_of(buf), want), dump(lines_of(buf)) .. " wanted " .. dump(want))
      chk(label .. ": nothing printed and no warning", #printed == 0 and #z_warns() == 0, dump(printed) .. dump(z_warns()))
      z_close(buf)
    end
    z_stop({ c_name, d_name })
    -- and with a TextDocumentEdit (documentChanges with the version the server holds): the outputs arrive while the
    -- answer is kept and not again while the menu is open, so the version it carries is the changedtick of the moment
    -- the round was read, and Neovim must not find the buffer newer than it
    local e_name = z_server({ "--action-dc" })
    local f_name = z_server({ "--answer-delay", "600" })
    for _, mode in ipairs({ "command", "edit" }) do
      local label = ("Z5 round of two servers, A's documentChanges kept while outputs arrive, picked after the menu [%s]"):format(mode)
      local buf, ci = z_open(ZCELLS.plain, { e_name, f_name }, mode, "c = a * 2")
      local ce = client_of(buf, e_name)
      printed, zmsgs = {}, {}
      local st, restore = z_menu(function(it) return it.action.title == "fake: edit" and it.ctx.client_id == ce.id end)
      vim.lsp.buf.code_action()
      vim.wait(250)
      O.arrive_now(buf, ci, OUT40)
      chk(label .. ": the menu is shown after B's answer (precondition)", poll_for(function() return st.shown end, 3000) and st.chosen ~= nil)
      local mid = lines_of(buf)
      poll_for(function() return st.picked end, MENU_MS + 3000)
      vim.wait(500)
      restore()
      local want = z_insert_before(mid, z_row_of(mid, "c = a * 2"), "# fixed")
      chk(label .. ": `# fixed` is the row above c3's `c = a * 2` now and every other row is as it is now",
          vim.deep_equal(lines_of(buf), want), dump(lines_of(buf)) .. " wanted " .. dump(want))
      chk(label .. ": nothing printed (no `newer than edits`) and no warning", #printed == 0 and #z_warns() == 0, dump(printed) .. dump(z_warns()))
      z_close(buf)
    end
    z_stop({ e_name, f_name })
  end
  vim.notify = notify_before_z
  print = print0

  vim.lsp.enable(ALL, false)
  for _, n in ipairs(ALL) do
    for _, cl in ipairs(vim.lsp.get_clients({ name = n })) do cl:stop(true) end
  end
  local failed
  for _, n in ipairs(notes) do
    if n:find("bridge failed", 1, true) then failed = n end
  end
  chk("X2 to X7 never raised a fault in the bridge", failed == nil, tostring(failed))
  vim.notify = notify0
end

-- ═══ F18: the row map, the code key and the row mover, on layouts built by hand ═════════════════════════
io.write("-- F18 units\n")
local have_rm, RM = pcall(require, "jupynvim.lsp.rowmap")
if not (have_rm and CV and CV.map and CV.code_key) then
  chk("F18 units: lsp/rowmap.lua, CV.map and CV.code_key exist", false)
else
  local function nb_layout(cells)
    local b = vim.api.nvim_create_buf(true, false)
    local snap = { cells = {} }
    for i, c in ipairs(cells) do
      snap.cells[i] = { id = c.id, cell_type = c[1], source = c[2], outputs = c.outputs or {} }
    end
    local nb = NB.create(b, tmp .. "/units.ipynb", "units-" .. b, snap)
    nb.notebook_meta = { label = "Python" }
    vim.api.nvim_buf_set_lines(b, 0, -1, false, (nb:to_lines()))
    return b, nb
  end
  local out = { { output_type = "stream", name = "stdout", text = "o1\no2\no3\n" } }
  local b0, nb0 = nb_layout({
    { "code", "a = 1\nprint(a)", id = "k1" },
    { "markdown", "# notes", id = "k2" },
    { "code", "b = a\nc = a\n# MARK", id = "k3" },
    { "markdown", "tail", id = "k4" },
  })
  local L0 = CV.layout(b0)
  -- rows: k1 0-1, sep 2, k2 3, sep 4, k3 5-7, sep 8, k4 9
  chk("F18 units: the layout lists the code cells with their rows", #L0.code == 2 and L0.code[1].id == "k1" and L0.code[1].start == 0
      and L0.code[1].stop == 2 and L0.code[2].id == "k3" and L0.code[2].start == 5 and L0.code[2].stop == 8, dump(L0.code))
  chk("F18 units: the same layout maps to itself with the identity", CV.map(L0, L0) == CV.IDENTITY and CV.map(L0, CV.layout(b0)) == CV.IDENTITY)
  local key0 = CV.code_key(L0)
  -- outputs for k1: three rows and their marker after its code
  nb0.cells[1].outputs = out
  vim.api.nvim_buf_set_lines(b0, 2, 2, false, { NB.OUT_SEP, " o1", " o2", " o3" })
  local L1 = CV.layout(b0)
  chk("F18 units: outputs change no code key", CV.code_key(L1) == key0, tostring(CV.code_key(L1) == key0))
  local f = CV.map(L0, L1)
  chk("F18 units: a row of the first cell stays", f(0) == 0 and f(1) == 1, dump({ f(0), f(1) }))
  chk("F18 units: a row of the later cell moves by the rows added above it", f(5) == 9 and f(7) == 11, dump({ f(5), f(7) }))
  chk("F18 units: a row between the cells is the row at the same offset from the start of its gap", f(3) == 3 and f(4) == 4, dump({ f(3), f(4) }))
  chk("F18 units: the code view's end moves with the code (a row past the end)", f(L0.rows and #L0.rows) == #L1.rows
      and f(#L0.rows + 2) == #L1.rows + 2, dump({ #L0.rows, #L1.rows, f(#L0.rows), f(#L0.rows + 2) }))
  local g = CV.map(L1, L0)
  chk("F18 units: the map back undoes it for the code rows", g(9) == 5 and g(11) == 7 and g(0) == 0, dump({ g(9), g(11), g(0) }))
  chk("F18 units: a gap row of the longer gap is clamped to the last row of the shorter one",
      g(3) == 3 and g(6) == 4 and g(7) == 4, dump({ g(3), g(6), g(7) }))
  -- a code edit: a new key, and the cell by id
  local L2base = L1
  vim.api.nvim_buf_set_lines(b0, 0, 1, false, { "a = 10" })
  local L2 = CV.layout(b0)
  chk("F18 units: a code edit is a new code key", CV.code_key(L2) ~= CV.code_key(L2base))
  chk("F18 units: and, with the same row counts, the identity", CV.map(L2base, L2) == CV.IDENTITY)
  -- a cell that is gone
  local b1 = nb_layout({ { "code", "a = 1\nprint(a)", id = "k1" }, { "markdown", "# notes", id = "k2" } })
  local M1 = CV.layout(b1)
  local h = CV.map(L0, M1)
  chk("F18 units: a row of a cell that is gone has no place", h(6) == nil, tostring(h(6)))
  chk("F18 units: a row of a cell both have keeps its place", h(0) == 0 and h(1) == 1, dump({ h(0), h(1) }))
  pcall(vim.api.nvim_buf_delete, b0, { force = true })
  pcall(vim.api.nvim_buf_delete, b1, { force = true })

  -- RM.params and RM.result
  local plus = function(r) return r + 10 end
  local uris = { ["file:///n.ipynb"] = true }
  local p = RM.params({ textDocument = { uri = "file:///n.ipynb" }, position = { line = 1, character = 2 },
    range = { start = { line = 3, character = 0 }, ["end"] = { line = 4, character = 1 } },
    ranges = { { start = { line = 5, character = 0 }, ["end"] = { line = 5, character = 2 } } },
    positions = { { line = 6, character = 0 } },
    context = { diagnostics = { { range = { start = { line = 7, character = 0 }, ["end"] = { line = 7, character = 1 } }, message = "m" } } },
    item = { uri = "file:///n.ipynb", range = { start = { line = 8, character = 0 }, ["end"] = { line = 8, character = 1 } },
             selectionRange = { start = { line = 8, character = 0 }, ["end"] = { line = 8, character = 1 } }, data = { line = 99, character = 1 } },
  }, plus, uris, "file:///n.ipynb")
  chk("F18 units: RM.params moves the position, range, ranges, positions, the context's diagnostics and a hierarchy item",
      p.position.line == 11 and p.range.start.line == 13 and p.range["end"].line == 14 and p.ranges[1].start.line == 15
      and p.positions[1].line == 16 and p.context.diagnostics[1].range.start.line == 17 and p.item.range.start.line == 18
      and p.item.selectionRange["end"].line == 18, dump(p))
  chk("F18 units: and leaves a server's own data alone", p.item.data.line == 99)
  local orig = { position = { line = 1, character = 2 } }
  local p2 = RM.params(orig, plus)
  chk("F18 units: RM.params never changes the table it is given", orig.position.line == 1 and p2.position.line == 11)
  chk("F18 units: a row with no place answers the request nil", RM.params({ position = { line = 1, character = 0 } }, function() return nil end) == nil)
  local R = function(l) return { start = { line = l, character = 0 }, ["end"] = { line = l, character = 1 } } end
  local ans = {
    { uri = "file:///n.ipynb", range = R(1) },
    { uri = "file:///other.py", range = R(1) },
    { targetUri = "file:///n.ipynb", targetRange = R(2), targetSelectionRange = R(2), originSelectionRange = R(3) },
  }
  RM.result(ans, plus, "file:///n.ipynb", uris, "textDocument/definition", {})
  chk("F18 units: RM.result moves a Location of the notebook and not a Location of another file",
      ans[1].range.start.line == 11 and ans[2].range.start.line == 1)
  chk("F18 units: a LocationLink: target ranges in its targetUri, originSelectionRange in the asked document",
      ans[3].targetRange.start.line == 12 and ans[3].targetSelectionRange.start.line == 12 and ans[3].originSelectionRange.start.line == 13)
  local other_doc = { { range = R(1) } }
  RM.result(other_doc, plus, "file:///other.py", uris, "textDocument/hover", {})
  chk("F18 units: places with no document of their own are in the asked one (here another file: untouched)", other_doc[1].range.start.line == 1)
  local edit = { changes = { ["file:///n.ipynb"] = { { range = R(1), newText = "x" } }, ["file:///other.py"] = { { range = R(1), newText = "x" } } },
                 documentChanges = { { textDocument = { uri = "file:///n.ipynb", version = 3 }, edits = { { range = R(2), newText = "y" } } } } }
  RM.result(edit, plus, nil, uris, "textDocument/rename", {})
  chk("F18 units: a WorkspaceEdit: changes by key, documentChanges by their textDocument",
      edit.changes["file:///n.ipynb"][1].range.start.line == 11 and edit.changes["file:///other.py"][1].range.start.line == 1
      and edit.documentChanges[1].edits[1].range.start.line == 12)
  local lst = { { range = R(1) }, { range = R(5) }, { range = R(9) } }
  RM.result(lst, function(r) if r == 5 then return nil end return r + 1 end, "file:///n.ipynb", uris, "textDocument/documentHighlight", {})
  chk("F18 units: an element with a row that has no place leaves its list", #lst == 2 and lst[1].range.start.line == 2 and lst[2].range.start.line == 10, dump(lst))
  local fold = { { startLine = 2, endLine = 6, kind = "region" } }
  RM.result(fold, plus, "file:///n.ipynb", uris, "textDocument/foldingRange", {})
  chk("F18 units: a foldingRange's startLine and endLine", fold[1].startLine == 12 and fold[1].endLine == 16)
  local incoming = { { from = { uri = "file:///n.ipynb", range = R(1), selectionRange = R(1) }, fromRanges = { R(2) } } }
  RM.result(incoming, plus, "file:///n.ipynb", uris, "callHierarchy/incomingCalls", { item = { uri = "file:///other.py" } })
  chk("F18 units: an incoming call's fromRanges are in the document of its from", incoming[1].from.range.start.line == 11
      and incoming[1].fromRanges[1].start.line == 12)
  local outgoing = { { to = { uri = "file:///other.py", range = R(1), selectionRange = R(1) }, fromRanges = { R(2) } } }
  RM.result(outgoing, plus, "file:///n.ipynb", uris, "callHierarchy/outgoingCalls", { item = { uri = "file:///n.ipynb" } })
  chk("F18 units: an outgoing call's fromRanges are in the document of the request's item, its `to` in its own",
      outgoing[1].to.range.start.line == 1 and outgoing[1].fromRanges[1].start.line == 12)
  local item = { label = "x", data = { uri = "file:///n.ipynb", range = R(4) }, command = { command = "c", arguments = { { line = 4, character = 0 } } },
                 textEdit = { range = R(4), newText = "x" } }
  RM.result(item, plus, "file:///n.ipynb", uris, "completionItem/resolve", {})
  chk("F18 units: what a server keeps for itself (data, a command's arguments) is never moved, its textEdit is",
      item.data.range.start.line == 4 and item.command.arguments[1].line == 4 and item.textEdit.range.start.line == 14)
  local hv = { contents = "x", range = R(2) }
  chk("F18 units: an answer whose own range has no place is no answer",
      RM.result(hv, function() return nil end, "file:///n.ipynb", uris, "textDocument/hover", {}) == nil)
  -- RM.tokens: rows moved, order kept, re-encoded; a token with no place is left out
  local toks = { 1, 0, 3, 0, 0,   0, 4, 2, 1, 0,   2, 1, 5, 2, 0 }  -- rows 1, 1, 3
  local mapped = RM.tokens(toks, plus)
  chk("F18 units: RM.tokens moves each token's row and encodes the deltas again",
      vim.deep_equal(mapped, { 11, 0, 3, 0, 0,   0, 4, 2, 1, 0,   2, 1, 5, 2, 0 }), dump(mapped))
  local dropped = RM.tokens(toks, function(r) if r == 1 then return nil end return r end)
  chk("F18 units: a token with no place is left out, the deltas stay right", vim.deep_equal(dropped, { 3, 1, 5, 2, 0 }), dump(dropped))
  local merged = RM.tokens(toks, function(r) return r == 3 and 1 or r end)
  chk("F18 units: tokens that land on one row keep their columns in order", vim.deep_equal(merged, { 1, 0, 3, 0, 0,   0, 1, 5, 2, 0,   0, 3, 2, 1, 0 }), dump(merged))
  local edited = RM.apply_token_edits({ 1, 2, 3, 4, 5, 6 }, { { start = 2, deleteCount = 2, data = { 9, 9, 9 } } })
  chk("F18 units: the edits of a delta answer applied to the raw tokens", vim.deep_equal(edited, { 1, 2, 9, 9, 9, 5, 6 }), dump(edited))
end

-- ═══ F2: the code view rules, one case per member ════════════════════════════
io.write("-- F2 code view rules\n")
if not CV then
  chk("F2 lsp/codeview.lua exists", false, "module jupynvim.lsp.codeview not found")
else
  local function view(cells, lang)
    local b = vim.api.nvim_create_buf(true, false)
    local snapshot = { cells = {} }
    for i, c in ipairs(cells) do
      snapshot.cells[i] = { id = "t" .. i, cell_type = c[1], source = c[2], outputs = c.outputs or {} }
    end
    local nb = NB.create(b, tmp .. "/f2.ipynb", "f2-" .. b, snapshot)
    nb.notebook_meta = { label = lang or "Python" }
    vim.api.nvim_buf_set_lines(b, 0, -1, false, (nb:to_lines()))
    return CV.text_lines(b), b, nb
  end
  local function show(rows) return "{" .. table.concat(vim.tbl_map(function(r) return ("%q"):format(r) end, rows), ", ") .. "}" end
  -- blank rows, n of them
  local function B(n) local t = {} for i = 1, n do t[i] = "" end return t end
  local function R(...)
    local out = {}
    for _, part in ipairs({ ... }) do
      if type(part) == "table" then vim.list_extend(out, part) else out[#out + 1] = part end
    end
    return out
  end
  local function case(label, cells, want, lang)
    local rows, b = view(cells, lang)
    chk("F2 " .. label, vim.deep_equal(rows, want), ("got %s, wanted %s"):format(show(rows), show(want)))
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end
  local OUT2 = { output_type = "stream", name = "stdout", text = "o1\no2\n" }
  local n_out = #NB.output_lines({ cell_type = "code", outputs = { OUT2 } })

  -- layout rules
  case("a code row keeps its place and text", { { "code", "a = 1\nb = 2" } }, { "a = 1", "b = 2" })
  case("markdown, raw and separator rows are blank",
    { { "code", "a" }, { "markdown", "# t" }, { "raw", "r" }, { "code", "b" } }, R("a", B(5), "b"))
  case("trailing non-code rows are dropped", { { "code", "a" }, { "markdown", "m" } }, { "a" })
  case("trailing blank code rows are dropped", { { "code", "a\n\n" }, { "code", "" } }, { "a" })
  case("a notebook with no code is an empty view", { { "markdown", "m" } }, {})
  case("a blank code row between code stays", { { "code", "a\n\nb" } }, { "a", "", "b" })
  case("whitespace-only rows are kept as they are", { { "code", "a\n  \nb" } }, { "a", "  ", "b" })
  case("output rows are blank", { { "code", "a", outputs = { OUT2 } }, { "code", "b" } }, R("a", B(2 + n_out), "b"))
  case("trailing output rows are dropped", { { "code", "a", outputs = { OUT2 } } }, { "a" })
  case("a marker-like source row loses its one escape space",
    { { "code", NB.CELL_SEP .. "\nx" } }, { NB.CELL_SEP, "x" })

  -- python members
  case("a line magic row is blank", { { "code", "%matplotlib inline\nx = 1" } }, { "", "x = 1" })
  case("an indented line magic row is blank", { { "code", "if t:\n    %timeit x\n    y = 2" } }, { "if t:", "", "    y = 2" })
  case("a shell row is blank", { { "code", "!ls -la\nx = 1" } }, { "", "x = 1" })
  case("a ? help row is blank", { { "code", "?np.arange\nx = 1" } }, { "", "x = 1" })
  case("a ?? help row is blank", { { "code", "??np.arange\nx = 1" } }, { "", "x = 1" })
  case("a help row obj? is blank", { { "code", "np.arange?\nx = 1" } }, { "", "x = 1" })
  case("a help row obj?? is blank", { { "code", "obj??\nx = 1" } }, { "", "x = 1" })
  case("a help row with indentation and a trailing space is blank", { { "code", "  obj.attr? \nx = 1" } }, { "", "x = 1" })
  case("a comment ending in a question mark is kept", { { "code", "x = 1  # why?\ny = 2" } }, { "x = 1  # why?", "y = 2" })
  case("a string row ending in a question mark is kept", { { "code", "q = 'really?'\ny = 2" } }, { "q = 'really?'", "y = 2" })
  case("a %%time cell: only its first row is blank", { { "code", "%%time\nw = 1\nw" } }, { "", "w = 1", "w" })
  case("a %%timeit cell with options: only its first row", { { "code", "%%timeit -n 3\nw = 1" } }, { "", "w = 1" })
  case("a %%capture cell keeps its body", { { "code", "%%capture out\nw = 1" } }, { "", "w = 1" })
  case("a %%prun cell keeps its body", { { "code", "%%prun\nw = 1" } }, { "", "w = 1" })
  case("a %%debug cell keeps its body", { { "code", "%%debug\nw = 1" } }, { "", "w = 1" })
  case("a %%python cell keeps its body", { { "code", "%%python\nw = 1" } }, { "", "w = 1" })
  case("a %%python3 cell keeps its body", { { "code", "%%python3\nw = 1" } }, { "", "w = 1" })
  case("a %%pypy cell keeps its body", { { "code", "%%pypy\nw = 1" } }, { "", "w = 1" })
  case("magic rows inside a python-bodied cell magic are blank too",
    { { "code", "%%time\n%matplotlib inline\nw = 1" } }, { "", "", "w = 1" })
  for _, m in ipairs({ "bash", "sh", "html", "javascript", "js", "latex", "markdown", "writefile x.py", "file x.py",
                       "perl", "ruby", "script x", "svg", "sql", "anything" }) do
    case("a %%" .. m .. " cell is blank whole",
      { { "code", "a = 0" }, { "code", "%%" .. m .. "\nbody = 1\nmore" }, { "code", "b = 1" } }, R("a = 0", B(5), "b = 1"))
  end
  case("a cell magic after blank rows still decides the cell", { { "code", "\n%%bash\necho" }, { "code", "k = 1" } }, R(B(4), "k = 1"))
  case("% is not a magic mid-row", { { "code", "x = 5 % 3\ny = 1" } }, { "x = 5 % 3", "y = 1" })
  case("a != continuation row inside brackets is kept",
    { { "code", "ok = (a\n      != b)\nz = 1" } }, { "ok = (a", "      != b)", "z = 1" })
  case("a % continuation row inside brackets is kept",
    { { "code", "print('%d items'\n      % n)\nx = 1" } }, { "print('%d items'", "      % n)", "x = 1" })
  case("a % continuation row after a backslash is kept",
    { { "code", "t = a \\\n    % b\nx = 1" } }, { "t = a \\", "    % b", "x = 1" })
  case("magic-like rows inside a triple-quoted string are kept",
    { { "code", "s = '''\n%not\n!also\n'''\nx = 1" } }, { "s = '''", "%not", "!also", "'''", "x = 1" })
  case("a bracket inside a string does not open a continuation",
    { { "code", "s = '('\n%time s\nz = 1" } }, { "s = '('", "", "z = 1" })
  case("a bracket inside a comment does not open a continuation",
    { { "code", "# (\n%time s\nz = 1" } }, { "# (", "", "z = 1" })
  case("a magic after the brackets closed is blank", { { "code", "f(a,\n  b)\n%time f\nz = 1" } }, { "f(a,", "  b)", "", "z = 1" })
  case("a magic in the next cell is blank even after an open bracket in this one",
    { { "code", "f(a," }, { "code", "%time f\nz = 1" } }, { "f(a,", "", "", "z = 1" })

  -- julia
  case("julia: a help cell is blank", { { "code", "a = 1" }, { "code", "?println" }, { "code", "b = 2" } }, R("a = 1", B(3), "b = 2"), "Julia")
  case("julia: a shell-mode cell is blank", { { "code", "a = 1" }, { "code", ";ls -la\nmore" }, { "code", "b = 2" } },
       R("a = 1", B(4), "b = 2"), "Julia")
  case("julia: a Pkg-mode cell is blank", { { "code", "a = 1" }, { "code", "]add Foo" }, { "code", "b = 2" } }, R("a = 1", B(3), "b = 2"), "Julia")
  case("julia: a Pkg-mode cell after blank rows is blank", { { "code", "a = 1" }, { "code", "\n]st" }, { "code", "b = 2" } },
       R("a = 1", B(4), "b = 2"), "Julia")
  case("julia: % and ! rows are code", { { "code", "%x\n!y\nz?" } }, { "%x", "!y", "z?" }, "Julia")
  case("julia: a ? in the middle of a cell is code", { { "code", "a = 1\n?x" } }, { "a = 1", "?x" }, "Julia")
  case("julia: markdown and output rows are blank",
    { { "code", "a = 1", outputs = { OUT2 } }, { "markdown", "m" }, { "code", "b = 2" } }, R("a = 1", B(2 + n_out + 2), "b = 2"), "Julia")
  -- R and others
  case("r: no rule, % and ! rows are code", { { "code", "%in% x\n!y" } }, { "%in% x", "!y" }, "R")
  case("r: ? is code", { { "code", "?mean\nx" } }, { "?mean", "x" }, "R")
  case("another language: no rule", { { "code", "%x\n?y" } }, { "%x", "?y" }, "Rust")

  -- layout and caches
  do
    local rows, b, nb = view({ { "code", "a" }, { "markdown", "m" }, { "code", "b\n\nc" }, { "code", "" } }, "Python")
    local lay = CV.layout(b)
    chk("F2 layout cells in order with types and rows", #lay.cells == 4 and lay.cells[1].type == "code" and lay.cells[2].type == "markdown"
        and lay.cells[3].start == 4 and lay.cells[3].stop == 7 and lay.cells[3].idx == 3 and lay.cells[3].id == "t3", dump(lay.cells))
    chk("F2 layout first and last non-blank code rows", lay.cells[3].first_code == 4 and lay.cells[3].last_code == 6
        and lay.cells[1].first_code == 0 and lay.cells[1].last_code == 0 and lay.cells[4].first_code == nil, dump(lay.cells))
    chk("F2 layout is_code covers exactly the code cells' source rows",
        lay.is_code[0] and lay.is_code[4] and lay.is_code[5] and lay.is_code[6] and lay.is_code[8]
        and not lay.is_code[1] and not lay.is_code[2] and not lay.is_code[3] and not lay.is_code[7], dump(lay.is_code))
    chk("F2 the layout is cached while nothing changes", CV.layout(b) == lay and CV.text_lines(b) == rows and CV.text(b) == CV.text(b))
    nb.cells[2].cell_type = "code"
    nb._lsp_gen = (nb._lsp_gen or 0) + 1
    local lay2 = CV.layout(b)
    chk("F2 bumping nb._lsp_gen rebuilds the layout", lay2 ~= lay and lay2.cells[2].type == "code" and lay2.is_code[2] and lay2.rows[3] == "m",
        dump(lay2.cells[2]))
    chk("F2 CV.text is the rows plus a final newline", CV.text(b) == table.concat(CV.text_lines(b), "\n") .. "\n")
    vim.api.nvim_buf_set_lines(b, 0, 1, false, { "a2" })
    chk("F2 a buffer change rebuilds the text", CV.text_lines(b)[1] == "a2")
    chk("F2 CV.cell_lines gives the exact rows of a cell", table.concat(CV.cell_lines(b, 3), "|") == "b||c"
        and table.concat(CV.cell_lines(b, CV.layout(b).cells[3]), "|") == "b||c", dump(CV.cell_lines(b, 3)))
    chk("F2 CV.text of a view with no row is empty", (function()
      local _, b2 = view({ { "markdown", "m" } }); local t = CV.text(b2); pcall(vim.api.nvim_buf_delete, b2, { force = true }); return t == "" end)())
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end
  do
    local b = vim.api.nvim_create_buf(true, false)
    chk("F2 a buffer that is no notebook has no layout", CV.layout(b) == nil and CV.text_lines(b) == nil)
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end
  do
    -- the language changes with the kernel: the same rows, another code view
    local rows, b, nb = view({ { "code", "%x\n?y\nz = 1" } }, "Python")
    chk("F2 python view blanks the rows", vim.deep_equal(rows, { "", "", "z = 1" }), show(rows))
    nb.notebook_meta = { label = "Julia" }
    chk("F2 the same notebook seen as julia keeps them", vim.deep_equal(CV.text_lines(b), { "%x", "?y", "z = 1" }), show(CV.text_lines(b)))
    nb.kernel_language = "python"
    chk("F2 a started kernel's language wins over the file's", vim.deep_equal(CV.text_lines(b), { "", "", "z = 1" }), show(CV.text_lines(b)))
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end
end

-- ═══ S7: budgets ═════════════════════════════════════════════════════════════
io.write("-- S7 budgets\n")
if CV then
  local cpus = vim.uv.available_parallelism()
  local function median(t) table.sort(t); return t[math.floor(#t / 2) + 1] end
  local function load1() return (vim.uv.loadavg()) end
  -- run `measure` (returns a median in ms) up to four times while the load is over the CPU count;
  -- beside other sections (JNV_SECTION_QUIET) a run over its limit is deferred, not judged
  local function budgeted(label, limit, measure)
    -- the limit held at this machine's speed: times the run's machine factor (tests/lib/suite/machine_factor.lua)
    limit = (package.loaded.jnv_machine_factor or dofile((vim.env.JNV_REPO or vim.fn.getcwd())
      .. "/tests/lib/suite/machine_factor.lua")).limit(limit)
    local last
    for attempt = 1, 4 do
      local before = load1()
      local v = measure()
      local after = load1()
      last = v
      local over = v > limit or FORCE_OVER
      if not over then
        chk(("S7 %s: %.3f ms <= %.2f ms"):format(label, v, limit), true)
        return
      end
      if QUIET ~= "" then
        io.write(("  DEFERRED beside other sections (run again alone): S7 %s: %.3f ms > %.2f ms%s (load %.1f/%.1f on %d CPUs)\n")
          :format(label, v, limit, FORCE_OVER and " (JNV_COALESCE_FORCE_OVER=1)" or "", before, after, cpus))
        deferred[#deferred + 1] = label
        return
      end
      if before <= cpus and after <= cpus then
        chk(("S7 %s: %.3f ms <= %.2f ms"):format(label, v, limit), false, ("load %.1f/%.1f on %d CPUs"):format(before, after, cpus))
        return
      end
    end
    if DECIDE then
      chk(("S7 %s"):format(label), false, ("UNDECIDED (JNV_COALESCE_DECIDE=1): load %.1f on %d CPUs, last %.3f ms"):format(load1(), cpus, last))
    else
      io.write(("  ok S7 %s UNDECIDED (load %.1f on %d CPUs), last %.3f ms\n"):format(label, load1(), cpus, last))
    end
  end

  local function big_notebook(ncells, rows_per, with_magic)
    local b = vim.api.nvim_create_buf(true, false)
    local snap = { cells = {} }
    for i = 1, ncells do
      local src = {}
      for r = 1, rows_per do
        if r == 1 and with_magic and i % 10 == 0 then src[r] = "%matplotlib inline"
        elseif r % 3 == 0 then src[r] = "    value_" .. r .. " = compute(" .. i .. ", " .. r .. ")"
        else src[r] = "result_" .. i .. "_" .. r .. " = value + " .. r end
      end
      local ty = (i % 7 == 0) and "markdown" or "code"
      snap.cells[i] = { id = "b" .. i, cell_type = ty, source = table.concat(src, "\n"), outputs = {} }
    end
    local nb = NB.create(b, tmp .. "/big.ipynb", "big-" .. b, snap)
    nb.notebook_meta = { label = "Python" }
    vim.api.nvim_buf_set_lines(b, 0, -1, false, (nb:to_lines()))
    return b, nb
  end

  -- B1: 1,000 cells, about 20,000 rows
  do
    local b, nb = big_notebook(1000, 19, true)
    local nrows = vim.api.nvim_buf_line_count(b)
    chk("S7 the B1 notebook is 1,000 cells and about 20,000 rows", #nb.cells == 1000 and nrows > 19000, tostring(nrows))
    budgeted("B1 CV.text_lines cold", 4.0, function()
      local t = {}
      for i = 1, 21 do
        vim.api.nvim_buf_set_lines(b, 0, 1, false, { "result_1_1 = value + " .. i }) -- a new changedtick
        local t0 = vim.uv.hrtime()
        CV.text_lines(b)
        t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
      end
      table.remove(t, 1) -- the first one warms the JIT
      return median(t)
    end)
    budgeted("B1 CV.text_lines cached", 0.05, function()
      CV.text_lines(b)
      local t = {}
      for i = 1, 20 do
        local t0 = vim.uv.hrtime()
        CV.text_lines(b)
        t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
      end
      return median(t)
    end)
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end

  -- B2: the bridge's work for one didChange in 100 cells, 2,000 rows
  do
    local BR = require("jupynvim.lsp.bridge")
    local b = big_notebook(100, 19, true)
    local client = { name = "budgetfake", offset_encoding = "utf-16", flags = {}, server_capabilities = {
      textDocumentSync = { openClose = true, change = 2 } } }
    local params = { textDocument = { uri = vim.uri_from_bufnr(b), version = 1 }, contentChanges = { { text = "" } } }
    local st = BR._new_state and BR._new_state(client, b)
    chk("S7 the bridge exposes its didChange work for the budget", type(BR._change_params) == "function")
    if type(BR._change_params) == "function" then
      local first
      budgeted("B2 one-character edit, bridge work per didChange", 1.5, function()
        local t = {}
        local state = BR._new_state(client, b)
        local last_params
        for i = 1, 41 do
          local r = 1000
          local line = vim.api.nvim_buf_get_lines(b, r, r + 1, false)[1]
          vim.api.nvim_buf_set_text(b, r, #line, r, #line, { "x" })
          local t0 = vim.uv.hrtime()
          last_params = BR._change_params(client, b, state, params)
          t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
        end
        first = last_params
        table.remove(t, 1)
        return median(t)
      end)
      local ch = first and first.contentChanges
      chk("S7 B2 the incremental change spans only the edited row",
          ch and #ch == 1 and ch[1].range and ch[1].range.start.line == 1000 and ch[1].range["end"].line == 1000, dump(ch))
    end
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end

  -- B18 and B19 (F18): the row map and the code key on 100 cells and 2,000 rows, 40 output rows added in cell 1
  do
    local BR = require("jupynvim.lsp.bridge")
    local b = big_notebook(100, 19, true)
    local from = CV.layout(b)
    local r1 = from.cells[1].stop
    local add = { NB.OUT_SEP }
    for i = 1, 40 do add[#add + 1] = "out " .. i end
    vim.api.nvim_buf_set_lines(b, r1, r1, false, add)
    local to = CV.layout(b)
    chk("S7 the B18 notebook is 100 cells and 2,000 rows, with 40 output rows added in cell 1",
        #from.cells == 100 and #from.rows >= 1900 and #to.cells == 100 and to.cells[50].start == from.cells[50].start + 41,
        ("%d cells, %d rows, cell 50 at %s then %s"):format(#from.cells, #from.rows, from.cells[50].start, to.cells[50].start))
    local nrows = #from.rows
    if type(CV.map) == "function" and type(CV.code_key) == "function" then
      local f = CV.map(from, to)
      chk("S7 B18 the map moves a row of cell 50 down by the rows added above it",
          f(from.cells[50].start + 3) == from.cells[50].start + 3 + 41, tostring(f(from.cells[50].start + 3)))
      chk("S7 B18 and a row above them stays", f(from.cells[1].start + 2) == from.cells[1].start + 2)
      budgeted("B18 CV.map of 1,000 positions, 40 output rows added in cell 1", 1.0, function()
        local t = {}
        for _ = 1, 31 do
          local t0 = vim.uv.hrtime()
          local g = CV.map(from, to)
          local acc = 0
          for k = 1, 1000 do acc = acc + (g((k * 2) % nrows) or 0) end
          t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
          if acc < 0 then print(acc) end
        end
        table.remove(t, 1)
        return median(t)
      end)
      -- identity layouts: the same rows after a change that moved none
      local line = vim.api.nvim_buf_get_lines(b, 5, 6, false)[1]
      vim.api.nvim_buf_set_text(b, 5, #line, 5, #line, { "x" })
      local same = CV.layout(b)
      chk("S7 B18 the identity layouts are two layouts (precondition)", same ~= to and same.tick ~= to.tick)
      budgeted("B18 CV.map of 1,000 positions, identity layouts", 0.05, function()
        local t = {}
        for _ = 1, 31 do
          local t0 = vim.uv.hrtime()
          local g = CV.map(to, same)
          local acc = 0
          for k = 1, 1000 do acc = acc + (g((k * 2) % nrows) or 0) end
          t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
          if acc < 0 then print(acc) end
        end
        table.remove(t, 1)
        return median(t)
      end)
      budgeted("B19 CV.code_key", 0.5, function()
        local t = {}
        for i = 1, 31 do
          vim.api.nvim_buf_set_lines(b, 3, 4, false, { "result_1_3 = value + " .. i })
          local lay = CV.layout(b)
          local t0 = vim.uv.hrtime()
          CV.code_key(lay)
          t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
        end
        table.remove(t, 1)
        return median(t)
      end)
      local client = { name = "budgetfake", offset_encoding = "utf-16", flags = {}, server_capabilities = {
        textDocumentSync = { openClose = true, change = 2 } } }
      local params = { textDocument = { uri = vim.uri_from_bufnr(b), version = 1 }, contentChanges = { { text = "" } } }
      local last = false
      budgeted("B19 one change of output rows alone, bridge work per didChange", 0.6, function()
        local state = BR._new_state(client, b)
        BR._change_params(client, b, state, params)
        local t = {}
        for i = 1, 41 do
          local row = CV.layout(b).cells[1].stop + 1
          vim.api.nvim_buf_set_lines(b, row, row, false, { "more " .. i })
          local t0 = vim.uv.hrtime()
          last = BR._change_params(client, b, state, params)
          t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
        end
        table.remove(t, 1)
        return median(t)
      end)
      chk("S7 B19 a change of output rows alone sends nothing (no params)", last == nil, dump(last))
      -- (figure, no budget) the relay of a published list after each frame that moved it: 50 diagnostics in cells 50 to
      -- 99, one output row more in cell 1 each time (the bridge's own work, the layout of the frame built in it)
      if type(BR._relay_diagnostics) == "function" then
        local lay0 = CV.layout(b)
        local diags = {}
        for i = 1, 50 do
          local c = lay0.cells[49 + i]
          diags[i] = { range = { start = { line = c.start, character = 0 }, ["end"] = { line = c.start, character = 1 } },
                       severity = 1, message = "d" .. i, source = "figure" }
        end
        local u = vim.uri_from_bufnr(b)
        local st = { mode = "text", uri = u, server_uri = u, buf = b, held = { lines = lay0.rows, lay = lay0, key = CV.code_key(lay0) },
                     ring = { { version = 1, lay = lay0 } }, pub = { uri = u, version = 1, diagnostics = diags } }
        local delivered = 0
        local jnv = { deliver = function() delivered = delivered + 1 end }
        local t = {}
        for i = 1, 41 do
          local row = CV.layout(b).cells[1].stop + 1
          vim.api.nvim_buf_set_lines(b, row, row, false, { "relay " .. i })
          local t0 = vim.uv.hrtime()
          BR._relay_diagnostics({ offset_encoding = "utf-16" }, jnv, b, st)
          t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
        end
        table.remove(t, 1)
        chk("S7 the relay hands on the list after each frame that moved it (precondition of the figure)", delivered == 41,
            tostring(delivered))
        io.write(("  ok S7 (figure, no budget) the relay of 50 diagnostics after a frame that moved them, 2,000 rows: %.3f ms median\n")
          :format(median(t)))
      end
      -- B20 (F19): the refresh step of one answer. A request about the notebook was made, the changedtick moved: with
      -- the code unchanged (a markdown row edited: the key is the one of the request, no row moved, so no map is built)
      -- the answer's context gets the changedtick; with the code changed nothing is refreshed (the key compare alone)
      if type(BR._record) == "function" and type(BR._refresh) == "function" then
        local uri = vim.uri_from_bufnr(b)
        local params = { textDocument = { uri = uri }, position = { line = 5, character = 2 } }
        local md = CV.layout(b).cells[7]
        chk("S7 B20 the B13 notebook's cell 7 is markdown (precondition)", md ~= nil and md.type == "markdown")
        -- (Neovim's own attach keeps vim.lsp.util.buf_versions[b] at the changedtick; this buffer has no client)
        local function sync_version() vim.lsp.util.buf_versions[b] = vim.api.nvim_buf_get_changedtick(b) end
        local function step(edit_code)
          sync_version()
          local rec = BR._record(b, params)
          if edit_code then
            local line = vim.api.nvim_buf_get_lines(b, 3, 4, false)[1]
            vim.api.nvim_buf_set_text(b, 3, #line, 3, #line, { "x" })
          else
            local line = vim.api.nvim_buf_get_lines(b, md.start, md.start + 1, false)[1]
            vim.api.nvim_buf_set_text(b, md.start, #line, md.start, #line, { "x" })
          end
          sync_version()
          -- (the bridge has the layout and its key for the change it sends the server: not part of the step)
          CV.code_key(CV.layout(b))
          local t0 = vim.uv.hrtime()
          local ctx
          for _ = 1, 200 do
            ctx = { method = "textDocument/hover", version = rec.tick, params = params }
            BR._refresh(b, rec, ctx)
          end
          return (vim.uv.hrtime() - t0) / 1e6 / 200, ctx, rec
        end
        local _, ctx, rec = step(false)
        chk("S7 B20 with the code unchanged the answer's version is the changedtick now",
            ctx.version == vim.lsp.util.buf_versions[b] and ctx.version ~= rec.tick and ctx.params == params, dump({ ctx.version, rec.tick }))
        _, ctx, rec = step(true)
        chk("S7 B20 with the code changed the answer is left as Neovim made it",
            ctx.version == rec.tick and ctx.params == params, dump({ ctx.version, rec.tick }))
        budgeted("B20 the refresh step of one answer, code unchanged (key compare, no map)", 0.05, function()
          local t = {}
          for _ = 1, 31 do t[#t + 1] = (step(false)) end
          table.remove(t, 1)
          return median(t)
        end)
        budgeted("B20 the refresh step of one answer, code changed (key compare only)", 0.05, function()
          local t = {}
          for _ = 1, 31 do t[#t + 1] = (step(true)) end
          table.remove(t, 1)
          return median(t)
        end)
      else
        chk("S7 B20 the bridge exposes its refresh step for the budget", false)
      end
      -- B21 (F19): CV.rebase of a formatter's result with 50 hunks over the notebook with 40 output rows added
      local function ED_hunks(a, b2) return require("jupynvim.lsp.edits").hunks(a, b2) end
      if type(CV.rebase) == "function" then
        local rows0 = from.rows
        local rows1 = vim.list_slice(rows0, 1, #rows0)
        local edited = {}
        local stride = math.floor(#rows0 / 50)
        for i = 3, #rows0, stride do
          local k = i
          while k <= #rows0 and (rows0[k] == "" or rows1[k] ~= rows0[k]) do k = k + 1 end
          if k <= #rows0 and #edited < 50 then
            rows1[k] = rows0[k] .. "  # f"
            edited[#edited + 1] = k
          end
        end
        chk("S7 B21 the change is 50 hunks on the notebook with 40 output rows added in cell 1 (precondition)",
            #edited == 50 and #ED_hunks(rows0, rows1) == 50 and to.cells[50].start == from.cells[50].start + 41,
            ("%d rows edited, %d hunks"):format(#edited, #ED_hunks(rows0, rows1)))
        local out = CV.rebase(rows0, rows1, from, to)
        local f = CV.map(from, to)
        local want = vim.list_slice(to.rows, 1, #to.rows)
        for _, k in ipairs(edited) do want[f(k - 1) + 1] = rows1[k] end
        chk("S7 B21 the rebased rows are the rows now with each hunk at its row moved", vim.deep_equal(out, want),
            ("%d rows, %d wanted"):format(#out, #want))
        chk("S7 B21 and the rows of the layout now were not changed", #to.rows == #want and to.rows[f(edited[1] - 1) + 1] == rows0[edited[1]])
        budgeted("B21 CV.rebase, 50 hunks, 40 output rows added in cell 1", 3.0, function()
          local t = {}
          for _ = 1, 31 do
            local t0 = vim.uv.hrtime()
            CV.rebase(rows0, rows1, from, to)
            t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
          end
          table.remove(t, 1)
          return median(t)
        end)
      else
        chk("S7 B21 CV.rebase exists", false)
      end
    else
      chk("S7 B18 and B19: CV.map and CV.code_key exist", false)
    end
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end

  -- B23 (F22, T24): the apply-time step of a stamped edit (ED.restamp, called by the functions that apply an edit) on the
  -- B13 notebook (100 cells, 2,000 rows): with the changedtick not moved since the stamp, and with the changedtick moved,
  -- 50 edits (each inside one of the code cells 1 to 58) and 40 output rows added in cell 1 since the stamp
  do
    local ED = require("jupynvim.lsp.edits")
    local b = big_notebook(100, 19, true)
    local lay0 = CV.layout(b)
    local function edits_template()
      local list = {}
      local k = 1
      while #list < 50 do
        local c = lay0.cells[k]
        if c.type == "code" then
          local r = c.start + 2
          list[#list + 1] = { range = { start = { line = r, character = 0 }, ["end"] = { line = r, character = 4 } }, newText = "zzzz" }
        end
        k = k + 1
      end
      return list
    end
    local base = edits_template()
    -- (Neovim's own attach keeps vim.lsp.util.buf_versions[b] at the changedtick; this buffer has no client)
    local function sync_version() vim.lsp.util.buf_versions[b] = vim.api.nvim_buf_get_changedtick(b) end
    sync_version()
    -- 32 stamped lists as the layout is now (to be moved) and 32 more for the unmoved case
    local moved, same = {}, {}
    for i = 1, 32 do
      moved[i] = vim.deepcopy(base)
      ED.stamp(moved[i], b, "utf-16")
    end
    local add = { NB.OUT_SEP }
    for i = 1, 40 do add[#add + 1] = "out " .. i end
    local r1 = lay0.cells[1].stop
    local tick0 = vim.lsp.util.buf_versions[b]
    -- (the stamps of `same` are taken after the rows were added: their changedtick is the one now)
    vim.api.nvim_buf_set_lines(b, r1, r1, false, add)
    sync_version()
    for i = 1, 32 do
      same[i] = vim.deepcopy(base)
      for _, e in ipairs(same[i]) do
        e.range.start.line = e.range.start.line + 41
        e.range["end"].line = e.range["end"].line + 41
      end
      ED.stamp(same[i], b, "utf-16")
    end
    -- ED.by_hunks writes an edit that replaces several rows as the hunks it makes of them, and leaves an edit of a server
    -- that holds the cells (marked ED.CELL, made against the cell's own text, where the code view shows a magic row
    -- blank) as it is: cell 10 of this notebook starts with a magic row, and the edit below keeps the row after it
    do
      local c = lay0.cells[10]
      -- (the rows of the layout before the output rows were added: the code view, where the magic row is blank)
      chk("S7 the first row of cell 10 is a magic row that the code view shows blank (precondition)",
          lay0.rows[c.start + 1] == "" and lay0.rows[c.start + 2] ~= "", dump({ lay0.rows[c.start + 1], lay0.rows[c.start + 2] }))
      local text = "%matplotlib widget\n" .. lay0.rows[c.start + 2] .. "\nzzz = 1\n"
      local function multi(marked)
        local e = { range = { start = { line = c.start, character = 0 }, ["end"] = { line = c.start + 3, character = 0 } }, newText = text }
        if marked then e[ED.CELL] = true end
        return { e }
      end
      local as_marked, as_plain = multi(true), multi(false)
      ED.by_hunks(as_marked, lay0, "utf-16")
      ED.by_hunks(as_plain, lay0, "utf-16")
      chk("S7 ED.by_hunks leaves an edit of several rows marked ED.CELL as it is, and writes the same edit unmarked as its two hunks",
          #as_marked == 1 and as_marked[1].range["end"].line == c.start + 3 and as_marked[1].newText == text and #as_plain == 2,
          dump({ as_marked, as_plain }))
    end
    local lay1 = CV.layout(b)
    chk("S7 the B23 notebook is the B13 notebook with 40 output rows added in cell 1 (precondition)",
        #lay0.cells == 100 and #lay0.rows >= 1900 and lay1.cells[50].start == lay0.cells[50].start + 41
        and vim.lsp.util.buf_versions[b] ~= tick0 and ED.STAMP[moved[1]].tick == tick0, ("cell 50 at %s then %s"):format(lay0.cells[50].start, lay1.cells[50].start))
    -- the first call builds nothing new here (the layout now is the one the unmoved case reads), and moves 50 edits
    local v = ED.restamp(moved[1], moved[1], b)
    chk("S7 B23 with the changedtick moved the edits below cell 1 are moved to the rows now (cell 1's edit stays) and the changedtick now is returned",
        v == vim.lsp.util.buf_versions[b] and moved[1][1].range.start.line == base[1].range.start.line
        and moved[1][2].range.start.line == base[2].range.start.line + 41 and moved[1][50].range.start.line == base[50].range.start.line + 41
        and moved[1][50].range["end"].line == base[50].range["end"].line + 41,
        dump({ v, moved[1][1].range.start.line, base[1].range.start.line, moved[1][50].range.start.line, base[50].range.start.line }))
    local v2 = ED.restamp(moved[1], moved[1], b)
    chk("S7 B23 a second application of the same list moves nothing again (it is stamped as of now)",
        v2 == nil and moved[1][50].range.start.line == base[50].range.start.line + 41, dump({ v2, moved[1][50].range.start.line }))
    budgeted("B23 the apply-time step of a stamped edit, the changedtick not moved", 0.02, function()
      local t = {}
      for i = 1, 31 do
        local list = same[i]
        local t0 = vim.uv.hrtime()
        for _ = 1, 200 do ED.restamp(list, list, b) end
        t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6 / 200
      end
      return median(t)
    end)
    budgeted("B23 the apply-time step of a stamped edit, the changedtick moved, 50 edits and 40 output rows added in cell 1", 1.0, function()
      local t = {}
      for i = 2, 32 do
        local list = moved[i]
        -- (a list that was stamped again by a run before this one is made over)
        if ED.STAMP[list].tick == vim.lsp.util.buf_versions[b] then
          moved[i] = vim.deepcopy(base)
          ED.STAMP[moved[i]] = { buf = b, tick = tick0, lay = lay0, enc = "utf-16" }
          list = moved[i]
        end
        local t0 = vim.uv.hrtime()
        ED.restamp(list, list, b)
        t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
      end
      return median(t)
    end)
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end

  -- B3 for a server shown the notebook under another name (julials): the
  -- names in a hover answer translated back
  do
    local BR = require("jupynvim.lsp.bridge")
    chk("S7 the bridge exposes its name translation for the budget", type(BR._walk_back) == "function")
    if type(BR._walk_back) == "function" then
      local u = "file:///home/someone/projects/analysis/notebook.ipynb"
      local su = u .. ".jl"
      local jnv = { fwd = { [u] = su }, back = { [su] = u },
        back_text = { [su] = u, ["/home/someone/projects/analysis/notebook.ipynb.jl"] = "/home/someone/projects/analysis/notebook.ipynb" },
        min_len = #"/home/someone/projects/analysis/notebook.ipynb.jl", mapped = true }
      local function hover_answer()
        return { contents = { kind = "markdown", value = ("```julia\nhelper(x::Int64)\n```\nDefined in " .. su
          .. "#L1\n\n" .. ("A docstring line that says what helper does. "):rep(12)) },
          range = { start = { line = 3, character = 4 }, ["end"] = { line = 3, character = 10 } } }
      end
      local function completion_answer()
        local items = {}
        for i = 1, 2000 do
          items[i] = { label = "name_" .. i, kind = 3, detail = "Base.name_" .. i .. "(x)",
            documentation = { kind = "markdown", value = "The function name_" .. i .. " of Base." },
            sortText = ("%05d"):format(i), data = { uri = su, id = i } }
        end
        return { isIncomplete = false, items = items }
      end
      budgeted("B3 a hover answer's names translated back (text mode)", 0.3, function()
        local t = {}
        for i = 1, 41 do
          local a = hover_answer()
          local t0 = vim.uv.hrtime()
          BR._walk_back(jnv, a)
          t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
          if i == 41 then
            chk("S7 B3 the hover's text names the notebook", a.contents.value:find(u .. "#L1", 1, true) ~= nil
                and not a.contents.value:find(".ipynb.jl", 1, true))
          end
        end
        table.remove(t, 1)
        return median(t)
      end)
      local t = {}
      for _ = 1, 6 do
        local a = completion_answer()
        local t0 = vim.uv.hrtime()
        BR._walk_back(jnv, a)
        t[#t + 1] = (vim.uv.hrtime() - t0) / 1e6
      end
      table.remove(t, 1)
      io.write(("  ok S7 (figure, no budget) a 2,000-item completion answer's names translated back: %.3f ms median\n"):format(median(t)))
    end
  end
else
  chk("S7 lsp/codeview.lua exists", false, "module jupynvim.lsp.codeview not found")
end

vim.fn.delete(tmp, "rf")

if fails == 0 and #deferred > 0 then
  local f = assert(io.open(QUIET, "w"))
  f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred,
    table.concat(deferred, "; ")))
  f:close()
  io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
  vim.cmd("qa!")
elseif fails == 0 then
  io.write("\nALL BRIDGE-TEXT CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nBRIDGE-TEXT: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
