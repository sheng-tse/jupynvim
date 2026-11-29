-- An edit a language server makes to a notebook applies in cell command mode.
--
-- A notebook opens in cell command mode: the buffer is not modifiable, and
-- Neovim refuses every edit to it with E21. The edits a language-server
-- client makes (rename, a code action from the menu, codeAction/resolve, a
-- server's workspace/applyEdit, formatting, willSaveWaitUntil, an edit made
-- from another window) all end in vim.lsp.util.apply_text_edits, which
-- lua/jupynvim/lsp/init.lua wraps once so that such an edit runs with the
-- buffer modifiable, as the plugin's own cell operations do. Afterwards the
-- mode, 'modifiable' and the cursor's cell are what they were, the edit is in
-- the text undo of edit mode and :w writes it. A notebook the user made
-- nomodifiable in edit mode keeps refusing.
--
-- The servers are tests/lib/lsp/fake_server.py processes (never in-process),
-- started with --edits (and --willsave): each answer that is an edit is one
-- deterministic edit (the header of the fake lists them). Every case runs
-- with a server that holds the notebook as one code view (text mode) and with
-- one that holds it as cell documents (notebook mode), each notebook opened
-- and left in command mode as after an open. The expectations come from an
-- oracle written here from the buffer's own rows, never from the module
-- under test.
--
--   M0  what the wrap is: installed once, nothing else of vim.lsp.util
--       replaced but the two functions that apply an edit (apply_text_edits and
--       apply_text_document_edit), the buffer it does not handle goes to Neovim's function
--   M1  vim.lsp.buf.rename from command mode: the rows, the mode, :w
--   M2  the code action menu, vim.lsp.buf.code_action({ apply = true }), for
--       an action with an edit, one resolved first, and one that is a command
--   M3  a server's workspace/applyEdit (client:exec_cmd of fake.apply)
--   M4  vim.lsp.buf.format() (in notebook mode one request per code cell) and willSaveWaitUntil on a real :w
--   M5  in edit mode afterwards, u takes the edit back
--   M6  a notebook made nomodifiable in edit mode keeps refusing (E21)
--   M7  a rename run in a .py window whose edit reaches the notebook in
--       command mode in another window
--   M8  the other places Neovim applies an edit: the formatexpr of gq, an edit
--       made to the buffer number 0, to a buffer that is not current
--   B9  budget: the wrap adds at most 0.005 ms to a buffer that is no notebook
--   M9 to M16 and B13: an edit applied to a notebook changes its code rows only
--       (lua/jupynvim/lsp/edits.lua, F13). On a notebook of four cells (code
--       with an output, markdown, code, code whose first row is a magic row), each
--       case in cell command mode and in edit mode, with a text-mode server
--       (tests/lib/lsp/fake_server.py --whole-doc answers like pylsp: one edit that
--       replaces the whole code view): M9 the whole-document rename, rows exact,
--       the .ipynb after :w keeps "# notes"; M10 the whole-document formatting
--       keeps the blank, markdown, separator, output and magic rows; M11 an
--       ambiguous hunk over two cells is not applied, one WARN, the other hunks
--       are (and one that splits exactly is applied); M12 a completion's
--       auto-import at row 0 lands in the first code cell, and after a cell of
--       imports is appended to it; M13 rangeFormatting; M14 the code action's edit
--       and a server's workspace/applyEdit; M15 u gives the rows before, exactly;
--       M16 per-occurrence edits, and an edit on the blank rows after the last code
--       row, reach Neovim's function unchanged; M17 the hunk rules H1 to H3 on
--       crafted edits (a blank row of spaces, blank rows inside a cell and at its
--       edges, a cell magic's blank row, an insertion at a markdown row, a row
--       written over a separator); M18 a notebook-mode server's edits are applied
--       as the server made them (tests/lib/lsp/fake_server.py --fixall fixes a cell
--       the way ruff's Fix all does, one edit per cell over its magic, shell, help,
--       %%time and %%bash rows), from a command's workspace/applyEdit and from the
--       code action menu, the action Neovim sends back to codeAction/resolve and
--       an item sent to completionItem/resolve carrying no field of the plugin's;
--       B13 budget: the wrap on a notebook of 100 cells and 2,000 rows
--   M19 to M23, M21b, M21c, B25 and B26: a text-mode server's formatting lands in the right cells, and no edit is placed by a guess
--       (lua/jupynvim/lsp/textformat.lua, lua/jupynvim/lsp/edits.lua, F24; the fake's --fmt-black formats like black and
--       styler: it tidies rows, takes the blank rows at the ends away and puts two blank rows above a def, above the
--       comment rows that lead it): M19 vim.lsp.buf.format() on every shape (S5, S1, C3, O, G; the format document
--       <notebook>.jnvfmt-<n>.py is opened once, asked once, closed once), synchronous and asynchronous, with outputs
--       arriving in the flight and with a code edit as the control, after outputs arrived since the server's last code
--       change (whole document on S5, S1, C3 and a range over two cells), a range over two cells and gq, an endpoint on a mark
--       row, two ranges, a mark the server loses, a cancel through formatexpr's timeout, the diagnostics of the format
--       document, its names, an error answer, a Julia notebook with a Pkg-mode cell; M20 an edit computed on the code view
--       is applied only when no row that is not editable changes (M11's two inputs, the probe's shape); M21 whole-document
--       code action, applyEdit and willSaveWaitUntil edits that change the blank rows between cells are refused, the save
--       goes on; M21b the same edits (whole-document, keeping every blank row) after a cell was run, applied on the rows now
--       with the output rows as the run left them; M21c the same arrival with the edits that change the blank rows: refused
--       whole with one WARN, every row as it is now, the save goes on; M22 the real formatters through the format document
--       (the R languageserver with styler, pylsp with python-lsp-black, julials as the no-regression control); M23 pylsp's
--       rename after outputs arrived; B25 budget: the work of one whole-document answer on 100 cells and 2,000 rows;
--       B26 budget: the exact step (ED.by_hunks, lsp/edits.lua) on a whole-document edit with output rows drawn since
--   R   real servers (JUPYNVIM_TEST_LSP_ENV names the folder
--       tests/lib/lsp/provision.sh made; a server it lacks is SKIPped): ty
--       (rename), ruff on the same notebook (a code action with an edit, and
--       its fix command, which sends workspace/applyEdit), pyright and pylsp
--       (rename in text mode, pylsp in both cell modes with every row exact), ruff's
--       Fix all (ruff.applyAutofix and the notebook.source.fixAll code action) on
--       cells that mix imports and line magics, in both cell modes, exactly as ruff
--       made it,
--       the R languageserver's formatting (styler) of an R notebook with a
--       markdown cell and an output, pyright's auto-import in a notebook whose
--       first cell is markdown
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
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/edit_spec.lua" -c 'cquit 3'
-- (JNV_EDIT_ONLY=<Lua pattern> runs only the sections whose name matches it)
-- (With JUPYNVIM_TEST_LSP_ENV set and no JNV_EDIT_ONLY the real-server cases, the sections named R ..., M22 ... and M23 ..., run in a
-- Neovim of their own that this one starts first and waits for at its end: together they would pass the 300 s a spec may run
-- in the suite.)
-- from the repository root, inside tests/lib/suite/test_env.sh.

local ROOT = vim.fn.getcwd()
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;./lua/?.lua;./lua/?/init.lua;" .. package.path
vim.opt.runtimepath:prepend(ROOT)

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

local FAKE = ROOT .. "/tests/lib/lsp/fake_server.py"
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

-- Neovim's own function, before the plugin is set up
local ORIG_APPLY = vim.lsp.util.apply_text_edits
local UTIL_BEFORE = {}
for k, v in pairs(vim.lsp.util) do UTIL_BEFORE[k] = v end

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
J.setup({ log_level = "info" })
vim.cmd("filetype plugin on")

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
local function eq(a, b) return vim.deep_equal(a, b) end

-- a section that dies with a Lua error is one failed check, and the others still run.
-- JNV_EDIT_ONLY (a Lua pattern) runs only the sections whose name matches it: a way to run one case while it is written
local ONLY = vim.env.JNV_EDIT_ONLY
-- The cases of the real servers (the sections named "R ...", "M22 ..." and "M23 ...") take minutes, and the suite stops a spec that runs
-- 300 s. With JUPYNVIM_TEST_LSP_ENV set and no JNV_EDIT_ONLY they run in a Neovim of their own (JNV_EDIT_REAL=child), started
-- now, while this one runs every other section; its output and its status are this spec's at the end.
local AS_CHILD = vim.env.JNV_EDIT_REAL == "child"
local function real_name(name) return name == "R real servers" or name:find("^R ") ~= nil or name:find("^M22") ~= nil or name:find("^M23") ~= nil end
local real_job
if not AS_CHILD and (vim.env.JUPYNVIM_TEST_LSP_ENV or "") ~= "" and (ONLY == nil or ONLY == "") then
  -- (a state and a cache folder of its own: two editors that start together make the shared undo folder at the same moment,
  -- which Neovim itself can fail, E5003)
  real_job = vim.system({ "perl", "-e", "alarm 290; exec @ARGV", vim.v.progpath, "--headless", "-u", "NONE",
                          "-c", "luafile " .. ROOT .. "/tests/spec/lsp/edit_spec.lua", "-c", "cquit 3" },
                        { text = true, cwd = ROOT, env = { JNV_EDIT_REAL = "child", XDG_STATE_HOME = tmp .. "/child-xdg/state",
                                                           XDG_CACHE_HOME = tmp .. "/child-xdg/cache" } })
end
local function section(name, fn)
  if ONLY and ONLY ~= "" and name ~= "R real servers" and not name:find(ONLY) then return end
  if AS_CHILD and not real_name(name) then return end
  if real_job and real_name(name) then return end
  local ok, err = pcall(fn)
  if not ok then chk(name .. " ran to the end", false, tostring(err)) end
end

-- ── the fake servers ────────────────────────────────────────────────────────
local SEL_PY = { { notebook = { notebookType = "jupyter-notebook", scheme = "file" }, cells = { { language = "python" } } } }

local function caps_of(mode, flags)
  local c = {
    textDocumentSync = { openClose = true, change = 2 },
    renameProvider = true,
    codeActionProvider = { resolveProvider = true },
    documentFormattingProvider = true,
    documentRangeFormattingProvider = true,
    colorProvider = true,
    completionProvider = { resolveProvider = false },
    executeCommandProvider = { commands = { "fake.apply", "fake.applydc" } },
  }
  if mode == "notebook" then c.notebookDocumentSync = { notebookSelector = SEL_PY, save = false } end
  if vim.tbl_contains(flags or {}, "--fixall") then
    vim.list_extend(c.executeCommandProvider.commands, { "fake.fixall", "fake.fixalldc" })
  end
  -- (the formatter of M19 formats ranges, several at once)
  if vim.tbl_contains(flags or {}, "--fmt-black") then c.documentRangeFormattingProvider = { rangesSupport = true } end
  return c
end

local fake_n = 0
local function log_records(path)
  local out = {}
  local f = io.open(path)
  if not f then return out end
  for line in f:lines() do
    local ok, rec = pcall(vim.json.decode, line)
    if ok and rec then out[#out + 1] = rec end
  end
  f:close()
  return out
end

-- the requests the server received
local function received(path)
  local out = {}
  for _, r in ipairs(log_records(path)) do
    local m = r.msg
    if r.dir == "in" and m and m.method then out[#out + 1] = m end
  end
  return out
end

local function count(path, method)
  local n = 0
  for _, m in ipairs(received(path)) do if m.method == method then n = n + 1 end end
  return n
end

-- what the client answered to the server's own requests (workspace/applyEdit), as the server logged them. The client
-- sends its answer once it has applied the edit, and the server logs it when it reads it: a loaded host does that well
-- after the rows changed (the efficiency cores of a Mac read an empty log right after the edit landed). So the log is
-- read until an answer is in (at most 6 s), then once more 200 ms later, so that a second answer counts too.
local function applied_answers(path)
  local function read()
    local out = {}
    for _, r in ipairs(log_records(path)) do
      local m = r.msg
      if r.dir == "in" and m and m.method == nil and type(m.id) == "string" and type(m.result) == "table" then
        out[#out + 1] = m.result
      end
    end
    return out
  end
  if vim.wait(6000, function() return #read() > 0 end, 20) then vim.wait(200) end
  return read()
end

-- Start a fake server (a new process, a new log) that serves every python
-- notebook and file; `fn(name, log)` runs with it enabled; it is stopped
-- afterwards.
local function with_fake(mode, flags, fn, ft)
  fake_n = fake_n + 1
  local name = ("efake%d"):format(fake_n)
  local log = ("%s/%s.log"):format(tmp, name)
  local cmd = { "python3", "-I", FAKE, "--log", log, "--caps", vim.json.encode(caps_of(mode, flags)), "--name", name, "--edits" }
  for _, f in ipairs(flags or {}) do cmd[#cmd + 1] = f end
  vim.lsp.config(name, { cmd = cmd, filetypes = { ft or "python" }, root_dir = tmp })
  vim.lsp.enable(name)
  local ok, err = pcall(fn, name, log)
  vim.lsp.enable(name, false)
  for _, cl in ipairs(vim.lsp.get_clients({ name = name })) do cl:stop(true) end
  vim.wait(2000, function() return #vim.lsp.get_clients({ name = name }) == 0 end, 10)
  if not ok then error(err, 0) end
end

local function client_of(buf, name) return vim.lsp.get_clients({ bufnr = buf, name = name })[1] end

local function fake_state(client, buf)
  local res = client:request_sync("fake/state", {}, 5000, buf)
  return res and res.result or nil
end

-- ── notebooks ───────────────────────────────────────────────────────────────
local nbn = 0
local function write_nb(cells, lang)
  nbn = nbn + 1
  local p = ("%s/t%d.ipynb"):format(tmp, nbn)
  local cs = {}
  for i, c in ipairs(cells) do
    local cc = { cell_type = c[1], id = c.id or ("c" .. i), metadata = vim.empty_dict(), source = c[2] }
    if c[1] == "code" then cc.execution_count = vim.NIL; cc.outputs = c.outputs or {} end
    cs[#cs + 1] = cc
  end
  local f = io.open(p, "w")
  f:write(vim.json.encode({
    cells = cs, nbformat = 4, nbformat_minor = 5,
    metadata = lang == "julia"
      and { kernelspec = { display_name = "Julia 1.10", language = "julia", name = "julia-1.10" },
            language_info = { name = "julia", file_extension = ".jl" } }
      or { kernelspec = { display_name = "python", language = "python", name = "python3" },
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
local function settle(buf, name, mode)
  local uri = vim.uri_from_bufnr(buf)
  wait_for(function() local c = client_of(buf, name); return c ~= nil and c.initialized end, 8000)
  local c = client_of(buf, name)
  if c then
    poll_for(function()
      local st = fake_state(c, buf)
      if not st then return false end
      if mode == "notebook" then return st.nb[uri] ~= nil end
      return st.documents[uri] ~= nil
    end, 5000)
  end
  return c
end

local function enc(id)
  return (id:gsub("[^%w%-%._~]", function(ch) return ("%%%02x"):format(ch:byte()) end))
end
local function cell_uri(buf, id) return "vscode-notebook-cell:" .. vim.uri_from_bufnr(buf):sub(6) .. "#" .. enc(id) end

-- the source rows of each cell of `buf` from its separator rows alone:
-- { [id] = { start, stop } } (0-based, stop exclusive)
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
    by[m and m.id or ("cell" .. i)] = c
  end
  return by
end

local function get_lines(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end

-- the notebook of every case: y is bound in c1 and used in c3 (and nowhere else)
local SRC = {
  { "code", "x = 1\ny = x + 1", id = "c1" },
  { "markdown", "# notes", id = "m2" },
  { "code", "z = y * 2\nprint(y)", id = "c3" },
}

-- a new notebook open on the fake `name` in command mode: buf, client, uri, R (cell rows by id), path
local function fresh(mode, name)
  local p = write_nb(SRC)
  local buf = edit(p)
  vim.cmd("buffer " .. buf)
  local c = settle(buf, name, mode)
  return buf, c, vim.uri_from_bufnr(buf), cell_rows(buf), p
end

local function drop(buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.wait(150)
end

-- `lines` with the whole word `old` written as `new`
local function reword(lines, old, new)
  local out = {}
  for i, l in ipairs(lines) do
    out[i] = (l:gsub("%f[%w_]" .. old .. "%f[^%w_]", new))
  end
  return out
end

-- `lines` with the list `new` inserted before 0-based row `row`
local function insert_before(lines, row, new)
  local out = {}
  for i = 1, row do out[#out + 1] = lines[i] end
  for _, x in ipairs(new) do out[#out + 1] = x end
  for i = row + 1, #lines do out[#out + 1] = lines[i] end
  return out
end

local function diff_rows(got, want)
  local out = {}
  for i = 1, math.max(#got, #want) do
    if got[i] ~= want[i] then out[#out + 1] = ("%d: %q want %q"):format(i - 1, tostring(got[i]), tostring(want[i])) end
    if #out >= 4 then break end
  end
  return table.concat(out, "; ")
end

local function set_cursor(buf, row, col)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { row + 1, col })
end

local function messages() return vim.api.nvim_exec2("messages", { output = true }).output end
local function reset_errors()
  vim.v.errmsg = ""
  vim.cmd("messages clear")
end
-- the refusal of a change to a buffer that is not modifiable, in v:errmsg or :messages
local function refusal() return (vim.v.errmsg .. "\n" .. messages()):match("E21") or (vim.v.errmsg .. "\n" .. messages()):match("modifiable") end

local function read_json(path)
  local f = assert(io.open(path))
  local t = f:read("*a")
  f:close()
  return vim.json.decode(t)
end
local function source_of(nbjson, id)
  for _, c in ipairs(nbjson.cells) do
    if c.id == id then
      local s = c.source
      return type(s) == "table" and table.concat(s) or s
    end
  end
end

-- :w, and the file read back holds `want` (cell id -> source) and every cell it had
local function saved_holds(label, path, want)
  reset_errors()
  local ok, err = pcall(vim.cmd, "write")
  local nbj = read_json(path)
  local got = {}
  for id in pairs(want) do got[id] = source_of(nbj, id) end
  chk(label .. ": :w succeeds and the file read back holds the edit, with its 3 cells",
      ok and not refusal() and #nbj.cells == 3 and eq(got, want), tostring(err) .. " " .. dump(got) .. " cells " .. #nbj.cells)
end

-- the mode, 'modifiable' and the cursor's cell are what they were
local function state_of(buf) return { CM.mode(buf), vim.bo[buf].modifiable, CM.selected_idx(buf) } end

local function command_untouched(label, buf, st0)
  chk(label .. ": still in cell command mode, not modifiable, the cursor in its cell",
      eq(state_of(buf), st0) and st0[1] == "command" and st0[2] == false, dump(state_of(buf)))
end

local MODES = { "text", "notebook" }

-- ═══ M0: what the wrap is ═══════════════════════════════════════════════════
io.write("-- M0 the wrap\n")
section("M0 the wrap", function()
  local util = vim.lsp.util
  chk("M0 vim.lsp.util.apply_text_edits is the plugin's function, not Neovim's", util.apply_text_edits ~= ORIG_APPLY)
  local replaced = {}
  for k, v in pairs(UTIL_BEFORE) do if util[k] ~= v then replaced[#replaced + 1] = k end end
  local added = {}
  for k in pairs(util) do if UTIL_BEFORE[k] == nil then added[#added + 1] = k end end
  -- (T24: apply_text_document_edit is wrapped too, to move a stamped TextDocumentEdit to the rows now: lsp/init.lua)
  table.sort(replaced)
  chk("M0 nothing else of vim.lsp.util is replaced or added: the two functions that apply an edit are the plugin's",
      eq(replaced, { "apply_text_document_edit", "apply_text_edits" }) and #added == 0, dump(replaced) .. " added " .. dump(added))
  local first, first_doc = util.apply_text_edits, util.apply_text_document_edit
  require("jupynvim.lsp").setup()
  J.setup({ log_level = "info" })
  chk("M0 setting up again does not wrap them again", util.apply_text_edits == first and util.apply_text_document_edit == first_doc)
  -- the buffers it does not handle reach Neovim's function: a scratch buffer, a nomodifiable one
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "abc" })
  local edit1 = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 1 } }, newText = "X" } }
  util.apply_text_edits(edit1, b, "utf-16")
  chk("M0 a scratch buffer is edited as Neovim edits it", get_lines(b)[1] == "Xbc", dump(get_lines(b)))
  vim.bo[b].modifiable = false
  local ok, err = pcall(util.apply_text_edits, edit1, b, "utf-16")
  chk("M0 a scratch buffer that is not modifiable is refused as before", not ok and tostring(err):find("modifiable") ~= nil, tostring(err))
  chk("M0 and its 'modifiable' is untouched", vim.bo[b].modifiable == false)
  vim.api.nvim_buf_delete(b, { force = true })
end)

-- ═══ M1 to M5, M6: the notebook's own buffer ════════════════════════════════
for _, mode in ipairs(MODES) do
  local P = ("[%s] "):format(mode)

  -- M1: rename, both shapes of a WorkspaceEdit (changes, documentChanges)
  for _, newname in ipairs({ "y2", "dc_y2" }) do
    local shape = newname == "y2" and "changes" or "documentChanges"
    section(P .. "M1 rename " .. shape, function()
      with_fake(mode, nil, function(name, log)
        local buf, _, _, _, path = fresh(mode, name)
        local before = get_lines(buf)
        chk(P .. "M1 the notebook is open in cell command mode, not modifiable",
            CM.mode(buf) == "command" and vim.bo[buf].modifiable == false, dump(state_of(buf)))
        set_cursor(buf, 1, 0)  -- the y of `y = x + 1`
        local st0 = state_of(buf)
        reset_errors()
        vim.lsp.buf.rename(newname)
        local want = reword(before, "y", newname)
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        chk(P .. "M1 rename (" .. shape .. ") from command mode: every row of every cell holds the new name", landed,
            diff_rows(get_lines(buf), want))
        chk(P .. "M1 (" .. shape .. ") the rename asked the server once", count(log, "textDocument/rename") == 1)
        chk(P .. "M1 (" .. shape .. ") no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
        command_untouched(P .. "M1 (" .. shape .. ")", buf, st0)
        -- the edit is in the file after :w
        reset_errors()
        local ok, err = pcall(vim.cmd, "write")
        chk(P .. "M1 (" .. shape .. ") :w succeeds", ok and not refusal(), tostring(err) .. " " .. vim.v.errmsg)
        local nbj = read_json(path)
        chk(P .. "M1 (" .. shape .. ") :w writes the new name: the .ipynb read back holds it in both cells",
            source_of(nbj, "c1") == "x = 1\n" .. newname .. " = x + 1"
            and source_of(nbj, "c3") == "z = " .. newname .. " * 2\nprint(" .. newname .. ")",
            dump({ source_of(nbj, "c1"), source_of(nbj, "c3") }))
        command_untouched(P .. "M1 (" .. shape .. ") after :w", buf, st0)
        drop(buf)
      end)
    end)
  end

  -- M5: undo in edit mode takes the rename back
  section(P .. "M5 undo", function()
    with_fake(mode, nil, function(name)
      local buf = fresh(mode, name)
      local before = get_lines(buf)
      set_cursor(buf, 1, 0)
      reset_errors()
      vim.lsp.buf.rename("y2")
      local want = reword(before, "y", "y2")
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      chk(P .. "M5 the rename from command mode landed", landed, diff_rows(get_lines(buf), want))
      CM.enter_edit(buf)
      vim.wait(100)
      vim.cmd("normal u")
      chk(P .. "M5 in edit mode u takes the rename back, every cell", poll_for(function() return eq(get_lines(buf), before) end, 3000),
          diff_rows(get_lines(buf), before))
      CM.enter_command(buf)
      drop(buf)
    end)
  end)

  -- M6: a notebook the user made nomodifiable in edit mode keeps refusing
  section(P .. "M6 nomodifiable by the user", function()
    with_fake(mode, nil, function(name)
      local buf = fresh(mode, name)
      local before = get_lines(buf)
      CM.enter_edit(buf)
      vim.bo[buf].modifiable = false
      set_cursor(buf, 1, 0)
      reset_errors()
      vim.lsp.buf.rename("y2")
      poll_for(function() return refusal() end, 4000)
      vim.wait(300)
      chk(P .. "M6 the rename of a notebook the user made nomodifiable in edit mode is refused (E21)", refusal() ~= nil,
          vim.v.errmsg)
      chk(P .. "M6 and the rows are untouched", eq(get_lines(buf), before), diff_rows(get_lines(buf), before))
      chk(P .. "M6 and it is still in edit mode and not modifiable", CM.mode(buf) == "edit" and vim.bo[buf].modifiable == false,
          dump(state_of(buf)))
      vim.bo[buf].modifiable = true
      CM.enter_command(buf)
      drop(buf)
    end)
  end)

  -- M2: the code action menu, for each kind of action
  for _, a in ipairs({
    { "fake: edit", "an action that carries its edit" },
    { "fake: resolve", "an action resolved first (codeAction/resolve)" },
    { "fake: command", "an action that is a command (the server then sends workspace/applyEdit)" },
  }) do
    section(P .. "M2 " .. a[1], function()
      with_fake(mode, nil, function(name, log)
        local buf, _, _, R, path = fresh(mode, name)
        local before = get_lines(buf)
        set_cursor(buf, R.c3.start, 0)
        local st0 = state_of(buf)
        reset_errors()
        vim.lsp.buf.code_action({ apply = true, filter = function(act) return act.title == a[1] end })
        local want = insert_before(before, R.c3.start, { "# fixed" })
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        chk(P .. "M2 code action from command mode, " .. a[2] .. ": the row is above the asked row", landed,
            diff_rows(get_lines(buf), want))
        chk(P .. "M2 " .. a[1] .. ": no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
        command_untouched(P .. "M2 " .. a[1], buf, st0)
        saved_holds(P .. "M2 " .. a[1], path, { c1 = "x = 1\ny = x + 1", c3 = "# fixed\nz = y * 2\nprint(y)" })
        if a[1] == "fake: resolve" then
          chk(P .. "M2 the action was resolved by the server (codeAction/resolve)", count(log, "codeAction/resolve") == 1)
        elseif a[1] == "fake: command" then
          local ans = applied_answers(log)
          chk(P .. "M2 the server's applyEdit was answered applied", #ans == 1 and ans[1].applied == true, dump(ans))
        end
        drop(buf)
      end)
    end)
  end

  -- M2 through the menu (gra): the list of the three actions is shown and the user picks one
  section(P .. "M2 menu", function()
    with_fake(mode, nil, function(name)
      local buf, _, _, R = fresh(mode, name)
      local before = get_lines(buf)
      set_cursor(buf, R.c3.start, 0)
      local st0 = state_of(buf)
      local shown, ui_select = nil, vim.ui.select
      vim.ui.select = function(items, _, on_choice)
        shown = {}
        local pick
        for _, it in ipairs(items) do
          shown[#shown + 1] = it.action.title
          if it.action.title == "fake: resolve" then pick = it end
        end
        on_choice(pick)
      end
      reset_errors()
      vim.lsp.buf.code_action()
      local want = insert_before(before, R.c3.start, { "# fixed" })
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      vim.ui.select = ui_select
      table.sort(shown or {})
      chk(P .. "M2 the menu lists the three actions", eq(shown, { "fake: command", "fake: edit", "fake: resolve" }), dump(shown))
      chk(P .. "M2 the action picked from the menu (a resolved one) applies from command mode", landed,
          diff_rows(get_lines(buf), want))
      chk(P .. "M2 menu: no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
      command_untouched(P .. "M2 menu", buf, st0)
      drop(buf)
    end)
  end)

  -- M3: a server's workspace/applyEdit, both shapes
  for _, cmdname in ipairs({ "fake.apply", "fake.applydc" }) do
    local shape = cmdname == "fake.apply" and "changes" or "documentChanges"
    section(P .. "M3 applyEdit " .. shape, function()
      with_fake(mode, nil, function(name, log)
        local buf, c, uri, R, path = fresh(mode, name)
        local before = get_lines(buf)
        set_cursor(buf, R.c3.start, 0)
        local st0 = state_of(buf)
        local arg_uri, arg_row = uri, R.c3.start
        if mode == "notebook" then arg_uri, arg_row = cell_uri(buf, "c3"), 0 end
        reset_errors()
        c:exec_cmd({ title = cmdname, command = cmdname, arguments = { arg_uri, arg_row } }, { bufnr = buf })
        local want = insert_before(before, R.c3.start, { "# fixed" })
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        chk(P .. "M3 a server's workspace/applyEdit (" .. shape .. ") from command mode: the row is above the asked row", landed,
            diff_rows(get_lines(buf), want))
        local ans = applied_answers(log)
        chk(P .. "M3 (" .. shape .. ") the client answered the server's request: applied", #ans == 1 and ans[1].applied == true, dump(ans))
        chk(P .. "M3 (" .. shape .. ") no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
        command_untouched(P .. "M3 (" .. shape .. ")", buf, st0)
        saved_holds(P .. "M3 (" .. shape .. ")", path, { c1 = "x = 1\ny = x + 1", c3 = "# fixed\nz = y * 2\nprint(y)" })
        drop(buf)
      end)
    end)
  end

  -- M4: formatting (sync and async, the whole buffer and a range), and willSaveWaitUntil. A server that holds the
  -- notebook as one code view is asked once; one that holds the cells is asked once for each code cell the request
  -- meets (lsp/translate.lua): c1 and c3 for the whole buffer, c1 alone for the range of c1's second row.
  for _, v in ipairs({
    { "format()", {}, 0, "textDocument/formatting", 2 },
    { "format({ async = true })", { async = true }, 0, "textDocument/formatting", 2 },
    { "format({ range })", { range = { start = { 2, 0 }, ["end"] = { 2, 5 } } }, 1, "textDocument/rangeFormatting", 1 },
    { "format({ range, async = true })", { range = { start = { 2, 0 }, ["end"] = { 2, 5 } }, async = true }, 1,
      "textDocument/rangeFormatting", 1 },
  }) do
    section(P .. "M4 " .. v[1], function()
      with_fake(mode, nil, function(name, log)
        local buf, _, _, R, path = fresh(mode, name)
        local before = get_lines(buf)
        set_cursor(buf, 1, 0)
        local st0 = state_of(buf)
        reset_errors()
        local opts = vim.tbl_extend("force", { bufnr = buf, name = name, timeout_ms = 4000 }, v[2])
        local ok, err = pcall(vim.lsp.buf.format, opts)
        local want = insert_before(before, v[3], { "# formatted" })
        local c1 = v[3] == 0 and "# formatted\nx = 1\ny = x + 1" or "x = 1\n# formatted\ny = x + 1"
        local c3 = "z = y * 2\nprint(y)"
        if mode == "notebook" and v[3] == 0 then
          -- the whole buffer: the edit of c3 is above its first row too
          want = insert_before(want, R.c3.start + 1, { "# formatted" })
          c3 = "# formatted\nz = y * 2\nprint(y)"
        end
        chk(P .. "M4 vim.lsp.buf." .. v[1] .. " from command mode: the server's edit is applied" .. (mode == "notebook" and " to each cell it was asked about" or ""),
            ok and poll_for(function() return eq(get_lines(buf), want) end, 4000), tostring(err) .. " " .. diff_rows(get_lines(buf), want))
        chk(P .. "M4 " .. v[1] .. ": the server was asked " .. (mode == "text" and 1 or v[5]) .. " time(s)",
            count(log, v[4]) == (mode == "text" and 1 or v[5]), count(log, v[4]))
        chk(P .. "M4 " .. v[1] .. ": no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
        command_untouched(P .. "M4 " .. v[1], buf, st0)
        saved_holds(P .. "M4 " .. v[1], path, { c1 = c1, c3 = c3 })
        drop(buf)
      end)
    end)
  end

  section(P .. "M4 willSaveWaitUntil", function()
    with_fake(mode, { "--willsave" }, function(name, log)
      local buf, c, _, _, path = fresh(mode, name)
      local before = get_lines(buf)
      chk(P .. "M4 the server announces willSaveWaitUntil",
          c and c.server_capabilities and c.server_capabilities.textDocumentSync
          and c.server_capabilities.textDocumentSync.willSaveWaitUntil == true)
      set_cursor(buf, 1, 0)
      local st0 = state_of(buf)
      reset_errors()
      -- A real :w: the write of a notebook fires BufWritePre, where Neovim sends willSaveWaitUntil and applies what
      -- comes back, and then writes the notebook (no event is fired by hand)
      local ok, err = pcall(vim.cmd, "write")
      chk(P .. "M4 :w from command mode succeeds", ok and not refusal(), tostring(err) .. " " .. vim.v.errmsg)
      local nbj = read_json(path)
      if mode == "text" then
        local want = insert_before(before, 0, { "# willsave" })
        chk(P .. "M4 :w with willSaveWaitUntil: the server's edit is applied to the rows", eq(get_lines(buf), want),
            diff_rows(get_lines(buf), want))
        chk(P .. "M4 and written: the first cell's source starts with it", (source_of(nbj, "c1") or ""):sub(1, 10) == "# willsave",
            dump(source_of(nbj, "c1")))
        chk(P .. "M4 the server was asked once", count(log, "textDocument/willSaveWaitUntil") == 1)
      else
        chk(P .. "M4 in notebook mode willSaveWaitUntil is not asked (the server holds cells): rows and file as they were",
            count(log, "textDocument/willSaveWaitUntil") == 0 and eq(get_lines(buf), before)
            and source_of(nbj, "c1") == "x = 1\ny = x + 1", dump(source_of(nbj, "c1")))
      end
      chk(P .. "M4 no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
      command_untouched(P .. "M4 :w", buf, st0)
      drop(buf)
    end)
  end)
end

-- ═══ M7: a rename run in a .py window reaches the notebook in command mode ══
io.write("-- M7 an edit made from another window\n")
section("M7 an edit from another window", function()
  with_fake("text", nil, function(name, log)
    local mod = tmp .. "/mod.py"
    local f = io.open(mod, "w")
    f:write("y = 1\nprint(y)\n")
    f:close()
    local buf, c, _, _, path = fresh("text", name)
    local nbwin = vim.api.nvim_get_current_win()
    local before = get_lines(buf)
    vim.cmd("split " .. vim.fn.fnameescape(mod))
    local mbuf = vim.api.nvim_get_current_buf()
    local mc = poll_for(function() return client_of(mbuf, name) end, 8000)
    chk("M7 the .py file and the notebook are served by the same client", mc and c and mc.id == c.id,
        dump({ mc and mc.id, c and c.id }))
    -- the server holds both documents
    poll_for(function()
      local st = c and fake_state(c, buf)
      return st and st.documents[vim.uri_from_bufnr(mbuf)] ~= nil
    end, 5000)
    local st0 = state_of(buf)
    local cur0 = vim.api.nvim_win_get_cursor(nbwin)
    vim.api.nvim_set_current_win(vim.fn.bufwinid(mbuf))
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    reset_errors()
    vim.lsp.buf.rename("y2")
    local want = reword(before, "y", "y2")
    local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
    chk("M7 a rename run in mod.py: the command-mode notebook in another window has the new name", landed,
        diff_rows(get_lines(buf), want))
    chk("M7 and mod.py has it too", poll_for(function() return eq(get_lines(mbuf), { "y2 = 1", "print(y2)" }) end, 3000),
        dump(get_lines(mbuf)))
    chk("M7 no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
    command_untouched("M7", buf, st0)
    chk("M7 the cursor of the notebook's own window did not move", vim.api.nvim_win_get_buf(nbwin) == buf
        and eq(vim.api.nvim_win_get_cursor(nbwin), cur0), dump({ cur0, vim.api.nvim_win_get_cursor(nbwin) }))
    -- the file written from the notebook's window holds it
    vim.api.nvim_set_current_win(nbwin)
    reset_errors()
    local ok, err = pcall(vim.cmd, "write")
    local nbj = read_json(path)
    chk("M7 :w of the notebook writes the new name", ok and source_of(nbj, "c1") == "x = 1\ny2 = x + 1"
        and source_of(nbj, "c3") == "z = y2 * 2\nprint(y2)", tostring(err) .. " " .. dump({ source_of(nbj, "c1"), source_of(nbj, "c3") }))
    command_untouched("M7 after :w", buf, st0)
    pcall(vim.cmd, "only")
    pcall(vim.api.nvim_buf_delete, mbuf, { force = true })
    drop(buf)
  end)
end)

section("M7 a notebook shown in no window", function()
  with_fake("text", nil, function(name, log)
    local mod = tmp .. "/mod2.py"
    local f = io.open(mod, "w")
    f:write("y = 1\nprint(y)\n")
    f:close()
    local buf, c, _, _, path = fresh("text", name)
    local before = get_lines(buf)
    vim.cmd("edit " .. vim.fn.fnameescape(mod))
    local mbuf = vim.api.nvim_get_current_buf()
    local shown = vim.fn.bufwinid(buf) ~= -1
    chk("M7 the notebook is loaded and shown in no window (a hidden buffer)", not shown and vim.api.nvim_buf_is_loaded(buf),
        dump({ shown, vim.api.nvim_buf_is_loaded(buf) }))
    local mc = poll_for(function() return client_of(mbuf, name) end, 8000)
    chk("M7 hidden: the .py file and the notebook are served by the same client", mc and c and mc.id == c.id)
    poll_for(function()
      local st = c and fake_state(c, buf)
      return st and st.documents[vim.uri_from_bufnr(mbuf)] ~= nil
    end, 5000)
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    reset_errors()
    vim.lsp.buf.rename("y2")
    local want = reword(before, "y", "y2")
    local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
    chk("M7 hidden: a rename run in mod2.py reaches the notebook that is in no window", landed, diff_rows(get_lines(buf), want))
    chk("M7 hidden: no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
    chk("M7 hidden: the notebook is still in command mode and not modifiable", CM.mode(buf) == "command" and vim.bo[buf].modifiable == false)
    vim.cmd("buffer " .. buf)
    local ok, err = pcall(vim.cmd, "write")
    local nbj = read_json(path)
    chk("M7 hidden: :w of the notebook writes the new name", ok and source_of(nbj, "c1") == "x = 1\ny2 = x + 1"
        and source_of(nbj, "c3") == "z = y2 * 2\nprint(y2)", tostring(err) .. " " .. dump({ source_of(nbj, "c1"), source_of(nbj, "c3") }))
    pcall(vim.api.nvim_buf_delete, mbuf, { force = true })
    drop(buf)
  end)
end)

-- ═══ M8: the other places Neovim applies an edit ════════════════════════════
io.write("-- M8 the other places\n")
section("M8 buffer number 0 and the other callers", function()
  with_fake("text", nil, function(name)
    local buf = fresh("text", name)
    local before = get_lines(buf)
    set_cursor(buf, 1, 0)
    local st0 = state_of(buf)
    reset_errors()
    local edit1 = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }, newText = "# zero\n" } }
    -- Neovim's function refuses buffer number 0 itself (an explicit buffer number is required): for a buffer that is no
    -- notebook the wrap hands it over, and the notebook's rows are not touched
    local scratch = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(scratch)
    local ok0, err0 = pcall(vim.lsp.util.apply_text_edits, edit1, 0, "utf-16")
    chk("M8 buffer number 0 with a scratch buffer current is handed to Neovim, which requires an explicit number",
        not ok0 and tostring(err0):find("Explicit buffer number") ~= nil and eq(get_lines(buf), before), tostring(err0))
    chk("M8 and the scratch buffer is not edited", eq(get_lines(scratch), { "" }), dump(get_lines(scratch)))
    -- an edit to a buffer number that is not a buffer is Neovim's own error
    local ok2 = pcall(vim.lsp.util.apply_text_edits, edit1, 99999, "utf-16")
    chk("M8 an edit to a buffer number that is no buffer is handed to Neovim (it errors as before)", not ok2)
    -- one made while another buffer is current
    local ok3, err3 = pcall(vim.lsp.util.apply_text_edits, edit1, buf, "utf-16")
    chk("M8 an edit to the notebook while another buffer is current applies",
        ok3 and eq(get_lines(buf), insert_before(before, 0, { "# zero" })), tostring(err3))
    chk("M8 and the notebook is still in command mode and not modifiable", CM.mode(buf) == "command" and vim.bo[buf].modifiable == false)
    vim.api.nvim_buf_delete(scratch, { force = true })
    -- buffer number 0 is the current buffer when that is the notebook (F13)
    vim.api.nvim_set_current_buf(buf)
    local edit0 = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }, newText = "# zero0\n" } }
    local ok1, err1 = pcall(vim.lsp.util.apply_text_edits, edit0, 0, "utf-16")
    chk("M8 buffer number 0 with the notebook current is the notebook: the edit applies",
        ok1 and eq(get_lines(buf), insert_before(before, 0, { "# zero0", "# zero" })), tostring(err1) .. " " .. diff_rows(get_lines(buf), before))
    command_untouched("M8 buffer 0", buf, st0)
    drop(buf)
  end)
end)

-- gq: 'formatexpr' is vim.lsp.formatexpr(), which asks the server for rangeFormatting and applies it
for _, mode in ipairs(MODES) do
  section(("[%s] M8 gq"):format(mode), function()
    with_fake(mode, nil, function(name, log)
      local P = ("[%s] "):format(mode)
      local buf = fresh(mode, name)
      local before = get_lines(buf)
      chk(P .. "M8 the buffer's 'formatexpr' is Neovim's LSP one", vim.bo[buf].formatexpr:find("vim.lsp.formatexpr", 1, true) ~= nil,
          vim.bo[buf].formatexpr)
      set_cursor(buf, 1, 0)
      local st0 = state_of(buf)
      reset_errors()
      local ok, err = pcall(vim.cmd, "normal gqq")
      vim.wait(500)
      if mode == "text" then
        local want = insert_before(before, 1, { "# formatted" })
        chk(P .. "M8 gqq from command mode: the server's edit is applied (one rangeFormatting request)",
            ok and count(log, "textDocument/rangeFormatting") == 1 and eq(get_lines(buf), want), tostring(err) .. " " .. diff_rows(get_lines(buf), want))
      else
        -- the range is one row of c1: one request, for that cell, and its edit lands on the row
        local want = insert_before(before, 1, { "# formatted" })
        chk(P .. "M8 gqq in notebook mode: one rangeFormatting request, for the cell of the row, and its edit is applied",
            ok and count(log, "textDocument/rangeFormatting") == 1 and eq(get_lines(buf), want), tostring(err) .. " " .. diff_rows(get_lines(buf), want))
      end
      chk(P .. "M8 gqq: no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
      command_untouched(P .. "M8 gqq", buf, st0)
      drop(buf)
    end)
  end)
end

-- the color presentation of the document colors (vim.lsp.document_color.color_presentation)
section("M8 color presentation", function()
  if not (vim.lsp.document_color and vim.lsp.document_color.color_presentation) then
    io.write("  SKIP M8 color presentation: this Neovim has no vim.lsp.document_color\n")
    return
  end
  local mode = "text"
  local P = "[text] "
  local COLOR_SRC = { { "code", "x = 1\nc = '#ff0000'", id = "c1" }, { "markdown", "# notes", id = "m2" }, { "code", "d = 2", id = "c3" } }
  with_fake(mode, nil, function(name, log)
    local buf = edit(write_nb(COLOR_SRC))
    vim.cmd("buffer " .. buf)
    local c = settle(buf, name, mode)
    local before = get_lines(buf)
    vim.lsp.document_color.enable(true, { bufnr = buf })
    -- the cursor on the color: the row of `c = '#ff0000'`, inside the token
    local row
    for i, l in ipairs(before) do if l:find("#ff0000", 1, true) then row = i - 1 end end
    set_cursor(buf, row, 8)
    local st0 = state_of(buf)
    local found = poll_for(function() return count(log, "textDocument/documentColor") > 0 end, 5000)
    chk(P .. "M8 the server was asked for the document's colors", found)
    local shown, ui_select = false, vim.ui.select
    vim.ui.select = function(items, _, on_choice) shown = items and #items or 0; on_choice(items and items[1]) end
    reset_errors()
    -- the colors are drawn when the answer has arrived: ask for the presentation until there is one
    local want = vim.deepcopy(before)
    want[row + 1] = before[row + 1]:gsub("#ff0000", "#00ff00")
    local landed = false
    for _ = 1, 20 do
      vim.lsp.document_color.color_presentation()
      landed = poll_for(function() return eq(get_lines(buf), want) end, 400)
      if landed then break end
    end
    vim.ui.select = ui_select
    chk(P .. "M8 the color presentation chosen from command mode is applied to the row", landed, diff_rows(get_lines(buf), want))
    chk(P .. "M8 color presentation: no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
    command_untouched(P .. "M8 color presentation", buf, st0)
    drop(buf)
  end)
end)

-- ═══ the timed checks (B9, B13) ═════════════════════════════════════════════
local cpus = vim.uv.available_parallelism()
local function load1() return (vim.uv.loadavg()) end
local function median(t)
  table.sort(t)
  return t[math.ceil(#t / 2)]
end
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
      chk(("%s: %.5f ms <= %.3f ms"):format(label, v, limit), true)
      return
    end
    if QUIET ~= "" then
      io.write(("  DEFERRED beside other sections (run again alone): %s: %.5f ms > %.3f ms%s (load %.1f/%.1f on %d CPUs)\n")
        :format(label, v, limit, FORCE_OVER and " (JNV_COALESCE_FORCE_OVER=1)" or "", before, after_, cpus))
      deferred[#deferred + 1] = label
      return
    end
    if before <= cpus and after_ <= cpus then
      chk(("%s: %.5f ms <= %.3f ms"):format(label, v, limit), false, ("load %.1f/%.1f on %d CPUs"):format(before, after_, cpus))
      return
    end
  end
  if DECIDE then
    chk(label, false, ("UNDECIDED (JNV_COALESCE_DECIDE=1): load %.1f on %d CPUs, last %.5f ms"):format(load1(), cpus, last))
  else
    io.write(("  ok %s UNDECIDED (load %.1f on %d CPUs), last %.5f ms\n"):format(label, load1(), cpus, last))
  end
end


-- ═══ M9 to M16: an edit applied to a notebook changes its code rows only (F13) ═══
io.write("-- M9 to M16 an edit changes the code rows only\n")

-- the notebook of these cases: c1 code with an output, m2 markdown, c3 code (an indented block), c4 code whose first
-- row is a magic row (a server of the code view sees it blank)
local NB10 = {
  { "code", "x=1\ny = x + 1", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\ntwo\n" } } },
  { "markdown", "# notes", id = "m2" },
  { "code", "z = y * 2\nif z:\n  print(y)", id = "c3" },
  { "code", "%matplotlib inline\nw=y + 1", id = "c4" },
}

-- the notebook of NB10 open on the fake `name` (no server when it is nil), in cell command mode or (how == "edit") in edit mode:
-- buf, path, its rows, its cell rows
local function open10(name, how, cells, lang)
  local p = write_nb(cells or NB10, lang)
  local buf = edit(p)
  vim.cmd("buffer " .. buf)
  if name then settle(buf, name, "text") end
  if how == "edit" then CM.enter_edit(buf) end
  return buf, p, get_lines(buf), cell_rows(buf)
end

-- the source rows of the code cells of NB10, but for the magic row: the rows an edit of a server of the code view may change
local function editable_set(R)
  local set = {}
  for _, id in ipairs({ "c1", "c3", "c4" }) do
    for r = R[id].start, R[id].stop - 1 do set[r] = true end
  end
  set[R.c4.start] = nil
  return set
end

-- every row that is not editable is as it was (and no row was added or taken away)
local function keeps_protected(label, rows0, rows1, R)
  local set = editable_set(R)
  local bad
  for i = 1, #rows0 do
    if not set[i - 1] and rows1[i] ~= rows0[i] then bad = bad or ("row %d is %q, was %q"):format(i - 1, tostring(rows1[i]), rows0[i]) end
  end
  chk(label .. ": every markdown, separator, output and magic row is as it was, and the row count is", bad == nil and #rows1 == #rows0,
      tostring(bad) .. " rows " .. #rows1 .. " was " .. #rows0)
end

-- the rows of NB10 as the --whole-doc formatter writes them
local function formatted(rows0, R)
  local want = vim.deepcopy(rows0)
  want[R.c1.start + 1] = "x = 1"
  want[R.c3.start + 3] = "    print(y)"
  want[R.c4.start + 2] = "w = y + 1"
  return want
end

-- :w, and the file read back holds `want` (cell id -> source) and its 4 cells
local function saved10(label, path, want)
  reset_errors()
  local ok, err = pcall(vim.cmd, "write")
  local nbj = read_json(path)
  local got = {}
  for id in pairs(want) do got[id] = source_of(nbj, id) end
  chk(label .. ": :w succeeds and the file read back holds the code, the markdown cell as it was, and 4 cells",
      ok and not refusal() and #nbj.cells == 4 and eq(got, want), tostring(err) .. " " .. dump(got) .. " cells " .. #nbj.cells)
end

local HOW = { "command", "edit" }

-- M9 the whole-document rename
for _, how in ipairs(HOW) do
  section(("[%s mode] M9 whole-document rename"):format(how), function()
    with_fake("text", { "--whole-doc" }, function(name, log)
      local P = ("[%s mode] "):format(how)
      local buf, path, rows0, R = open10(name, how)
      set_cursor(buf, R.c1.start + 1, 0)
      local st0 = state_of(buf)
      reset_errors()
      vim.lsp.buf.rename("y2")
      local want = reword(rows0, "y", "y2")
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      chk(P .. "M9 the rename (one whole-document edit of the code view): every row is as expected, the code rows reworded", landed,
          diff_rows(get_lines(buf), want))
      chk(P .. "M9 the server was asked once and answered one edit that replaces the whole document", count(log, "textDocument/rename") == 1)
      keeps_protected(P .. "M9", rows0, get_lines(buf), R)
      chk(P .. "M9 the markdown row still reads '# notes'", get_lines(buf)[R.m2.start + 1] == "# notes", tostring(get_lines(buf)[R.m2.start + 1]))
      chk(P .. "M9 no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
      if how == "command" then command_untouched(P .. "M9", buf, st0) end
      saved10(P .. "M9", path, { c1 = "x=1\ny2 = x + 1", m2 = "# notes", c3 = "z = y2 * 2\nif z:\n  print(y2)", c4 = "%matplotlib inline\nw=y2 + 1" })
      drop(buf)
    end)
  end)
end

-- M10 the whole-document formatting
for _, how in ipairs(HOW) do
  section(("[%s mode] M10 whole-document formatting"):format(how), function()
    with_fake("text", { "--whole-doc" }, function(name, log)
      local P = ("[%s mode] "):format(how)
      local buf, path, rows0, R = open10(name, how)
      set_cursor(buf, R.c1.start, 0)
      local st0 = state_of(buf)
      reset_errors()
      vim.lsp.buf.format()
      local want = formatted(rows0, R)
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      chk(P .. "M10 vim.lsp.buf.format(): the code rows are formatted and every other row is as it was", landed, diff_rows(get_lines(buf), want))
      chk(P .. "M10 the server was asked once (its edit also takes a blank row off the run between cells and adds one above cell 4)",
          count(log, "textDocument/formatting") == 1)
      keeps_protected(P .. "M10", rows0, get_lines(buf), R)
      local rows = get_lines(buf)
      chk(P .. "M10 no cell gained a leading blank row: the first row of c1, c3 and c4 is code (c4's is the magic row)",
          rows[R.c1.start + 1] == "x = 1" and rows[R.c3.start + 1] == "z = y * 2" and rows[R.c4.start + 1] == "%matplotlib inline",
          dump({ rows[R.c1.start + 1], rows[R.c3.start + 1], rows[R.c4.start + 1] }))
      chk(P .. "M10 no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
      if how == "command" then command_untouched(P .. "M10", buf, st0) end
      saved10(P .. "M10", path, { c1 = "x = 1\ny = x + 1", m2 = "# notes", c3 = "z = y * 2\nif z:\n    print(y)", c4 = "%matplotlib inline\nw = y + 1" })
      drop(buf)
    end)
  end)
end

-- M11: a hunk over two cells that cannot be split is not applied
local function whole_edit(buf, rows)
  local n = #(require("jupynvim.lsp.codeview").text_lines(buf))
  return { { range = { start = { line = 0, character = 0 }, ["end"] = { line = n, character = 0 } },
             newText = table.concat(rows, "\n") .. "\n" } }
end

for _, how in ipairs(HOW) do
  section(("[%s mode] M11 an ambiguous hunk"):format(how), function()
    local P = ("[%s mode] "):format(how)
    local buf, _, rows0, R = open10(nil, how)
    local CVm = require("jupynvim.lsp.codeview")
    local code = vim.deepcopy(CVm.text_lines(buf))
    local nrows = #code
    -- c1's two rows, the six blank rows between and c3's first row are one hunk of 9 rows whose new text is
    -- 4 rows with no blank row in them: which row is c1's and which c3's cannot be told; c4's row is another hunk
    local new = {}
    new[#new + 1] = "x = 1"
    new[#new + 1] = "def f():"
    new[#new + 1] = "    pass"
    new[#new + 1] = "z = y2 * 2"
    for r = R.c3.start + 1, nrows - 1 do new[#new + 1] = code[r + 1] end
    new[#new] = "w = y + 1"
    local msgs, notify = {}, vim.notify
    vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
    reset_errors()
    local ok, err = pcall(vim.lsp.util.apply_text_edits, whole_edit(buf, new), buf, "utf-16")
    vim.notify = notify
    chk(P .. "M11 the edit applied without an error", ok, tostring(err))
    -- (D29, T26: an edit whose hunk holds a row that is not editable is applied by no part: c4's hunk neither)
    chk(P .. "M11 every row is as it was (the hunk over c1 and c3, and c4's row, are not applied)", eq(get_lines(buf), rows0),
        diff_rows(get_lines(buf), rows0))
    local warns = {}
    for _, m in ipairs(msgs) do if m[2] == vim.log.levels.WARN then warns[#warns + 1] = m[1] end end
    chk(P .. "M11 one WARN, naming cells 1 and 2, whose rows the hunk takes in (c1's output rows, the markdown cell): "
        .. "an edit changed rows outside the code cells (cells 1, 2); it was not applied",
        #warns == 1 and warns[1] == "jupynvim: an edit changed rows outside the code cells (cells 1, 2); it was not applied", dump(msgs))
    keeps_protected(P .. "M11", rows0, get_lines(buf), R)
    drop(buf)
  end)

  -- the same hunk, split exactly: the new text has one inner run of blank lines for the two editable runs
  section(("[%s mode] M11 a hunk that splits exactly"):format(how), function()
    local P = ("[%s mode] "):format(how)
    local buf, _, rows0, R = open10(nil, how)
    local CVm = require("jupynvim.lsp.codeview")
    local code = vim.deepcopy(CVm.text_lines(buf))
    local nrows = #code
    -- a blank line of spaces matches no blank row of the code view, so the 9 rows are one hunk again; its new
    -- text has one inner blank run for c1's rows and c3's first row
    local new = { "x = 1", "y = x + 2", "   ", "z = y2 * 2" }
    for r = R.c3.start + 1, nrows - 1 do new[#new + 1] = code[r + 1] end
    local msgs, notify = {}, vim.notify
    vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
    local ok, err = pcall(vim.lsp.util.apply_text_edits, whole_edit(buf, new), buf, "utf-16")
    vim.notify = notify
    chk(P .. "M11 the edit applied without an error", ok, tostring(err))
    -- (D29: the split is a guess about which blank row is which cell's; the edit is applied by no part)
    chk(P .. "M11 the exact split is not applied either: every row is as it was", eq(get_lines(buf), rows0), diff_rows(get_lines(buf), rows0))
    local warns = {}
    for _, m in ipairs(msgs) do if m[2] == vim.log.levels.WARN then warns[#warns + 1] = m[1] end end
    chk(P .. "M11 and one WARN, naming cells 1 and 2: an edit changed rows outside the code cells (cells 1, 2); it was not applied",
        #warns == 1 and warns[1] == "jupynvim: an edit changed rows outside the code cells (cells 1, 2); it was not applied", dump(msgs))
    drop(buf)
  end)
end

-- M10 on a Julia notebook (a text-mode julials by fake): the Pkg-mode cell is blank for the server and is never changed
local NB10J = {
  { "code", "x=1\ny = x + 1", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\ntwo\n" } } },
  { "markdown", "# notes", id = "m2" },
  { "code", "]add Foo\nFoo.bar=1", id = "c3" },
  { "code", "z=y", id = "c4" },
}
for _, how in ipairs(HOW) do
  section(("[%s mode] M10 Julia notebook, a Pkg-mode cell"):format(how), function()
    with_fake("text", { "--whole-doc" }, function(name, log)
      local P = ("[%s mode] "):format(how)
      local buf, _, rows0, R = open10(name, how, NB10J, "julia")
      set_cursor(buf, R.c1.start, 0)
      reset_errors()
      vim.lsp.buf.format()
      local want = vim.deepcopy(rows0)
      want[R.c1.start + 1] = "x = 1"
      want[R.c4.start + 1] = "z = y"
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      chk(P .. "M10 julia: the code rows are formatted; the markdown, separator, output rows and the Pkg-mode cell (`]add Foo`, `Foo.bar=1`) are as they were",
          landed, diff_rows(get_lines(buf), want))
      chk(P .. "M10 julia: the server was asked once", count(log, "textDocument/formatting") == 1)
      chk(P .. "M10 julia: no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
      drop(buf)
    end, "julia")
  end)
end

-- M10 trailing rows: a notebook that ends with a markdown cell; an edit that adds rows at the end of the document,
-- and a document that ends with more blank rows, change no row after the last code row
local NB10T = vim.deepcopy(NB10)
NB10T[#NB10T + 1] = { "markdown", "# end", id = "m5" }
for _, how in ipairs(HOW) do
  section(("[%s mode] M10 trailing rows"):format(how), function()
    with_fake("text", { "--whole-doc" }, function(name)
      local P = ("[%s mode] "):format(how)
      local CVm = require("jupynvim.lsp.codeview")
      local buf, _, rows0, R = open10(name, how, NB10T)
      local code = vim.deepcopy(CVm.text_lines(buf))
      local n = #code
      -- the code view ends at c4's last row: an edit at the end of the document appends to the last code cell
      local tail = { { range = { start = { line = n, character = 0 }, ["end"] = { line = n, character = 0 } }, newText = "tail = 1\n" } }
      local ok, err = pcall(vim.lsp.util.apply_text_edits, tail, buf, "utf-16")
      local want = insert_before(rows0, R.c4.stop, { "tail = 1" })
      chk(P .. "M10 trailing: rows added at the end of the code view are appended to the last code cell, the markdown cell after it is as it was",
          ok and eq(get_lines(buf), want), tostring(err) .. " " .. diff_rows(get_lines(buf), want))
      -- the whole document again, ending with blank rows
      local rows1 = get_lines(buf)
      local code1 = vim.deepcopy(CVm.text_lines(buf))
      local blank_tail = vim.deepcopy(code1)
      blank_tail[#blank_tail + 1] = ""
      blank_tail[#blank_tail + 1] = ""
      local ok2, err2 = pcall(vim.lsp.util.apply_text_edits, whole_edit(buf, blank_tail), buf, "utf-16")
      chk(P .. "M10 trailing: a document with two more blank rows at its end changes nothing", ok2 and eq(get_lines(buf), rows1), tostring(err2) .. " " .. diff_rows(get_lines(buf), rows1))
      drop(buf)
    end)
  end)
end

-- M10 willSaveWaitUntil: Neovim's save hook sends it on BufWritePre and applies the answer
for _, how in ipairs(HOW) do
  section(("[%s mode] M10 willSaveWaitUntil"):format(how), function()
    with_fake("text", { "--whole-doc", "--whole-doc-keep", "--willsave" }, function(name, log)
      local P = ("[%s mode] "):format(how)
      local buf, path, rows0, R = open10(name, how)
      set_cursor(buf, R.c1.start, 0)
      -- a real :w (no event fired by hand): its BufWritePre makes Neovim ask for willSaveWaitUntil and apply the answer
      reset_errors()
      local okw, errw = pcall(vim.cmd, "write")
      local want = formatted(rows0, R)
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      chk(P .. "M10 willSaveWaitUntil: :w succeeds", okw and not refusal(), tostring(errw) .. " " .. vim.v.errmsg)
      chk(P .. "M10 willSaveWaitUntil: the server's whole-document edit changes the code rows only", landed, diff_rows(get_lines(buf), want))
      chk(P .. "M10 willSaveWaitUntil: the server was asked once", count(log, "textDocument/willSaveWaitUntil") == 1)
      keeps_protected(P .. "M10 willSaveWaitUntil", rows0, get_lines(buf), R)
      local nbj = read_json(path)
      local got = {}
      for _, id in ipairs({ "c1", "m2", "c3", "c4" }) do got[id] = source_of(nbj, id) end
      chk(P .. "M10 willSaveWaitUntil: the file read back holds the code, the markdown cell as it was, and 4 cells",
          #nbj.cells == 4 and eq(got, { c1 = "x = 1\ny = x + 1", m2 = "# notes", c3 = "z = y * 2\nif z:\n    print(y)", c4 = "%matplotlib inline\nw = y + 1" }),
          dump(got) .. " cells " .. #nbj.cells)
      drop(buf)
    end)
  end)
end

-- M12 a completion's additional edits at a protected row
local NB12A = {
  { "markdown", "# title", id = "m1" },
  { "code", "x = 1", id = "c2" },
  { "code", "print(os.getcwd())", id = "c3" },
}
local NB12B = {
  { "code", "import sys\nimport re", id = "c1" },
  { "markdown", "# title", id = "m2" },
  { "code", "print(os.getcwd())", id = "c3" },
}
local function accept_autoimport(buf, c)
  -- what Neovim does when the user accepts the item: its additionalTextEdits go to apply_text_edits
  local params = vim.lsp.util.make_position_params(0, c.offset_encoding)
  local res = c:request_sync("textDocument/completion", params, 5000, buf)
  local item = res and res.result and res.result.items and res.result.items[1]
  if not item or not item.additionalTextEdits then return nil, "no item with additionalTextEdits: " .. dump(res) end
  vim.lsp.util.apply_text_edits(item.additionalTextEdits, buf, c.offset_encoding)
  return true
end
for _, how in ipairs(HOW) do
  section(("[%s mode] M12 auto-import at row 0"):format(how), function()
    with_fake("text", { "--autoimport" }, function(name)
      local P = ("[%s mode] "):format(how)
      local buf, path, rows0, R = open10(name, how, NB12A)
      local c = client_of(buf, name)
      set_cursor(buf, R.c3.start, 6)
      reset_errors()
      local ok, err = accept_autoimport(buf, c)
      chk(P .. "M12 the completion item with its auto-import was answered and applied", ok, tostring(err))
      local want = insert_before(rows0, R.c2.start, { "import os" })
      chk(P .. "M12 'import os' is the first row of the first code cell; the markdown first cell is as it was", eq(get_lines(buf), want),
          diff_rows(get_lines(buf), want))
      chk(P .. "M12 no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
      reset_errors()
      local okw, errw = pcall(vim.cmd, "write")
      local nbj = read_json(path)
      chk(P .. "M12 :w writes the import in the first code cell and the markdown cell as it was",
          okw and source_of(nbj, "m1") == "# title" and source_of(nbj, "c2") == "import os\nx = 1" and source_of(nbj, "c3") == "print(os.getcwd())",
          tostring(errw) .. " " .. dump({ source_of(nbj, "m1"), source_of(nbj, "c2") }))
      drop(buf)
    end)
  end)
  section(("[%s mode] M12 auto-import after an imports cell"):format(how), function()
    with_fake("text", { "--autoimport", "--autoimport-after", "2" }, function(name)
      local P = ("[%s mode] "):format(how)
      local buf, _, rows0, R = open10(name, how, NB12B)
      local c = client_of(buf, name)
      set_cursor(buf, R.c3.start, 6)
      local ok, err = accept_autoimport(buf, c)
      chk(P .. "M12 the completion item with its auto-import (at the row after the imports) was applied", ok, tostring(err))
      local want = insert_before(rows0, 2, { "import os" })
      chk(P .. "M12 'import os' is appended to the cell of imports, the separator row stays where it was", eq(get_lines(buf), want),
          diff_rows(get_lines(buf), want))
      drop(buf)
    end)
  end)
end

-- M13 rangeFormatting
for _, how in ipairs(HOW) do
  section(("[%s mode] M13 rangeFormatting"):format(how), function()
    with_fake("text", { "--whole-doc" }, function(name, log)
      local P = ("[%s mode] "):format(how)
      local buf, path, rows0, R = open10(name, how)
      set_cursor(buf, R.c3.start, 0)
      local st0 = state_of(buf)
      reset_errors()
      local last = get_lines(buf)[R.c3.stop]
      vim.lsp.buf.format({ range = { start = { R.c3.start + 1, 0 }, ["end"] = { R.c3.stop, #last } } })
      local want = formatted(rows0, R)
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      chk(P .. "M13 vim.lsp.buf.format({ range }) over c3: the server's whole-document edit changes the code rows only", landed,
          diff_rows(get_lines(buf), want))
      chk(P .. "M13 the server was asked once, with a range", count(log, "textDocument/rangeFormatting") == 1)
      keeps_protected(P .. "M13", rows0, get_lines(buf), R)
      chk(P .. "M13 no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
      if how == "command" then command_untouched(P .. "M13", buf, st0) end
      saved10(P .. "M13", path, { c1 = "x = 1\ny = x + 1", m2 = "# notes", c3 = "z = y * 2\nif z:\n    print(y)", c4 = "%matplotlib inline\nw = y + 1" })
      drop(buf)
    end)
  end)
end

-- M14 a code action's edit, and a server's workspace/applyEdit, each a whole-document edit
for _, how in ipairs(HOW) do
  for _, a in ipairs({
    { "fake: edit", "an action that carries its edit" },
    { "fake: resolve", "an action resolved first (codeAction/resolve)" },
    { "fake: command", "an action that is a command (the server then sends workspace/applyEdit)" },
  }) do
    section(("[%s mode] M14 %s"):format(how, a[1]), function()
      with_fake("text", { "--whole-doc", "--whole-doc-keep" }, function(name, log)
        local P = ("[%s mode] "):format(how)
        local buf, path, rows0, R = open10(name, how)
        set_cursor(buf, R.c3.start, 0)
        local st0 = state_of(buf)
        reset_errors()
        vim.lsp.buf.code_action({ apply = true, filter = function(act) return act.title == a[1] end })
        local want = formatted(rows0, R)
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        chk(P .. "M14 code action, " .. a[2] .. ": the whole-document edit changes the code rows only", landed, diff_rows(get_lines(buf), want))
        keeps_protected(P .. "M14 " .. a[1], rows0, get_lines(buf), R)
        chk(P .. "M14 " .. a[1] .. ": no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
        if how == "command" then command_untouched(P .. "M14 " .. a[1], buf, st0) end
        if a[1] == "fake: command" then
          local ans = applied_answers(log)
          chk(P .. "M14 the server's applyEdit was answered applied", #ans == 1 and ans[1].applied == true, dump(ans))
        end
        saved10(P .. "M14 " .. a[1], path, { c1 = "x = 1\ny = x + 1", m2 = "# notes", c3 = "z = y * 2\nif z:\n    print(y)", c4 = "%matplotlib inline\nw = y + 1" })
        drop(buf)
      end)
    end)
  end
  -- workspace/applyEdit as documentChanges (a TextDocumentEdit with the document's version)
  section(("[%s mode] M14 applyEdit documentChanges"):format(how), function()
    with_fake("text", { "--whole-doc", "--whole-doc-keep" }, function(name, log)
      local P = ("[%s mode] "):format(how)
      local buf, _, rows0, R = open10(name, how)
      local c = client_of(buf, name)
      local st0 = state_of(buf)
      reset_errors()
      c:exec_cmd({ title = "fake.applydc", command = "fake.applydc", arguments = { vim.uri_from_bufnr(buf), 0 } }, { bufnr = buf })
      local want = formatted(rows0, R)
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      chk(P .. "M14 workspace/applyEdit (documentChanges), one whole-document edit: the code rows only", landed, diff_rows(get_lines(buf), want))
      local ans = applied_answers(log)
      chk(P .. "M14 the server's applyEdit was answered applied", #ans == 1 and ans[1].applied == true, dump(ans))
      keeps_protected(P .. "M14 applyEdit dc", rows0, get_lines(buf), R)
      if how == "command" then command_untouched(P .. "M14 applyEdit dc", buf, st0) end
      drop(buf)
    end)
  end)
end

-- M15 u gives the rows before, exactly: the whole-document rename and a whole-document formatting are one undo step each
for _, how in ipairs(HOW) do
  for _, what in ipairs({ "rename", "format" }) do
    section(("[%s mode] M15 undo of a %s"):format(how, what), function()
      with_fake("text", { "--whole-doc" }, function(name)
        local P = ("[%s mode] "):format(how)
        local buf, _, rows0, R = open10(name, how)
        set_cursor(buf, R.c1.start + 1, 0)
        local want
        if what == "rename" then
          vim.lsp.buf.rename("y2")
          want = reword(rows0, "y", "y2")
        else
          vim.lsp.buf.format()
          want = formatted(rows0, R)
        end
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        chk(P .. "M15 the " .. what .. " landed", landed, diff_rows(get_lines(buf), want))
        if how == "command" then CM.enter_edit(buf) end
        vim.cmd("normal! u")
        chk(P .. "M15 one u gives the rows from before the " .. what .. " exactly (one undo step)", eq(get_lines(buf), rows0),
            diff_rows(get_lines(buf), rows0))
        vim.cmd("normal! \x12")
        chk(P .. "M15 and <C-r> gives them back", eq(get_lines(buf), want), diff_rows(get_lines(buf), want))
        drop(buf)
      end)
    end)
  end
end

-- M16 per-occurrence edits (pyright's shape, and every notebook-mode edit) are not changed: they reach Neovim's function as they are
for _, how in ipairs(HOW) do
  section(("[%s mode] M16 per-occurrence edits"):format(how), function()
    with_fake("text", nil, function(name, log)
      local P = ("[%s mode] "):format(how)
      local ED = require("jupynvim.lsp.edits")
      local buf, _, rows0, R = open10(name, how)
      -- the edits a pyright rename sends: one per occurrence, each inside one cell's source rows
      local occ = {}
      for r = 0, #rows0 - 1 do
        local l = rows0[r + 1]
        if editable_set(R)[r] then
          local from = 1
          while true do
            local a = l:find("%f[%w_]y%f[^%w_]", from)
            if not a then break end
            occ[#occ + 1] = { range = { start = { line = r, character = a - 1 }, ["end"] = { line = r, character = a } }, newText = "y2" }
            from = a + 1
          end
        end
      end
      chk(P .. "M16 the oracle found the occurrences of y (4, in three cells)", #occ == 4, tostring(#occ))
      local never = function() error("the edits went to a scratch buffer: they are not on the fast path") end
      local e2, warn = ED.to_cells(buf, occ, "utf-16", never)
      chk(P .. "M16 ED.to_cells gives back the very table it was given (the original function gets it as it is), no warning", e2 == occ and warn == nil)
      -- the edit that takes away the last row of a cell ends at column 0 of the separator row below it: that row only moves
      local del_last = { { range = { start = { line = R.c1.start + 1, character = 0 }, ["end"] = { line = R.c1.start + 2, character = 0 } }, newText = "" } }
      chk(P .. "M16 an edit that takes away a cell's last row (it ends at column 0 of the separator row) is given back as it is",
          ED.to_cells(buf, del_last, "utf-16", never) == del_last)
      local replace_last = { { range = { start = { line = R.c1.start + 1, character = 0 }, ["end"] = { line = R.c1.start + 2, character = 0 } }, newText = "y = 0\n" } }
      chk(P .. "M16 and one that rewrites a cell's last row as whole rows", ED.to_cells(buf, replace_last, "utf-16", never) == replace_last)
      local joins = { { range = { start = { line = R.c1.start + 1, character = 3 }, ["end"] = { line = R.c1.start + 2, character = 0 } }, newText = "" } }
      chk(P .. "M16 (control) one that starts inside the row and joins the separator row to it is not given back as it is",
          ED.to_cells(buf, joins, "utf-16", vim.lsp.util.apply_text_edits) ~= joins)
      -- a whole-document edit is not given back
      local whole = whole_edit(buf, vim.deepcopy(require("jupynvim.lsp.codeview").text_lines(buf)))
      local e3 = ED.to_cells(buf, whole, "utf-16", vim.lsp.util.apply_text_edits)
      chk(P .. "M16 (control) an edit that replaces the whole document is not given back as it is", e3 ~= whole)
      -- a real rename: the rows, one call (one undo step)
      set_cursor(buf, R.c1.start + 1, 0)
      reset_errors()
      vim.lsp.buf.rename("y2")
      local want = reword(rows0, "y", "y2")
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      chk(P .. "M16 rename (one edit per occurrence): the rows are the reworded ones", landed, diff_rows(get_lines(buf), want))
      if how == "command" then CM.enter_edit(buf) end
      vim.cmd("normal! u")
      chk(P .. "M16 one u takes every occurrence back (one call, one undo step)", eq(get_lines(buf), rows0), diff_rows(get_lines(buf), rows0))
      drop(buf)
    end)
  end)
end

-- M17 the hunk rules of F13 (H1 to H3), each on a whole-document or a single edit that meets protected rows
local NBH = {
  { "code", "x=1\n   \ny=2\n\n\nw=3\n", id = "c1" },
  { "markdown", "# notes", id = "m2" },
  { "code", "z=1", id = "c3" },
  { "code", "%%bash\nls\n\necho hi", id = "c4" },
  { "code", "q=1", id = "c5" },
  { "markdown", "# end", id = "m6" },
}
-- name, what the case does to the code view (`code`, its rows copied; `R` the cell rows by id; returns the new rows or an
-- edit list), the rows it wants (from `rows0`)
local H_CASES = {
  { "H2 a blank row of spaces inside a cell is written as a blank row (changed blank rows change as asked)",
    function(code, R) code[R.c1.start + 2] = ""; return code end,
    function(rows0, R) rows0[R.c1.start + 2] = ""; return rows0 end },
  { "H1/H2 a blank row added between two source rows of one cell is added (it is inside the cell)",
    function(code, R) table.insert(code, R.c1.start + 5, ""); return code end,
    function(rows0, R) table.insert(rows0, R.c1.start + 5, ""); return rows0 end },
  { "H2 a blank row taken away between two source rows of one cell is taken away",
    function(code, R) table.remove(code, R.c1.start + 4); return code end,
    function(rows0, R) table.remove(rows0, R.c1.start + 4); return rows0 end },
  { "H1 a blank row added after the last source row of a cell is not added (no cell gains a trailing blank row)",
    function(code, R) table.insert(code, R.c1.stop + 1, ""); return code end,
    function(rows0) return rows0 end },
  { "H1 a blank row added above the first source row of a cell is not added (no cell gains a leading blank row)",
    function(code, R) table.insert(code, R.c3.start + 1, ""); return code end,
    function(rows0) return rows0 end },
  { "H1 an insertion at a blank row inside a cell whose cell magic blanks it goes before the first editable row after it",
    function(code, R)
      return { { range = { start = { line = R.c4.start + 2, character = 0 }, ["end"] = { line = R.c4.start + 2, character = 0 } }, newText = "foo\n" } }
    end,
    function(rows0, R) return insert_before(rows0, R.c5.start, { "foo" }) end },
  { "H1 an insertion at a markdown row with no editable row after it goes after the last editable row before it",
    function(code, R)
      return { { range = { start = { line = R.m6.start, character = 0 }, ["end"] = { line = R.m6.start, character = 0 } }, newText = "bar\n" } }
    end,
    function(rows0, R) return insert_before(rows0, R.c5.stop, { "bar" }) end },
  -- (D29, T26: a row written over a separator is a change of a row that is not editable: the edit is refused whole, one WARN)
  { "D29 a row written over the separator above a cell: the edit is not applied (the separator is no row of a cell), one WARN",
    function(code, R) code[R.c3.start] = "foo"; return code end,
    function(rows0) return rows0 end, true },
  { "D29 a row written over the separator and the first row of a cell: the edit is not applied, one WARN",
    function(code, R) code[R.c3.start] = "   "; code[R.c3.start + 1] = "z = 2"; return code end,
    function(rows0) return rows0 end, true },
  { "H1 and H2 together: a row inserted at a markdown row that is placed before a cell's first row, and that first row changed, are one edit",
    function(code, R)
      -- "foo" between the markdown row and the separator below it (a blank row each side), and c3's row changed
      table.insert(code, R.m2.start + 2, "foo")
      code[R.c3.start + 2] = "z=2"
      return code
    end,
    function(rows0, R) rows0[R.c3.start + 1] = "z=2"; return insert_before(rows0, R.c3.start, { "foo" }) end },
  { "H2 a cell whose only row the server takes away keeps one empty row (a cell is never left with no row)",
    function(code, R) table.remove(code, R.c3.start + 1); return code end,
    function(rows0, R) rows0[R.c3.start + 1] = ""; return rows0 end },
}
for _, how in ipairs(HOW) do
  for i, case in ipairs(H_CASES) do
    section(("[%s mode] M17 case %d"):format(how, i), function()
      local P = ("[%s mode] "):format(how)
      local buf, _, rows0, R = open10(nil, how, NBH)
      local CVm = require("jupynvim.lsp.codeview")
      local code = vim.deepcopy(CVm.text_lines(buf))
      local res = case[2](code, R)
      local edits = res[1] and type(res[1]) == "table" and res[1].range and res or whole_edit(buf, res)
      local msgs, notify = {}, vim.notify
      vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
      local ok, err = pcall(vim.lsp.util.apply_text_edits, edits, buf, "utf-16")
      vim.notify = notify
      local want = case[3](vim.deepcopy(rows0), R)
      chk(P .. "M17 " .. case[1], ok and eq(get_lines(buf), want), tostring(err) .. " " .. diff_rows(get_lines(buf), want))
      if case[4] then
        local warns = {}
        for _, m in ipairs(msgs) do if m[2] == vim.log.levels.WARN then warns[#warns + 1] = m[1] end end
        chk(P .. "M17 case " .. i .. ": one WARN, an edit changed rows outside the code cells (cell i, or cells i, j); it was not applied",
            #warns == 1 and warns[1]:find("^jupynvim: an edit changed rows outside the code cells %(cells? [%d, ]+%); it was not applied$") ~= nil,
            dump(msgs))
      else
        chk(P .. "M17 case " .. i .. ": no warning", #msgs == 0, dump(msgs))
      end
      drop(buf)
    end)
  end
end

-- M16 (notebook-mode shape) an edit on the blank rows after the last code row of the last cell is applied as it is, and an
-- edit in an empty last cell too: they are source rows of a code cell
for _, how in ipairs(HOW) do
  section(("[%s mode] M16 blank source rows after the last code row"):format(how), function()
    local P = ("[%s mode] "):format(how)
    local ED = require("jupynvim.lsp.edits")
    local buf, _, rows0, R = open10(nil, how, {
      { "code", "x = 1", id = "c1" },
      { "code", "y = 2\n\n\n", id = "c2" },
    })
    local CVm = require("jupynvim.lsp.codeview")
    chk(P .. "M16 the last cell has two blank rows after its last code row (precondition)",
        R.c2.stop - R.c2.start == 3 and #CVm.text_lines(buf) == R.c2.start + 1, dump({ R, #CVm.text_lines(buf) }))
    local del = { { range = { start = { line = R.c2.start, character = 5 }, ["end"] = { line = R.c2.start + 2, character = 0 } }, newText = "" } }
    local e2, warn = ED.to_cells(buf, del, "utf-16", function() error("went to a scratch buffer") end)
    chk(P .. "M16 an edit that takes the blank rows away is on the fast path (given back as it is)", e2 == del and warn == nil)
    reset_errors()
    local ok, err = pcall(vim.lsp.util.apply_text_edits, del, buf, "utf-16")
    chk(P .. "M16 and is applied: the cell ends at its last code row", ok and eq(get_lines(buf), { "x = 1", "# %%[jupynvim:cell-sep]", "y = 2" }),
        tostring(err) .. " " .. dump(get_lines(buf)))
    chk(P .. "M16 no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
    drop(buf)

    local buf2, _, _, R2 = open10(nil, how, { { "code", "x = 1", id = "c1" }, { "code", "", id = "c2" } })
    local ins = { { range = { start = { line = R2.c2.start, character = 0 }, ["end"] = { line = R2.c2.start, character = 0 } }, newText = "import os\n" } }
    local e3 = ED.to_cells(buf2, ins, "utf-16", function() error("went to a scratch buffer") end)
    chk(P .. "M16 an insertion in an empty last cell is on the fast path", e3 == ins)
    local ok2, err2 = pcall(vim.lsp.util.apply_text_edits, ins, buf2, "utf-16")
    chk(P .. "M16 and lands in that cell", ok2 and eq(get_lines(buf2), { "x = 1", "# %%[jupynvim:cell-sep]", "import os", "" }),
        tostring(err2) .. " " .. dump(get_lines(buf2)))
    drop(buf2)
  end)
end

-- ═══ M18: a notebook-mode server's edit is applied as the server made it ═════
-- A server that holds the notebook as cells is sent each cell's own text, the rows the code view blanks included, and
-- its edits are made against that text: a magic, shell or help row inside such an edit is real text the server kept.
-- The fake (--fixall) fixes cells the way ruff's Fix all does: one edit per cell from its row 0 to the row after its last
-- changed row, so the magic, shell, help and %%time rows above the last change lie inside the edit, kept as they are.
io.write("-- M18 a notebook-mode server's edit is applied as the server made it\n")

local NB18 = {
  { "code", "import os\nx=1\n%matplotlib inline\ny=2", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
  { "markdown", "# notes", id = "m2" },
  { "code", "%load_ext autoreload\n%autoreload 2\nimport os\nz=3\nprint(z)", id = "c3" },
  { "code", "a=1\n!pip install numpy\nb=2", id = "c4" },
  { "code", "c=1\nlen?\nd=2", id = "c5" },
  { "code", "%%time\nt=1\nu = t", id = "c6" },
  { "code", "%%bash\nV=1", id = "c7" },
  { "code", "import re", id = "c8" },
}
local CODE18 = { "c1", "c3", "c4", "c5", "c6", "c7", "c8" }

-- the rows of a cell as the --fixall fix writes them (the oracle, from the fake's header): a row `import os` or
-- `import re` taken away, `NAME=VALUE` written `NAME = VALUE`, every other row as it is; a cell left with no row is one
-- empty row
local function fix_rows(rows)
  local out = {}
  for _, r in ipairs(rows) do
    if not (r:match("^%s*import os%s*$") or r:match("^%s*import re%s*$")) then
      local a, b = r:match("^(%s*[%a_][%w_]*)=([^=].*)$")
      out[#out + 1] = a and (a .. " = " .. b) or r
    end
  end
  return out
end

-- the notebook's rows with the code cells `ids` fixed, every other row as it was
local function fixed18(rows0, R, ids)
  local want = vim.deepcopy(rows0)
  local order = vim.deepcopy(ids)
  table.sort(order, function(a, b) return R[a].start > R[b].start end)
  for _, id in ipairs(order) do
    local new = fix_rows(vim.list_slice(rows0, R[id].start + 1, R[id].stop))
    if #new == 0 then new = { "" } end
    for _ = R[id].start + 1, R[id].stop do table.remove(want, R[id].start + 1) end
    for k, l in ipairs(new) do table.insert(want, R[id].start + k, l) end
  end
  return want
end

-- NB18 open on the notebook-mode fake `name`, in cell command mode or (how == "edit") in edit mode
local function open18(name, how)
  local p = write_nb(NB18)
  local buf = edit(p)
  vim.cmd("buffer " .. buf)
  local c = settle(buf, name, "notebook")
  if how == "edit" then CM.enter_edit(buf) end
  return buf, p, get_lines(buf), cell_rows(buf), c
end

local function mode18(c, buf) return c and c._jnv and c._jnv.bufs[buf] and c._jnv.bufs[buf].mode end

-- :w, and every cell of the file read back is the source the rows `want` hold
local function saved18(label, path, want)
  reset_errors()
  local ok, err = pcall(vim.cmd, "write")
  local nbj = read_json(path)
  local got, exp = {}, {}
  for _, c in ipairs(NB18) do got[c.id] = source_of(nbj, c.id) end
  -- the source rows of each cell of `want`, from its separator and output rows
  local list, cur = {}, { start = 0 }
  for r0 = 0, #want - 1 do
    local l = want[r0 + 1]
    if l == NB.CELL_SEP then
      cur.stop = cur.stop or r0
      list[#list + 1] = cur
      cur = { start = r0 + 1 }
    elseif l == NB.OUT_SEP then
      cur.stop = cur.stop or r0
    end
  end
  cur.stop = cur.stop or #want
  list[#list + 1] = cur
  for i, c in ipairs(NB18) do
    exp[c.id] = c[1] == "code" and table.concat(vim.list_slice(want, list[i].start + 1, list[i].stop), "\n") or c[2]
  end
  chk(label .. ": :w succeeds and every cell of the file read back is its rows, the markdown cell as it was",
      ok and not refusal() and #nbj.cells == #NB18 and eq(got, exp), tostring(err) .. " " .. dump(got) .. " want " .. dump(exp))
end

for _, how in ipairs(HOW) do
  -- fake.fixall: one workspace/applyEdit with the fix of every code cell (changes, then documentChanges)
  for _, cmd in ipairs({ "fake.fixall", "fake.fixalldc" }) do
    section(("[%s mode] M18 %s"):format(how, cmd), function()
      with_fake("notebook", { "--fixall" }, function(name, log)
        local P = ("[%s mode] M18 %s "):format(how, cmd)
        local buf, path, rows0, R, c = open18(name, how)
        chk(P .. "the server holds the notebook in notebook mode", mode18(c, buf) == "notebook", dump(mode18(c, buf)))
        local st0 = state_of(buf)
        local msgs, notify = {}, vim.notify
        vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
        reset_errors()
        c:exec_cmd({ title = "fix all", command = cmd, arguments = { vim.uri_from_bufnr(buf) } }, { bufnr = buf })
        local want = fixed18(rows0, R, CODE18)
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        vim.wait(200)
        vim.notify = notify
        chk(P .. "every cell's edit is applied as the server made it: the magic, shell, help, %%time and %%bash rows once, "
            .. "each where it was, the code fixed, the markdown, separator and output rows as they were", landed,
            diff_rows(get_lines(buf), want))
        chk(P .. "no warning", #msgs == 0, dump(msgs))
        local ans = applied_answers(log)
        chk(P .. "the server's applyEdit was answered applied", #ans == 1 and ans[1].applied == true, dump(ans))
        chk(P .. "no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
        if how == "command" then command_untouched(P, buf, st0) end
        saved18(P, path, want)
        -- one undo step gives the rows before exactly
        if how == "command" then CM.enter_edit(buf) end
        vim.cmd("silent! normal! u")
        chk(P .. "u gives the rows before exactly", eq(get_lines(buf), rows0), diff_rows(get_lines(buf), rows0))
        drop(buf)
      end)
    end)
  end

  -- the code action "fake: fix all" of one cell, from the menu: only that cell changes, as the server made it, and the
  -- action Neovim sends back to codeAction/resolve carries no field of the plugin's
  for _, at in ipairs({
    { "c1", "a line magic between two changed rows" },
    { "c3", "two line magics above the changed rows" },
    { "c4", "a shell row between two changed rows" },
    { "c5", "a help row between two changed rows" },
    { "c6", "a %%time row at the top of the edit" },
    { "c7", "a %%bash cell" },
    { "c8", "a cell whose only row is taken away" },
  }) do
    section(("[%s mode] M18 code action, %s"):format(how, at[2]), function()
      with_fake("notebook", { "--fixall" }, function(name, log)
        local P = ("[%s mode] M18 code action (%s) "):format(how, at[2])
        local buf, _, rows0, R, c = open18(name, how)
        chk(P .. "the server holds the notebook in notebook mode", mode18(c, buf) == "notebook", dump(mode18(c, buf)))
        set_cursor(buf, R[at[1]].stop - 1, 0)
        local msgs, notify = {}, vim.notify
        vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
        reset_errors()
        vim.lsp.buf.code_action({ apply = true, filter = function(act) return act.title == "fake: fix all" end })
        local want = fixed18(rows0, R, { at[1] })
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        vim.wait(200)
        vim.notify = notify
        chk(P .. "the cell's edit is applied as the server made it, every other row as it was", landed, diff_rows(get_lines(buf), want))
        chk(P .. "no warning", #msgs == 0, dump(msgs))
        chk(P .. "no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
        local leaked = {}
        for _, m in ipairs(received(log)) do
          if m.method == "codeAction/resolve" and vim.json.encode(m.params):find(require("jupynvim.lsp.edits").CELL, 1, true) then
            leaked[#leaked + 1] = m.params
          end
        end
        chk(P .. "the action was resolved and what reached the server carries no field of the plugin's",
            count(log, "codeAction/resolve") >= 1 and #leaked == 0, dump(leaked))
        drop(buf)
      end)
    end)
  end
end

-- a completion's auto-import from a notebook-mode server (its additionalTextEdits at row 0 of the cell, the row of a
-- magic): accepted the way Neovim's completion does, the item having passed through a Vim value (complete()'s
-- user_data), the import lands where the server put it, above the magic row
for _, how in ipairs(HOW) do
  section(("[%s mode] M18 auto-import of a notebook-mode server"):format(how), function()
    with_fake("notebook", { "--autoimport" }, function(name)
      local P = ("[%s mode] M18 auto-import of a notebook-mode server "):format(how)
      local p = write_nb({
        { "code", "%matplotlib inline\nimport sys\nx = 1", id = "c1" },
        { "markdown", "# notes", id = "m2" },
        { "code", "y = 2", id = "c3" },
      })
      local buf = edit(p)
      vim.cmd("buffer " .. buf)
      local c = settle(buf, name, "notebook")
      if how == "edit" then CM.enter_edit(buf) end
      local rows0, R = get_lines(buf), cell_rows(buf)
      chk(P .. "the server holds the notebook in notebook mode", mode18(c, buf) == "notebook", dump(mode18(c, buf)))
      set_cursor(buf, R.c1.start + 2, 4)
      local params = vim.lsp.util.make_position_params(0, c.offset_encoding)
      local res = c:request_sync("textDocument/completion", params, 5000, buf)
      local item = res and res.result and res.result.items and res.result.items[1]
      vim.api.nvim_set_var("jnv_edit_spec_item", item or vim.NIL)
      local back = vim.api.nvim_get_var("jnv_edit_spec_item")
      local msgs, notify = {}, vim.notify
      vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
      reset_errors()
      local ok, err = pcall(vim.lsp.util.apply_text_edits, type(back) == "table" and back.additionalTextEdits or {}, buf, c.offset_encoding)
      vim.notify = notify
      local want = insert_before(rows0, R.c1.start, { "import os" })
      chk(P .. "the import is the cell's first row, above the magic row, as the server put it", ok and eq(get_lines(buf), want),
          tostring(err) .. " " .. diff_rows(get_lines(buf), want) .. " " .. dump(back))
      chk(P .. "no warning, no E21", #msgs == 0 and not refusal(), dump(msgs))
      drop(buf)
    end)
  end)
end

-- The same edits handed to vim.lsp.util.apply_text_edits directly, with no mark (a caller that read the cells' real text
-- from elsewhere than the bridge): an edit that takes in a magic, shell, help or %%time row and keeps it was made against
-- that text and is applied as it is; one that writes such a row blank, or changes a row outside the code cells, is an
-- edit of the code view as before. (A %%bash cell's body is hidden whole: only the bridge's mark tells an edit of it.)

-- the --fixall edit of cell `id` (rows `rows0`, cell rows R), as the fake makes it, on the buffer's rows
local function fix_edit18(rows0, R, id)
  local old = vim.list_slice(rows0, R[id].start + 1, R[id].stop)
  local new = fix_rows(old)
  local keep = 0
  while keep < #old and keep < #new and old[#old - keep] == new[#new - keep] do keep = keep + 1 end
  local stop = #old - keep
  local part = vim.list_slice(new, 1, #new - keep)
  local s0 = R[id].start
  if stop < #old then
    local text = ""
    for _, l in ipairs(part) do text = text .. l .. "\n" end
    return { range = { start = { line = s0, character = 0 }, ["end"] = { line = s0 + stop, character = 0 } }, newText = text }
  end
  return { range = { start = { line = s0, character = 0 }, ["end"] = { line = s0 + #old - 1, character = #old[#old] } },
           newText = table.concat(part, "\n") }
end

for _, how in ipairs(HOW) do
  local cases = {
    { { "c1" }, "a line magic between two changed rows" },
    { { "c3" }, "two line magics above the changed rows" },
    { { "c4" }, "a shell row between two changed rows" },
    { { "c5" }, "a help row between two changed rows" },
    { { "c6" }, "a %%time row at the top of the edit" },
    { { "c1", "c3", "c4", "c5", "c6", "c8" }, "every code cell but the %%bash one in one call" },
  }
  for _, case in ipairs(cases) do
    section(("[%s mode] M18 direct, %s"):format(how, case[2]), function()
      local P = ("[%s mode] M18 direct (%s) "):format(how, case[2])
      local buf, _, rows0, R = open10(nil, how, NB18)
      local edits = {}
      for _, id in ipairs(case[1]) do
        local e = fix_edit18(rows0, R, id)
        if e.newText ~= nil then edits[#edits + 1] = e end
      end
      local msgs, notify = {}, vim.notify
      vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
      reset_errors()
      local ok, err = pcall(vim.lsp.util.apply_text_edits, edits, buf, "utf-16")
      vim.notify = notify
      local want = fixed18(rows0, R, case[1])
      chk(P .. "applied as it is: the row the code view hides once, where it was", ok and eq(get_lines(buf), want),
          tostring(err) .. " " .. diff_rows(get_lines(buf), want))
      chk(P .. "no warning, no E21", #msgs == 0 and not refusal(), dump(msgs) .. " " .. vim.v.errmsg)
      if how == "command" then
        CM.enter_edit(buf)
        vim.cmd("silent! normal! u")
        chk(P .. "one undo step gives the rows before", eq(get_lines(buf), rows0), diff_rows(get_lines(buf), rows0))
      end
      drop(buf)
    end)
  end

  section(("[%s mode] M18 direct, edits of the code view stay edits of the code view"):format(how), function()
    local P = ("[%s mode] M18 direct "):format(how)
    -- the shell row of c4 written blank, as a server shown the code view writes it: the shell row keeps its text
    local buf, _, rows0, R = open10(nil, how, NB18)
    local s4 = R.c4.start
    local blanked = { { range = { start = { line = s4, character = 0 }, ["end"] = { line = s4 + 2, character = 3 } }, newText = "a = 1\n\nb = 2" } }
    local ok, err = pcall(vim.lsp.util.apply_text_edits, blanked, buf, "utf-16")
    local want = vim.deepcopy(rows0)
    want[s4 + 1], want[s4 + 3] = "a = 1", "b = 2"
    chk(P .. "an edit that writes the hidden shell row blank is an edit of the code view: the shell row keeps its text",
        ok and eq(get_lines(buf), want), tostring(err) .. " " .. diff_rows(get_lines(buf), want))
    drop(buf)
    -- c1's fix and the markdown row rewritten in one edit: a row outside the code cells changes, so it is no edit of the
    -- cells' own text; through the code view the markdown, output and separator rows keep their text
    local buf2, _, rows2, R2 = open10(nil, how, NB18)
    local new = fix_rows(vim.list_slice(rows2, R2.c1.start + 1, R2.c1.stop))
    local tail = vim.list_slice(rows2, R2.c1.stop + 1, R2.m2.start)
    local text = table.concat(new, "\n") .. "\n" .. table.concat(tail, "\n") .. "\n# changed"
    local wide = { { range = { start = { line = R2.c1.start, character = 0 }, ["end"] = { line = R2.m2.start, character = 7 } }, newText = text } }
    local msgs, notify = {}, vim.notify
    vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
    local ok2, err2 = pcall(vim.lsp.util.apply_text_edits, wide, buf2, "utf-16")
    vim.notify = notify
    local rows = get_lines(buf2)
    local function n_of(list, row)
      local k = 0
      for _, l in ipairs(list) do if l == row then k = k + 1 end end
      return k
    end
    chk(P .. "an edit that keeps the magic row and also rewrites the markdown row goes through the code view: the output, "
        .. "separator and markdown rows keep their text",
        ok2 and n_of(rows, "# notes") == 1 and n_of(rows, "# changed") == 0 and n_of(rows, NB.CELL_SEP) == n_of(rows2, NB.CELL_SEP)
        and n_of(rows, NB.OUT_SEP) == n_of(rows2, NB.OUT_SEP) and n_of(rows, rows2[R2.c1.stop + 2]) == 1
        and n_of(rows, "%matplotlib inline") == 1,
        tostring(err2) .. " " .. dump(rows) .. " " .. dump(msgs))
    drop(buf2)
    -- a whole-document edit of the code view (it meets the magic row, and lies over every cell) goes to one scratch
    -- buffer, the code view's: it is never tried on the notebook's own rows first
    local ED = require("jupynvim.lsp.edits")
    local buf3 = open10(nil, how, NB18)
    local code = vim.deepcopy(require("jupynvim.lsp.codeview").text_lines(buf3))
    code[1] = "import sys"
    local applies = 0
    local function counting(...)
      applies = applies + 1
      return ORIG_APPLY(...)
    end
    local e3 = ED.to_cells(buf3, whole_edit(buf3, code), "utf-16", counting)
    chk(P .. "a whole-document edit of the code view is applied to the code view alone (one scratch buffer)",
        applies == 1 and type(e3) == "table" and #e3 == 1, dump({ applies, e3 }))
    drop(buf3)
  end)
end

-- the field that marks an edit as a cell's: an edit that does not lie on the rows of one code cell is not taken as it is,
-- and the way back to the server (completionItem/resolve) drops it
section("M18 a marked edit across a separator, and the way back", function()
  local ED = require("jupynvim.lsp.edits")
  local buf, _, rows0, R = open10(nil, "command")
  local marked = { range = { start = { line = R.c1.start, character = 0 }, ["end"] = { line = R.c1.start, character = 0 } },
                   newText = "import os\n", [ED.CELL] = true }
  local e1 = ED.to_cells(buf, { marked }, "utf-16", function() error("went to a scratch buffer") end)
  chk("M18 a marked edit on the rows of one code cell is given back as it is", e1 ~= nil and e1[1] == marked)
  -- a marked edit that runs from c1's last row over the output and separator rows into the markdown row
  local over = { range = { start = { line = R.c1.stop - 1, character = 0 }, ["end"] = { line = R.m2.start, character = 7 } },
                 newText = "y = 2", [ED.CELL] = true }
  reset_errors()
  local ok, err = pcall(vim.lsp.util.apply_text_edits, { over }, buf, "utf-16")
  local rows = get_lines(buf)
  chk("M18 a marked edit that does not lie on one code cell's rows goes through the code view: the markdown, output and "
      .. "separator rows are as they were", ok and rows[R.m2.start + 1] == "# notes" and #rows == #rows0
      and rows[R.c1.stop + 1] == rows0[R.c1.stop + 1], tostring(err) .. " " .. diff_rows(rows, rows0))
  drop(buf)
  local TR = require("jupynvim.lsp.translate")
  local item = { label = "os",
    textEdit = { range = { start = { line = 7, character = 0 }, ["end"] = { line = 7, character = 1 } }, newText = "os", [ED.CELL] = true },
    additionalTextEdits = { { range = { start = { line = 5, character = 0 }, ["end"] = { line = 5, character = 0 } },
                              newText = "import os\n", [ED.CELL] = true } } }
  local parts = TR.methods["completionItem/resolve"].split(
    { st = { completion = { uri = "vscode-notebook-cell:/x.ipynb#c1", base = 5 } }, cell_by_uri = { ["vscode-notebook-cell:/x.ipynb#c1"] = { idx = 1 } } },
    item)
  local p = parts[1] and parts[1].params
  chk("M18 completionItem/resolve sends the item to the server with its cell rows and without the field",
      p ~= nil and p.additionalTextEdits[1].range.start.line == 0 and p.additionalTextEdits[1][ED.CELL] == nil
      and p.textEdit[ED.CELL] == nil and p.textEdit.range.start.line == 2, dump(p))
end)

-- ═══ M19 to M21: a text-mode server's formatting lands in the right cells, and no edit is placed by a guess ═══
-- (T26, F24: the server is asked about a format document of its own that holds the marked view, D28; an edit a
-- server computed on the code view is applied only when no row that is not editable changes, D29)
io.write("-- M19 to M21 a text-mode server's formatting is placed by anchors, an edit never by a guess\n")
do
  local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
  local OUT_ONE = { { output_type = "stream", name = "stdout", text = "one\ntwo\n" } }

  -- the shapes (cells c1.. by position) and what each looks like after black's kind of formatting
  local SH = {
    S5 = {
      cells = { { "markdown", "# Title" }, { "code", "x=1" }, { "markdown", "## Part two" }, { "code", "y=2" } },
      want = { c2 = { "x = 1" }, c4 = { "y = 2" } },
    },
    S1 = {
      cells = { { "markdown", "# Title" }, { "code", "x = 1  \ny=2" }, { "markdown", "## Part two" },
                { "code", "def f( a ):\n  return a" } },
      want = { c2 = { "x = 1", "y = 2" }, c4 = { "def f(a):", "    return a" } },
    },
    C3 = {
      cells = { { "code", "import os\nx=1" }, { "markdown", "## Part two\nsecond row\nthird row" },
                { "code", "def f( a ):\n  return a" }, { "markdown", "end" } },
      want = { c1 = { "import os", "", "x = 1" }, c3 = { "def f(a):", "    return a" } },
    },
    O = {
      cells = { { "markdown", "# Title" }, { "code", "x = 1  \ny=2", outputs = OUT_ONE }, { "markdown", "## Part two" },
                { "code", "def f( a ):\n  return a" } },
      want = { c2 = { "x = 1", "y = 2" }, c4 = { "def f(a):", "    return a" } },
    },
    G = {
      cells = { { "code", "%matplotlib inline\nimport os\nx=1" }, { "markdown", "## Part two\nsecond row\nthird row" },
                { "code", "def f( a ):\n  return a" }, { "markdown", "end" } },
      want = { c1 = { "%matplotlib inline", "import os", "", "x = 1" }, c3 = { "def f(a):", "    return a" } },
    },
  }
  local SHAPES = { "S5", "S1", "C3", "O", "G" }

  -- `rows0` with the rows of each cell in `want` (id -> rows) written in place of that cell's source rows
  local function rows_with(rows0, R, want)
    local ids = {}
    for id in pairs(R) do ids[#ids + 1] = id end
    table.sort(ids, function(a, b) return R[a].start < R[b].start end)
    local out, pos = {}, 0
    for _, id in ipairs(ids) do
      local c = R[id]
      for r = pos + 1, c.start do out[#out + 1] = rows0[r] end
      if want[id] then
        for _, l in ipairs(want[id]) do out[#out + 1] = l end
      else
        for r = c.start + 1, c.stop do out[#out + 1] = rows0[r] end
      end
      pos = c.stop
    end
    for r = pos + 1, #rows0 do out[#out + 1] = rows0[r] end
    return out
  end

  -- the cells' sources as :w writes them: the formatted ones from `want`, every other one as it was
  local function saved_of(cells, want)
    local out = {}
    for i, d in ipairs(cells) do
      local id = "c" .. i
      out[id] = want[id] and table.concat(want[id], "\n") or d[2]
    end
    return out
  end

  local function saved_ok(label, path, cells, want)
    reset_errors()
    local ok, err = pcall(vim.cmd, "write")
    local nbj = read_json(path)
    local exp, got = saved_of(cells, want), {}
    for id in pairs(exp) do got[id] = source_of(nbj, id) end
    chk(label .. ": :w succeeds and the file holds the formatted code and every markdown cell as it was, in " .. #cells .. " cells",
        ok and not refusal() and #nbj.cells == #cells and eq(got, exp), tostring(err) .. " " .. dump(got) .. " want " .. dump(exp))
  end

  -- the messages about the format documents the server received, in order: { method, uri, params }
  -- (a $/cancelRequest names no document)
  local function fmtseq(log)
    local out = {}
    for _, m in ipairs(received(log)) do
      local td = m.params and m.params.textDocument
      local uri = type(td) == "table" and td.uri or nil
      if m.method == "$/cancelRequest" or (uri and uri:find("%.jnvfmt%-%d+%.%w+$")) then
        out[#out + 1] = { m.method, uri, m.params }
      end
    end
    return out
  end

  -- the text of a format document: every row that is no editable code row is a comment of its own naming its row
  local function marked_ok(text, rows0, R, cells)
    local lines = vim.split(text or "", "\n", { plain = true })
    if lines[#lines] == "" then lines[#lines] = nil end
    if #lines ~= #rows0 then return false, ("%d rows, the notebook has %d"):format(#lines, #rows0) end
    local code = {}
    for i, d in ipairs(cells) do
      local r = R["c" .. i]
      if d[1] == "code" and r then
        for row = r.start + 1, r.stop do
          if not rows0[row]:match("^%s*%%") then code[row] = true end
        end
      end
    end
    for i, l in ipairs(lines) do
      if code[i] then
        if l ~= rows0[i] then return false, ("row %d is %q, the notebook's code row is %q"):format(i, l, rows0[i]) end
      elseif not l:match("^%s*# jnv:%x+:%d+$") then
        return false, ("row %d is %q, which is no mark"):format(i, l)
      end
    end
    return true
  end

  local function capture()
    local msgs, notify = {}, vim.notify
    vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
    return msgs, function() vim.notify = notify end
  end
  local function warns_of(msgs)
    local w = {}
    for _, m in ipairs(msgs) do if m[2] == vim.log.levels.WARN then w[#w + 1] = m[1] end end
    return w
  end

  -- the format document of the one request of `seq` (didOpen, request, didClose of one name): ok, its uri
  local function one_request(seq, method, nb_uri)
    if #seq ~= 3 then return false end
    local fu = seq[1][2]
    local pat = "^" .. vim.pesc(nb_uri) .. "%.jnvfmt%-%d+%.py$"
    return seq[1][1] == "textDocument/didOpen" and seq[2][1] == method and seq[3][1] == "textDocument/didClose"
      and fu ~= nil and fu:find(pat) ~= nil and seq[2][2] == fu and seq[3][2] == fu, fu
  end

  -- nothing of the format document is in Neovim: no buffer of its name, no diagnostic on any buffer named like it
  local function doc_gone(fu)
    if not fu then return false end
    if vim.fn.bufexists(vim.uri_to_fname(fu)) ~= 0 then return false end
    for _, d in ipairs(vim.diagnostic.get()) do
      if vim.api.nvim_buf_get_name(d.bufnr):find("jnvfmt", 1, true) then return false end
    end
    return true
  end

  -- M19 vim.lsp.buf.format() on every shape, both cell modes
  for _, how in ipairs(HOW) do
    for _, shape in ipairs(SHAPES) do
      section(("[%s mode] M19 vim.lsp.buf.format() on %s"):format(how, shape), function()
        with_fake("text", { "--fmt-black" }, function(name, log)
          local P = ("[%s mode] M19 %s: "):format(how, shape)
          local sh = SH[shape]
          local buf, path, rows0, R = open10(name, how, sh.cells)
          set_cursor(buf, 0, 0)
          local st0 = state_of(buf)
          local nb_uri = vim.uri_from_bufnr(buf)
          local msgs, restore = capture()
          reset_errors()
          vim.lsp.buf.format({ timeout_ms = 4000 })
          local want = rows_with(rows0, R, sh.want)
          local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
          vim.wait(300)
          restore()
          chk(P .. "every code row is formatted in its own cell, every other row is as it was", landed, diff_rows(get_lines(buf), want))
          chk(P .. "no WARN", #warns_of(msgs) == 0, dump(msgs))
          local seq = fmtseq(log)
          local one, fu = one_request(seq, "textDocument/formatting", nb_uri)
          chk(P .. "the server got, in order, one didOpen of <notebook>.jnvfmt-<n>.py, one formatting request naming it and one didClose of it",
              one, dump(vim.tbl_map(function(x) return { x[1], x[2] } end, seq)))
          local td = seq[1] and seq[1][3] and seq[1][3].textDocument
          local mok, why = marked_ok(td and td.text, rows0, R, sh.cells)
          chk(P .. "the format document holds the code rows and, in place of every other row, a comment naming it", mok, tostring(why))
          chk(P .. "the format document is opened with the notebook's language and version 0", td ~= nil and td.languageId == "python" and td.version == 0,
              dump(td and { td.languageId, td.version }))
          chk(P .. "no buffer of the format document's name exists and no diagnostic names it", doc_gone(fu), tostring(fu))
          chk(P .. "no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
          if how == "command" then command_untouched(P, buf, st0) end
          saved_ok(P .. "after", path, sh.cells, sh.want)
          drop(buf)
        end)
      end)
    end
  end

  -- M19 vim.lsp.buf.format({ async = true }) on every shape, both cell modes
  for _, how in ipairs(HOW) do
    for _, shape in ipairs(SHAPES) do
      section(("[%s mode] M19 vim.lsp.buf.format({ async = true }) on %s"):format(how, shape), function()
        with_fake("text", { "--fmt-black", "--answer-delay", "100" }, function(name, log)
          local P = ("[%s mode] M19 async %s: "):format(how, shape)
          local sh = SH[shape]
          local buf, path, rows0, R = open10(name, how, sh.cells)
          set_cursor(buf, 0, 0)
          local st0 = state_of(buf)
          local nb_uri = vim.uri_from_bufnr(buf)
          local msgs, restore = capture()
          reset_errors()
          vim.lsp.buf.format({ async = true })
          local want = rows_with(rows0, R, sh.want)
          local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
          vim.wait(300)
          restore()
          chk(P .. "every code row is formatted in its own cell, every other row is as it was", landed, diff_rows(get_lines(buf), want))
          chk(P .. "no WARN", #warns_of(msgs) == 0, dump(msgs))
          local one, fu = one_request(fmtseq(log), "textDocument/formatting", nb_uri)
          chk(P .. "one didOpen, one formatting request about it, one didClose, and nothing of the document is left in Neovim",
              one and doc_gone(fu), dump(vim.tbl_map(function(x) return { x[1], x[2] } end, fmtseq(log))))
          chk(P .. "no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
          if how == "command" then command_untouched(P, buf, st0) end
          saved_ok(P .. "after", path, sh.cells, sh.want)
          drop(buf)
        end)
      end)
    end
  end

  -- M19 asynchronous: outputs arriving in c2 during the flight, and the control with a code edit
  for _, how in ipairs(HOW) do
    section(("[%s mode] M19 async format with outputs arriving, and a code edit as the control"):format(how), function()
      with_fake("text", { "--fmt-black", "--answer-delay", "300" }, function(name, log)
        local P = ("[%s mode] M19 async: "):format(how)
        local sh = SH.S1
        local buf, path, rows0, R = open10(name, how, sh.cells)
        set_cursor(buf, 0, 0)
        local msgs, restore = capture()
        vim.lsp.buf.format({ async = true })
        vim.wait(60)
        O.arrive(buf, 2, "arrived\n")
        O.settled(buf, 3000)
        local landed = poll_for(function() return get_lines(buf)[cell_rows(buf).c2.start + 1] == "x = 1" end, 6000)
        vim.wait(300)
        restore()
        local rows = get_lines(buf)
        local R1 = cell_rows(buf)
        chk(P .. "the outputs arrived in c2 during the flight (their rows are there)", vim.tbl_contains(rows, "  arrived"), dump(rows))
        chk(P .. "the result is on the rows now: every code row is formatted in its own cell", landed and eq(rows, rows_with(rows, R1, sh.want)),
            diff_rows(rows, rows_with(rows, R1, sh.want)))
        chk(P .. "no WARN", #warns_of(msgs) == 0, dump(msgs))
        saved_ok(P .. "after", path, sh.cells, sh.want)
        drop(buf)

        -- the control: a row typed into c2 during the flight changes the code
        local buf2, _, _, R2 = open10(name, how, sh.cells)
        set_cursor(buf2, 0, 0)
        local msgs2, restore2 = capture()
        vim.lsp.buf.format({ async = true })
        vim.wait(60)
        CM.with_modifiable(buf2, function() vim.api.nvim_buf_set_lines(buf2, R2.c2.start, R2.c2.start, false, { "x=9" }) end)
        local typed = get_lines(buf2)
        vim.wait(900)
        restore2()
        local w2 = warns_of(msgs2)
        chk(P .. "control, x=9 typed as c2's first row in the flight: nothing of the result is applied", eq(get_lines(buf2), typed),
            diff_rows(get_lines(buf2), typed))
        chk(P .. "control: one WARN, the notebook changed while the server formatted it",
            #w2 == 1 and w2[1] == ("jupynvim: the notebook changed while %s formatted it; the result was not applied"):format(name), dump(msgs2))
        drop(buf2)
      end)
    end)
  end

  -- M19 the lag axis: a cell was run after the server read the notebook (output rows it never saw), then the format. The
  -- format document is made from the rows now, so the marks, not the rows the server holds, place the answer: whole
  -- document on three shapes, and a range over two cells
  local LAG_AT = { S5 = 2, S1 = 2, C3 = 1 } -- the first code cell of each shape
  for _, how in ipairs(HOW) do
    for _, shape in ipairs({ "S5", "S1", "C3" }) do
      section(("[%s mode] M19 format after outputs arrived on %s"):format(how, shape), function()
        with_fake("text", { "--fmt-black" }, function(name, log)
          local P = ("[%s mode] M19 lag %s: "):format(how, shape)
          local sh = SH[shape]
          local buf, path, rows0 = open10(name, how, sh.cells)
          local nb_uri = vim.uri_from_bufnr(buf)
          O.arrive_now(buf, LAG_AT[shape], "line a\nline b\nline c\nline d\n")
          local rows1, R1 = get_lines(buf), cell_rows(buf)
          chk(P .. "the outputs arrived (the notebook has more rows than the server's text)", #rows1 > #rows0,
              ("%d rows, %d before"):format(#rows1, #rows0))
          set_cursor(buf, 0, 0)
          local msgs, restore = capture()
          reset_errors()
          vim.lsp.buf.format({ timeout_ms = 4000 })
          local want = rows_with(rows1, R1, sh.want)
          local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
          vim.wait(300)
          restore()
          chk(P .. "every code row is formatted in its own cell, every output row is as the run left it", landed, diff_rows(get_lines(buf), want))
          chk(P .. "no WARN", #warns_of(msgs) == 0, dump(msgs))
          local seq = fmtseq(log)
          chk(P .. "one didOpen, one formatting request naming the format document and one didClose of it",
              (one_request(seq, "textDocument/formatting", nb_uri)), dump(vim.tbl_map(function(x) return { x[1], x[2] } end, seq)))
          local td = seq[1] and seq[1][3] and seq[1][3].textDocument
          local mok, why = marked_ok(td and td.text, rows1, R1, sh.cells)
          chk(P .. "the format document is made from the rows now: the code rows and, in place of every other row, the new output rows too, a mark",
              mok, tostring(why))
          chk(P .. "no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
          saved_ok(P .. "after", path, sh.cells, sh.want)
          drop(buf)
        end)
      end)
    end
    section(("[%s mode] M19 a range over two cells after outputs arrived"):format(how), function()
      with_fake("text", { "--fmt-black" }, function(name, log)
        local P = ("[%s mode] M19 lag range: "):format(how)
        local sh = SH.C3
        local buf, _, rows0 = open10(name, how, sh.cells)
        local nb_uri = vim.uri_from_bufnr(buf)
        O.arrive_now(buf, 1, "line a\nline b\nline c\nline d\n")
        local rows1, R1 = get_lines(buf), cell_rows(buf)
        chk(P .. "the outputs arrived (the notebook has more rows than the server's text)", #rows1 > #rows0,
            ("%d rows, %d before"):format(#rows1, #rows0))
        local r1, r3 = R1.c1.stop, R1.c3.start + 1 -- c1's last source row and c3's first row, 1-based
        local msgs, restore = capture()
        reset_errors()
        vim.lsp.buf.format({ range = { start = { r1, 0 }, ["end"] = { r3, 0 } }, timeout_ms = 4000 })
        local want = rows_with(rows1, R1, { c1 = { "import os", "x = 1" }, c3 = { "def f(a):", "  return a" } })
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        vim.wait(300)
        restore()
        chk(P .. "the rows of the range are formatted per cell, the output rows and every other row are as the run left them", landed,
            diff_rows(get_lines(buf), want))
        chk(P .. "no WARN", #warns_of(msgs) == 0, dump(msgs))
        local seq = fmtseq(log)
        chk(P .. "one rangeFormatting request about the format document, didOpen before and didClose after",
            (one_request(seq, "textDocument/rangeFormatting", nb_uri)), dump(vim.tbl_map(function(x) return { x[1], x[2] } end, seq)))
        local rg = seq[2] and seq[2][3] and seq[2][3].range
        chk(P .. "its range is on the rows now: c1's last source row to c3's first row",
            rg ~= nil and rg.start.line == r1 - 1 and rg["end"].line == r3 - 1, dump(rg))
        drop(buf)
      end)
    end)
  end

  -- M19 a range over two cells, an endpoint on a mark row, and gq
  for _, how in ipairs(HOW) do
    section(("[%s mode] M19 a range over two cells"):format(how), function()
      with_fake("text", { "--fmt-black" }, function(name, log)
        local P = ("[%s mode] M19 range: "):format(how)
        local sh = SH.C3
        local buf, _, rows0, R = open10(name, how, sh.cells)
        local nb_uri = vim.uri_from_bufnr(buf)
        local r1, r3 = R.c1.stop, R.c3.start + 1 -- c1's last row and c3's first row, 1-based
        local msgs, restore = capture()
        vim.lsp.buf.format({ range = { start = { r1, 0 }, ["end"] = { r3, 0 } }, timeout_ms = 4000 })
        local want = rows_with(rows0, R, { c1 = { "import os", "x = 1" }, c3 = { "def f(a):", "  return a" } })
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        vim.wait(200)
        restore()
        chk(P .. "the rows of the range are formatted per cell (c1's last row, c3's first row), the rest is as before", landed,
            diff_rows(get_lines(buf), want))
        chk(P .. "no WARN", #warns_of(msgs) == 0, dump(msgs))
        local seq = fmtseq(log)
        local one, fu = one_request(seq, "textDocument/rangeFormatting", nb_uri)
        local rg = seq[2] and seq[2][3] and seq[2][3].range
        chk(P .. "one rangeFormatting request about the format document, didOpen before and didClose after", one,
            dump(vim.tbl_map(function(x) return { x[1], x[2] } end, seq)))
        -- (Neovim's selection is inclusive: the end `{ r3, 0 }` is sent as character 1 of c3's first row, a code row, kept as it is)
        chk(P .. "its range starts on c1's last row at character 0 and ends on c3's first row, where Neovim ended it",
            rg ~= nil and rg.start.line == r1 - 1 and rg.start.character == 0 and rg["end"].line == r3 - 1 and rg["end"].character == 1, dump(rg))
        drop(buf)

        -- a start on a markdown row is sent at character 0 of that row
        local buf2, _, rows2, R2 = open10(name, how, sh.cells)
        local md = R2.c2.start + 2 -- the markdown cell's second row, 1-based
        local m2, restore2 = capture()
        vim.lsp.buf.format({ range = { start = { md, 3 }, ["end"] = { R2.c3.start + 1, 0 } }, timeout_ms = 4000 })
        local want2 = rows_with(rows2, R2, { c3 = { "def f(a):", "  return a" } })
        local landed2 = poll_for(function() return eq(get_lines(buf2), want2) end, 6000)
        vim.wait(200)
        restore2()
        local seq2 = fmtseq(log)
        local last_req
        for _, x in ipairs(seq2) do if x[1] == "textDocument/rangeFormatting" then last_req = x end end
        local rg2 = last_req and last_req[3].range
        chk(P .. "a range that starts on a markdown row: c3's first row is formatted, no other row changes", landed2 and #warns_of(m2) == 0,
            diff_rows(get_lines(buf2), want2) .. " " .. dump(m2))
        chk(P .. "its start is sent at character 0 of that row", rg2 ~= nil and rg2.start.line == md - 1 and rg2.start.character == 0, dump(rg2))
        drop(buf2)

        -- an end on a markdown row is sent at the end of its mark row
        local buf3, _, rows3, R3 = open10(name, how, sh.cells)
        local mdrow = R3.c2.start + 2
        local m3, restore3 = capture()
        vim.lsp.buf.format({ range = { start = { R3.c1.stop, 0 }, ["end"] = { mdrow, 4 } }, timeout_ms = 4000 })
        local want3 = rows_with(rows3, R3, { c1 = { "import os", "x = 1" } })
        local landed3 = poll_for(function() return eq(get_lines(buf3), want3) end, 6000)
        vim.wait(200)
        restore3()
        local seq3 = fmtseq(log)
        local req3, open3
        for _, x in ipairs(seq3) do
          if x[1] == "textDocument/didOpen" then open3 = x end
          if x[1] == "textDocument/rangeFormatting" then req3 = x end
        end
        local lines3 = vim.split(open3 and open3[3].textDocument.text or "", "\n", { plain = true })
        local rg3 = req3 and req3[3].range
        chk(P .. "a range that ends on a markdown row: c1's last row is formatted, no other row changes", landed3 and #warns_of(m3) == 0,
            diff_rows(get_lines(buf3), want3) .. " " .. dump(m3))
        chk(P .. "its end is sent at the end of that row's mark",
            rg3 ~= nil and rg3["end"].line == mdrow - 1 and rg3["end"].character == #(lines3[mdrow] or "") and rg3["end"].character > 0,
            dump({ rg3, lines3[mdrow] }))
        drop(buf3)
      end)
    end)
  end

  -- M19 a range that starts on a magic row (a mark inside a code cell, G), and one that lies on a markdown row alone
  for _, how in ipairs(HOW) do
    section(("[%s mode] M19 a range from a magic row, and a range on a markdown row"):format(how), function()
      with_fake("text", { "--fmt-black" }, function(name, log)
        local P = ("[%s mode] M19 range on G: "):format(how)
        local sh = SH.G
        local buf, _, rows0, R = open10(name, how, sh.cells)
        local m1, restore = capture()
        -- from c1's first row (the magic row `%matplotlib inline`, a mark in the format document) to c3's first row
        vim.lsp.buf.format({ range = { start = { R.c1.start + 1, 5 }, ["end"] = { R.c3.start + 1, 0 } }, timeout_ms = 4000 })
        local want = rows_with(rows0, R, { c1 = { "%matplotlib inline", "import os", "", "x = 1" }, c3 = { "def f(a):", "  return a" } })
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        vim.wait(200)
        restore()
        chk(P .. "the magic row stays, c1 is formatted in its cell, c3's first row is formatted, no other row changes", landed,
            diff_rows(get_lines(buf), want))
        chk(P .. "no WARN", #warns_of(m1) == 0, dump(m1))
        local req
        for _, x in ipairs(fmtseq(log)) do if x[1] == "textDocument/rangeFormatting" then req = x end end
        chk(P .. "the range starts at character 0 of the magic row's mark", req ~= nil and req[3].range.start.line == R.c1.start
            and req[3].range.start.character == 0, dump(req and req[3].range))
        drop(buf)

        local buf2, _, rows2, R2 = open10(name, how, sh.cells)
        local m2, restore2 = capture()
        -- a range inside the markdown cell: nothing to format, nothing changes
        vim.lsp.buf.format({ range = { start = { R2.c2.start + 1, 0 }, ["end"] = { R2.c2.start + 3, 3 } }, timeout_ms = 4000 })
        vim.wait(500)
        restore2()
        chk(P .. "a range over markdown rows alone changes no row and says nothing", eq(get_lines(buf2), rows2) and #m2 == 0,
            diff_rows(get_lines(buf2), rows2) .. " " .. dump(m2))
        drop(buf2)
      end)
    end)
  end

  -- gq: Neovim's formatexpr (edit mode: the buffer is modifiable)
  section("[edit mode] M19 gq over two cells", function()
    with_fake("text", { "--fmt-black" }, function(name, log)
      local P = "[edit mode] M19 gq: "
      local sh = SH.C3
      local buf, _, rows0, R = open10(name, "edit", sh.cells)
      local nb_uri = vim.uri_from_bufnr(buf)
      local r1, r3 = R.c1.stop, R.c3.start + 1
      local msgs, restore = capture()
      reset_errors()
      local ok, err = pcall(vim.cmd, ("normal! %dGV%djgq"):format(r1, r3 - r1))
      local want = rows_with(rows0, R, { c1 = { "import os", "x = 1" }, c3 = { "def f(a):", "  return a" } })
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      vim.wait(200)
      restore()
      chk(P .. "gq over c1's last row to c3's first row gives the rows vim.lsp.buf.format({ range }) gives", ok and landed,
          tostring(err) .. " " .. diff_rows(get_lines(buf), want))
      local one = one_request(fmtseq(log), "textDocument/rangeFormatting", nb_uri)
      chk(P .. "one rangeFormatting request about a format document, opened before and closed after", one,
          dump(vim.tbl_map(function(x) return { x[1], x[2] } end, fmtseq(log))))
      chk(P .. "no WARN, no E21", #warns_of(msgs) == 0 and not refusal(), dump(msgs))
      drop(buf)
    end)
  end)

  -- M19 two ranges: one rangesFormatting request
  for _, how in ipairs(HOW) do
    section(("[%s mode] M19 two ranges"):format(how), function()
      with_fake("text", { "--fmt-black" }, function(name, log)
        local P = ("[%s mode] M19 ranges: "):format(how)
        local sh = SH.C3
        local buf, path, rows0, R = open10(name, how, sh.cells)
        local nb_uri = vim.uri_from_bufnr(buf)
        local msgs, restore = capture()
        vim.lsp.buf.format({
          range = {
            { start = { R.c1.start + 1, 0 }, ["end"] = { R.c1.stop, #rows0[R.c1.stop] } },
            { start = { R.c3.start + 1, 0 }, ["end"] = { R.c3.stop, #rows0[R.c3.stop] } },
          },
          timeout_ms = 4000,
        })
        local want = rows_with(rows0, R, sh.want)
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        vim.wait(200)
        restore()
        chk(P .. "both cells are formatted by their own range", landed, diff_rows(get_lines(buf), want))
        local seq = fmtseq(log)
        local one = one_request(seq, "textDocument/rangesFormatting", nb_uri)
        chk(P .. "one rangesFormatting request with two ranges about the format document",
            one and #(seq[2][3].ranges or {}) == 2, dump(vim.tbl_map(function(x) return { x[1], x[2] } end, seq)))
        chk(P .. "no WARN", #warns_of(msgs) == 0, dump(msgs))
        saved_ok(P .. "after", path, sh.cells, sh.want)
        drop(buf)
      end)
    end)
  end

  -- M19 a mark lost by the formatter: nothing is applied, one WARN, the format document is closed
  for _, how in ipairs(HOW) do
    section(("[%s mode] M19 a mark lost"):format(how), function()
      with_fake("text", { "--fmt-black", "--fmt-dropc" }, function(name, log)
        local P = ("[%s mode] M19 lost mark: "):format(how)
        local sh = SH.S5
        local buf, _, rows0 = open10(name, how, sh.cells)
        local nb_uri = vim.uri_from_bufnr(buf)
        local msgs, restore = capture()
        vim.lsp.buf.format({ timeout_ms = 4000 })
        vim.wait(500)
        restore()
        local w = warns_of(msgs)
        chk(P .. "every row is as it was", eq(get_lines(buf), rows0), diff_rows(get_lines(buf), rows0))
        chk(P .. "one WARN: the server moved code across the notebook's cells; its result was not applied",
            #w == 1 and w[1] == ("jupynvim: %s moved code across the notebook's cells; its result was not applied"):format(name), dump(msgs))
        chk(P .. "the format document was opened and closed once, around the request", (one_request(fmtseq(log), "textDocument/formatting", nb_uri)))
        drop(buf)
      end)
    end)
  end

  -- M19 a cancel: formatexpr's 500 ms timeout against an answer 800 ms late
  section("[edit mode] M19 a cancelled request", function()
    with_fake("text", { "--fmt-black", "--answer-delay", "800" }, function(name, log)
      local P = "[edit mode] M19 cancel: "
      local sh = SH.S5
      local buf, _, rows0, R = open10(name, "edit", sh.cells)
      local msgs, restore = capture()
      set_cursor(buf, R.c2.start, 0)
      pcall(vim.cmd, "normal! gqq")
      -- (gqq came back when the 500 ms wait ran out and the request was cancelled; the answer is due at 800 ms)
      vim.wait(150)
      local early = vim.tbl_map(function(x) return x[1] end, fmtseq(log))
      chk(P .. "right after the cancel, before the late answer, the server has been sent didClose: didOpen, the request, $/cancelRequest, didClose",
          eq(early, { "textDocument/didOpen", "textDocument/rangeFormatting", "$/cancelRequest", "textDocument/didClose" }), dump(early))
      vim.wait(1200)
      restore()
      local seq = fmtseq(log)
      local names = vim.tbl_map(function(x) return x[1] end, seq)
      chk(P .. "the late answer sends nothing more: still didOpen, the request, $/cancelRequest and didClose, once each",
          eq(names, { "textDocument/didOpen", "textDocument/rangeFormatting", "$/cancelRequest", "textDocument/didClose" }), dump(names))
      chk(P .. "didOpen, the request and didClose name one document", seq[1] and seq[2] and seq[4] and seq[1][2] == seq[2][2] and seq[2][2] == seq[4][2],
          dump(vim.tbl_map(function(x) return x[2] end, seq)))
      chk(P .. "no row changed, though the late answer arrived after the cancel", eq(get_lines(buf), rows0), diff_rows(get_lines(buf), rows0))
      chk(P .. "no WARN", #warns_of(msgs) == 0, dump(msgs))
      drop(buf)
    end)
  end)

  -- M19 the format document's diagnostics reach no buffer
  for _, how in ipairs(HOW) do
    section(("[%s mode] M19 the format document's diagnostics"):format(how), function()
      with_fake("text", { "--fmt-black" }, function(name, log)
        local P = ("[%s mode] M19 diagnostics: "):format(how)
        local cells = {
          { "markdown", "# Title" }, { "code", "x=1  # ERR" }, { "markdown", "## Part two" }, { "code", "y=2" },
        }
        local buf, _, rows0, R = open10(name, how, cells)
        local nb_uri = vim.uri_from_bufnr(buf)
        vim.lsp.buf.format({ timeout_ms = 4000 })
        local want = rows_with(rows0, R, { c2 = { "x = 1  # ERR" }, c4 = { "y = 2" } })
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        vim.wait(600)
        local seq = fmtseq(log)
        local _, fu = one_request(seq, "textDocument/formatting", nb_uri)
        local published = false
        for _, r in ipairs(log_records(log)) do
          local m = r.msg
          if r.dir == "out" and m and m.method == "textDocument/publishDiagnostics" and m.params.uri == fu and #m.params.diagnostics > 0 then
            published = true
          end
        end
        chk(P .. "the code is formatted", landed, diff_rows(get_lines(buf), want))
        chk(P .. "the server did publish a diagnostic for the format document (the check has something to drop)", published, tostring(fu))
        chk(P .. "no buffer of the format document's name exists and no diagnostic of any buffer names it", doc_gone(fu), tostring(fu))
        drop(buf)
      end)
    end)
  end

  -- M19 a Julia notebook with a Pkg-mode cell (`]add Foo`: blank for a server, every row of it a mark)
  for _, how in ipairs(HOW) do
    section(("[%s mode] M19 Julia with a Pkg-mode cell"):format(how), function()
      with_fake("text", { "--fmt-black" }, function(name, log)
        local P = ("[%s mode] M19 Julia Pkg: "):format(how)
        local cells = {
          { "code", "x=1\ny = x + 1", outputs = OUT_ONE }, { "markdown", "# notes" }, { "code", "]add Foo\nFoo.bar=1" }, { "code", "z=y" },
        }
        local buf, path, rows0, R = open10(name, how, cells, "julia")
        local nb_uri = vim.uri_from_bufnr(buf)
        local msgs, restore = capture()
        vim.lsp.buf.format({ timeout_ms = 4000 })
        local want_cells = { c1 = { "x = 1", "y = x + 1" }, c4 = { "z = y" } }
        local want = rows_with(rows0, R, want_cells)
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        vim.wait(200)
        restore()
        chk(P .. "the code rows are formatted; the markdown, output rows and the Pkg-mode cell (`]add Foo`, `Foo.bar=1`) are as they were",
            landed, diff_rows(get_lines(buf), want))
        chk(P .. "no WARN", #warns_of(msgs) == 0, dump(msgs))
        local seq = fmtseq(log)
        local pat = "^" .. vim.pesc(nb_uri) .. "%.jnvfmt%-%d+%.jl$"
        chk(P .. "the format document is <notebook>.jnvfmt-<n>.jl, opened as Julia, and closed after the request",
            #seq == 3 and seq[1][2] ~= nil and seq[1][2]:find(pat) ~= nil and seq[1][3].textDocument.languageId == "julia"
            and seq[3][1] == "textDocument/didClose", dump(vim.tbl_map(function(x) return { x[1], x[2] } end, seq)))
        saved_ok(P .. "after", path, cells, want_cells)
        drop(buf)
      end, "julia")
    end)
  end

  -- M19 a cell that ends with a comment row: the marked view has a blank row more there, and the rows after it are one
  -- row further in the format document than in the notebook (a range names rows of the notebook)
  for _, how in ipairs(HOW) do
    section(("[%s mode] M19 a code cell that ends with a comment row, whole document and a range after it"):format(how), function()
      with_fake("text", { "--fmt-black" }, function(name, log)
        local P = ("[%s mode] M19 comment row: "):format(how)
        local cells = { { "code", "x=1\n# the end of c1" }, { "markdown", "text" }, { "code", "y=2" } }
        local buf, path, rows0, R = open10(name, how, cells)
        local msgs, restore = capture()
        vim.lsp.buf.format({ timeout_ms = 4000 })
        local want = rows_with(rows0, R, { c1 = { "x = 1", "# the end of c1" }, c3 = { "y = 2" } })
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
        vim.wait(200)
        restore()
        chk(P .. "the whole document: c1 and c3 are formatted in their cells, the comment row, the markdown and the separators are as they were",
            landed and #warns_of(msgs) == 0, diff_rows(get_lines(buf), want) .. " " .. dump(msgs))
        drop(buf)

        -- a code cell that ends with a comment row and is followed by ONE row that is not editable (a separator) and a
        -- code cell: the marked view has a blank row and a mark for that row, so c2's row is one row further in the
        -- format document than in the notebook
        local cells2 = { { "code", "x=1\n# the end of c1" }, { "code", "y=2" } }
        local buf2, _, rows2, R2 = open10(name, how, cells2)
        local m2, restore2 = capture()
        vim.lsp.buf.format({ range = { start = { R2.c2.start + 1, 0 }, ["end"] = { R2.c2.start + 1, 2 } }, timeout_ms = 4000 })
        local want2 = rows_with(rows2, R2, { c2 = { "y = 2" } })
        local landed2 = poll_for(function() return eq(get_lines(buf2), want2) end, 6000)
        vim.wait(200)
        restore2()
        chk(P .. "a range on c2's row alone, one row further in the format document, formats that row and no other (c1's `x=1` stays)",
            landed2 and #warns_of(m2) == 0, diff_rows(get_lines(buf2), want2) .. " " .. dump(m2))
        local req2
        for _, x in ipairs(fmtseq(log)) do if x[1] == "textDocument/rangeFormatting" then req2 = x end end
        chk(P .. "its range names the row in the format document: one row further than the notebook's",
            req2 ~= nil and req2[3].range.start.line == R2.c2.start + 1, dump(req2 and req2[3].range))
        drop(buf2)
      end)
    end)
  end

  -- M19 one undo step (edit mode): u gives the rows before the format
  section("[edit mode] M19 u gives the rows before", function()
    with_fake("text", { "--fmt-black" }, function(name)
      local P = "[edit mode] M19 undo: "
      local sh = SH.S1
      local buf, _, rows0, R = open10(name, "edit", sh.cells)
      set_cursor(buf, 0, 0)
      vim.lsp.buf.format({ timeout_ms = 4000 })
      local want = rows_with(rows0, R, sh.want)
      local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
      vim.cmd("normal! u")
      chk(P .. "the format is applied, and one u gives the rows before it", landed and eq(get_lines(buf), rows0),
          diff_rows(get_lines(buf), rows0))
      drop(buf)
    end)
  end)

  -- M19 names: one name per request
  section("M19 the format document's names", function()
    local okm, TFm = pcall(require, "jupynvim.lsp.textformat")
    chk("M19 names: the module lsp/textformat.lua loads", okm, tostring(TFm))
    if okm then
      chk("M19 names: Python, a notebook the server holds under its own URI", TFm.uri_for("file:///p/nb.ipynb", ".py", 1) == "file:///p/nb.ipynb.jnvfmt-1.py",
          tostring(TFm.uri_for("file:///p/nb.ipynb", ".py", 1)))
      chk("M19 names: R, a notebook the server holds as <notebook>.ipynb.R", TFm.uri_for("file:///p/nb.ipynb.R", ".R", 2) == "file:///p/nb.ipynb.jnvfmt-2.R",
          tostring(TFm.uri_for("file:///p/nb.ipynb.R", ".R", 2)))
      chk("M19 names: Julia", TFm.uri_for("file:///p/nb.ipynb.jl", ".jl", 3) == "file:///p/nb.ipynb.jnvfmt-3.jl",
          tostring(TFm.uri_for("file:///p/nb.ipynb.jl", ".jl", 3)))
      chk("M19 names: is_doc accepts a format document's name and nothing else",
          TFm.is_doc("file:///p/nb.ipynb.jnvfmt-12.py") and TFm.is_doc("file:///p/nb.ipynb.jnvfmt-1.R") and not TFm.is_doc("file:///p/nb.ipynb")
          and not TFm.is_doc("file:///p/nb.ipynb.R") and not TFm.is_doc("file:///p/a.jnvfmt-.py") and not TFm.is_doc(nil))
    end
    with_fake("text", { "--fmt-black" }, function(name, log)
      local sh = SH.S5
      local buf, _, rows0 = open10(name, "command", sh.cells)
      vim.lsp.buf.format({ timeout_ms = 4000 })
      vim.wait(300)
      vim.lsp.buf.format({ timeout_ms = 4000 })
      vim.wait(300)
      local opens = {}
      for _, x in ipairs(fmtseq(log)) do if x[1] == "textDocument/didOpen" then opens[#opens + 1] = x[2] end end
      chk("M19 names: two requests, two format documents, two names", #opens == 2 and opens[1] ~= opens[2], dump(opens))
      local closes = {}
      for _, x in ipairs(fmtseq(log)) do if x[1] == "textDocument/didClose" then closes[#closes + 1] = x[2] end end
      chk("M19 names: each one closed after its own request", eq(closes, opens), dump({ opens, closes }))
      drop(buf)
    end)
  end)

  -- M19 an error: the format document is closed after an error answer too
  -- (a formatter that fails answers an error: the notebook is as it was, the document is closed)
  section("M19 an error answer closes the format document", function()
    with_fake("text", { "--fmt-black" }, function(name, log)
      local buf, _, rows0 = open10(name, "command", SH.S5.cells)
      local c = client_of(buf, name)
      local nb_uri = vim.uri_from_bufnr(buf)
      -- a request the bridge hands to TF and the server cannot read: an unknown range makes the fake answer an empty list;
      -- the error answer is made by a handler seen through a client whose request fails
      local got_err
      local orig_request = c.request
      -- (the wrap under test is c.request itself: it sends the request through the original, which here answers an error)
      local seen = {}
      local rpc_request = c.rpc.request
      c.rpc.request = function(method, params, cb, notify_reply)
        if method == "textDocument/formatting" then
          seen[#seen + 1] = params.textDocument.uri
          vim.schedule(function() cb({ code = -32603, message = "formatter failed" }, nil, 99) end)
          return true, 99
        end
        return rpc_request(method, params, cb, notify_reply)
      end
      local res = c:request_sync("textDocument/formatting", vim.lsp.util.make_formatting_params(), 4000, buf)
      got_err = res and res.err
      c.rpc.request = rpc_request
      vim.wait(300)
      local seq = fmtseq(log)
      local names = vim.tbl_map(function(x) return x[1] end, seq)
      chk("M19 error: the answer is an error and the notebook is as it was", got_err ~= nil and eq(get_lines(buf), rows0), dump({ got_err, diff_rows(get_lines(buf), rows0) }))
      chk("M19 error: the format document was opened, then closed once after the error answer",
          eq(names, { "textDocument/didOpen", "textDocument/didClose" }) and seq[1][2] == seen[1], dump({ names, seen }))
      drop(buf)
    end)
  end)

  -- ═══ M20: an edit computed on the code view is applied only when no row that is not editable changes (D29) ═══
  -- M11's two inputs are M20's first two (above, under their names); the probe's shape is here: the code view of a
  -- notebook that starts with markdown, written over with black's text for it
  for _, how in ipairs(HOW) do
    section(("[%s mode] M20 the probe's shape: black's text for the code view of a markdown-first notebook"):format(how), function()
      local P = ("[%s mode] M20 probe shape: "):format(how)
      local cells = {
        { "markdown", "# Title" }, { "code", "import os\nx=1" }, { "markdown", "## Part two\nsecond row\nthird row" },
        { "code", "def f( a ):\n  return a" }, { "markdown", "end" },
      }
      local buf, _, rows0 = open10(nil, how, cells)
      local CVm = require("jupynvim.lsp.codeview")
      local code = CVm.text_lines(buf)
      chk(P .. "the code view is the probe's: two blank rows, the imports, five blank rows, the def",
          eq(vim.list_slice(code, 1, 11), { "", "", "import os", "x=1", "", "", "", "", "", "def f( a ):", "  return a" }), dump(code))
      local new = { "import os", "", "x = 1", "", "", "def f(a):", "    return a" }
      local msgs, restore = capture()
      reset_errors()
      local ok, err = pcall(vim.lsp.util.apply_text_edits, whole_edit(buf, new), buf, "utf-16")
      restore()
      chk(P .. "the edit applied without an error", ok, tostring(err))
      chk(P .. "every row is as it was (no code row moved into another cell, none was formatted)", eq(get_lines(buf), rows0), diff_rows(get_lines(buf), rows0))
      local w = warns_of(msgs)
      chk(P .. "one WARN: an edit changed rows outside the code cells (cells ...); it was not applied",
          #w == 1 and w[1]:find("^jupynvim: an edit changed rows outside the code cells %(cells [%d, ]+%); it was not applied$") ~= nil, dump(msgs))
      drop(buf)
    end)
  end

  -- an edit that changes code rows only is applied (the same notebook, the same shape of edit: the rows of the code view
  -- as they are, one row formatted)
  for _, how in ipairs(HOW) do
    section(("[%s mode] M20 an edit that changes code rows only is applied"):format(how), function()
      local P = ("[%s mode] M20 code rows only: "):format(how)
      local cells = {
        { "markdown", "# Title" }, { "code", "import os\nx=1" }, { "markdown", "## Part two\nsecond row\nthird row" },
        { "code", "def f( a ):\n  return a" }, { "markdown", "end" },
      }
      local buf, _, rows0, R = open10(nil, how, cells)
      local CVm = require("jupynvim.lsp.codeview")
      local new = vim.deepcopy(CVm.text_lines(buf))
      new[4] = "x = 1"
      new[10] = "def f(a):"
      new[11] = "    return a"
      local msgs, restore = capture()
      local ok, err = pcall(vim.lsp.util.apply_text_edits, whole_edit(buf, new), buf, "utf-16")
      restore()
      local want = rows_with(rows0, R, { c2 = { "import os", "x = 1" }, c4 = { "def f(a):", "    return a" } })
      chk(P .. "the code rows are written, every other row is as it was, no WARN", ok and eq(get_lines(buf), want) and #msgs == 0,
          tostring(err) .. " " .. diff_rows(get_lines(buf), want) .. " " .. dump(msgs))
      drop(buf)
    end)
  end

  -- ═══ M21: whole-document edits of a server of the code view that change the blank rows between cells ═══
  -- (--whole-doc takes a blank row off the runs between cells and adds one above cell 4: refused whole, the save goes on;
  -- --whole-doc-keep keeps every blank row: applied, as M14 and M10 show)
  local SAVED10 = { c1 = "x=1\ny = x + 1", m2 = "# notes", c3 = "z = y * 2\nif z:\n  print(y)", c4 = "%matplotlib inline\nw=y + 1" }
  local REFUSED = "^jupynvim: an edit changed rows outside the code cells %(cells? [%d, ]+%); it was not applied$"
  for _, how in ipairs(HOW) do
    for _, a in ipairs({
      { "fake: edit", "a code action that carries its edit" },
      { "fake: resolve", "a code action resolved first" },
      { "fake: command", "a code action that is a command (workspace/applyEdit)" },
    }) do
      section(("[%s mode] M21 %s, whole-document edit that changes blank rows"):format(how, a[1]), function()
        with_fake("text", { "--whole-doc" }, function(name, log)
          local P = ("[%s mode] M21 %s: "):format(how, a[1])
          local buf, path, rows0, R = open10(name, how)
          set_cursor(buf, R.c3.start, 0)
          local msgs, restore = capture()
          reset_errors()
          vim.lsp.buf.code_action({ apply = true, filter = function(act) return act.title == a[1] end })
          vim.wait(1200)
          restore()
          local w = warns_of(msgs)
          chk(P .. a[2] .. ": every row is as it was", eq(get_lines(buf), rows0), diff_rows(get_lines(buf), rows0))
          chk(P .. "one WARN: an edit changed rows outside the code cells; it was not applied", #w == 1 and w[1]:find(REFUSED) ~= nil, dump(msgs))
          saved10(P, path, SAVED10)
          drop(buf)
        end)
      end)
    end
    section(("[%s mode] M21 applyEdit documentChanges, whole-document edit that changes blank rows"):format(how), function()
      with_fake("text", { "--whole-doc" }, function(name)
        local P = ("[%s mode] M21 applyEdit dc: "):format(how)
        local buf, _, rows0 = open10(name, how)
        local c = client_of(buf, name)
        local msgs, restore = capture()
        c:exec_cmd({ title = "fake.applydc", command = "fake.applydc", arguments = { vim.uri_from_bufnr(buf), 0 } }, { bufnr = buf })
        vim.wait(1200)
        restore()
        local w = warns_of(msgs)
        chk(P .. "every row is as it was and one WARN", eq(get_lines(buf), rows0) and #w == 1 and w[1]:find(REFUSED) ~= nil,
            diff_rows(get_lines(buf), rows0) .. " " .. dump(msgs))
        drop(buf)
      end)
    end)
    section(("[%s mode] M21 applyEdit changes, whole-document edit that changes blank rows"):format(how), function()
      with_fake("text", { "--whole-doc" }, function(name)
        local P = ("[%s mode] M21 applyEdit changes: "):format(how)
        local buf, _, rows0 = open10(name, how)
        local c = client_of(buf, name)
        local msgs, restore = capture()
        c:exec_cmd({ title = "fake.apply", command = "fake.apply", arguments = { vim.uri_from_bufnr(buf), 0 } }, { bufnr = buf })
        vim.wait(1200)
        restore()
        local w = warns_of(msgs)
        chk(P .. "every row is as it was and one WARN", eq(get_lines(buf), rows0) and #w == 1 and w[1]:find(REFUSED) ~= nil,
            diff_rows(get_lines(buf), rows0) .. " " .. dump(msgs))
        drop(buf)
      end)
    end)
    section(("[%s mode] M21 willSaveWaitUntil, whole-document edit that changes blank rows"):format(how), function()
      with_fake("text", { "--whole-doc", "--willsave" }, function(name, log)
        local P = ("[%s mode] M21 willSaveWaitUntil: "):format(how)
        local buf, path, rows0, R = open10(name, how)
        set_cursor(buf, R.c1.start, 0)
        local msgs, restore = capture()
        reset_errors()
        local okw, errw = pcall(vim.cmd, "write")
        vim.wait(600)
        restore()
        local w = warns_of(msgs)
        chk(P .. "the server was asked once", count(log, "textDocument/willSaveWaitUntil") == 1)
        chk(P .. ":w succeeds: the save goes on", okw and not refusal(), tostring(errw) .. " " .. vim.v.errmsg)
        chk(P .. "every row is as it was and one WARN", eq(get_lines(buf), rows0) and #w == 1 and w[1]:find(REFUSED) ~= nil,
            diff_rows(get_lines(buf), rows0) .. " " .. dump(msgs))
        local nbj = read_json(path)
        local got = {}
        for id in pairs(SAVED10) do got[id] = source_of(nbj, id) end
        chk(P .. "the file read back holds the rows as they were, in 4 cells", #nbj.cells == 4 and eq(got, SAVED10), dump(got))
        drop(buf)
      end)
    end)
  end
  -- M21b a server's whole-document edit made on the code it holds, after the notebook drew rows it never saw (a cell was
  -- run: its output rows changed, the code did not, so the server's text is the one it was given at the open): the edit
  -- is moved onto the rows now and applied, the output rows are as they are now (--whole-doc-keep keeps every blank row,
  -- as a rename of pylsp does). Without that step the edit would replace the new output rows with the old blank rows
  -- and be refused (D29)
  local LAG = {
    { "rename", "pylsp's rename (one edit that replaces the whole document)" },
    { "fake: edit", "a code action that carries its edit" },
    { "fake: resolve", "a code action resolved first" },
    { "applyEdit changes", "workspace/applyEdit as changes" },
    { "applyEdit documentChanges", "workspace/applyEdit as documentChanges" },
    { "willSaveWaitUntil", "willSaveWaitUntil on :w" },
  }
  for _, how in ipairs(HOW) do
    for _, a in ipairs(LAG) do
      section(("[%s mode] M21b %s after outputs arrived"):format(how, a[1]), function()
        with_fake("text", { "--whole-doc", "--whole-doc-keep", "--willsave" }, function(name, log)
          local P = ("[%s mode] M21b %s: "):format(how, a[1])
          local buf, _, rows0, R = open10(name, how)
          local c = client_of(buf, name)
          -- the cell is run: new output rows (more rows than the ones the server's text has blank for)
          O.arrive_now(buf, 1, "line a\nline b\nline c\nline d\n")
          local rows1, R1 = get_lines(buf), cell_rows(buf)
          chk(P .. "the outputs arrived (the notebook has more rows than the server's text)", #rows1 > #rows0, ("%d rows, %d before"):format(#rows1, #rows0))
          local want
          if a[1] == "rename" then
            want = reword(rows1, "y", "y2")
          else
            want = vim.deepcopy(rows1)
            want[R1.c1.start + 1] = "x = 1"
            want[R1.c3.start + 3] = "    print(y)"
            want[R1.c4.start + 2] = "w = y + 1"
          end
          local msgs, restore = capture()
          reset_errors()
          if a[1] == "rename" then
            set_cursor(buf, R1.c1.start + 1, 0)
            vim.lsp.buf.rename("y2")
          elseif a[1] == "fake: edit" or a[1] == "fake: resolve" then
            set_cursor(buf, R1.c3.start, 0)
            vim.lsp.buf.code_action({ apply = true, filter = function(act) return act.title == a[1] end })
          elseif a[1] == "applyEdit changes" then
            c:exec_cmd({ title = "fake.apply", command = "fake.apply", arguments = { vim.uri_from_bufnr(buf), 0 } }, { bufnr = buf })
          elseif a[1] == "applyEdit documentChanges" then
            c:exec_cmd({ title = "fake.applydc", command = "fake.applydc", arguments = { vim.uri_from_bufnr(buf), 0 } }, { bufnr = buf })
          else
            set_cursor(buf, R1.c1.start, 0)
            pcall(vim.cmd, "write")
          end
          local landed = poll_for(function() return eq(get_lines(buf), want) end, 6000)
          vim.wait(300)
          restore()
          chk(P .. a[2] .. ": applied on the rows now, every output row is as the cell's run left it", landed, diff_rows(get_lines(buf), want))
          chk(P .. "no WARN", #warns_of(msgs) == 0, dump(msgs))
          drop(buf)
        end)
      end)
    end
  end
  -- M21c the same arrival of output rows with --whole-doc (no keep): the edits change the blank rows between cells. The exact
  -- step moves them onto the rows now, and D29 then judges the moved hunks: a blank row of the server's text that the edit
  -- takes away stands for a row that is not editable code, so every one is refused whole with one WARN, every row as it is
  -- now (the output rows as the run left them), and the save goes on
  local LAGW = {
    { "fake: edit", "a code action that carries its edit" },
    { "fake: resolve", "a code action resolved first" },
    { "applyEdit changes", "workspace/applyEdit as changes" },
    { "applyEdit documentChanges", "workspace/applyEdit as documentChanges" },
    { "willSaveWaitUntil", "willSaveWaitUntil on :w" },
  }
  for _, how in ipairs(HOW) do
    for _, a in ipairs(LAGW) do
      section(("[%s mode] M21c %s after outputs arrived"):format(how, a[1]), function()
        with_fake("text", { "--whole-doc", "--willsave" }, function(name, log)
          local P = ("[%s mode] M21c %s: "):format(how, a[1])
          local buf, path, rows0 = open10(name, how)
          local c = client_of(buf, name)
          O.arrive_now(buf, 1, "line a\nline b\nline c\nline d\n")
          local rows1, R1 = get_lines(buf), cell_rows(buf)
          chk(P .. "the outputs arrived (the notebook has more rows than the server's text)", #rows1 > #rows0, ("%d rows, %d before"):format(#rows1, #rows0))
          local msgs, restore = capture()
          reset_errors()
          local okw, errw = true, nil
          if a[1] == "fake: edit" or a[1] == "fake: resolve" then
            set_cursor(buf, R1.c3.start, 0)
            vim.lsp.buf.code_action({ apply = true, filter = function(act) return act.title == a[1] end })
          elseif a[1] == "applyEdit changes" then
            c:exec_cmd({ title = "fake.apply", command = "fake.apply", arguments = { vim.uri_from_bufnr(buf), 0 } }, { bufnr = buf })
          elseif a[1] == "applyEdit documentChanges" then
            c:exec_cmd({ title = "fake.applydc", command = "fake.applydc", arguments = { vim.uri_from_bufnr(buf), 0 } }, { bufnr = buf })
          else
            set_cursor(buf, R1.c1.start, 0)
            okw, errw = pcall(vim.cmd, "write")
          end
          local seen = poll_for(function() return #warns_of(msgs) >= 1 end, 6000)
          vim.wait(400)
          restore()
          local w = warns_of(msgs)
          chk(P .. a[2] .. ": one WARN, an edit changed rows outside the code cells; it was not applied", seen and #w == 1 and w[1]:find(REFUSED) ~= nil, dump(msgs))
          chk(P .. "every row is as it is now, the output rows as the run left them", eq(get_lines(buf), rows1), diff_rows(get_lines(buf), rows1))
          if a[1] == "willSaveWaitUntil" then
            chk(P .. "the server was asked once", count(log, "textDocument/willSaveWaitUntil") == 1)
            chk(P .. ":w succeeds: the save goes on", okw and not refusal(), tostring(errw) .. " " .. vim.v.errmsg)
            local nbj = read_json(path)
            local got = {}
            for id in pairs(SAVED10) do got[id] = source_of(nbj, id) end
            chk(P .. "the file read back holds the rows as they were, in 4 cells", #nbj.cells == 4 and eq(got, SAVED10), dump(got))
          end
          drop(buf)
        end)
      end)
    end
  end
end

-- ═══ B9: budget ═════════════════════════════════════════════════════════════
io.write("-- B9 budget\n")
section("B9 budget", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "abcdefghij", "klmnopqrst" })
  local one = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 1 } }, newText = "a" } }
  local wrapped = vim.lsp.util.apply_text_edits
  local N = 10000
  budgeted("B9 the wrap adds, per apply_text_edits call on a buffer that is no notebook (10,000 one-edit applies)", 0.005, function()
    for _ = 1, 500 do wrapped(one, buf, "utf-16"); ORIG_APPLY(one, buf, "utf-16") end
    local tw, to = {}, {}
    local hr = vim.uv.hrtime
    -- the two functions alternate, so a change of the host's speed moves both
    for i = 1, N do
      local t0 = hr()
      wrapped(one, buf, "utf-16")
      local t1 = hr()
      ORIG_APPLY(one, buf, "utf-16")
      local t2 = hr()
      tw[i], to[i] = (t1 - t0) / 1e6, (t2 - t1) / 1e6
    end
    local mw, mo = median(tw), median(to)
    io.write(("    wrapped %.5f ms, Neovim's own %.5f ms (median of %d)\n"):format(mw, mo, N))
    return mw - mo
  end)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

-- ═══ B13: the wrap on a notebook of 100 cells and 2,000 rows ═════════════════
io.write("-- B13 budget\n")
section("B13 budget", function()
  local CVm = require("jupynvim.lsp.codeview")
  local ED = require("jupynvim.lsp.edits")
  local cells = {}
  for i = 1, 100 do
    local src = {}
    for r = 1, 20 do src[r] = ("a%d_%d = %d"):format(i, r, r) .. ((i * 20 + r) % 50 == 0 and " + foo" or "") end
    cells[i] = { "code", table.concat(src, "\n"), id = "b" .. i }
  end
  local buf = edit(write_nb(cells))
  vim.cmd("buffer " .. buf)
  CM.enter_edit(buf)
  local lay = CVm.layout(buf)
  chk("B13 the notebook has 100 cells and 2,000 source rows", #lay.cells == 100 and #lay.rows >= 2000 and #get_lines(buf) >= 2000,
      ("%d cells, %d code view rows, %d rows"):format(#lay.cells, #lay.rows, #get_lines(buf)))
  local wrapped = vim.lsp.util.apply_text_edits
  local hr = vim.uv.hrtime
  -- 50 edits, each inside one cell: row 3 of every other cell, its first character written as it is
  local function fast_edits()
    local out = {}
    for k = 1, 50 do
      local row = (k * 2 - 2) * 21 + 3
      local ch = get_lines(buf)[row + 1]:sub(1, 1)
      out[k] = { range = { start = { line = row, character = 0 }, ["end"] = { line = row, character = 1 } }, newText = ch }
    end
    return out
  end
  budgeted("B13 the wrap adds, to an apply of 50 edits each inside one cell (fast path, the layout current, as after a text sync)", 0.3, function()
    for _ = 1, 30 do wrapped(fast_edits(), buf, "utf-16"); ORIG_APPLY(fast_edits(), buf, "utf-16") end
    local tw, to = {}, {}
    for i = 1, 300 do
      local a, b = fast_edits(), fast_edits()
      CVm.layout(buf)
      local t0 = hr()
      wrapped(a, buf, "utf-16")
      local t1 = hr()
      CVm.layout(buf)
      local t2 = hr()
      ORIG_APPLY(b, buf, "utf-16")
      local t3 = hr()
      tw[i], to[i] = (t1 - t0) / 1e6, (t3 - t2) / 1e6
    end
    local mw, mo = median(tw), median(to)
    io.write(("    wrapped %.5f ms, Neovim's own %.5f ms (median of 300)\n"):format(mw, mo))
    return mw - mo
  end)
  -- the same with the layout stale (the first edit after a keystroke): the layout is built inside the wrap
  do
    local tw, to = {}, {}
    for i = 1, 100 do
      local a, b = fast_edits(), fast_edits()
      local t0 = hr()
      wrapped(a, buf, "utf-16")
      local t1 = hr()
      ORIG_APPLY(b, buf, "utf-16")
      local t2 = hr()
      tw[i], to[i] = (t1 - t0) / 1e6, (t2 - t1) / 1e6
    end
    io.write(("    information: with the layout stale the wrap adds %.5f ms (wrapped %.5f ms, Neovim's own %.5f ms, median of 100)\n")
      :format(median(tw) - median(to), median(tw), median(to)))
  end
  -- one whole-document edit (the code view with `foo` and `bar` swapped on 40 rows): classified, applied to a scratch
  -- buffer, diffed and written back
  local function whole(from, to)
    local rows = vim.deepcopy(CVm.text_lines(buf))
    for i, l in ipairs(rows) do rows[i] = l:gsub("%f[%w_]" .. from .. "%f[^%w_]", to) end
    return { { range = { start = { line = 0, character = 0 }, ["end"] = { line = #rows, character = 0 } }, newText = table.concat(rows, "\n") .. "\n" } }
  end
  local flip = true
  budgeted("B13 one whole-document edit (40 rows changed) on 2,000 rows, slow path, through the wrap", 15, function()
    for _ = 1, 5 do
      wrapped(whole(flip and "foo" or "bar", flip and "bar" or "foo"), buf, "utf-16")
      flip = not flip
    end
    local tw = {}
    for i = 1, 60 do
      local e = whole(flip and "foo" or "bar", flip and "bar" or "foo")
      CVm.layout(buf)
      local t0 = hr()
      wrapped(e, buf, "utf-16")
      tw[i] = (hr() - t0) / 1e6
      flip = not flip
    end
    local rows_ok = false
    for _, l in ipairs(get_lines(buf)) do if l:find("%f[%w_]foo%f[^%w_]") or l:find("%f[%w_]bar%f[^%w_]") then rows_ok = true; break end end
    io.write(("    median %.3f ms (of 60), the rows hold the word: %s\n"):format(median(tw), tostring(rows_ok)))
    return median(tw)
  end)
  CM.enter_command(buf)
  drop(buf)
end)

-- ═══ B25: the work of a text-mode server's formatting on 100 cells and 2,000 rows (T26) ═══════════════════
io.write("-- B25 budget\n")
section("B25 budget", function()
  local CVm = require("jupynvim.lsp.codeview")
  local ED = require("jupynvim.lsp.edits")
  local HK = require("jupynvim.lsp.savehooks")
  local cells = {}
  for i = 1, 100 do
    local src = {}
    for r = 1, 20 do src[r] = ("a%d_%d = %d"):format(i, r, r) .. ((i * 20 + r) % 50 == 0 and " + foo" or "") end
    cells[i] = { "code", table.concat(src, "\n"), id = "b" .. i }
  end
  local buf = edit(write_nb(cells))
  vim.cmd("buffer " .. buf)
  CM.enter_edit(buf)
  local hr = vim.uv.hrtime
  local v0 = HK.view(buf)
  chk("B25 the notebook has 100 cells and 2,000 source rows, and its marked view one row per row", v0 ~= nil and #v0.lay.cells == 100
      and #v0.rows >= 2000 and #v0.rows == #get_lines(buf), ("%d rows"):format(v0 and #v0.rows or -1))
  -- the server's answer: ONE edit that replaces the whole document, with row 4 of every other cell (50 cells) changed
  local function answer(v)
    local rows = vim.deepcopy(v.rows)
    for k = 1, 50 do
      local row = (k * 2 - 2) * 21 + 4
      rows[row] = rows[row] .. " + 0"
    end
    return { { range = { start = { line = 0, character = 0 }, ["end"] = { line = #rows, character = 0 } },
               newText = table.concat(rows, "\n") .. "\n" } }
  end
  local n_edits
  budgeted("B25 the marked view, the answer applied to a scratch buffer and the answer placed on the cells (one whole-document "
      .. "answer that changes 50 of 100 cells)", 5, function()
    local tot = {}
    for i = 1, 35 do
      local t0 = hr()
      local v = HK.view(buf)
      local t1 = hr()
      local edits = answer(v)
      local t2 = hr()
      local rows1 = ED.applied_to(v.rows, edits, "utf-16", vim.lsp.util.apply_text_edits)
      local t3 = hr()
      local res = HK.result_edits(buf, v, rows1, nil)
      local t4 = hr()
      n_edits = res and #res
      tot[i] = ((t1 - t0) + (t3 - t2) + (t4 - t3)) / 1e6
    end
    table.remove(tot, 1)
    table.remove(tot, 1)
    table.remove(tot, 1)
    io.write(("    median %.3f ms of 32 (the edits: %s)\n"):format(median(vim.deepcopy(tot)), tostring(n_edits)))
    return median(tot)
  end)
  chk("B25 the answer was placed as 50 edits, one per changed cell", n_edits == 50, tostring(n_edits))
  -- D29's check on B13's whole-document edit (40 rows changed on 2,000 rows)
  local lay = CVm.layout(buf)
  local rows = vim.deepcopy(CVm.text_lines(buf))
  local changed = 0
  for i, l in ipairs(rows) do
    if l:find("%f[%w_]foo%f[^%w_]") then rows[i] = l:gsub("%f[%w_]foo%f[^%w_]", "bar"); changed = changed + 1 end
  end
  local hunks = ED.hunks(lay.rows, rows)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, #lay.rows, false)
  local refusing = ED._outside(lay, hunks, ED._cell_of(buf, lay, lines))
  chk("B25 the strict check meets B13's edit: hunks to look at, none outside the code cells", #hunks >= 40 and refusing == nil,
      dump({ #hunks, changed, refusing }))
  budgeted("B25 D29's strict check of the hunks adds, to one whole-document edit (40 rows changed) on 2,000 rows", 0.1, function()
    local tt = {}
    for i = 1, 33 do
      local t0 = hr()
      local cell_of = ED._cell_of(buf, lay, lines)
      ED._outside(lay, hunks, cell_of)
      tt[i] = (hr() - t0) / 1e6
    end
    table.remove(tt, 1)
    table.remove(tt, 1)
    table.remove(tt, 1)
    return median(tt)
  end)
  CM.enter_command(buf)
  drop(buf)
end)

-- ═══ B26: the exact step (ED.by_hunks, lsp/edits.lua) on a whole-document edit made on the rows a server held (T26) ═══
io.write("-- B26 budget\n")
section("B26 budget", function()
  local CVm = require("jupynvim.lsp.codeview")
  local ED = require("jupynvim.lsp.edits")
  local BR = require("jupynvim.lsp.bridge")
  local cells = {}
  for i = 1, 100 do
    local src = {}
    for r = 1, 20 do src[r] = ("a%d_%d = %d"):format(i, r, r) .. ((i * 20 + r) % 50 == 0 and " + foo" or "") end
    cells[i] = { "code", table.concat(src, "\n"), id = "b" .. i }
  end
  local buf = edit(write_nb(cells))
  vim.cmd("buffer " .. buf)
  CM.enter_edit(buf)
  -- the code view as the server holds it, then a cell is run: 40 output rows the server never saw
  local held = CVm.layout(buf)
  local n0 = #get_lines(buf)
  local lines = {}
  for i = 1, 40 do lines[i] = "out row " .. i end
  dofile(ROOT .. "/tests/lib/lsp/outputs.lua").arrive_now(buf, 1, table.concat(lines, "\n") .. "\n")
  chk("B26 the notebook has 100 cells, 2,000 source rows, and 40 output rows the held layout lacks", #held.cells == 100 and #held.rows >= 2000
      and #get_lines(buf) >= n0 + 40, ("%d cells, %d held rows, %d rows now, %d before"):format(#held.cells, #held.rows, #get_lines(buf), n0))
  -- pylsp's rename: one edit that replaces the whole held document, `foo` written `bar` on 40 rows
  local rows = vim.deepcopy(held.rows)
  local changed = 0
  for i, l in ipairs(rows) do
    if l:find("%f[%w_]foo%f[^%w_]") then rows[i] = l:gsub("%f[%w_]foo%f[^%w_]", "bar"); changed = changed + 1 end
  end
  local function fresh()
    return { { range = { start = { line = 0, character = 0 }, ["end"] = { line = #rows, character = 0 } },
               newText = table.concat(rows, "\n") .. "\n" } }
  end
  local one = fresh()
  BR._exact_list(one, held, "utf-16")
  local whole_rows = true
  for _, e in ipairs(one) do
    local s, f = e.range.start, e.range["end"]
    if s.character ~= 0 or f.character ~= 0 or e.newText:sub(-1) ~= "\n" and e.newText ~= "" then whole_rows = false end
  end
  chk("B26 the edit was written as what it changes: 40 edits of whole rows, none over the output rows", changed == 40 and #one == 40 and whole_rows
      and #ED.hunks(held.rows, rows) == 40, ("%d changed rows, %d edits"):format(changed, #one))
  local hr = vim.uv.hrtime
  budgeted("B26 the exact step on one whole-document rename edit (40 rows changed on 2,000, 40 output rows drawn since)", 5, function()
    local tt = {}
    for i = 1, 33 do
      local list = fresh()
      local t0 = hr()
      BR._exact_list(list, held, "utf-16")
      tt[i] = (hr() - t0) / 1e6
    end
    table.remove(tt, 1)
    table.remove(tt, 1)
    table.remove(tt, 1)
    io.write(("    median %.3f ms of 30\n"):format(median(vim.deepcopy(tt))))
    return median(tt)
  end)
  CM.enter_command(buf)
  drop(buf)
end)

-- ═══ R: real servers from command mode ══════════════════════════════════════
io.write("-- R real servers\n")
section("R real servers", function()
  local ENV = vim.env.JUPYNVIM_TEST_LSP_ENV
  if not ENV or ENV == "" then
    io.write("  SKIP real servers (ty, ruff, pylsp): JUPYNVIM_TEST_LSP_ENV is not set\n")
    return
  end
  local S = dofile(ROOT .. "/tests/lib/lsp/servers.lua")
  local have = S.available(ENV)
  local real_n = 0

  -- the servers `names` enabled in a private project folder (pyproject.toml, the kernel's .venv), the working
  -- directory there; `fn(run)` runs; the servers are stopped and the directory is restored afterwards
  local function with_real(names, fn)
    real_n = real_n + 1
    local children0 = {}
    for _, pid in ipairs(vim.api.nvim_get_proc_children(vim.uv.os_getpid())) do children0[pid] = true end
    local run = ("%s/real%d"):format(tmp, real_n)
    vim.fn.mkdir(run .. "/home", "p")
    local home0 = vim.env.HOME
    vim.env.HOME = run .. "/home"
    for _, n in ipairs(names) do S.prepare_env(ENV, n) end
    vim.uv.fs_symlink(ENV .. "/pykernel", run .. "/.venv")
    local f = io.open(run .. "/pyproject.toml", "w")
    f:write('[project]\nname = "p"\nversion = "0"\n')
    f:close()
    vim.cmd.cd(vim.fn.fnameescape(run))
    for _, n in ipairs(names) do
      vim.lsp.config(n, S.config(n, ENV, run))
      vim.lsp.enable(n)
    end
    local ok, err = pcall(fn, run)
    for _, n in ipairs(names) do
      vim.lsp.enable(n, false)
      for _, cl in ipairs(vim.lsp.get_clients({ name = n })) do cl:stop(true) end
    end
    vim.wait(3000, function() return #vim.lsp.get_clients() == 0 end, 20)
    -- a server that is busy (julials indexing its symbols) never answers shutdown and outlives this Neovim: every process this
    -- section started under Neovim (the plugin's backend stays for the next section) is stopped by pid
    for _, pid in ipairs(vim.api.nvim_get_proc_children(vim.uv.os_getpid())) do
      local info = vim.api.nvim_get_proc(pid)
      if not children0[pid] and info and info.name ~= "jupynvim-core" then pcall(vim.uv.kill, pid, "sigkill") end
    end
    vim.cmd.cd(vim.fn.fnameescape(ROOT))
    vim.env.HOME = home0
    if not ok then error(err, 0) end
  end

  -- a notebook of `cells` in `run`, open in command mode, with every client of `names` initialized
  local function open_real(run, names, cells)
    local cs = {}
    for i, c in ipairs(cells) do
      local cc = { cell_type = c[1], id = c.id or ("c" .. i), metadata = vim.empty_dict(), source = c[2] }
      if c[1] == "code" then cc.execution_count = vim.NIL; cc.outputs = c.outputs or {} end
      cs[#cs + 1] = cc
    end
    local p = run .. "/nb.ipynb"
    local f = io.open(p, "w")
    f:write(vim.json.encode({ cells = cs, nbformat = 4, nbformat_minor = 5,
      metadata = { kernelspec = { display_name = "python", language = "python", name = "python3" },
                   language_info = { name = "python" } } }))
    f:close()
    local buf = edit(p)
    vim.cmd("buffer " .. buf)
    local clients = {}
    for _, n in ipairs(names) do
      wait_for(function() local c = client_of(buf, n); return c ~= nil and c.initialized end, 30000)
      clients[n] = client_of(buf, n)
    end
    return buf, clients, p
  end

  local function mode_of(c, buf) return c and c._jnv and c._jnv.bufs[buf] and c._jnv.bufs[buf].mode end

  local SRC_R = {
    { "code", "x = 1\ny = x + 1", id = "c1" },
    { "markdown", "# notes", id = "m2" },
    { "code", "z = y * 2\nprint(y)", id = "c3" },
  }

  -- a rename of y with the server `srv`: from command mode, or (edit_mode) from edit mode; the rows afterwards
  local function real_rename(srv, want_mode, label, edit_mode, cells, saved, arrive)
    local out_rows, before_rows
    with_real({ srv }, function(run)
      local buf, clients, path = open_real(run, { srv }, cells or SRC_R)
      local c = clients[srv]
      chk(label .. " the server is attached and holds the notebook in " .. want_mode .. " mode", c ~= nil and mode_of(c, buf) == want_mode,
          dump({ c and c.name, mode_of(c, buf) }))
      chk(label .. " the notebook is in cell command mode, not modifiable", CM.mode(buf) == "command" and vim.bo[buf].modifiable == false)
      if arrive then
        -- a cell is run after the server read the notebook: output rows the server never saw (the lag axis, M23)
        local n0 = #get_lines(buf)
        dofile(ROOT .. "/tests/lib/lsp/outputs.lua").arrive_now(buf, 1, "line a\nline b\nline c\nline d\n")
        chk(label .. " the outputs arrived (the notebook has more rows than the server's text)", #get_lines(buf) > n0, ("%d rows, %d before"):format(#get_lines(buf), n0))
      end
      if edit_mode then CM.enter_edit(buf) end
      local before = get_lines(buf)
      local want = reword(before, "y", "y2")
      set_cursor(buf, 1, 0)
      local st0 = state_of(buf)
      reset_errors()
      -- a server that has not read the notebook yet answers a rename with nothing: ask again until it has
      local landed = false
      for _ = 1, 12 do
        vim.lsp.buf.rename("y2")
        landed = poll_for(function()
          local got = get_lines(buf)
          for i, l in ipairs(before) do if l:find("%f[%w_]y%f[^%w_]") and got[i] ~= want[i] then return false end end
          return true
        end, 4000)
        if landed or refusal() then break end
      end
      before_rows, out_rows = before, get_lines(buf)
      chk(label .. " rename: every row that held the name holds the new name", landed, diff_rows(out_rows, want))
      chk(label .. " no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
      if not edit_mode then command_untouched(label, buf, st0) end
      local ok, err = pcall(vim.cmd, "write")
      local nbj = read_json(path)
      saved = saved or { c1 = "x = 1\ny2 = x + 1", c3 = "z = y2 * 2\nprint(y2)" }
      local got_saved = {}
      for id in pairs(saved) do got_saved[id] = source_of(nbj, id) end
      chk(label .. " :w writes the new name" .. (saved.m2 and " and keeps the markdown cell '# notes'" or ""), ok and eq(got_saved, saved),
          tostring(err) .. " " .. dump(got_saved))
      if edit_mode then CM.enter_command(buf) end
      drop(buf)
    end)
    return before_rows, out_rows
  end

  -- ty (notebook mode) and pyright (text mode, one edit per occurrence): the rows are exactly the reworded ones
  for _, spec in ipairs({ { "ty", "notebook" }, { "pyright", "text" } }) do
    local srv, want_mode = spec[1], spec[2]
    if not have[srv] then
      io.write(("  SKIP R %s rename: %s is not provisioned in %s\n"):format(srv, srv, ENV))
    else
      section("R " .. srv .. " rename", function()
        local before, rows = real_rename(srv, want_mode, "R " .. srv, false)
        chk("R " .. srv .. " the rows after the rename are the notebook's rows with every y written y2",
            rows ~= nil and eq(rows, reword(before, "y", "y2")), diff_rows(rows or {}, reword(before or {}, "y", "y2")))
      end)
    end
  end

  -- pylsp (text mode). Its rename is one edit that replaces the whole document with the code view it was shown,
  -- where the markdown and separator rows are blank: the edit must change the code rows only (F13). The notebook
  -- is the one of M9: an output, a markdown cell and a cell whose first row is a magic row; every row is exact,
  -- in command mode and in edit mode, and :w keeps the markdown cell.
  if not have.pylsp then
    io.write(("  SKIP R pylsp rename: pylsp is not provisioned in %s\n"):format(ENV))
  else
    local SAVED10 = { c1 = "x=1\ny2 = x + 1", m2 = "# notes", c3 = "z = y2 * 2\nif z:\n  print(y2)", c4 = "%matplotlib inline\nw=y2 + 1" }
    -- M23 the lag axis: pylsp's rename after a cell was run (output rows the server never saw). Its edit replaces the whole
    -- document with the rows it holds; it is written as what it changes (ED.by_hunks, lsp/edits.lua) and lands on the rows now
    section("M23 R pylsp rename after outputs arrived", function()
      for _, how in ipairs(HOW) do
        local label = ("M23 R pylsp after outputs arrived [%s mode]"):format(how)
        local before, rows = real_rename("pylsp", "text", label, how == "edit", NB10, SAVED10, true)
        chk(label .. " the rows after the rename are the notebook's rows with every y written y2, every other row exact",
            rows ~= nil and eq(rows, reword(before, "y", "y2")), diff_rows(rows or {}, reword(before or {}, "y", "y2")))
        if rows then
          -- (an output row is drawn indented)
          local seen = {}
          for _, l in ipairs(rows) do seen[vim.trim(l)] = true end
          chk(label .. " the output rows the run drew are there, the markdown row reads '# notes'",
              seen["line a"] and seen["line b"] and seen["line c"] and seen["line d"] and seen["# notes"], dump(rows))
        end
      end
    end)
    section("R pylsp rename", function()
      for _, how in ipairs(HOW) do
        local label = ("R pylsp [%s mode]"):format(how)
        local before, rows = real_rename("pylsp", "text", label, how == "edit", NB10, SAVED10)
        chk(label .. " the rows after the rename are the notebook's rows with every y written y2, every other row exact",
            rows ~= nil and eq(rows, reword(before, "y", "y2")), diff_rows(rows or {}, reword(before or {}, "y", "y2")))
        if rows then
          -- the markdown row, the separators, the output rows and the magic row
          chk(label .. " the markdown row reads '# notes', the magic row '%matplotlib inline', and the output rows are there",
              vim.tbl_contains(rows, "# notes") and vim.tbl_contains(rows, "%matplotlib inline") and vim.tbl_contains(rows, "  one")
              and vim.tbl_contains(rows, "  two"), dump(rows))
        end
      end
    end)
  end

  -- ruff, on a notebook that ty also holds: a code action with an edit, and its fix command
  if not have.ruff then
    io.write(("  SKIP R ruff code actions: ruff is not provisioned in %s\n"):format(ENV))
  else
    local SRC_RUFF = {
      { "code", "import os\nimport sys\nx = sys.argv", id = "c1" },
      { "markdown", "# notes", id = "m2" },
      { "code", "y = x\nprint(y)", id = "c3" },
    }
    local names = have.ty and { "ty", "ruff" } or { "ruff" }
    section("R ruff code action with an edit", function()
      with_real(names, function(run)
        local buf, clients = open_real(run, names, SRC_RUFF)
        local c = clients.ruff
        chk("R ruff the server is attached and holds the notebook in notebook mode", c ~= nil and mode_of(c, buf) == "notebook",
            dump(mode_of(c, buf)))
        local got = poll_for(function()
          for _, d in ipairs(vim.diagnostic.get(buf)) do if d.code == "F401" then return true end end
        end, 30000)
        chk("R ruff reports the unused import (F401) on the notebook's first row", got)
        local before = get_lines(buf)
        set_cursor(buf, 0, 7)  -- on the `os` of `import os`: the diagnostic's range
        local st0 = state_of(buf)
        reset_errors()
        -- (Neovim 0.11 passes the filter the action alone, 0.12 the client's id as well: the title says it is ruff's)
        vim.lsp.buf.code_action({ apply = true, filter = function(a)
          return a.title:find("Ruff", 1, true) ~= nil and a.title:find("Remove unused import", 1, true) ~= nil
        end })
        local want = vim.list_slice(before, 2, #before)
        local landed = poll_for(function() return eq(get_lines(buf), want) end, 15000)
        chk("R ruff code action with an edit (Remove unused import) from command mode: the row is gone and nothing else moved", landed,
            diff_rows(get_lines(buf), want))
        chk("R ruff no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
        command_untouched("R ruff code action", buf, st0)
        drop(buf)
      end)
    end)

    -- ruff announces codeAction resolveProvider: the action picked from the menu is sent back to codeAction/resolve
    -- first. A cell above prints while the menu is open (40 output rows): ruff must get the action as it made it (the
    -- rows of its answer and of the diagnostic a quickfix names, a `changes` map), never refuse it ("Ruff failed to
    -- handle a request from the editor"). Organize imports (I001, an action of the cell) and Remove unused import (F401,
    -- a quickfix that carries its diagnostic).
    local RESOLVE_CASES = {
      { what = "organize imports", pick = "[Oo]rganize",
        src = "import sys\nimport os\nprint(os.name, sys.argv)",
        -- (ruff's isort: the imports sorted, one blank row before the code)
        want = function(rows)
          for i, l in ipairs(rows) do
            if l == "import sys" then rows[i] = "import os"
            elseif l == "import os" then rows[i] = "import sys"; table.insert(rows, i + 1, ""); break end
          end
          return rows
        end },
      { what = "remove unused import (F401)", pick = "Remove unused import", code = "F401",
        src = "import sys\nimport os\nprint(os.name)",
        want = function(rows)
          for i, l in ipairs(rows) do
            if l == "import sys" then table.remove(rows, i); break end
          end
          return rows
        end },
    }
    local OUT40 = {}
    for i = 1, 40 do OUT40[i] = "out " .. i end
    OUT40 = table.concat(OUT40, "\n") .. "\n"
    for _, case in ipairs(RESOLVE_CASES) do
      for _, how in ipairs(HOW) do
        for _, variant in ipairs({ "arrive", "none" }) do
          local P = ("R ruff %s resolved after the menu [%s mode, %s] "):format(case.what, how,
              variant == "arrive" and "40 output rows drawn into c1 during the menu" or "control: no outputs")
          section(P, function()
            with_real({ "ruff" }, function(run)
              local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
              local buf, clients = open_real(run, { "ruff" }, {
                { "code", "x = 1\nprint(x)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
                { "markdown", "notes", id = "m2" },
                { "code", case.src, id = "c3" },
              })
              local c = clients.ruff
              chk(P .. "the server holds the notebook in notebook mode and resolves code actions (precondition)",
                  c ~= nil and mode_of(c, buf) == "notebook" and c:supports_method("codeAction/resolve"), dump(mode_of(c, buf)))
              vim.wait(800)
              O.arrive_now(buf, 1, "uno\n")
              vim.wait(800)
              if case.code then
                chk(P .. "ruff reports " .. case.code .. " on c3 (precondition)", poll_for(function()
                  for _, d in ipairs(vim.diagnostic.get(buf)) do if d.code == case.code then return true end end
                end, 30000))
              end
              local row
              for i, l in ipairs(get_lines(buf)) do if l == "import sys" then row = i - 1 end end
              -- (on the `sys` of `import sys`: the range of F401's diagnostic)
              set_cursor(buf, row, 8)
              if how == "edit" then
                CM.enter_edit(buf)
                set_cursor(buf, row, 8)
              end
              local msgs, notify = {}, vim.notify
              vim.notify = function(m, lvl) msgs[#msgs + 1] = { tostring(m), lvl or vim.log.levels.INFO } end
              -- every codeAction/resolve sent, with the error it was answered with
              local resolves, req = {}, c.request
              c.request = function(self, m, p, h, b)
                if m == "codeAction/resolve" and type(h) == "function" then
                  local rec = {}
                  resolves[#resolves + 1] = rec
                  local h0 = h
                  h = function(err, ...)
                    rec.done, rec.err = true, err
                    return h0(err, ...)
                  end
                end
                return req(self, m, p, h, b)
              end
              local st = { shown = false }
              local sel = vim.ui.select
              vim.ui.select = function(items, _, on_choice)
                st.shown = true
                st.titles = vim.tbl_map(function(it) return it.action.title end, items)
                for _, it in ipairs(items) do
                  if it.action.title:find(case.pick) then st.chosen = it; break end
                end
                vim.defer_fn(function() st.picked = true; on_choice(st.chosen) end, 1000)
              end
              vim.lsp.buf.code_action()
              poll_for(function() return st.shown end, 8000)
              local r0 = #get_lines(buf)
              if variant == "arrive" then
                vim.wait(300)
                O.arrive_now(buf, 1, OUT40)
              end
              local mid = get_lines(buf)
              poll_for(function() return st.picked end, 4000)
              poll_for(function() return resolves[1] ~= nil and resolves[1].done end, 8000)
              vim.wait(800)
              vim.ui.select = sel
              c.request = req
              vim.notify = notify
              chk(P .. "the menu holds the action and the outputs added their rows (precondition)", st.chosen ~= nil
                  and (variant == "none" or #mid > r0 + 30), dump({ st.titles, #mid, r0 }))
              chk(P .. "the action was sent to codeAction/resolve and ruff answered it with no error", #resolves == 1
                  and resolves[1].done and resolves[1].err == nil, dump(resolves))
              local errs = {}
              for _, m in ipairs(msgs) do
                if m[2] >= vim.log.levels.WARN then errs[#errs + 1] = m[1] end
              end
              chk(P .. "no warning or error message", #errs == 0, dump(errs))
              local want = case.want(vim.deepcopy(mid))
              chk(P .. "the edit is applied to c3 where it is now and every other row is as it is now", eq(get_lines(buf), want),
                  diff_rows(get_lines(buf), want))
              if how == "edit" then CM.enter_command(buf) end
              drop(buf)
            end)
          end)
        end
      end
    end

    section("R ruff fix command", function()
      with_real({ "ruff" }, function(run)
        local buf, clients = open_real(run, { "ruff" }, SRC_RUFF)
        local c = clients.ruff
        poll_for(function()
          for _, d in ipairs(vim.diagnostic.get(buf)) do if d.code == "F401" then return true end end
        end, 30000)
        local before = get_lines(buf)
        local st0 = state_of(buf)
        reset_errors()
        local aw = vim.lsp.util.apply_workspace_edit
        local applied = 0
        vim.lsp.util.apply_workspace_edit = function(...) applied = applied + 1; return aw(...) end
        -- the command ruff's documentation gives for a user command: the notebook's uri and its version
        c:exec_cmd({ title = "Ruff: Fix all auto-fixable problems", command = "ruff.applyAutofix",
          arguments = { { uri = vim.uri_from_bufnr(buf), version = vim.lsp.util.buf_versions[buf] } } }, { bufnr = buf })
        local landed = poll_for(function() return get_lines(buf)[1] ~= "import os" end, 15000)
        vim.wait(300)
        vim.lsp.util.apply_workspace_edit = aw
        local rows = get_lines(buf)
        chk("R ruff fix command (ruff.applyAutofix) sends workspace/applyEdit and it applies from command mode: the unused import is gone",
            landed and applied == 1 and not vim.tbl_contains(rows, "import os") and vim.tbl_contains(rows, "import sys")
            and vim.tbl_contains(rows, "x = sys.argv") and vim.tbl_contains(rows, "y = x") and vim.tbl_contains(rows, "print(y)"),
            dump({ applied, rows }))
        chk("R ruff fix command: no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
        command_untouched("R ruff fix command", buf, st0)
        drop(buf)
      end)
    end)

    -- ruff's Fix all on cells that mix imports and line magics (notebook mode): ruff is sent each cell's own text, the
    -- magic rows included, and answers one edit per cell over the rows around them; it is applied as ruff made it
    local SRC_RUFF_MAGIC = {
      { "code", "import os\nimport matplotlib.pyplot as plt\n%matplotlib inline\nimport re\nplt.plot([1])", id = "c1" },
      { "markdown", "# notes", id = "m2" },
      { "code", "import os\n%load_ext autoreload\n%autoreload 2\nimport sys\nimport re\nprint(sys.argv)", id = "c3" },
    }
    for _, how in ipairs(HOW) do
      for _, way in ipairs({ "ruff.applyAutofix", "notebook.source.fixAll" }) do
        section(("R ruff fix all over magic rows, %s [%s mode]"):format(way, how), function()
          with_real({ "ruff" }, function(run)
            local P = ("R ruff fix all over magic rows, %s [%s mode] "):format(way, how)
            local buf, clients, path = open_real(run, { "ruff" }, SRC_RUFF_MAGIC)
            local c = clients.ruff
            local uri = vim.uri_from_bufnr(buf)
            chk(P .. "the server holds the notebook in notebook mode", c ~= nil and mode_of(c, buf) == "notebook", dump(mode_of(c, buf)))
            poll_for(function()
              local n = 0
              for _, d in ipairs(vim.diagnostic.get(buf)) do if d.code == "F401" then n = n + 1 end end
              return n >= 4
            end, 30000)
            if how == "edit" then CM.enter_edit(buf) end
            local before = get_lines(buf)
            local st0 = state_of(buf)
            reset_errors()
            local msgs, notify = {}, vim.notify
            vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
            local aw = vim.lsp.util.apply_workspace_edit
            local seen = {}
            vim.lsp.util.apply_workspace_edit = function(we, ...)
              seen[#seen + 1] = vim.deepcopy(we)
              return aw(we, ...)
            end
            if way == "ruff.applyAutofix" then
              c:exec_cmd({ title = "Ruff: Fix all auto-fixable problems", command = "ruff.applyAutofix",
                arguments = { { uri = uri, version = vim.lsp.util.buf_versions[buf] } } }, { bufnr = buf })
            else
              -- the code action ruff offers for the whole notebook, asked from a row of c1
              set_cursor(buf, 1, 0)
              vim.lsp.buf.code_action({ apply = true, context = { only = { "notebook.source.fixAll" } } })
            end
            local landed = poll_for(function() return not eq(get_lines(buf), before) end, 15000)
            vim.wait(300)
            vim.lsp.util.apply_workspace_edit = aw
            vim.notify = notify
            local rows = get_lines(buf)
            -- ruff's own result: the edits it made for the notebook, applied as they are to a plain buffer of the rows before
            local list = {}
            local we = seen[1] or {}
            vim.list_extend(list, (we.changes or {})[uri] or {})
            for _, ch in ipairs(we.documentChanges or {}) do
              if ch.textDocument and ch.textDocument.uri == uri then vim.list_extend(list, ch.edits or {}) end
            end
            local sb = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_buf_set_lines(sb, 0, -1, false, before)
            vim.lsp.util.apply_text_edits(list, sb, c.offset_encoding)
            local want = vim.api.nvim_buf_get_lines(sb, 0, -1, false)
            vim.api.nvim_buf_delete(sb, { force = true })
            local function n_of(row)
              local k = 0
              for _, l in ipairs(rows) do if l == row then k = k + 1 end end
              return k
            end
            chk(P .. "ruff's fix reaches Neovim as one workspace edit of the notebook", landed and #seen == 1 and #list >= 1,
                dump({ #seen, list }))
            chk(P .. "the rows are ruff's own result exactly (its edits applied as it made them)", eq(rows, want), diff_rows(rows, want))
            chk(P .. "the unused imports are gone and each magic row is there once",
                n_of("import os") == 0 and n_of("import re") == 0 and n_of("%matplotlib inline") == 1 and n_of("%load_ext autoreload") == 1
                and n_of("%autoreload 2") == 1 and n_of("import matplotlib.pyplot as plt") == 1 and n_of("import sys") == 1,
                dump(rows))
            chk(P .. "the markdown row and the separators are as they were", n_of("# notes") == 1 and n_of(NB.CELL_SEP) == 2, dump(rows))
            chk(P .. "no warning", #msgs == 0, dump(msgs))
            chk(P .. "no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
            if how == "command" then command_untouched(P, buf, st0) end
            -- :w writes each cell's rows
            local ok, err = pcall(vim.cmd, "write")
            local nbj = read_json(path)
            local got, exp = {}, {}
            local parts, cur = {}, {}
            for _, l in ipairs(want) do
              if l == NB.CELL_SEP then
                parts[#parts + 1] = cur
                cur = {}
              else
                cur[#cur + 1] = l
              end
            end
            parts[#parts + 1] = cur
            for i, cdef in ipairs(SRC_RUFF_MAGIC) do
              got[cdef.id] = source_of(nbj, cdef.id)
              exp[cdef.id] = table.concat(parts[i] or {}, "\n")
            end
            chk(P .. ":w writes ruff's result: each magic row once, the markdown cell as it was", ok and eq(got, exp),
                tostring(err) .. " " .. dump(got) .. " want " .. dump(exp))
            drop(buf)
          end)
        end)
      end
    end
  end

  -- pyright (text mode): a completion's auto-import accepted in c3 of a notebook whose first cell is markdown:
  -- the import lands in the first code cell, the markdown cell is as it was
  if not have.pyright then
    io.write(("  SKIP R pyright auto-import: pyright is not provisioned in %s\n"):format(ENV))
  else
    for _, how in ipairs(HOW) do
      section(("R pyright auto-import [%s mode]"):format(how), function()
        with_real({ "pyright" }, function(run)
          local P = ("R pyright auto-import [%s mode] "):format(how)
          local buf, clients, path = open_real(run, { "pyright" }, {
            { "markdown", "# title", id = "m1" },
            { "code", "x = 1", id = "c2" },
            { "code", "y = defaultdic", id = "c3" },
          })
          local c = clients.pyright
          chk(P .. "the server is attached and holds the notebook in text mode", c ~= nil and mode_of(c, buf) == "text", dump(mode_of(c, buf)))
          if how == "edit" then CM.enter_edit(buf) end
          local rows0 = get_lines(buf)
          local R = cell_rows(buf)
          set_cursor(buf, R.c3.start, #"y = defaultdic")
          -- the item whose import is the edit: asked until the server has read the notebook
          local item
          poll_for(function()
            local res = c:request_sync("textDocument/completion", vim.lsp.util.make_position_params(0, c.offset_encoding), 8000, buf)
            for _, it in ipairs(res and res.result and (res.result.items or res.result) or {}) do
              if it.label == "DefaultDict" and (it.additionalTextEdits or it.data) then item = it; return true end
            end
          end, 30000)
          if not item then
            local res = c:request_sync("textDocument/completion", vim.lsp.util.make_position_params(0, c.offset_encoding), 8000, buf)
            local its = res and res.result and (res.result.items or res.result) or {}
            local labels = {}
            for i = 1, math.min(#its, 8) do labels[i] = its[i].label end
            io.write("    pyright answered " .. #its .. " items: " .. dump(labels) .. " err " .. dump(res and res.err) .. " row " ..
              dump(get_lines(buf)[R.c3.start + 1]) .. "\n")
          end
          chk(P .. "pyright offers `DefaultDict` (typing) with an auto-import", item ~= nil)
          if item then
            local edits = item.additionalTextEdits
            if not edits then
              local rr = c:request_sync("completionItem/resolve", item, 8000, buf)
              edits = rr and rr.result and rr.result.additionalTextEdits
            end
            chk(P .. "the item carries its import as additionalTextEdits", type(edits) == "table" and #edits >= 1, dump(edits))
            if edits then
              io.write("    pyright's edit: " .. dump(edits) .. "\n")
              reset_errors()
              vim.lsp.util.apply_text_edits(edits, buf, c.offset_encoding)
              local rows = get_lines(buf)
              chk(P .. "the markdown first cell is as it was (row 0 reads '# title')", rows[R.m1.start + 1] == "# title", dump(rows))
              local imp
              for i, l in ipairs(rows) do if l:find("from typing import DefaultDict", 1, true) then imp = i - 1 end end
              local after = cell_rows(buf)
              chk(P .. "the import is in the first code cell (c2), as its first row", imp ~= nil and imp >= after.c2.start and imp < after.c2.stop
                  and imp == after.c2.start, tostring(imp) .. " " .. dump(rows))
              local want_rest = true
              for _, id in ipairs({ "c3" }) do
                local r = after[id]
                if get_lines(buf)[r.start + 1] ~= "y = defaultdic" then want_rest = false end
              end
              chk(P .. "c3's row is as it was and the import is in no other cell", want_rest)
              chk(P .. "no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
              reset_errors()
              local ok, err = pcall(vim.cmd, "write")
              local nbj = read_json(path)
              chk(P .. ":w keeps the markdown cell as '# title' and writes the import in c2",
                  ok and source_of(nbj, "m1") == "# title" and (source_of(nbj, "c2") or ""):find("from typing import DefaultDict", 1, true) == 1,
                  tostring(err) .. " " .. dump({ source_of(nbj, "m1"), source_of(nbj, "c2") }))
            end
          end
          if how == "edit" then CM.enter_command(buf) end
          drop(buf)
        end)
      end)
    end
  end

  -- the R languageserver (text mode, the code view as <notebook>.ipynb.R): vim.lsp.buf.format() restyles the whole
  -- document (styler, from the system library); on a notebook with an output and a markdown cell the code rows are
  -- formatted, the others are as they were
  if not have.r_language_server then
    io.write(("  SKIP R r_language_server format: the R language server is not provisioned in %s\n"):format(ENV))
  else
    local R_CELLS = {
      { "code", "x<-1\ny<-x+1", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\ntwo\n" } } },
      { "markdown", "# notes", id = "m2" },
      { "code", "z<-y*2\nprint(z)", id = "c3" },
    }
    for _, how in ipairs(HOW) do
      section(("R r_language_server format [%s mode]"):format(how), function()
        with_real({ "r_language_server" }, function(run)
          local P = ("R r_language_server format [%s mode] "):format(how)
          local cs = {}
          for i, c in ipairs(R_CELLS) do
            local cc = { cell_type = c[1], id = c.id, metadata = vim.empty_dict(), source = c[2] }
            if c[1] == "code" then cc.execution_count = vim.NIL; cc.outputs = c.outputs or {} end
            cs[#cs + 1] = cc
          end
          local path = run .. "/nb.ipynb"
          local f = io.open(path, "w")
          f:write(vim.json.encode({ cells = cs, nbformat = 4, nbformat_minor = 5,
            metadata = { kernelspec = { name = "ir", display_name = "R", language = "R" },
                         language_info = { name = "R", file_extension = ".r" } } }))
          f:close()
          local buf = edit(path)
          vim.cmd("buffer " .. buf)
          wait_for(function() local c = client_of(buf, "r_language_server"); return c ~= nil and c.initialized end, 60000)
          local c = client_of(buf, "r_language_server")
          chk(P .. "the server is attached to the R notebook", c ~= nil)
          if c then
            if how == "edit" then CM.enter_edit(buf) end
            local rows0 = get_lines(buf)
            local R = cell_rows(buf)
            local want = vim.deepcopy(rows0)
            want[R.c1.start + 1] = "x <- 1"
            want[R.c1.start + 2] = "y <- x + 1"
            want[R.c3.start + 1] = "z <- y * 2"
            local st0 = state_of(buf)
            set_cursor(buf, R.c1.start, 0)
            reset_errors()
            -- a server that has not read the notebook yet answers with no edit: ask again until it has
            local landed = false
            for _ = 1, 12 do
              vim.lsp.buf.format({ timeout_ms = 20000 })
              landed = poll_for(function() return eq(get_lines(buf), want) end, 5000)
              if landed then break end
            end
            chk(P .. "vim.lsp.buf.format() restyles the code rows (styler) and no other row changes", landed, diff_rows(get_lines(buf), want))
            local rows = get_lines(buf)
            chk(P .. "the markdown row reads '# notes', the output rows are there, the row count is as it was",
                rows[R.m2.start + 1] == "# notes" and vim.tbl_contains(rows, "  one") and vim.tbl_contains(rows, "  two") and #rows == #rows0,
                dump(rows))
            chk(P .. "no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
            if how == "command" then command_untouched(P, buf, st0) end
            reset_errors()
            local ok, err = pcall(vim.cmd, "write")
            local nbj = read_json(path)
            chk(P .. ":w writes the styled code, keeps the markdown cell '# notes' and all 3 cells",
                ok and #nbj.cells == 3 and source_of(nbj, "m2") == "# notes" and source_of(nbj, "c1") == "x <- 1\ny <- x + 1"
                and source_of(nbj, "c3") == "z <- y * 2\nprint(z)", tostring(err) .. " " .. dump({ source_of(nbj, "m2"), source_of(nbj, "c1"), source_of(nbj, "c3") }))
            if how == "edit" then CM.enter_command(buf) end
          end
          drop(buf)
        end)
      end)
    end
  end

  -- ═══ M22 (T26): the real formatters, through the format document ═══
  -- Each case asserts first that the client that answers is the notebook's bridged client under its config name, in
  -- text mode. Neovim sends tabSize 4 (shiftwidth 4, expandtab).
  do
    local function nb22(run, cells, kind)
      local cs = {}
      for i, c in ipairs(cells) do
        local cc = { cell_type = c[1], id = "c" .. i, metadata = vim.empty_dict(), source = c[2] }
        if c[1] == "code" then cc.execution_count = vim.NIL; cc.outputs = c.outputs or {} end
        cs[#cs + 1] = cc
      end
      local meta
      if kind == "r" then
        meta = { kernelspec = { name = "ir", display_name = "R", language = "R" }, language_info = { name = "R", file_extension = ".r" } }
      elseif kind == "julia" then
        meta = { kernelspec = { display_name = "Julia 1.12", language = "julia", name = "julia-1.12" },
                 language_info = { name = "julia", file_extension = ".jl" } }
      else
        meta = { kernelspec = { display_name = "python", language = "python", name = "python3" }, language_info = { name = "python" } }
      end
      local p = run .. "/nb.ipynb"
      local f = io.open(p, "w")
      f:write(vim.json.encode({ cells = cs, nbformat = 4, nbformat_minor = 5, metadata = meta }))
      f:close()
      return p
    end

    -- `rows0` with the rows of each cell in `want` written in place of its source rows
    local function with22(rows0, R, want)
      local ids = {}
      for id in pairs(R) do ids[#ids + 1] = id end
      table.sort(ids, function(a, b) return R[a].start < R[b].start end)
      local out, pos = {}, 0
      for _, id in ipairs(ids) do
        local c = R[id]
        for r = pos + 1, c.start do out[#out + 1] = rows0[r] end
        if want[id] then
          for _, l in ipairs(want[id]) do out[#out + 1] = l end
        else
          for r = c.start + 1, c.stop do out[#out + 1] = rows0[r] end
        end
        pos = c.stop
      end
      for r = pos + 1, #rows0 do out[#out + 1] = rows0[r] end
      return out
    end

    -- format with `srv` (the server's own ask-again loop: a server that has not read the notebook yet answers nothing),
    -- until the rows are `want`; true when they are, and the rows
    local function format22(buf, want, opts)
      local landed = false
      for _ = 1, 14 do
        vim.lsp.buf.format(vim.tbl_extend("force", { timeout_ms = 20000 }, opts or {}))
        landed = poll_for(function() return eq(get_lines(buf), want) end, 4000)
        if landed then break end
      end
      return landed
    end

    local function cases22(srv, kind, label, cells, want, both_modes, mkrange)
      for _, how in ipairs(both_modes and HOW or { "edit" }) do
        section(("M22 %s [%s mode]"):format(label, how), function()
          with_real({ srv }, function(run)
            local P = ("M22 %s [%s mode] "):format(label, how)
            local path = nb22(run, cells, kind)
            local buf = edit(path)
            vim.cmd("buffer " .. buf)
            wait_for(function() local c = client_of(buf, srv); return c ~= nil and c.initialized end, 60000)
            local c = client_of(buf, srv)
            chk(P .. "the answering client is the notebook's bridged client of config " .. srv .. ", in text mode",
                c ~= nil and c.name == srv and mode_of(c, buf) == "text", dump({ c and c.name, mode_of(c, buf) }))
            if srv == "pylsp" then
              local r = vim.system({ ENV .. "/py/bin/python", "-c", "import pylsp_black" }, { text = true }):wait()
              chk(P .. "python-lsp-black is installed in the server's environment", r.code == 0, tostring(r.stderr))
            end
            if srv == "julials" then
              wait_for(function() return c ~= nil and c:supports_method("textDocument/formatting", buf) end, 60000)
              chk(P .. "julials has registered formatting", c ~= nil and c:supports_method("textDocument/formatting", buf))
            end
            if how == "edit" then CM.enter_edit(buf) end
            vim.bo[buf].shiftwidth = 4
            vim.bo[buf].expandtab = true
            local rows0 = get_lines(buf)
            local R = cell_rows(buf)
            local st0 = state_of(buf)
            set_cursor(buf, 0, 0)
            reset_errors()
            local msgs, notify = {}, vim.notify
            vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
            local w = with22(rows0, R, want)
            local landed = format22(buf, w)
            vim.notify = notify
            chk(P .. "every code row is formatted in its own cell, every other row is as it was", landed, diff_rows(get_lines(buf), w))
            local warns = {}
            for _, m in ipairs(msgs) do if m[2] == vim.log.levels.WARN then warns[#warns + 1] = m[1] end end
            chk(P .. "no WARN", #warns == 0, dump(msgs))
            chk(P .. "no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
            if how == "command" then command_untouched(P, buf, st0) end
            local ok, err = pcall(vim.cmd, "write")
            local nbj = read_json(path)
            local got, exp = {}, {}
            for i, d in ipairs(cells) do
              got["c" .. i] = source_of(nbj, "c" .. i)
              exp["c" .. i] = want["c" .. i] and table.concat(want["c" .. i], "\n") or d[2]
            end
            chk(P .. ":w writes the formatted code and every other cell as it was", ok and #nbj.cells == #cells and eq(got, exp),
                tostring(err) .. " " .. dump(got) .. " want " .. dump(exp))
            if mkrange then mkrange(P, buf, rows0, R, how) end
            if how == "edit" then CM.enter_command(buf) end
            drop(buf)
          end)
        end)
      end
    end

    -- the R languageserver (styler) on R S5
    local R_S5 = {
      { "markdown", "# Title" }, { "code", "x<-1\nz<-c(1,2)" }, { "markdown", "## Part two\nsecond row\nthird row" },
      { "code", "y<-2\nf<-function(a){a+1}" }, { "markdown", "end" },
    }
    local R_S5_WANT = { c2 = { "x <- 1", "z <- c(1, 2)" }, c4 = { "y <- 2", "f <- function(a) {", "    a + 1", "}" } }
    if not have.r_language_server then
      io.write(("  SKIP M22 R: the R language server is not provisioned in %s\n"):format(ENV))
    else
      cases22("r_language_server", "r", "R languageserver with styler, S5", R_S5, R_S5_WANT, true)
      -- a range over c2's last row and c4's first row
      for _, how in ipairs(HOW) do
        section(("M22 R languageserver with styler, a range over two cells [%s mode]"):format(how), function()
          with_real({ "r_language_server" }, function(run)
            local P = ("M22 R range [%s mode] "):format(how)
            local path = nb22(run, R_S5, "r")
            local buf = edit(path)
            vim.cmd("buffer " .. buf)
            wait_for(function() local c = client_of(buf, "r_language_server"); return c ~= nil and c.initialized end, 60000)
            local c = client_of(buf, "r_language_server")
            chk(P .. "the answering client is the notebook's bridged client of config r_language_server, in text mode",
                c ~= nil and c.name == "r_language_server" and mode_of(c, buf) == "text", dump({ c and c.name, mode_of(c, buf) }))
            if how == "edit" then CM.enter_edit(buf) end
            vim.bo[buf].shiftwidth = 4
            vim.bo[buf].expandtab = true
            local rows0 = get_lines(buf)
            local R = cell_rows(buf)
            set_cursor(buf, 0, 0)
            local want = with22(rows0, R, { c2 = { "x<-1", "z <- c(1, 2)" }, c4 = { "y <- 2", "f<-function(a){a+1}" } })
            local msgs, notify = {}, vim.notify
            vim.notify = function(m, lvl) msgs[#msgs + 1] = { m, lvl } end
            local landed = format22(buf, want, { range = { start = { R.c2.stop, 0 }, ["end"] = { R.c4.start + 1, #rows0[R.c4.start + 1] } } })
            vim.notify = notify
            chk(P .. "the rows of the range are formatted in their own cells (c2's last row, c4's first row), the rest is as it was",
                landed, diff_rows(get_lines(buf), want))
            local warns = {}
            for _, m in ipairs(msgs) do if m[2] == vim.log.levels.WARN then warns[#warns + 1] = m[1] end end
            chk(P .. "no WARN", #warns == 0, dump(msgs))
            if how == "edit" then CM.enter_command(buf) end
            drop(buf)
          end)
        end)
      end
    end

    -- pylsp with python-lsp-black on S5, S1, C3
    if not have.pylsp then
      io.write(("  SKIP M22 pylsp: pylsp is not provisioned in %s\n"):format(ENV))
    else
      local PY = {
        S5 = { { { "markdown", "# Title" }, { "code", "x=1" }, { "markdown", "## Part two" }, { "code", "y=2" } },
               { c2 = { "x = 1" }, c4 = { "y = 2" } } },
        S1 = { { { "markdown", "# Title" }, { "code", "x = 1  \ny=2" }, { "markdown", "## Part two" }, { "code", "def f( a ):\n  return a" } },
               { c2 = { "x = 1", "y = 2" }, c4 = { "def f(a):", "    return a" } } },
        C3 = { { { "code", "import os\nx=1" }, { "markdown", "## Part two\nsecond row\nthird row" }, { "code", "def f( a ):\n  return a" },
                 { "markdown", "end" } },
               { c1 = { "import os", "", "x = 1" }, c3 = { "def f(a):", "    return a" } } },
      }
      for _, shape in ipairs({ "S5", "S1", "C3" }) do
        cases22("pylsp", "python", "pylsp with python-lsp-black, " .. shape, PY[shape][1], PY[shape][2], true)
      end
    end

    -- julials on Julia S5: the no-regression control (today's path gives the same)
    if not have.julials then
      io.write(("  SKIP M22 julials: julials is not provisioned in %s\n"):format(ENV))
    else
      local JL = {
        { "markdown", "# Title" }, { "code", "x=1\nz=[1,2]" }, { "markdown", "## Part two" },
        { "code", "y=2\nfunction f(a)\nreturn a+1\nend" },
      }
      local JL_WANT = { c2 = { "x=1", "z=[1, 2]" }, c4 = { "y=2", "function f(a)", "    return a+1", "end" } }
      cases22("julials", "julia", "julials, Julia S5", JL, JL_WANT, false)
    end
  end
end)

pcall(function() vim.fn.delete(tmp, "rf") end)

if real_job then
  local res = real_job:wait()
  io.write("-- the real servers, run in a Neovim of their own\n")
  io.write(res.stdout or "")
  io.write(res.stderr or "")
  chk("the real-server cases (R, M22), run in a Neovim of their own, ended 0", res.code == 0, ("rc %s, signal %s"):format(res.code, res.signal))
end

if fails == 0 and #deferred > 0 then
  local f = assert(io.open(QUIET, "w"))
  f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred,
    table.concat(deferred, "; ")))
  f:close()
  io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
  vim.cmd("qa!")
elseif fails == 0 then
  io.write("\nALL EDIT CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nEDIT: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
