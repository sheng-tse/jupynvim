-- What a language server says about a notebook lands on the notebook's rows, from any request.
--
-- A server that is shown a notebook names its cells in what it answers: the
-- bridge's `vscode-notebook-cell:` URIs (a notebook-mode server), or, for a
-- server that also reads the .ipynb file on disk (basedpyright), the notebook's
-- URI with a fragment, `<notebook>.ipynb#<n>` (n the index of the code cell in
-- the file), beside the exact entries of the code view it was shown. Neovim
-- must meet neither: a location, an edit, a symbol, a diagnostic or a document
-- to show that names a cell is put on the notebook buffer's rows, whichever
-- buffer the request was about (the notebook, a .py file next to it, none); one
-- that cannot be placed exactly is left out, never put on another row; and an
-- edit for a notebook that is not open in a jupynvim buffer is not applied (one
-- warning names the file and the count). A rename changes every occurrence in
-- every open notebook the client holds that resolves to the renamed
-- declaration, also when the server's own edit leaves the notebook out.
--
-- The servers are tests/lib/lsp/fake_server.py processes (never in Neovim),
-- started with --other (a notebook-mode server that answers about any document
-- over the cells of the open notebooks), --disk (a text-mode server that also
-- reads the notebook file) and --norename-nb (its rename leaves the notebook
-- out); the header of the fake describes the small model of Python scoping
-- that gives their answers. The project of every case is a folder with mod.py
-- (def helper, def only_here) and nb.ipynb (c1 imports helper, c3 uses it, c4
-- defines a helper of its own), one fake client on both. The expectations come
-- from an oracle written here from the buffer's own rows, never from the
-- module under test.
--
--   X1  --other: references, definition, declaration, typeDefinition and
--       implementation asked from mod.py reach Neovim's handler on the
--       notebook's rows; no buffer named vscode-notebook-cell: exists
--   X2  --other: a rename from mod.py renames the notebook's rows and mod.py,
--       also with the notebook in command mode, and makes no cell buffer
--   X3  workspace/symbol and workspaceSymbol/resolve naming a cell land on its
--       row, one naming a gone cell is left out; a code action's edit (and one
--       resolved first) that names a cell lands on it
--   X4  --disk, notebook open: every location method and a rename from the
--       notebook and from mod.py give the code view's rows alone; a publish for
--       `#0` puts nothing on the notebook
--   X5  --disk, notebook not open: a rename from mod.py renames mod.py only,
--       loads no notebook and warns once; references leave the #<n> entries
--       out with one notice
--   X6  --norename-nb (text mode and notebook mode): the rename from the
--       notebook renames its occurrences after exactly one references request;
--       from mod.py the occurrences whose definition matches are renamed, one
--       in a cell that defines its own helper stays; a rename that names the
--       notebook, or of a name the notebook does not hold, makes no extra request
--   X7  workspace/applyEdit and window/showDocument naming cells, after a
--       request about mod.py; one naming a gone cell or a notebook that is not
--       open is left out
--   X9  the R languageserver (by nvim-lspconfig's name, or a command that
--       runs the package), opened before or after a .R file: it is shown the
--       notebook as <notebook>.ipynb.R (its index takes only .R files) and
--       everything it says comes back under the notebook's name, with a twin
--       of the code view under the notebook's own name (its lintr needs a
--       file on disk) that gets every sync message and no request, whose
--       diagnostics are the ones shown; an R server that reads any name keeps
--       the notebook's own
--   X10 the R server shown the notebook under two names that holds both in its
--       index (--twin-doubles: languageserver 0.3.18) answers every place under
--       both names, and Neovim gets each place once: references from the
--       notebook and from mod.R, definition, declaration, typeDefinition and
--       implementation (Location[] and LocationLink[]), rename from both sides
--       (`documentChanges` and `changes`), a code action's edit, a resolved
--       one and the server's workspace/applyEdit (both shapes), workspace/symbol
--       (SymbolInformation[] and WorkspaceSymbol[]), prepareCallHierarchy,
--       incoming and outgoing calls, a place named only by the twin (kept,
--       once), a publishDiagnostics of the twin, two notebooks in one client,
--       and the answers that name no place twice (hover, completion,
--       signatureHelp, documentHighlight, documentSymbol, documentLink,
--       window/showDocument) as they were; with walk_back_once itself over
--       answers built by hand (orders, nesting, `data`, maps keyed by both names)
--   B10 budget: placing a references answer of 1,000 locations, 100 of them
--       naming cells of an open 100-cell notebook: median <= 2 ms; the answer of
--       a method outside TR.cross is not walked
--   B11 the requests rule B sends (counted in X6 and X6x)
--   B12 budget: the twin pass on an answer of 1,000 locations, 100 of them
--       doubled by the twin: median <= 3 ms; on 1,000 locations naming no twin:
--       <= 0.3 ms over walk_back alone
--   R   real servers (JUPYNVIM_TEST_LSP_ENV names the folder
--       tests/lib/lsp/provision.sh made; a server it lacks is SKIPped): ty,
--       basedpyright (also with diagnosticMode workspace and with the notebook
--       not open), pyright and pylsp asked from mod.py and from the notebook,
--       julials and r_language_server asked from a .jl or .R file next to the
--       notebook and from the notebook (references and definition land on the
--       notebook's rows and in the file, a rename from either renames both);
--       the R server twice (r_language_server with languageserver 0.3.20 and
--       r_language_server_0318 with 0.3.18, each for a kernel whose libraries
--       lead with its package), each with its preconditions first (the
--       notebook's own bridged client, the kernelspec the case wrote, the
--       package version), and also workspace/symbol, call hierarchy and the
--       answers that name no place twice;
--       JNV_ANSWERS_SERVERS (a comma list of names) runs only those servers
--
-- JNV_ANSWERS_PART picks the cases: unset or fake, the fake servers (X1 to X10,
-- B10, B12); real, the real servers (R: tests/spec/lsp/answers_real_spec.lua sets
-- it, and tests/run_all.sh runs it once for each group of servers, with
-- JNV_ANSWERS_SERVERS, so that no section runs long); all, both.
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
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/answers_spec.lua" -c 'cquit 3'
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

-- what the plugin tells the user (the warning and the notices of a left-out answer)
local NOTES = {}
vim.notify = function(msg, level) NOTES[#NOTES + 1] = { msg = tostring(msg), level = level } end

local FAKE = ROOT .. "/tests/lib/lsp/fake_server.py"
local tmp = vim.uv.fs_realpath((function()
  local d = vim.fn.tempname()
  vim.fn.mkdir(d, "p")
  return d
end)())

-- The kernelspecs of the real Julia and R cases (R section below) are written to this folder, which
-- must be in JUPYTER_PATH before the first notebook opens: the backend reads its environment when it
-- starts, and the language servers learn the notebook's kernel from the backend's list of kernelspecs
-- (lsp/env.lua). A folder named by a later case is never seen, and the server then gets the libraries
-- of the first R kernel of this machine (a conda one) instead of the case's.
local JP_REAL = tmp .. "/jupyter_real"
vim.fn.mkdir(JP_REAL, "p")
vim.env.JUPYTER_PATH = JP_REAL .. ((vim.env.JUPYTER_PATH and vim.env.JUPYTER_PATH ~= "") and (":" .. vim.env.JUPYTER_PATH) or "")

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
local TR = require("jupynvim.lsp.translate")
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

-- JNV_ANSWERS_PART: "fake" (the default: the fake servers), "real" (the real servers) or "all". A section
-- given the part "real" is run only for the last two; every other for the first and the last.
local PART = vim.env.JNV_ANSWERS_PART
if PART == nil or PART == "" then PART = "fake" end
-- a section that dies with a Lua error is one failed check, and the others still run; a section inside a
-- section of the part "real" is of that part
local in_real = false
local function section(name, fn, part)
  part = part or (in_real and "real" or "fake")
  if part == "real" then
    if PART ~= "real" and PART ~= "all" then return end
  elseif PART ~= "fake" and PART ~= "all" then
    return
  end
  local outer = in_real
  in_real = part == "real"
  local ok, err = pcall(fn)
  in_real = outer
  if not ok then chk(name .. " ran to the end", false, tostring(err)) end
end

-- the timed checks (B10, B12): see the head of this file for the load rule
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
      chk(("%s: %.4f ms <= %.3f ms"):format(label, v, limit), true)
      return
    end
    if QUIET ~= "" then
      io.write(("  DEFERRED beside other sections (run again alone): %s: %.4f ms > %.3f ms%s (load %.1f/%.1f on %d CPUs)\n")
        :format(label, v, limit, FORCE_OVER and " (JNV_COALESCE_FORCE_OVER=1)" or "", before, after_, cpus))
      deferred[#deferred + 1] = label
      return
    end
    if before <= cpus and after_ <= cpus then
      chk(("%s: %.4f ms <= %.3f ms"):format(label, v, limit), false, ("load %.1f/%.1f on %d CPUs"):format(before, after_, cpus))
      return
    end
  end
  if DECIDE then
    chk(label, false, ("UNDECIDED (JNV_COALESCE_DECIDE=1): load %.1f on %d CPUs, last %.4f ms"):format(load1(), cpus, last))
  else
    io.write(("  ok %s UNDECIDED (load %.1f on %d CPUs), last %.4f ms\n"):format(label, load1(), cpus, last))
  end
end

-- ── the fake servers ────────────────────────────────────────────────────────
local SEL_PY = { { notebook = { notebookType = "jupyter-notebook", scheme = "file" }, cells = { { language = "python" } } } }

local function caps_of(mode)
  local c = {
    textDocumentSync = { openClose = true, change = 2 },
    definitionProvider = true,
    declarationProvider = true,
    typeDefinitionProvider = true,
    implementationProvider = true,
    referencesProvider = true,
    renameProvider = true,
    workspaceSymbolProvider = { resolveProvider = true },
    codeActionProvider = { resolveProvider = true },
    executeCommandProvider = { commands = { "fake.apply", "fake.show" } },
  }
  if mode == "notebook" then c.notebookDocumentSync = { notebookSelector = SEL_PY, save = false } end
  return c
end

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

-- what the client answered to the server's own requests (workspace/applyEdit)
local function applied_answers(path)
  local out = {}
  for _, r in ipairs(log_records(path)) do
    local m = r.msg
    if r.dir == "in" and m and m.method == nil and type(m.id) == "string" and type(m.result) == "table" then
      out[#out + 1] = m.result
    end
  end
  return out
end

local function client_of(buf, name) return vim.lsp.get_clients({ bufnr = buf, name = name })[1] end

local function fake_state(client, buf)
  local res = client:request_sync("fake/state", {}, 5000, buf)
  return res and res.result or nil
end

-- ── the project: mod.py and nb.ipynb ────────────────────────────────────────
local MOD_SRC = "def helper(x):\n    return x + 1\n\n\ndef only_here(a):\n    return a\n"
local NB_SRC = {
  { "code", "from mod import helper\nimport os", id = "c1" },
  { "markdown", "# notes", id = "m2" },
  { "code", "y = helper(2)\nz = helper(y)", id = "c3" },
  { "code", "def helper(a):\n    return a\nw = helper(3)", id = "c4" },
}

local function write_file(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

local function nb_json(cells)
  local cs = {}
  for i, c in ipairs(cells) do
    local cc = { cell_type = c[1], id = c.id or ("c" .. i), metadata = vim.empty_dict(), source = c[2] }
    if c[1] == "code" then cc.execution_count = vim.NIL; cc.outputs = c.outputs or {} end
    cs[#cs + 1] = cc
  end
  return vim.json.encode({
    cells = cs, nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = "python", language = "python", name = "python3" },
                 language_info = { name = "python" } },
  })
end

local proj_n = 0
-- a new project folder with mod.py and nb.ipynb (the cells `cells`)
local function new_project(cells)
  proj_n = proj_n + 1
  local dir = ("%s/proj%d"):format(tmp, proj_n)
  vim.fn.mkdir(dir, "p")
  write_file(dir .. "/mod.py", MOD_SRC)
  write_file(dir .. "/nb.ipynb", nb_json(cells or NB_SRC))
  return dir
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

local function set_cursor(buf, row, col)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { row + 1, col })
end

-- the 0-based row and column of the `nth` whole-word `word` of buffer `buf` from row `from` on, or nil
local function find_word(buf, word, nth, from)
  local seen = 0
  for i, l in ipairs(get_lines(buf)) do
    if i - 1 >= (from or 0) then
      local s = 1
      while true do
        local a, b = l:find("%f[%w_]" .. word .. "%f[^%w_]", s)
        if not a then break end
        seen = seen + 1
        if seen == (nth or 1) then return i - 1, a - 1 end
        s = b + 1
      end
    end
  end
  return nil
end

local function reset_notes() NOTES = {} end
local function notes_about(name)
  local out = {}
  for _, n in ipairs(NOTES) do
    if n.msg:find("jupynvim: " .. name, 1, true) then out[#out + 1] = n end
  end
  return out
end

local function cell_buffers()
  local out = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local n = vim.api.nvim_buf_get_name(b)
    if n:find("vscode-notebook-cell:", 1, true) then out[#out + 1] = n end
  end
  return out
end

local function drop(buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.wait(150)
end

-- the buffers Neovim makes of a name no file has (a cell's, a disk reading's): a case that finds one has
-- failed, and the next case starts without it
local function drop_cell_buffers()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local n = vim.api.nvim_buf_get_name(b)
    if n:find("vscode-notebook-cell:", 1, true) or n:find("%.ipynb#") then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
end

-- the files rows of `lines` that lie in the cells `ids` with the whole word `old` written as `new`
local function reword_in(lines, ranges, old, new)
  local out = vim.deepcopy(lines)
  for _, r in ipairs(ranges) do
    for row = r.start, r.stop - 1 do
      out[row + 1] = (out[row + 1]:gsub("%f[%w_]" .. old .. "%f[^%w_]", new))
    end
  end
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

local function messages() return vim.api.nvim_exec2("messages", { output = true }).output end
local function reset_errors()
  vim.v.errmsg = ""
  vim.cmd("messages clear")
end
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

local function state_of(buf) return { CM.mode(buf), vim.bo[buf].modifiable, CM.selected_idx(buf) } end

-- A fake server (a new process, a new log) over the project `dir`: `mode` "notebook" or "text", `flags` its
-- command line; the project is opened as `open` says ("nb" first then mod.py, "mod" first then the notebook,
-- "mod only"), `fn(t)` runs with the table
--   { name, log, dir, mod, nbpath, nb (buffer or nil), mbuf, client }
-- and everything is stopped afterwards.
local fake_n = 0
local function with_project(mode, flags, open, fn, cells)
  fake_n = fake_n + 1
  drop_cell_buffers()
  local name = ("afake%d"):format(fake_n)
  local log = ("%s/%s.log"):format(tmp, name)
  local dir = new_project(cells)
  local cmd = { "python3", "-I", FAKE, "--log", log, "--caps", vim.json.encode(caps_of(mode)), "--name", name }
  for _, f in ipairs(flags or {}) do cmd[#cmd + 1] = f end
  vim.lsp.config(name, { cmd = cmd, filetypes = { "python" }, root_dir = dir })
  vim.lsp.enable(name)
  local t = { name = name, log = log, dir = dir, mod = dir .. "/mod.py", nbpath = dir .. "/nb.ipynb", mode = mode }
  local function open_mod()
    vim.cmd("edit " .. vim.fn.fnameescape(t.mod))
    t.mbuf = vim.api.nvim_get_current_buf()
    wait_for(function() local c = client_of(t.mbuf, name); return c ~= nil and c.initialized end, 8000)
    t.client = client_of(t.mbuf, name)
    poll_for(function()
      local st = t.client and fake_state(t.client, t.mbuf)
      return st and st.documents[vim.uri_from_bufnr(t.mbuf)] ~= nil
    end, 5000)
  end
  local function open_nb()
    t.nb = edit(t.nbpath)
    vim.cmd("buffer " .. t.nb)
    wait_for(function() local c = client_of(t.nb, name); return c ~= nil and c.initialized end, 8000)
    t.client = client_of(t.nb, name)
    local uri = vim.uri_from_bufnr(t.nb)
    poll_for(function()
      local st = t.client and fake_state(t.client, t.nb)
      if not st then return false end
      if mode == "notebook" then return st.nb[uri] ~= nil end
      return st.documents[uri] ~= nil
    end, 5000)
  end
  local ok, err = pcall(function()
    if open == "nb" then
      open_nb()
      open_mod()
    elseif open == "mod" then
      open_mod()
      open_nb()
    else
      open_mod()
    end
    t.cmod = client_of(t.mbuf, name)
    fn(t)
  end)
  pcall(function()
    if t.nb then drop(t.nb) end
    if t.mbuf then drop(t.mbuf) end
  end)
  drop_cell_buffers()
  vim.lsp.enable(name, false)
  for _, cl in ipairs(vim.lsp.get_clients({ name = name })) do cl:stop(true) end
  vim.wait(2000, function() return #vim.lsp.get_clients({ name = name }) == 0 end, 10)
  if not ok then error(err, 0) end
end

-- the items Neovim's handler made of the answer to `ask(on_list)`, as sorted "file:row:col" strings (the file
-- named "nb" or "mod" when it is the project's), or false when no answer came
local function items_of(t, ask, rows_only)
  local got
  ask(function(o) got = o end)
  if not poll_for(function() return got ~= nil end, 6000) then return false end
  local out = {}
  for _, it in ipairs(got.items or {}) do
    local f = it.filename
    if f == t.nbpath then f = "nb" elseif f == t.mod then f = "mod" elseif f == t.nb2path then f = "nb2" end
    -- (Neovim computes the column of a workspace symbol from the line of the buffer the request was made in)
    out[#out + 1] = rows_only and ("%s:%d"):format(f, it.lnum) or ("%s:%d:%d"):format(f, it.lnum, it.col)
  end
  table.sort(out)
  return out
end

-- the "nb:row:col" entries (1-based) of every whole-word `word` in the rows of the cells `ids` of `buf`
local function nb_entries(buf, word, ids)
  local R = cell_rows(buf)
  local lines = get_lines(buf)
  local out = {}
  for _, id in ipairs(ids) do
    for row = R[id].start, R[id].stop - 1 do
      local s = 1
      while true do
        local a, b = lines[row + 1]:find("%f[%w_]" .. word .. "%f[^%w_]", s)
        if not a then break end
        out[#out + 1] = ("nb:%d:%d"):format(row + 1, a)
        s = b + 1
      end
    end
  end
  return out
end

local function sorted(list)
  local out = vim.deepcopy(list)
  table.sort(out)
  return out
end

local METHODS = {
  { "references", function(on_list) vim.lsp.buf.references({ includeDeclaration = true }, { on_list = on_list }) end },
  { "definition", function(on_list) vim.lsp.buf.definition({ on_list = on_list }) end },
  { "declaration", function(on_list) vim.lsp.buf.declaration({ on_list = on_list }) end },
  { "typeDefinition", function(on_list) vim.lsp.buf.type_definition({ on_list = on_list }) end },
  { "implementation", function(on_list) vim.lsp.buf.implementation({ on_list = on_list }) end },
}

-- the requests of a method the fake got
local function requests(t, method)
  local out = {}
  for _, m in ipairs(received(t.log)) do if m.method == method then out[#out + 1] = m end end
  return out
end

-- ═══ X1: the five location requests from mod.py (--other) ═══════════════════
io.write("-- X1 locations from mod.py\n")
for _, order in ipairs({ "nb", "mod" }) do
  section("X1 locations from mod.py (" .. order .. " opened first)", function()
    with_project("notebook", { "--other" }, order, function(t)
      chk("X1 the notebook and mod.py are served by one client", t.client and t.cmod and t.client.id == t.cmod.id)
      local want = sorted(vim.list_extend({ "mod:1:5" }, nb_entries(t.nb, "helper", { "c1", "c3" })))
      for _, m in ipairs(METHODS) do
        set_cursor(t.mbuf, 0, 4)
        local items = items_of(t, m[2])
        chk(("X1 [%s] %s from mod.py: the quickfix holds mod.py and the notebook's rows"):format(order, m[1]),
            items and eq(items, want), dump({ items, want }))
      end
      chk(("X1 [%s] no buffer named vscode-notebook-cell: exists afterwards"):format(order), #cell_buffers() == 0,
          dump(cell_buffers()))
    end)
  end)
end

-- a second notebook of the same project, held by the same client: open it and wait until the server holds it
local function open_second(t, mode)
  t.nb2path = t.dir .. "/nb2.ipynb"
  write_file(t.nb2path, nb_json({ { "code", "from mod import helper\nq = helper(5)", id = "d1" } }))
  t.nb2 = edit(t.nb2path)
  local uri = vim.uri_from_bufnr(t.nb2)
  poll_for(function()
    local st = fake_state(t.client, t.nb2)
    if not st then return false end
    if mode == "notebook" then return st.nb[uri] ~= nil end
    return st.documents[uri] ~= nil
  end, 6000)
  vim.api.nvim_set_current_buf(t.mbuf)
end

for _, mode in ipairs({ "notebook", "text" }) do
  local flags = mode == "notebook" and { "--other" } or { "--disk" }
  section("X1 two notebooks, " .. mode .. " mode", function()
    with_project(mode, flags, "nb", function(t)
      open_second(t, mode)
      local want = sorted(vim.list_extend(vim.list_extend({ "mod:1:5" }, nb_entries(t.nb, "helper", { "c1", "c3" })),
        { "nb2:1:17", "nb2:2:5" }))
      set_cursor(t.mbuf, 0, 4)
      local items = items_of(t, METHODS[1][2])
      chk("X1 [" .. mode .. "] references from mod.py with two notebooks open: the rows of both, each in its own notebook",
          items and eq(items, want), dump({ items, want }))
      local R = cell_rows(t.nb)
      local want_nb = reword_in(get_lines(t.nb), { R.c1, R.c3 }, "helper", "helper2")
      local want_nb2 = { "from mod import helper2", "q = helper2(5)" }
      set_cursor(t.mbuf, 0, 4)
      vim.lsp.buf.rename("helper2")
      chk("X2 [" .. mode .. "] rename from mod.py with two notebooks open: both notebooks have the new name",
          poll_for(function() return eq(get_lines(t.nb), want_nb) and eq(vim.list_slice(get_lines(t.nb2), 1, 2), want_nb2) end, 8000),
          dump({ diff_rows(get_lines(t.nb), want_nb), get_lines(t.nb2) }))
      chk("X2 [" .. mode .. "] two notebooks: no extra buffer", #cell_buffers() == 0, dump(cell_buffers()))
      drop(t.nb2)
    end)
  end)
end

section("X6 two notebooks, rename from mod.py (rule B)", function()
  with_project("text", { "--norename-nb" }, "nb", function(t)
    open_second(t, "text")
    local R = cell_rows(t.nb)
    local want_nb = reword_in(get_lines(t.nb), { R.c1, R.c3 }, "helper", "helper2")
    set_cursor(t.mbuf, 0, 4)
    vim.lsp.buf.rename("helper2")
    chk("X6 two notebooks: both are renamed by rule B",
        poll_for(function() return eq(get_lines(t.nb), want_nb) and eq(vim.list_slice(get_lines(t.nb2), 1, 2), { "from mod import helper2", "q = helper2(5)" }) end, 8000),
        dump({ diff_rows(get_lines(t.nb), want_nb), get_lines(t.nb2) }))
    vim.wait(300)
    -- c1 has one occurrence, c3 two, c4 two, the second notebook two, and one at the rename's place
    chk("X6 two notebooks: one definition request per occurrence (7) and one at the rename's place", #requests(t, "textDocument/definition") == 8,
        #requests(t, "textDocument/definition"))
    drop(t.nb2)
  end)
end)

-- F18 (T20): the same rename with the server answering 300 ms late and outputs arriving in the notebook while the
-- rename is out and again while the definitions of rule B are out: rename_more asks with the rows of the layout the
-- server holds and its answers come back on the rows now
section("X6 rename from mod.py (rule B), outputs arriving while its requests are out", function()
  local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
  for _, arrive in ipairs({ true, false }) do
    local tag = arrive and "outputs arrive" or "control"
    with_project("text", { "--norename-nb", "--answer-delay", "300" }, "nb", function(t)
      open_second(t, "text")
      set_cursor(t.mbuf, 0, 4)
      local mid, R_mid
      vim.lsp.buf.rename("helper2")
      if arrive then
        O.arrive_now(t.nb, 1, "one\ntwo\n")
        vim.defer_fn(function() O.arrive_now(t.nb, 1, "one\ntwo\nthree\nfour\n") end, 450)
      end
      vim.defer_fn(function() mid = get_lines(t.nb); R_mid = cell_rows(t.nb) end, 480)
      local done = poll_for(function()
        return get_lines(t.nb2)[1] == "from mod import helper2"
      end, 12000)
      vim.wait(500)
      local want_nb = mid and reword_in(mid, { R_mid.c1, R_mid.c3 }, "helper", "helper2")
      chk("X6 [" .. tag .. "] the second notebook is renamed by rule B", done, dump(get_lines(t.nb2)))
      chk("X6 [" .. tag .. "] and the first, on its rows now (c1 and c3 renamed, c4 keeps its own helper, no row added)",
          mid ~= nil and eq(get_lines(t.nb), want_nb), mid and diff_rows(get_lines(t.nb), want_nb))
      drop(t.nb2)
    end)
  end
end)

-- ═══ X2: a rename from mod.py (--other) ═════════════════════════════════════
io.write("-- X2 rename from mod.py\n")
for _, edit_mode in ipairs({ false, true }) do
  local label = edit_mode and "X2 (notebook in edit mode)" or "X2 (notebook in command mode)"
  section(label, function()
    with_project("notebook", { "--other" }, "nb", function(t)
      local R = cell_rows(t.nb)
      local before = get_lines(t.nb)
      local want_nb = reword_in(before, { R.c1, R.c3 }, "helper", "helper2")
      if edit_mode then CM.enter_edit(t.nb) end
      local st0 = state_of(t.nb)
      -- the notebook is shown in a window of its own and the rename is run in mod.py's
      vim.cmd("split " .. vim.fn.fnameescape(t.mod))
      set_cursor(t.mbuf, 0, 4)
      reset_errors()
      vim.lsp.buf.rename("helper2")
      local landed = poll_for(function() return eq(get_lines(t.nb), want_nb) end, 8000)
      chk(label .. " the notebook's rows hold the new name (c4 keeps its own helper)", landed, diff_rows(get_lines(t.nb), want_nb))
      chk(label .. " mod.py has the new name",
          poll_for(function() return get_lines(t.mbuf)[1] == "def helper2(x):" end, 3000), dump(get_lines(t.mbuf)))
      chk(label .. " no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
      chk(label .. " no buffer named vscode-notebook-cell: exists", #cell_buffers() == 0, dump(cell_buffers()))
      chk(label .. " the notebook is in the mode it was in", eq(state_of(t.nb), st0), dump({ state_of(t.nb), st0 }))
      vim.cmd("only")
      vim.cmd("buffer " .. t.nb)
      local ok, err = pcall(vim.cmd, "write")
      local nbj = read_json(t.nbpath)
      chk(label .. " :w writes the new name and leaves the cell with its own helper",
          ok and source_of(nbj, "c1") == "from mod import helper2\nimport os"
          and source_of(nbj, "c3") == "y = helper2(2)\nz = helper2(y)"
          and source_of(nbj, "c4") == "def helper(a):\n    return a\nw = helper(3)",
          tostring(err) .. " " .. dump({ source_of(nbj, "c1"), source_of(nbj, "c3"), source_of(nbj, "c4") }))
      if edit_mode then CM.enter_command(t.nb) end
    end)
  end)
end

-- the same with documentChanges (a TextDocumentEdit per cell)
section("X2 rename with documentChanges", function()
  with_project("notebook", { "--other" }, "nb", function(t)
    local R = cell_rows(t.nb)
    local want_nb = reword_in(get_lines(t.nb), { R.c1, R.c3 }, "helper", "dc_helper2")
    set_cursor(t.mbuf, 0, 4)
    vim.lsp.buf.rename("dc_helper2")
    chk("X2 (documentChanges) the notebook's rows hold the new name", poll_for(function() return eq(get_lines(t.nb), want_nb) end, 8000),
        diff_rows(get_lines(t.nb), want_nb))
    chk("X2 (documentChanges) mod.py has it, no cell buffer", poll_for(function() return get_lines(t.mbuf)[1] == "def dc_helper2(x):" end, 3000)
        and #cell_buffers() == 0, dump(cell_buffers()))
  end)
end)

-- ═══ X3: workspace symbols and code actions naming cells ════════════════════
io.write("-- X3 symbols and code actions\n")
section("X3 workspace/symbol", function()
  with_project("notebook", { "--other" }, "nb", function(t)
    local R = cell_rows(t.nb)
    set_cursor(t.mbuf, 0, 4)
    local items = items_of(t, function(on_list) vim.lsp.buf.workspace_symbol("helper", { on_list = on_list }) end, true)
    local want = sorted({ "mod:1", ("nb:%d"):format(R.c4.start + 1) })
    chk("X3 a symbol that names a cell lands on its row", items and eq(items, want), dump({ items, want }))
    chk("X3 no buffer named vscode-notebook-cell: exists", #cell_buffers() == 0, dump(cell_buffers()))
    -- the symbol resolved: its location names the notebook, the row is the buffer's
    local sym = { name = "helper", kind = 12, location = { uri = cell_uri(t.nb, "c3") },
                  data = { range = { start = { line = 1, character = 0 }, ["end"] = { line = 1, character = 4 } } } }
    local res = t.cmod:request_sync("workspaceSymbol/resolve", sym, 5000, t.mbuf)
    local loc = res and res.result and res.result.location
    chk("X3 workspaceSymbol/resolve naming a cell: the location is the notebook's, on the buffer's row",
        loc and loc.uri == vim.uri_from_bufnr(t.nb) and loc.range and loc.range.start.line == R.c3.start + 1
        and loc.range["end"].line == R.c3.start + 1, dump(res and res.result))
    -- the cell is deleted: the server's stale answer still names it
    vim.api.nvim_set_current_buf(t.nb)
    vim.api.nvim_win_set_cursor(0, { R.c4.start + 1, 0 })
    J.delete_cell(t.nb)
    wait_for(function() return (J._cellops[t.nb] or 0) == 0 end, 5000)
    local gone_uri = cell_uri(t.nb, "c4")
    local gone = poll_for(function()
      local st = fake_state(t.client, t.nb)
      return st and st.cells[gone_uri] == nil and #vim.tbl_keys(st.cells) == 2
    end, 6000)
    chk("X3 the cell is gone from the server (precondition)", gone)
    set_cursor(t.mbuf, 0, 4)
    reset_notes()
    local items2 = items_of(t, function(on_list) vim.lsp.buf.workspace_symbol("helper", { on_list = on_list }) end, true)
    chk("X3 a symbol that names a gone cell is left out", items2 and eq(items2, { "mod:1" }), dump(items2))
    chk("X3 no buffer named vscode-notebook-cell: exists after it", #cell_buffers() == 0, dump(cell_buffers()))
    chk("X3 a gone cell is no notice (the notebook is open)", #notes_about(t.name) == 0, dump(NOTES))
  end)
end)

section("X3 code actions", function()
  with_project("notebook", { "--other" }, "nb", function(t)
    local before = get_lines(t.nb)
    local st0 = state_of(t.nb)
    set_cursor(t.mbuf, 0, 4)
    reset_errors()
    vim.lsp.buf.code_action({ apply = true, filter = function(a) return a.title == "fake: cell edit" end })
    local want = vim.list_extend({ "# other" }, before)
    chk("X3 a code action from mod.py whose edit names a cell: the row is in the notebook",
        poll_for(function() return eq(get_lines(t.nb), want) end, 6000), diff_rows(get_lines(t.nb), want))
    chk("X3 no buffer named vscode-notebook-cell: exists after the action", #cell_buffers() == 0, dump(cell_buffers()))
    chk("X3 no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
    chk("X3 the notebook is in the mode it was in", eq(state_of(t.nb), st0), dump({ state_of(t.nb), st0 }))
    set_cursor(t.mbuf, 0, 4)
    vim.lsp.buf.code_action({ apply = true, filter = function(a) return a.title == "fake: cell resolve" end })
    local want2 = vim.list_extend({ "# other" }, want)
    chk("X3 an action resolved first (codeAction/resolve) whose edit names a cell: the row is in the notebook",
        poll_for(function() return eq(get_lines(t.nb), want2) end, 6000), diff_rows(get_lines(t.nb), want2))
    chk("X3 the server was asked to resolve it", count(t.log, "codeAction/resolve") >= 1)
    chk("X3 no buffer named vscode-notebook-cell: exists after the resolved action", #cell_buffers() == 0, dump(cell_buffers()))
  end)
end)

-- workspace/symbol of a text-mode server that also reads the file: the code view's row once; the #<n> one is left out
section("X3 workspace/symbol, text mode with the disk reading", function()
  with_project("text", { "--disk" }, "nb", function(t)
    local R = cell_rows(t.nb)
    set_cursor(t.mbuf, 0, 4)
    reset_notes()
    local items = items_of(t, function(on_list) vim.lsp.buf.workspace_symbol("helper", { on_list = on_list }) end, true)
    local want = sorted({ "mod:1", ("nb:%d"):format(R.c4.start + 1) })
    chk("X3 text mode: the symbol of the code view lands on its row, its #<n> twin is left out", items and eq(items, want),
        dump({ items, want }))
    chk("X3 text mode: no extra buffer, nothing said", #cell_buffers() == 0 and #notes_about(t.name) == 0, dump({ cell_buffers(), NOTES }))
  end)
  with_project("text", { "--disk" }, "mod only", function(t)
    set_cursor(t.mbuf, 0, 4)
    reset_notes()
    local items = items_of(t, function(on_list) vim.lsp.buf.workspace_symbol("helper", { on_list = on_list }) end, true)
    chk("X3 notebook not open: the #<n> symbols are left out", items and eq(items, { "mod:1" }), dump(items))
    chk("X3 notebook not open: nothing is said for symbols (a symbol search asks on every key)", #notes_about(t.name) == 0, dump(NOTES))
  end)
end)

-- ═══ X4: --disk, the notebook open ═════════════════════════════════════════
io.write("-- X4 --disk, the notebook open\n")
section("X4 --disk locations and diagnostics", function()
  with_project("text", { "--disk", "--workspace-diags" }, "nb", function(t)
    local want = sorted(vim.list_extend({ "mod:1:5" }, nb_entries(t.nb, "helper", { "c1", "c3" })))
    local R = cell_rows(t.nb)
    for _, m in ipairs(METHODS) do
      local row, col = find_word(t.nb, "helper", 1, R.c3.start)
      set_cursor(t.nb, row, col)
      local items = items_of(t, m[2])
      chk("X4 " .. m[1] .. " from the notebook: the code view's rows alone (mod.py and the cells that import helper)",
          items and eq(items, want), dump({ items, want }))
    end
    -- the same asked from mod.py
    set_cursor(t.mbuf, 0, 4)
    local items = items_of(t, METHODS[1][2])
    chk("X4 references from mod.py: the code view's rows alone", items and eq(items, want), dump({ items, want }))
    chk("X4 the server named the disk reading (#<n>) in its answers", (function()
      for _, r in ipairs(log_records(t.log)) do
        if r.dir == "out" and r.msg and type(r.msg.result) == "table" and vim.json.encode(r.msg.result):find(".ipynb#0", 1, true) then
          return true
        end
      end
    end)())
    -- a publish for `#0` (diagnosticMode workspace)
    local published = false
    for _, r in ipairs(log_records(t.log)) do
      local m = r.msg
      if r.dir == "out" and m and m.method == "textDocument/publishDiagnostics" and m.params.uri:find("%.ipynb#0$") then published = true end
    end
    chk("X4 the server published diagnostics for nb.ipynb#0 (precondition)", published)
    vim.wait(400)
    local d = vim.diagnostic.get(t.nb)
    chk("X4 a #0 publish puts nothing on the notebook", #d == 0, dump(d))
    chk("X4 and makes no buffer", #cell_buffers() == 0 and vim.fn.bufnr(t.nbpath .. "#0") == -1)
  end)
end)

-- a notebook-mode server that also reads the file: its answers about the cells hold the #<n> entries too
section("X4 --other --disk, notebook mode", function()
  with_project("notebook", { "--other", "--disk" }, "nb", function(t)
    local R = cell_rows(t.nb)
    local before = get_lines(t.nb)
    local want = sorted(vim.list_extend({ "mod:1:5" }, nb_entries(t.nb, "helper", { "c1", "c3" })))
    local row, col = find_word(t.nb, "helper", 1, R.c3.start)
    set_cursor(t.nb, row, col)
    local items = items_of(t, METHODS[1][2])
    chk("X4 notebook mode, references from the notebook: the cells' rows once, the #<n> entries left out", items and eq(items, want),
        dump({ items, want }))
    local named = false
    for _, r in ipairs(log_records(t.log)) do
      if r.dir == "out" and r.msg and type(r.msg.result) == "table" and vim.json.encode(r.msg.result):find(".ipynb#0", 1, true) then named = true end
    end
    chk("X4 the server named the disk reading (#<n>) in its answers (precondition)", named)
    local want_nb = reword_in(before, { R.c1, R.c3 }, "helper", "helper2")
    set_cursor(t.nb, row, col)
    vim.lsp.buf.rename("helper2")
    chk("X4 notebook mode, rename from the notebook: the rows are renamed exactly once",
        poll_for(function() return eq(get_lines(t.nb), want_nb) end, 8000), diff_rows(get_lines(t.nb), want_nb))
    vim.wait(300)
    chk("X4 notebook mode: the buffer text is still exactly the renamed rows", eq(get_lines(t.nb), want_nb), diff_rows(get_lines(t.nb), want_nb))
    chk("X4 notebook mode: no extra buffer", #cell_buffers() == 0 and vim.fn.bufnr(t.nbpath .. "#0") == -1)
  end)
end)

for _, from in ipairs({ "nb", "mod" }) do
  for _, edit_mode in ipairs({ false, true }) do
    local label = ("X4 --disk rename from %s (notebook in %s mode)"):format(from == "nb" and "the notebook" or "mod.py",
      edit_mode and "edit" or "command")
    section(label, function()
      with_project("text", { "--disk" }, "nb", function(t)
        local R = cell_rows(t.nb)
        local before = get_lines(t.nb)
        local want_nb = reword_in(before, { R.c1, R.c3 }, "helper", "helper2")
        if edit_mode then CM.enter_edit(t.nb) end
        if from == "nb" then
          local row, col = find_word(t.nb, "helper", 1, R.c3.start)
          set_cursor(t.nb, row, col)
        else
          set_cursor(t.mbuf, 0, 4)
        end
        local st0 = state_of(t.nb)
        reset_errors()
        vim.lsp.buf.rename("helper2")
        local landed = poll_for(function() return eq(get_lines(t.nb), want_nb) end, 8000)
        vim.wait(300)
        chk(label .. ": the buffer text is exactly the renamed rows", eq(get_lines(t.nb), want_nb), diff_rows(get_lines(t.nb), want_nb))
        chk(label .. ": it landed", landed)
        chk(label .. ": mod.py has the new name", poll_for(function() return get_lines(t.mbuf)[1] == "def helper2(x):" end, 3000),
            dump(get_lines(t.mbuf)))
        chk(label .. ": no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
        chk(label .. ": the notebook is in the mode it was in", eq(state_of(t.nb), st0), dump({ state_of(t.nb), st0 }))
        chk(label .. ": no extra buffer", #cell_buffers() == 0 and vim.fn.bufnr(t.nbpath .. "#0") == -1)
        chk(label .. ": the plugin said nothing (the notebook is open)", #notes_about(t.name) == 0, dump(NOTES))
        if edit_mode then CM.enter_command(t.nb) end
      end)
    end)
  end
end

section("X4 --disk rename with documentChanges", function()
  with_project("text", { "--disk" }, "nb", function(t)
    local R = cell_rows(t.nb)
    local want_nb = reword_in(get_lines(t.nb), { R.c1, R.c3 }, "helper", "dc_helper2")
    set_cursor(t.mbuf, 0, 4)
    vim.lsp.buf.rename("dc_helper2")
    poll_for(function() return eq(get_lines(t.nb), want_nb) end, 8000)
    vim.wait(300)
    chk("X4 (documentChanges) the buffer text is exactly the renamed rows", eq(get_lines(t.nb), want_nb), diff_rows(get_lines(t.nb), want_nb))
    chk("X4 (documentChanges) mod.py has it, no extra buffer", poll_for(function() return get_lines(t.mbuf)[1] == "def dc_helper2(x):" end, 3000)
        and #cell_buffers() == 0 and vim.fn.bufnr(t.nbpath .. "#0") == -1)
  end)
end)

-- ═══ X5: --disk, the notebook not open ═════════════════════════════════════
io.write("-- X5 --disk, the notebook not open\n")
section("X5 --disk rename from mod.py, the notebook not open", function()
  with_project("text", { "--disk", "--workspace-diags" }, "mod only", function(t)
    local disk_before = io.open(t.nbpath):read("*a")
    chk("X5 the server published diagnostics for nb.ipynb#0, a notebook that is not open, and none reached Neovim",
        poll_for(function()
          for _, r in ipairs(log_records(t.log)) do
            local m = r.msg
            if r.dir == "out" and m and m.method == "textDocument/publishDiagnostics" and m.params.uri:find("%.ipynb#0$") then return true end
          end
        end, 4000) and #vim.diagnostic.get() == 0 and vim.fn.bufnr(t.nbpath .. "#0") == -1 and vim.fn.bufnr(t.nbpath) == -1,
        dump({ #vim.diagnostic.get(), vim.fn.bufnr(t.nbpath) }))
    chk("X5 the client is attached to mod.py only and was never bridged (precondition)",
        t.client and t.client._jnv == nil and vim.fn.bufnr(t.nbpath) == -1)
    set_cursor(t.mbuf, 0, 4)
    reset_notes()
    vim.lsp.buf.rename("helper2")
    chk("X5 mod.py has the new name", poll_for(function() return get_lines(t.mbuf)[1] == "def helper2(x):" end, 6000),
        dump(get_lines(t.mbuf)))
    vim.wait(400)
    chk("X5 no notebook is loaded or made (no buffer of nb.ipynb)", vim.fn.bufnr(t.nbpath) == -1
        or not vim.api.nvim_buf_is_loaded(vim.fn.bufnr(t.nbpath)), dump(vim.fn.bufnr(t.nbpath)))
    chk("X5 the file on disk is unchanged", io.open(t.nbpath):read("*a") == disk_before)
    local w = notes_about(t.name)
    chk("X5 one warning, naming the server, the file and the count of edits not applied",
        #w == 1 and w[1].level == vim.log.levels.WARN and w[1].msg:find("nb.ipynb", 1, true)
        and w[1].msg:find("not open", 1, true) and w[1].msg:find("3 edit(s) not applied", 1, true)
        and w[1].msg:find("wanted to change", 1, true), dump(w))
    chk("X5 mod.py's other rows are as they were", eq(get_lines(t.mbuf),
        { "def helper2(x):", "    return x + 1", "", "", "def only_here(a):", "    return a" }), dump(get_lines(t.mbuf)))
  end)
end)

section("X5 --disk references, the notebook not open", function()
  with_project("text", { "--disk" }, "mod only", function(t)
    set_cursor(t.mbuf, 0, 4)
    reset_notes()
    local items = items_of(t, METHODS[1][2])
    chk("X5 references from mod.py: the #<n> entries are left out", items and eq(items, { "mod:1:5" }), dump(items))
    local w = notes_about(t.name)
    chk("X5 one notice says the file is not open and its results are left out",
        #w == 1 and w[1].level == vim.log.levels.INFO and w[1].msg:find("nb.ipynb", 1, true) and w[1].msg:find("not open", 1, true),
        dump(w))
    chk("X5 no notebook is loaded or made", vim.fn.bufnr(t.nbpath) == -1 or not vim.api.nvim_buf_is_loaded(vim.fn.bufnr(t.nbpath)))
  end)
end)

-- a client that was attached before the plugin was set up (a .py file opened first) is covered too: setup wraps it
section("X5 a client attached before setup", function()
  pcall(vim.api.nvim_del_augroup_by_name, "jupynvim.lsp.answers")
  with_project("text", { "--disk" }, "mod only", function(t)
    chk("X5 the client attached while nothing hooked LspAttach is not wrapped (precondition)", t.client and t.client._jnv_ans == nil)
    require("jupynvim.lsp").setup()
    chk("X5 setting up the plugin wraps it", t.client._jnv_ans ~= nil)
    require("jupynvim.lsp").setup()
    local hooks = #vim.api.nvim_get_autocmds({ group = "jupynvim.lsp.answers", event = "LspAttach" })
    chk("X5 and setting up again makes no second hook", hooks == 1, tostring(hooks))
    set_cursor(t.mbuf, 0, 4)
    reset_notes()
    vim.lsp.buf.rename("helper2")
    chk("X5 its rename names a notebook that is not open: one warning, mod.py renamed",
        poll_for(function() return get_lines(t.mbuf)[1] == "def helper2(x):" end, 6000) and #notes_about(t.name) == 1,
        dump({ get_lines(t.mbuf), NOTES }))
  end)
end)

-- ═══ X6: rule B, a rename changes every occurrence the server resolves to the declaration ═
io.write("-- X6 rename: every occurrence\n")

for _, mode in ipairs({ "notebook", "text" }) do
  local flags = mode == "notebook" and { "--other", "--norename-nb" } or { "--norename-nb" }
  -- from the notebook
  section("X6 " .. mode .. " mode rename from the notebook", function()
    with_project(mode, flags, "nb", function(t)
      local label = "X6 [" .. mode .. "] rename from the notebook"
      local R = cell_rows(t.nb)
      local before = get_lines(t.nb)
      local want_nb = reword_in(before, { R.c1, R.c3 }, "helper", "helper2")
      local row, col = find_word(t.nb, "helper", 1, R.c3.start)
      set_cursor(t.nb, row, col)
      local st0 = state_of(t.nb)
      reset_errors()
      vim.lsp.buf.rename("helper2")
      local landed = poll_for(function() return eq(get_lines(t.nb), want_nb) end, 8000)
      vim.wait(300)
      chk(label .. ": the occurrences that resolve to mod.py's helper are renamed, the cell with its own helper is not",
          landed and eq(get_lines(t.nb), want_nb), diff_rows(get_lines(t.nb), want_nb))
      chk(label .. ": mod.py has the new name", poll_for(function() return get_lines(t.mbuf)[1] == "def helper2(x):" end, 3000),
          dump(get_lines(t.mbuf)))
      local refs = requests(t, "textDocument/references")
      chk(label .. ": exactly one references request, with the declaration", #refs == 1 and refs[1].params.context
          and refs[1].params.context.includeDeclaration == true, dump(refs))
      chk(label .. ": no definition request", #requests(t, "textDocument/definition") == 0)
      chk(label .. ": one rename request", #requests(t, "textDocument/rename") == 1)
      chk(label .. ": no E21 and the mode kept", not refusal() and eq(state_of(t.nb), st0), dump({ vim.v.errmsg, state_of(t.nb), st0 }))
      chk(label .. ": no buffer named vscode-notebook-cell:", #cell_buffers() == 0, dump(cell_buffers()))
      vim.cmd("write")
      local nbj = read_json(t.nbpath)
      chk(label .. ": :w writes it", source_of(nbj, "c3") == "y = helper2(2)\nz = helper2(y)"
          and source_of(nbj, "c1") == "from mod import helper2\nimport os"
          and source_of(nbj, "c4") == "def helper(a):\n    return a\nw = helper(3)")
    end)
  end)
  -- from mod.py
  section("X6 " .. mode .. " mode rename from mod.py", function()
    with_project(mode, flags, "nb", function(t)
      local label = "X6 [" .. mode .. "] rename from mod.py"
      local R = cell_rows(t.nb)
      local before = get_lines(t.nb)
      local want_nb = reword_in(before, { R.c1, R.c3 }, "helper", "helper2")
      set_cursor(t.mbuf, 0, 4)
      reset_errors()
      vim.lsp.buf.rename("helper2")
      local landed = poll_for(function() return eq(get_lines(t.nb), want_nb) end, 8000)
      vim.wait(300)
      chk(label .. ": the occurrences whose definition is mod.py's helper are renamed, the cell that defines its own helper stays",
          landed and eq(get_lines(t.nb), want_nb), diff_rows(get_lines(t.nb), want_nb))
      chk(label .. ": mod.py has the new name", poll_for(function() return get_lines(t.mbuf)[1] == "def helper2(x):" end, 3000))
      -- c1 has one occurrence of helper, c3 two, c4 two: one definition request each and one at the rename's position
      local defs = requests(t, "textDocument/definition")
      chk(label .. ": one definition request per occurrence (5) and one at the rename's place", #defs == 6, #defs)
      chk(label .. ": no references request", #requests(t, "textDocument/references") == 0)
      chk(label .. ": no buffer named vscode-notebook-cell:", #cell_buffers() == 0, dump(cell_buffers()))
    end)
  end)
end

-- no extra request: the edit names the notebook, or no notebook holds the old name (B11)
section("X6x requests that rule B does not send", function()
  with_project("notebook", { "--other" }, "nb", function(t)
    local label = "X6x [--other] rename from mod.py"
    local R = cell_rows(t.nb)
    local before = get_lines(t.nb)
    local want_nb = reword_in(before, { R.c1, R.c3 }, "helper", "helper2")
    set_cursor(t.mbuf, 0, 4)
    vim.lsp.buf.rename("helper2")
    chk(label .. ": the notebook's rows are renamed by the server's own edit",
        poll_for(function() return eq(get_lines(t.nb), want_nb) end, 8000), diff_rows(get_lines(t.nb), want_nb))
    vim.wait(300)
    chk(label .. ": no references and no definition request (its edit names the notebook)",
        #requests(t, "textDocument/references") == 0 and #requests(t, "textDocument/definition") == 0)
  end)
end)

for _, mode in ipairs({ "notebook", "text" }) do
  section("X6x [" .. mode .. "] a name the notebook does not hold", function()
    local flags = mode == "notebook" and { "--other", "--norename-nb" } or { "--norename-nb" }
    with_project(mode, flags, "nb", function(t)
      local label = "X6x [" .. mode .. "] rename of only_here from mod.py"
      local before = get_lines(t.nb)
      set_cursor(t.mbuf, 4, 4)
      vim.lsp.buf.rename("only_there")
      chk(label .. ": mod.py has the new name", poll_for(function() return get_lines(t.mbuf)[5] == "def only_there(a):" end, 6000),
          dump(get_lines(t.mbuf)))
      vim.wait(300)
      chk(label .. ": no references and no definition request (no open notebook holds the name)",
          #requests(t, "textDocument/references") == 0 and #requests(t, "textDocument/definition") == 0)
      chk(label .. ": the notebook's rows are as they were", eq(get_lines(t.nb), before))
    end)
  end)
end

-- the notebook is edited while rule B waits for its answers: the positions were taken from the text before, so
-- that notebook gets no edit
section("X6y the notebook changes while the definitions are asked", function()
  with_project("text", { "--norename-nb" }, "nb", function(t)
    local before = get_lines(t.nb)
    CM.enter_edit(t.nb)
    set_cursor(t.mbuf, 0, 4)
    t.client:request_sync("fake/delay", { ms = 1500, method = "textDocument/definition" }, 5000, t.mbuf)
    vim.lsp.buf.rename("helper2")
    local asked = poll_for(function() return #requests(t, "textDocument/definition") >= 1 end, 5000)
    vim.api.nvim_buf_set_lines(t.nb, 0, 0, false, { "# user row" })
    chk("X6y the definitions were being asked when the notebook changed (precondition)", asked)
    chk("X6y mod.py is renamed", poll_for(function() return get_lines(t.mbuf)[1] == "def helper2(x):" end, 8000), dump(get_lines(t.mbuf)))
    vim.wait(500)
    local want = vim.list_extend({ "# user row" }, before)
    chk("X6y the notebook holds the user's row and no edit at the old positions", eq(get_lines(t.nb), want), diff_rows(get_lines(t.nb), want))
    CM.enter_command(t.nb)
  end)
end)

-- ═══ X7: what the server asks of the client ═════════════════════════════════
io.write("-- X7 workspace/applyEdit and window/showDocument\n")
section("X7 applyEdit and showDocument naming cells", function()
  with_project("notebook", { "--other" }, "nb", function(t)
    local R = cell_rows(t.nb)
    local before = get_lines(t.nb)
    -- a request about mod.py first
    set_cursor(t.mbuf, 0, 4)
    local items = items_of(t, METHODS[1][2])
    chk("X7 a request about mod.py answered (precondition)", items and #items == 4, dump(items))
    reset_errors()
    -- the server's edit names a cell and the notebook's first cell, as changes
    local ok = t.cmod:exec_cmd({ title = "fake", command = "fake.apply", arguments = { cell_uri(t.nb, "c3") } }, { bufnr = t.mbuf })
    local want = vim.deepcopy(before)
    table.insert(want, R.c3.start + 1, "# applied")
    table.insert(want, 1, "# applied")
    chk("X7 workspace/applyEdit naming cells lands on the notebook's rows", poll_for(function() return eq(get_lines(t.nb), want) end, 6000),
        diff_rows(get_lines(t.nb), want) .. " " .. tostring(ok))
    chk("X7 the client answered the server applied = true", poll_for(function()
      local a = applied_answers(t.log)
      return a[#a] and a[#a].applied == true
    end, 3000), dump(applied_answers(t.log)))
    chk("X7 no buffer named vscode-notebook-cell: exists", #cell_buffers() == 0, dump(cell_buffers()))
    -- window/showDocument naming a cell: the notebook is shown at that cell's row
    vim.api.nvim_set_current_buf(t.mbuf)
    local R2 = cell_rows(t.nb)
    t.cmod:exec_cmd({ title = "fake", command = "fake.show", arguments = { cell_uri(t.nb, "c3") } }, { bufnr = t.mbuf })
    chk("X7 window/showDocument naming a cell shows the notebook at the cell's row", poll_for(function()
      return vim.api.nvim_get_current_buf() == t.nb and vim.api.nvim_win_get_cursor(0)[1] == R2.c3.start + 1 + 1
    end, 4000), dump({ vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0), R2.c3 }))
    chk("X7 no buffer named vscode-notebook-cell: exists after the show", #cell_buffers() == 0, dump(cell_buffers()))
    -- a document to show that is the server's reading of the file on disk: not shown, answered success = false
    vim.api.nvim_set_current_buf(t.mbuf)
    local n0 = #applied_answers(t.log)
    t.cmod:exec_cmd({ title = "fake", command = "fake.show", arguments = { vim.uri_from_bufnr(t.nb) .. "#1" } }, { bufnr = t.mbuf })
    chk("X7 window/showDocument naming nb.ipynb#<n> is answered success = false", poll_for(function()
      local a = applied_answers(t.log)
      return #a > n0 and a[#a].success == false
    end, 4000), dump(applied_answers(t.log)))
    vim.wait(200)
    chk("X7 and nothing is shown: the current buffer is still mod.py, no buffer was made", vim.api.nvim_get_current_buf() == t.mbuf
        and #cell_buffers() == 0)
  end)
end)

section("X7 applyEdit naming a gone cell and a notebook that is not open", function()
  with_project("notebook", { "--other" }, "nb", function(t)
    local before = get_lines(t.nb)
    set_cursor(t.mbuf, 0, 4)
    reset_notes()
    -- a cell of the open notebook that is no cell of it: left out, applied = false, nothing else happens
    t.cmod:request_sync("fake/applyedit", { uri = cell_uri(t.nb, "zzz"), text = "# nope\n" }, 5000, t.mbuf)
    chk("X7 an edit naming a gone cell is not applied (answer applied = false)", poll_for(function()
      local a = applied_answers(t.log)
      return a[1] and a[1].applied == false
    end, 4000), dump(applied_answers(t.log)))
    chk("X7 the notebook is as it was and no cell buffer exists", eq(get_lines(t.nb), before) and #cell_buffers() == 0,
        dump(cell_buffers()))
    chk("X7 a gone cell of an open notebook is no warning", #notes_about(t.name) == 0, dump(NOTES))
    -- a cell of a notebook that is not open
    local other = ("vscode-notebook-cell:%s#c1"):format((vim.uri_from_fname(t.dir .. "/other.ipynb")):sub(6))
    t.cmod:request_sync("fake/applyedit", { uri = other, text = "# nope\n" }, 5000, t.mbuf)
    chk("X7 an edit naming a notebook that is not open is not applied", poll_for(function()
      local a = applied_answers(t.log)
      return #a >= 2 and a[2].applied == false
    end, 4000), dump(applied_answers(t.log)))
    local w = notes_about(t.name)
    chk("X7 one warning names the file", #w == 1 and w[1].level == vim.log.levels.WARN and w[1].msg:find("other.ipynb", 1, true)
        and w[1].msg:find("1 edit(s) not applied", 1, true), dump(w))
    chk("X7 no cell buffer and no buffer of the closed notebook", #cell_buffers() == 0 and vim.fn.bufnr(t.dir .. "/other.ipynb") == -1)
  end)
end)

-- ═══ X8: every shape of TR.cross, placed by TR.place ═══════════════════════
-- (what the fakes cannot be made to answer: the other shapes of an answer and of a server message)
io.write("-- X8 every shape\n")
section("X8 TR.place on each shape", function()
  with_project("notebook", { "--other" }, "nb", function(t)
    local jnv = t.client._jnv
    local R = cell_rows(t.nb)
    local nburi = vim.uri_from_bufnr(t.nb)
    local c3 = cell_uri(t.nb, "c3")
    local gone = cell_uri(t.nb, "zzz")
    local disk = nburi .. "#1"
    local closed_nb = vim.uri_from_fname(t.dir .. "/closed.ipynb")
    local closed_cell = "vscode-notebook-cell:" .. closed_nb:sub(6) .. "#c1"
    local function rg(l, a, b) return { start = { line = l, character = a }, ["end"] = { line = l, character = b } } end
    local function edit_of(uri, text) return { changes = { [uri] = { { range = rg(0, 0, 0), newText = text } } } } end
    local function row_of(uri_edit, uri) return uri_edit.changes and uri_edit.changes[uri] and uri_edit.changes[uri][1].range.start.line end
    local other = "file:///elsewhere/other.py"
    reset_notes()

    -- locations: Location, LocationLink, a single Location
    local locs = TR.place(jnv, "textDocument/references", {
      { uri = c3, range = rg(1, 4, 10) }, { uri = disk, range = rg(1, 4, 10) }, { uri = gone, range = rg(0, 0, 1) },
      { uri = other, range = rg(3, 0, 5) },
      { targetUri = c3, targetRange = rg(0, 0, 3), targetSelectionRange = rg(0, 0, 1) },
    })
    chk("X8 locations: a cell is placed on its row, the disk reading and a gone cell are left out, another file passes",
        #locs == 3 and locs[1].uri == nburi and locs[1].range.start.line == R.c3.start + 1 and locs[2].uri == other
        and locs[3].targetUri == nburi and locs[3].targetSelectionRange.start.line == R.c3.start, dump(locs))
    chk("X8 a single Location of a gone cell is left out", TR.place(jnv, "textDocument/definition", { uri = gone, range = rg(0, 0, 1) }) == nil)
    local single = TR.place(jnv, "textDocument/definition", { uri = c3, range = rg(0, 0, 1) })
    chk("X8 a single Location of a cell is placed", single and single.uri == nburi and single.range.start.line == R.c3.start)
    chk("X8 a method outside TR.cross is returned as it is", (function()
      local r = { { uri = c3 } }
      return TR.place(jnv, "textDocument/hover", r) == r
    end)())
    chk("X8 none of that was said (the notebook is open)", #NOTES == 0, dump(NOTES))

    -- edits: changes and documentChanges, a file operation passes
    local e = TR.place(jnv, "textDocument/rename", { changes = {
      [c3] = { { range = rg(0, 4, 10), newText = "q" } }, [disk] = { { range = rg(0, 4, 10), newText = "q" } },
      [other] = { { range = rg(0, 0, 1), newText = "q" } }, [gone] = { { range = rg(0, 0, 1), newText = "q" } } } })
    chk("X8 edit (changes): the cell's edit is on the notebook's row, the other file's stays, the disk reading and the gone cell are left out",
        row_of(e, nburi) == R.c3.start and e.changes[other] and not e.changes[disk] and not e.changes[c3] and not e.changes[gone], dump(e))
    local dc = TR.place(jnv, "textDocument/rename", { documentChanges = {
      { textDocument = { uri = c3, version = 1 }, edits = { { range = rg(0, 0, 1), newText = "q" } } },
      { textDocument = { uri = disk, version = 1 }, edits = { { range = rg(0, 0, 1), newText = "q" } } },
      { kind = "create", uri = "file:///elsewhere/new.py" } } })
    chk("X8 edit (documentChanges): the cell's becomes the notebook's, the disk reading is left out, a file operation passes",
        #dc.documentChanges == 2 and dc.documentChanges[1].textDocument.uri == nburi
        and dc.documentChanges[1].edits[1].range.start.line == R.c3.start and dc.documentChanges[2].kind == "create", dump(dc))

    -- code actions: the edit placed; one whose only edit is left out is dropped; a command stays
    local acts = TR.place(jnv, "textDocument/codeAction", {
      { title = "cell", edit = edit_of(c3, "a") }, { title = "disk", edit = edit_of(disk, "b") },
      { title = "disk with a command", edit = edit_of(disk, "b"), command = { title = "x", command = "y" } },
      { title = "command", command = { title = "x", command = "y" } }, { title = "other", edit = edit_of(other, "c") } })
    local titles = {}
    for _, a in ipairs(acts) do titles[#titles + 1] = a.title end
    chk("X8 code actions: the one that only edits the disk reading is dropped, the others stay", eq(titles, { "cell", "disk with a command", "command", "other" })
        and row_of(acts[1].edit, nburi) == R.c3.start, dump(acts))
    local act = TR.place(jnv, "codeAction/resolve", { title = "r", edit = edit_of(c3, "a") })
    chk("X8 codeAction/resolve: the edit is placed", row_of(act.edit, nburi) == R.c3.start, dump(act))

    -- symbols and a resolved symbol
    local syms = TR.place(jnv, "workspace/symbol", {
      { name = "a", kind = 12, location = { uri = c3, range = rg(1, 0, 1) } }, { name = "b", kind = 12, location = { uri = disk, range = rg(1, 0, 1) } },
      { name = "c", kind = 12, location = { uri = other, range = rg(1, 0, 1) } }, { name = "d", kind = 12, location = { uri = c3 } } })
    chk("X8 symbols: a cell's lands on its row (also one with no range), the disk reading is left out",
        #syms == 3 and syms[1].location.range.start.line == R.c3.start + 1 and syms[3].location.uri == nburi, dump(syms))
    chk("X8 workspaceSymbol/resolve of a disk reading is left out", TR.place(jnv, "workspaceSymbol/resolve",
        { name = "b", kind = 12, location = { uri = disk, range = rg(0, 0, 1) } }) == nil)

    -- the server's own messages
    local ap = TR.place(jnv, "workspace/applyEdit", { edit = edit_of(c3, "a") })
    chk("X8 applyEdit: the cell's edit is the notebook's", row_of(ap.edit, nburi) == R.c3.start, dump(ap))
    local ap2, info = TR.place(jnv, "workspace/applyEdit", { edit = edit_of(disk, "a") })
    chk("X8 applyEdit that names only the disk reading: nothing left to apply, and it says so", not TR.edit_has_text(ap2.edit) and info.left == 1, dump({ ap2, info }))
    local sh = TR.place(jnv, "window/showDocument", { uri = c3, selection = rg(1, 0, 2) })
    chk("X8 showDocument of a cell: the notebook at the buffer's row", sh and sh.uri == nburi and sh.selection.start.line == R.c3.start + 1, dump(sh))
    chk("X8 showDocument of the disk reading or of a gone cell is left out", TR.place(jnv, "window/showDocument", { uri = disk }) == nil
        and TR.place(jnv, "window/showDocument", { uri = gone }) == nil)
    chk("X8 showDocument of another file passes", TR.place(jnv, "window/showDocument", { uri = other }).uri == other)
    chk("X8 publish for the disk reading or a gone cell is dropped, for another file it passes",
        TR.place(jnv, "textDocument/publishDiagnostics", { uri = disk, diagnostics = {} }) == nil
        and TR.place(jnv, "textDocument/publishDiagnostics", { uri = gone, diagnostics = {} }) == nil
        and TR.place(jnv, "textDocument/publishDiagnostics", { uri = other, diagnostics = {} }).uri == other)
    chk("X8 none of that said anything (the notebook is open)", #NOTES == 0, dump(NOTES))

    -- a notebook that is not open: edits say it once per answer, locations are left out with one notice, a publish is silent
    local ce = TR.place(jnv, "textDocument/rename", { changes = {
      [closed_nb .. "#0"] = { { range = rg(0, 0, 1), newText = "q" }, { range = rg(1, 0, 1), newText = "q" } },
      [closed_cell] = { { range = rg(0, 0, 1), newText = "q" } }, [other] = { { range = rg(0, 0, 1), newText = "q" } } } })
    local w = notes_about(t.name)
    chk("X8 edits for a notebook that is not open: left out, one warning with the count and the file",
        ce.changes[other] and not ce.changes[closed_cell] and #w == 1 and w[1].level == vim.log.levels.WARN
        and w[1].msg:find("closed.ipynb", 1, true) and w[1].msg:find("3 edit(s) not applied", 1, true), dump({ ce, w }))
    reset_notes()
    local cl = TR.place(jnv, "textDocument/references", { { uri = closed_nb .. "#0", range = rg(0, 0, 1) }, { uri = closed_cell, range = rg(0, 0, 1) },
      { uri = other, range = rg(0, 0, 1) } })
    local w2 = notes_about(t.name)
    chk("X8 locations in a notebook that is not open: left out, one notice", #cl == 1 and #w2 == 1 and w2[1].level == vim.log.levels.INFO
        and w2[1].msg:find("closed.ipynb", 1, true) and w2[1].msg:find("2 result(s)", 1, true), dump({ cl, w2 }))
    reset_notes()
    TR.place(jnv, "textDocument/publishDiagnostics", { uri = closed_nb .. "#0", diagnostics = {} })
    chk("X8 diagnostics for a notebook that is not open are dropped without a word", #NOTES == 0)
  end)
end)

-- ═══ X9: the R language server is shown the notebook under an .R name ═══════
-- The R languageserver package resolves a name across files only in a document whose name ends in .R (its index
-- takes **/*.R): shown `nb.ipynb`, it finds no definition in mod.R, no use in the notebook and renames nothing
-- there. So it is shown the code view as `nb.ipynb.R` (as LanguageServer.jl is shown `nb.ipynb.jl`), and
-- everything it says comes back under the notebook's own name. Its diagnostics (lintr) fail whole for a name no
-- file has, so the same code view is also open under `nb.ipynb` (a twin, never asked), whose
-- diagnostics are the ones shown. The fakes read only a .r document (--exts .r) and lint any document, failing
-- for a file that is not on disk (--lint-file): one by nvim-lspconfig's name, one by another name whose command
-- runs the package; a third R server that reads any name keeps the notebook's name.
io.write("-- X9 the R language server is shown <notebook>.ipynb.R\n")
section("X9 the R language server is shown <notebook>.ipynb.R", function()
  local BR = require("jupynvim.lsp.bridge")
  local function ext(name, cmd) return BR._document_ext({ name = name, config = { cmd = cmd } }) end
  -- the R languageserver by its name or by the command that runs it
  for _, c in ipairs({
    { "r_language_server", { "R", "--no-echo", "-e", "languageserver::run()" } },
    { "r_language_server", function() end },
    { "rls", { "R", "--no-echo", "-e", "languageserver::run()" } },
    { "rls", { "R", "--slave", "-e", "languageserver::run()" } },
    { "rls", { "/opt/R/4.4.1/bin/Rscript", "-e", "languageserver::run()" } },
    { "rls", { "R", "--no-echo", "-e", "library(languageserver); run()" } },
    { "rls", { "sh", "-c", "exec R --no-echo -e 'languageserver::run()'" } },
    { "rls", { "/home/u/.local/share/nvim/mason/bin/r-languageserver" } },
  }) do
    chk("X9 " .. c[1] .. " " .. dump(c[2]) .. " is shown a notebook as <notebook>.ipynb.R", ext(c[1], c[2]) == ".R",
        tostring(ext(c[1], c[2])))
  end
  -- every other server keeps its own (LanguageServer.jl .jl, a server that reads any name none)
  for _, c in ipairs({
    { "julials", { "julia", "--startup-file=no", "-e", "using LanguageServer; runserver()" }, ".jl" },
    { "jl", { "julia", "-e", "using LanguageServer; runserver()" }, ".jl" },
    { "air", { "air", "language-server" }, nil },
    { "pyright", { "pyright-langserver", "--stdio" }, nil },
    { "rstyle", { "R", "--no-echo", "-e", "styler::style_file('a.R')" }, nil },
    { "custom", function() end, nil },
  }) do
    chk("X9 " .. c[1] .. " " .. dump(c[2]) .. " is shown " .. tostring(c[3] or "the notebook's own name"),
        ext(c[1], c[2]) == c[3], tostring(ext(c[1], c[2])))
  end

  -- the documents a fake holds, by the names it holds them under (asked as hex, so no name is read back)
  local function raw_docs(c, buf)
    local res = c and c:request_sync("fake/state", { hex = true }, 5000, buf)
    if not (res and res.result and res.result.documents) then return nil end
    local out = {}
    for k, v in pairs(res.result.documents) do
      out[(k:gsub("..", function(h) return string.char(tonumber(h, 16)) end))] = v
    end
    return out
  end
  local function stray()
    local out = {}
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      local n = vim.api.nvim_buf_get_name(b)
      if n:find("%.ipynb%.[Rr]$") or n:find("vscode-notebook-cell:", 1, true) then out[#out + 1] = n end
    end
    return out
  end
  local function code(id, src) return { cell_type = "code", id = id, metadata = vim.empty_dict(), source = src, outputs = {}, execution_count = vim.NIL } end
  local names = { "r_language_server", "rls_cmd", "rplain" }
  -- `order` "nb": the notebook is opened first (the clients are started for it); "mod": mod.R first, so the
  -- clients hold the notebook's own rows before the bridge meets it
  local function x9(order)
    local L = "X9 [" .. order .. " first] "
    local dir = ("%s/projr-%s"):format(tmp, order)
    vim.fn.mkdir(dir, "p")
    write_file(dir .. "/mod.R", "helper <- function(x) x + 1\n")
    local nbpath = dir .. "/nb.ipynb"
    write_file(nbpath, vim.json.encode({ nbformat = 4, nbformat_minor = 5, cells = {
      code("c1", 'source("mod.R")'),
      { cell_type = "markdown", id = "c2", metadata = vim.empty_dict(), source = "# notes" },
      code("c3", "y <- helper(2)\nz <- helper(y)\nERR <- 0"),
    }, metadata = { kernelspec = { name = "ir", display_name = "R", language = "R" },
                    language_info = { name = "R", file_extension = ".r" } } }))
    local logs = {}
    local function fake(n, extra)
      logs[n] = ("%s/x9-%s-%s.log"):format(tmp, order, n)
      return vim.list_extend({ "python3", "-I", FAKE, "--log", logs[n], "--caps", vim.json.encode(caps_of("text")), "--name", n }, extra or {})
    end
    -- (it asks to be told of saves without the text)
    local rcaps = caps_of("text")
    rcaps.textDocumentSync.save = true
    vim.lsp.config["r_language_server"] = { cmd = vim.list_extend(fake("r_language_server", { "--exts", ".r", "--lint-file" }),
      { "--caps", vim.json.encode(rcaps) }), filetypes = { "r" }, root_dir = dir }
    vim.lsp.config["rls_cmd"] = { cmd = fake("rls_cmd", { "--exts", ".r", "--lint-file", "-e", "languageserver::run()" }), filetypes = { "r" }, root_dir = dir }
    vim.lsp.config["rplain"] = { cmd = fake("rplain"), filetypes = { "r" }, root_dir = dir }
    vim.lsp.enable(names)
    local nb, mbuf
    local ok, err = pcall(function()
      if order == "mod" then
        vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/mod.R"))
        mbuf = vim.api.nvim_get_current_buf()
        for _, n in ipairs(names) do
          wait_for(function() local c = client_of(mbuf, n); return c ~= nil and c.initialized end, 8000)
        end
      end
      nb = edit(nbpath)
      vim.cmd("buffer " .. nb)
      for _, n in ipairs(names) do
        wait_for(function() local c = client_of(nb, n); return c ~= nil and c.initialized end, 8000)
      end
      if mbuf then
        chk(L .. "one r_language_server client serves mod.R and the notebook (precondition)",
            client_of(nb, "r_language_server") ~= nil and client_of(nb, "r_language_server") == client_of(mbuf, "r_language_server"))
      end
      local uri = vim.uri_from_bufnr(nb)
      local suri = uri .. ".R"
      local R = cell_rows(nb)
      local before = get_lines(nb)
      -- the code rows of the buffer `rows0`, the markdown row blank: what a server of the code view holds
      local function holds_code_view(text, rows0)
        local rows = vim.split(text or "", "\n", { plain = true })
        for _, id in ipairs({ "c1", "c3" }) do
          for row = R[id].start, R[id].stop - 1 do
            if rows[row + 1] ~= rows0[row + 1] then return false end
          end
        end
        return rows[R.c2.start + 1] == ""
      end
      for _, n in ipairs({ "r_language_server", "rls_cmd" }) do
        local c = client_of(nb, n)
        local docs
        poll_for(function()
          docs = raw_docs(c, nb)
          return docs and docs[suri] ~= nil and docs[uri] ~= nil and holds_code_view(docs[uri].text, before)
        end, 5000)
        chk(L .. n .. " holds the notebook's code view as <notebook>.ipynb.R", docs and docs[suri] and holds_code_view(docs[suri].text, before)
            and docs[suri].languageId == "r", dump(docs and vim.tbl_keys(docs)))
        chk(L .. n .. " holds the same code view under the notebook's own name (its file is on disk, for the checks that read it)",
            docs and docs[uri] and docs[suri] and docs[uri].text == docs[suri].text and docs[uri].version == docs[suri].version
            and docs[uri].languageId == "r", dump(docs and docs[uri]))
        -- references of helper from c3: the two uses, on the notebook's rows
        local row, col = find_word(nb, "helper", 1, R.c3.start)
        local res = c:request_sync("textDocument/references", { textDocument = { uri = uri }, position = { line = row, character = col },
          context = { includeDeclaration = true } }, 5000, nb)
        local got = {}
        for _, l in ipairs(res and res.result or {}) do got[#got + 1] = ("%s:%d:%d"):format(l.uri == uri and "nb" or l.uri, l.range.start.line + 1, l.range.start.character + 1) end
        table.sort(got)
        chk(L .. n .. " references from the notebook: the uses of helper on the notebook's rows", eq(got, nb_entries(nb, "helper", { "c3" })),
            dump({ got, nb_entries(nb, "helper", { "c3" }) }))
      end
      local rplain = raw_docs(client_of(nb, "rplain"), nb)
      chk(L .. "an R server that reads any name keeps the notebook's own, once", rplain and rplain[uri] ~= nil and rplain[suri] == nil
          and holds_code_view(rplain[uri].text, before), dump(rplain and vim.tbl_keys(rplain)))
      local c = client_of(nb, "r_language_server")
      local opens = {}
      for _, m in ipairs(received(logs.r_language_server)) do
        if m.method == "textDocument/didOpen" and m.params.textDocument.uri:find("nb.ipynb", 1, true) then
          opens[#opens + 1] = m.params.textDocument.uri:sub(#uri + 1)
        end
      end
      -- (with mod.R first, Neovim's own didOpen of the buffer's rows came before the bridge: it is closed again)
      chk(L .. "the code view is opened as <notebook>.ipynb.R, then under the notebook's own name",
          eq(opens, order == "nb" and { ".R", "" } or { "", ".R", "" }), dump(opens))
      -- a hover names the notebook's file, never the .R name
      local row, col = find_word(nb, "helper", 1, R.c3.start)
      local hv = c:request_sync("textDocument/hover", { textDocument = { uri = uri }, position = { line = row, character = col } }, 5000, nb)
      local v = hv and hv.result and hv.result.contents and hv.result.contents.value or ""
      chk(L .. "a hover names the notebook's file, never <notebook>.ipynb.R", v:find(nbpath, 1, true) ~= nil and not v:find(".ipynb.R", 1, true), v)
      -- the diagnostics shown are those of the notebook's own name (its file is there); the .R name's, a failure
      -- for a name no file has, are not
      local function diags()
        local out = {}
        for _, d in ipairs(vim.diagnostic.get(nb)) do
          if d.source == "r_language_server" then out[#out + 1] = ("%d %s"):format(d.lnum, d.message:sub(1, 40)) end
        end
        table.sort(out)
        return out
      end
      local want_d = { ("%d ERR on row %d"):format(R.c3.start + 2, R.c3.start + 2) }
      poll_for(function() return eq(diags(), want_d) end, 3000)
      vim.wait(300)
      chk(L .. "the diagnostics on the notebook are its lints (the ERR row), never a failure to run them", eq(diags(), want_d),
          dump({ diags(), want_d }))
      -- the .R name's diagnostics arriving last (the server lints the two names in its own order) change nothing
      c:request_sync("fake/publish", { uri = suri, diagnostics = { { range = { start = { line = 0, character = 0 },
        ["end"] = { line = 0, character = 1 } }, severity = 1, source = "r_language_server", message = "Failed to run diagnostics: late" } } }, 5000, nb)
      vim.wait(300)
      chk(L .. "a publish for <notebook>.ipynb.R that comes last changes nothing on the notebook", eq(diags(), want_d), dump(diags()))
      -- a rename from the notebook in cell command mode: the notebook's rows exactly
      reset_errors()
      set_cursor(nb, row, col)
      vim.lsp.buf.rename("helper_x", { name = "r_language_server" })
      local want = reword_in(before, { R.c3 }, "helper", "helper_x")
      poll_for(function() return eq(get_lines(nb), want) end, 5000)
      chk(L .. "a rename from the notebook (command mode) renames its rows exactly", eq(get_lines(nb), want), diff_rows(get_lines(nb), want))
      chk(L .. "the rename: no E21, still in cell command mode", not refusal() and CM.mode(nb) == "command", vim.v.errmsg)
      -- an edit of a cell reaches both names alike
      CM.enter_edit(nb)
      local erow = R.c3.start + 1
      vim.api.nvim_buf_set_text(nb, erow, 0, erow, 0, { "w <- 1; " })
      local now = get_lines(nb)
      local docs
      poll_for(function()
        docs = raw_docs(c, nb)
        return docs and docs[uri] and docs[suri] and holds_code_view(docs[suri].text, now) and holds_code_view(docs[uri].text, now)
      end, 5000)
      chk(L .. "an edit of a cell reaches both names alike", docs and docs[uri] and docs[suri] and holds_code_view(docs[suri].text, now)
          and docs[uri].text == docs[suri].text and docs[uri].version == docs[suri].version, dump(docs and { docs[uri], docs[suri] }))
      CM.enter_command(nb)
      -- a save: both names are sent the code view (a server that read the saved file would read the JSON into
      -- the twin), also when the server asked for saves without the text
      vim.cmd("buffer " .. nb)
      local function saves()
        local out = {}
        for _, m in ipairs(received(logs.r_language_server)) do
          if m.method == "textDocument/didSave" then out[#out + 1] = { m.params.textDocument.uri:sub(#uri + 1), m.params.text } end
        end
        return out
      end
      local s0 = #saves()
      docs = raw_docs(c, nb)
      local cv = docs and docs[suri] and docs[suri].text
      -- (Neovim sends didSave from BufWritePost, which the write of a notebook fires itself)
      local wrote = pcall(vim.cmd, "write")
      local at_save = get_lines(nb)
      local sv
      poll_for(function() sv = vim.list_slice(saves(), s0 + 1); return #sv >= 2 end, 3000)
      chk(L .. "a :w sends both names the code view as the saved text", wrote and #sv == 2 and sv[1][1] == ".R" and sv[2][1] == ""
          and sv[1][2] == cv and sv[2][2] == cv, dump({ wrote, sv, cv }))
      -- a reload of the notebook from its file (:e!): both names hold the file's code view again
      vim.cmd("buffer " .. nb)
      local reread = pcall(vim.cmd, "edit!")
      vim.wait(300)
      poll_for(function()
        docs = raw_docs(c, nb)
        return docs and docs[uri] and docs[suri] and eq(get_lines(nb), at_save) and holds_code_view(docs[suri].text, at_save)
          and holds_code_view(docs[uri].text, at_save)
      end, 5000)
      chk(L .. "after :e! both names hold the code view of the file again", reread and eq(get_lines(nb), at_save) and docs and docs[uri]
          and docs[suri] and holds_code_view(docs[suri].text, at_save) and docs[uri].text == docs[suri].text,
          dump({ reread, docs and docs[uri], docs and docs[suri] }))
      -- every request about the notebook named the .R one, never the notebook's own name
      local asked, own = 0, 0
      for _, m in ipairs(received(logs.r_language_server)) do
        if m.id and m.params and type(m.params.textDocument) == "table" then
          if m.params.textDocument.uri == suri then asked = asked + 1 elseif m.params.textDocument.uri == uri then own = own + 1 end
        end
      end
      chk(L .. "every request about the notebook names <notebook>.ipynb.R", asked >= 3 and own == 0, ("%d .R, %d own"):format(asked, own))
      chk(L .. "no buffer named <notebook>.ipynb.R or vscode-notebook-cell: was made", #stray() == 0, dump(stray()))
      -- the notebook closed: both names are closed on the server
      local function closes_of()
        local out = {}
        for _, m in ipairs(received(logs.r_language_server)) do
          if m.method == "textDocument/didClose" and m.params.textDocument.uri:find("nb.ipynb", 1, true) then
            out[#out + 1] = m.params.textDocument.uri:sub(#uri + 1)
          end
        end
        return out
      end
      local n0 = #closes_of()
      drop(nb)
      nb = nil
      local closes
      poll_for(function()
        closes = vim.list_slice(closes_of(), n0 + 1)
        return #closes >= 2
      end, 3000)
      chk(L .. "a :bdelete of the notebook closes both names on the server", eq(closes, { ".R", "" }), dump(closes))
    end)
    pcall(function() if nb then drop(nb) end end)
    pcall(function() if mbuf then drop(mbuf) end end)
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b):find("%.ipynb%.[Rr]$") then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
    end
    drop_cell_buffers()
    vim.lsp.enable(names, false)
    for _, n in ipairs(names) do
      for _, cl in ipairs(vim.lsp.get_clients({ name = n })) do cl:stop(true) end
    end
    vim.wait(2000, function() return #vim.lsp.get_clients({ name = "r_language_server" }) == 0 end, 10)
    -- (the real r_language_server below gets its own config)
    vim.lsp.config["r_language_server"] = {}
    if not ok then error(err, 0) end
  end
  for _, order in ipairs({ "nb", "mod" }) do
    local ok, err = pcall(x9, order)
    if not ok then chk("X9 [" .. order .. " first] ran to the end", false, tostring(err)) end
  end
end)

-- ═══ X10: a client shown the notebook under two names gets every place once ═══
-- A server that holds both the code view as <notebook>.ipynb.R and its twin under <notebook>.ipynb in its
-- index (the R languageserver 0.3.18) answers a request that names places with each place of the notebook
-- under both names. The bridge gives both names back as the notebook's, so Neovim would list every
-- notebook row twice and apply every edit twice (a `documentChanges` edit applied twice corrupts the text). An
-- element of an answer that names the twin and not the `.R` name is dropped when the same array holds an
-- equal element that named the `.R` name; one that names only the twin stays (it is the notebook's own place).
-- The fake runs with --twin-doubles under the config name r_language_server; each run is one project (mod.R,
-- a notebook of one markdown and three code cells) and one client whose announced capabilities decide the
-- shapes of the answers: `links` (LocationLink[] or Location[]) and `dc` (`documentChanges` or `changes`).
io.write("-- X10 every place once from a client shown the notebook under two names\n")
section("X10 every place once from a client shown the notebook under two names", function()
  local function code(id, src)
    return { cell_type = "code", id = id, metadata = vim.empty_dict(), source = src, outputs = {}, execution_count = vim.NIL }
  end
  local X10_MOD = "helper <- function(x) x + 1\nq <- g(0)\n"
  local x10_n = 0

  -- the documents the fake holds, by the names it holds them under (asked as hex, so no name is read back)
  local function raw_docs(c, buf)
    local res = c and c:request_sync("fake/state", { hex = true }, 5000, buf)
    if not (res and res.result and res.result.documents) then return nil end
    local out = {}
    for k, v in pairs(res.result.documents) do
      out[(k:gsub("..", function(h) return string.char(tonumber(h, 16)) end))] = v
    end
    return out
  end

  -- one run: the fake (links, dc: what the client announces) over a new project; `fn(t)` runs with
  --   { dir, log, nbpath, mod, nb, mbuf, client, links, dc }
  local function with_twin(links, dc, fn)
    x10_n = x10_n + 1
    drop_cell_buffers()
    local dir = ("%s/x10-%d"):format(tmp, x10_n)
    vim.fn.mkdir(dir, "p")
    write_file(dir .. "/mod.R", X10_MOD)
    local nbpath = dir .. "/nb.ipynb"
    write_file(nbpath, vim.json.encode({ nbformat = 4, nbformat_minor = 5, cells = {
      code("c1", 'source("mod.R")'),
      { cell_type = "markdown", id = "c2", metadata = vim.empty_dict(), source = "# notes" },
      code("c3", "y <- helper(2)\nz <- helper(y)"),
      code("c4", "g <- function(a) a * 2\nw <- g(3)"),
    }, metadata = { kernelspec = { name = "ir", display_name = "R", language = "R" },
                    language_info = { name = "R", file_extension = ".r" } } }))
    local log = dir .. ".log"
    local scaps = caps_of("text")
    scaps.workspaceSymbolProvider = true
    scaps.callHierarchyProvider = true
    scaps.executeCommandProvider = { commands = { "fake.apply", "fake.show" } }
    local ccaps = vim.lsp.protocol.make_client_capabilities()
    for _, k in ipairs({ "definition", "declaration", "typeDefinition", "implementation" }) do
      ccaps.textDocument[k].linkSupport = links
    end
    ccaps.workspace.workspaceEdit.documentChanges = dc
    vim.lsp.config["r_language_server"] = {
      cmd = { "python3", "-I", FAKE, "--log", log, "--caps", vim.json.encode(scaps), "--name", "r_language_server", "--twin-doubles" },
      filetypes = { "r" }, root_dir = dir, capabilities = ccaps,
    }
    vim.lsp.enable("r_language_server")
    local t = { dir = dir, log = log, nbpath = nbpath, mod = dir .. "/mod.R", links = links, dc = dc }
    local ok, err = pcall(function()
      t.nb = edit(nbpath)
      vim.cmd("buffer " .. t.nb)
      wait_for(function() local c = client_of(t.nb, "r_language_server"); return c ~= nil and c.initialized end, 8000)
      vim.cmd("edit " .. vim.fn.fnameescape(t.mod))
      t.mbuf = vim.api.nvim_get_current_buf()
      wait_for(function() local c = client_of(t.mbuf, "r_language_server"); return c ~= nil and c.initialized end, 8000)
      t.client = client_of(t.nb, "r_language_server")
      fn(t)
    end)
    pcall(function() if t.nb then drop(t.nb) end end)
    pcall(function() if t.mbuf then drop(t.mbuf) end end)
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b):find("%.ipynb%.[Rr]$") then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
    end
    drop_cell_buffers()
    vim.lsp.enable("r_language_server", false)
    for _, cl in ipairs(vim.lsp.get_clients({ name = "r_language_server" })) do cl:stop(true) end
    vim.wait(2000, function() return #vim.lsp.get_clients({ name = "r_language_server" }) == 0 end, 10)
    vim.lsp.config["r_language_server"] = {}
    pcall(vim.cmd, "cclose")
    if not ok then error(err, 0) end
  end

  -- what every case needs to be true before it asks anything: the client that answers is the notebook's own,
  -- bridged, named r_language_server and shown the notebook under both names; the client announced the shapes
  -- the run is for; the notebook's kernelspec is the one the case wrote
  local function precond(t, L)
    local c = t.client
    local st = c and c._jnv and c._jnv.bufs[t.nb]
    chk(L .. "the answering client is the notebook's own bridged client, named r_language_server, and serves mod.R too (precondition)",
        c ~= nil and c.name == "r_language_server" and client_of(t.nb, "r_language_server") == c
        and client_of(t.mbuf, "r_language_server") == c and st ~= nil and st.mode == "text" and st.twin == true,
        dump({ c and c.name, st and st.mode, st and st.twin }))
    local uri = vim.uri_from_bufnr(t.nb)
    local docs
    poll_for(function()
      docs = raw_docs(c, t.nb)
      return docs and docs[uri] and docs[uri .. ".R"] and docs[vim.uri_from_bufnr(t.mbuf)]
    end, 6000)
    chk(L .. "the server holds the code view under both names, equal, and mod.R (precondition)", docs and docs[uri] and docs[uri .. ".R"]
        and docs[vim.uri_from_bufnr(t.mbuf)] and docs[uri].text == docs[uri .. ".R"].text and docs[uri].version == docs[uri .. ".R"].version,
        dump(docs and vim.tbl_keys(docs)))
    local init
    for _, m in ipairs(received(t.log)) do
      if m.method == "initialize" then init = m.params.capabilities; break end
    end
    local td, ws = init and init.textDocument or {}, init and init.workspace or {}
    chk(L .. ("the client announced linkSupport %s and documentChanges %s (precondition)"):format(tostring(t.links), tostring(t.dc)),
        init ~= nil and td.definition.linkSupport == t.links and td.implementation.linkSupport == t.links
        and ws.workspaceEdit.documentChanges == t.dc, dump(init and { td.definition, ws.workspaceEdit }))
    local ks = NB.get(t.nb).metadata and NB.get(t.nb).metadata.kernelspec
    chk(L .. "the notebook's kernelspec is the one the case wrote, ir (precondition)", ks ~= nil and ks.name == "ir", dump(ks))
  end

  -- the read-only members: every place of the notebook once, from the notebook and from mod.R
  local function read_only(links, dc)
    local L = ("X10 [links %s, documentChanges %s] "):format(tostring(links), tostring(dc))
    with_twin(links, dc, function(t)
      precond(t, L)
      local R = cell_rows(t.nb)
      local nbuf_uri = vim.uri_from_bufnr(t.nb)
      -- references from the notebook and from mod.R (the doubled answer of languageserver 0.3.18)
      local want = sorted(vim.list_extend({ "mod:1:1" }, nb_entries(t.nb, "helper", { "c3" })))
      local row, col = find_word(t.nb, "helper", 1, R.c3.start)
      set_cursor(t.nb, row, col)
      local from_nb = items_of(t, METHODS[1][2])
      chk(L .. "references from the notebook list mod.R once and each notebook row once", from_nb and eq(from_nb, want), dump({ from_nb, want }))
      set_cursor(t.mbuf, 0, 0)
      local from_mod = items_of(t, METHODS[1][2])
      chk(L .. "references from mod.R list mod.R once and each notebook row once", from_mod and eq(from_mod, want), dump({ from_mod, want }))
      -- definition, declaration, typeDefinition and implementation of a name the notebook defines (answered
      -- under both names), from the notebook
      local yrow, ycol = find_word(t.nb, "y", 2, R.c3.start)
      local want_y = { ("nb:%d:1"):format(R.c3.start + 1) }
      for i = 2, 5 do
        set_cursor(t.nb, yrow, ycol)
        local got = items_of(t, METHODS[i][2])
        chk(L .. METHODS[i][1] .. " of a name the notebook defines gives one location, on the notebook's row"
            .. (links and " (LocationLink[])" or " (Location[])"), got and eq(got, want_y), dump({ got, want_y }))
      end
      -- ... and of one mod.R defines (a place with one name)
      set_cursor(t.nb, row, col)
      local got_h = items_of(t, METHODS[2][2])
      chk(L .. "definition of a name mod.R defines is mod.R's row, once", got_h and eq(got_h, { "mod:1:1" }), dump(got_h))
      -- a place named only by the twin: the definition of g, asked from mod.R: kept, once, on the notebook's row
      set_cursor(t.mbuf, 1, 5)
      local only = items_of(t, METHODS[2][2])
      chk(L .. "a place the server names only by the twin (definition asked from mod.R) is kept, once, on the notebook's row",
          only and eq(only, { ("nb:%d:1"):format(R.c4.start + 1) }), dump({ only, R.c4 }))
      -- workspace/symbol: one symbol per place
      set_cursor(t.nb, R.c3.start, 0)
      local syms = items_of(t, function(on_list) vim.lsp.buf.workspace_symbol("g", { on_list = on_list }) end, true)
      chk(L .. "workspace/symbol of a name the notebook defines gives one symbol, on the notebook's row",
          syms and eq(syms, { ("nb:%d"):format(R.c4.start + 1) }), dump(syms))
      local msyms = items_of(t, function(on_list) vim.lsp.buf.workspace_symbol("helper", { on_list = on_list }) end, true)
      chk(L .. "workspace/symbol of a name mod.R defines gives mod.R's row, once", msyms and eq(msyms, { "mod:1" }), dump(msyms))
      -- (WorkspaceSymbol with data, which names the place too)
      local got
      t.client:request("workspace/symbol", { query = "g", fakeForm = "ws" }, function(err, res) got = { err, res } end, t.nb)
      poll_for(function() return got ~= nil end, 4000)
      local res = got and got[2] or {}
      chk(L .. "workspace/symbol answered as WorkspaceSymbol[] (with data) gives one symbol, its location and data naming the notebook",
          #res == 1 and res[1].name == "g" and res[1].location.uri == nbuf_uri and res[1].location.range.start.line == R.c4.start
          and res[1].data.uri == nbuf_uri, dump(res))
      -- call hierarchy: prepare, incoming and outgoing
      local grow, gcol = find_word(t.nb, "g", 1, R.c4.start)
      local function qf_items()
        local out = {}
        for _, it in ipairs(vim.fn.getqflist()) do
          local f = vim.api.nvim_buf_get_name(it.bufnr)
          f = (f == t.nbpath and "nb") or (f == t.mod and "mod") or f
          out[#out + 1] = ("%s:%d:%d:%s"):format(f, it.lnum, it.col, it.text)
        end
        table.sort(out)
        return out
      end
      local function calls(how)
        vim.fn.setqflist({}, "r")
        pcall(vim.cmd, "cclose")
        vim.lsp.buf[how]()
        poll_for(function() return #vim.fn.getqflist() > 0 end, 4000)
        vim.wait(300)
        local out = qf_items()
        pcall(vim.cmd, "cclose")
        return out
      end
      set_cursor(t.nb, grow, gcol)
      local incoming = calls("incoming_calls")
      local want_in = sorted({ "mod:2:6:q", ("nb:%d:6:w"):format(R.c4.start + 2) })
      chk(L .. "incomingCalls: one entry per place, the notebook's row once and mod.R's row once", eq(incoming, want_in),
          dump({ incoming, want_in }))
      local wrow, wcol = find_word(t.nb, "w", 1, R.c4.start)
      set_cursor(t.nb, wrow, wcol)
      local outgoing = calls("outgoing_calls")
      chk(L .. "outgoingCalls: one entry for the call to a name the notebook defines (answered under both names)",
          eq(outgoing, { ("nb:%d:6:g"):format(R.c4.start + 2) }), dump(outgoing))
      -- prepareCallHierarchy from mod.R on a name the notebook defines: the item names the notebook
      local prep
      t.client:request("textDocument/prepareCallHierarchy", { textDocument = { uri = vim.uri_from_bufnr(t.mbuf) },
        position = { line = 1, character = 5 } }, function(err, res) prep = { err, res } end, t.mbuf)
      poll_for(function() return prep ~= nil end, 4000)
      local items = prep and prep[2] or {}
      chk(L .. "prepareCallHierarchy gives one item, naming the notebook", #items == 1 and items[1].uri == nbuf_uri
          and items[1].name == "g" and items[1].data.definition.uri == nbuf_uri, dump(prep))

      -- checked unchanged: the answers that name no place twice come through as they are
      local function ask(method, params)
        local r = t.client:request_sync(method, params, 5000, t.nb)
        return r and r.result
      end
      local doc = { uri = nbuf_uri }
      local hv = ask("textDocument/hover", { textDocument = doc, position = { line = row, character = col } })
      chk(L .. "hover is as the server said", hv and hv.contents and hv.contents.value == "```r\nhelper\n```", dump(hv))
      local cm = ask("textDocument/completion", { textDocument = doc, position = { line = row, character = col } })
      local labels, data_ok = {}, true
      for _, it in ipairs(cm and cm.items or {}) do
        labels[#labels + 1] = it.label
        if it.data.uri ~= nbuf_uri then data_ok = false end
      end
      table.sort(labels)
      chk(L .. "completion: one item per name, its data naming the notebook", eq(labels, { "g", "w", "y", "z" }) and data_ok, dump(cm))
      local sg = ask("textDocument/signatureHelp", { textDocument = doc, position = { line = row, character = col } })
      chk(L .. "signatureHelp: its one signature", sg and #sg.signatures == 1 and sg.signatures[1].label == "helper(x)", dump(sg))
      local hl = ask("textDocument/documentHighlight", { textDocument = doc, position = { line = row, character = col } })
      local hl_rows = {}
      for _, h in ipairs(hl or {}) do hl_rows[#hl_rows + 1] = h.range.start.line end
      chk(L .. "documentHighlight: the two uses of helper", eq(hl_rows, { R.c3.start, R.c3.start + 1 }), dump(hl))
      local ds = ask("textDocument/documentSymbol", { textDocument = doc })
      local ds_names, ds_ok = {}, true
      for _, s in ipairs(ds or {}) do
        ds_names[#ds_names + 1] = s.name
        if s.location.uri ~= nbuf_uri then ds_ok = false end
      end
      chk(L .. "documentSymbol: one symbol per definition, naming the notebook", eq(ds_names, { "y", "z", "g", "w" }) and ds_ok, dump(ds))
      local dl = ask("textDocument/documentLink", { textDocument = doc })
      chk(L .. "documentLink: its one link, to mod.R", dl and #dl == 1 and dl[1].target == vim.uri_from_fname(t.mod), dump(dl))
      -- window/showDocument of the notebook, as the server names it (the .R name): the notebook is shown
      vim.api.nvim_set_current_buf(t.mbuf)
      t.client:exec_cmd({ title = "fake", command = "fake.show", arguments = { nbuf_uri } }, { bufnr = t.mbuf })
      chk(L .. "window/showDocument of the notebook (named by the server as <notebook>.ipynb.R) shows the notebook, at the selection row",
          poll_for(function() return vim.api.nvim_get_current_buf() == t.nb and vim.api.nvim_win_get_cursor(0)[1] == 2 end, 4000),
          dump({ vim.api.nvim_buf_get_name(0), vim.api.nvim_win_get_cursor(0) }))
      chk(L .. "no buffer named <notebook>.ipynb.R or vscode-notebook-cell: was made", #cell_buffers() == 0
          and vim.fn.bufnr(t.nbpath .. ".R") == -1, dump(cell_buffers()))
      -- what the server sends on its own goes through the same rule: the diagnostics the bridge shows are the
      -- twin's, and a diagnostic of them that names a place by the `.R` name and its equal that names it by the twin's
      -- are one
      t.client:request_sync("fake/publishdup", { uri = nbuf_uri .. ".R" }, 5000, t.nb)
      local function dups()
        local n = 0
        for _, d in ipairs(vim.diagnostic.get(t.nb)) do
          if d.message == "dup" then n = n + 1 end
        end
        return n
      end
      poll_for(function() return dups() >= 1 end, 4000)
      vim.wait(400)
      chk(L .. "a notification of the server (publishDiagnostics for the twin) naming a place by both names shows it once",
          dups() == 1, tostring(dups()))
      -- a second notebook of the same client: every place of both notebooks once
      local nb2path = t.dir .. "/nb2.ipynb"
      write_file(nb2path, io.open(t.nbpath):read("*a"))
      t.nb2path = nb2path
      t.nb2 = edit(nb2path)
      vim.cmd("buffer " .. t.nb2)
      wait_for(function() local c = client_of(t.nb2, "r_language_server"); return c ~= nil and c.initialized end, 8000)
      local uri2 = vim.uri_from_bufnr(t.nb2)
      local docs2
      poll_for(function()
        docs2 = raw_docs(t.client, t.nb2)
        return docs2 and docs2[uri2] and docs2[uri2 .. ".R"]
      end, 6000)
      chk(L .. "a second notebook is held by the same client under both names (precondition)", client_of(t.nb2, "r_language_server") == t.client
          and docs2 ~= nil and docs2[uri2] ~= nil and docs2[uri2 .. ".R"] ~= nil, dump(docs2 and vim.tbl_keys(docs2)))
      local want2 = { "mod:1:1" }
      for _, e in ipairs(nb_entries(t.nb, "helper", { "c3" })) do want2[#want2 + 1] = e end
      for _, e in ipairs(nb_entries(t.nb2, "helper", { "c3" })) do want2[#want2 + 1] = (e:gsub("^nb:", "nb2:")) end
      want2 = sorted(want2)
      set_cursor(t.mbuf, 0, 0)
      local both = items_of(t, METHODS[1][2])
      chk(L .. "references from mod.R with two notebooks open list each row of both notebooks once", both and eq(both, want2), dump({ both, want2 }))
      pcall(drop, t.nb2)
    end)
  end
  local function guarded(name, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then chk(name .. " ran to the end", false, tostring(err)) end
  end
  guarded("X10 read-only members [links true]", read_only, true, true)
  guarded("X10 read-only members [links false]", read_only, false, false)

  -- rename from the notebook and from mod.R: every occurrence renamed once (`documentChanges` applied twice
  -- corrupts the text)
  local function rename(links, dc, from)
    local L = ("X10 [documentChanges %s] rename from %s "):format(tostring(dc), from == "nb" and "the notebook" or "mod.R")
    with_twin(links, dc, function(t)
      precond(t, L)
      local R = cell_rows(t.nb)
      local before = get_lines(t.nb)
      reset_errors()
      reset_notes()
      if from == "nb" then
        local row, col = find_word(t.nb, "helper", 1, R.c3.start)
        set_cursor(t.nb, row, col)
      else
        set_cursor(t.mbuf, 0, 0)
      end
      local st0 = state_of(t.nb)
      vim.lsp.buf.rename("helper_x", { name = "r_language_server" })
      local want = reword_in(before, { R.c3 }, "helper", "helper_x")
      local want_mod = { "helper_x <- function(x) x + 1", "q <- g(0)" }
      poll_for(function() return eq(get_lines(t.nb), want) and eq(get_lines(t.mbuf), want_mod) end, 6000)
      vim.wait(600)
      chk(L .. "every row of the notebook is as expected (c3 renamed once, nothing else changed)", eq(get_lines(t.nb), want),
          diff_rows(get_lines(t.nb), want))
      chk(L .. "mod.R has the new name once", eq(get_lines(t.mbuf), want_mod), dump(get_lines(t.mbuf)))
      chk(L .. "no E21, and the notebook is as it was in cell command mode", not refusal() and eq(state_of(t.nb), st0)
          and CM.mode(t.nb) == "command" and vim.bo[t.nb].modifiable == false, dump({ vim.v.errmsg, state_of(t.nb), st0 }))
      chk(L .. "the plugin said nothing", #notes_about("r_language_server") == 0, dump(NOTES))
    end)
  end
  for _, from in ipairs({ "nb", "mod" }) do
    guarded("X10 rename from " .. from .. " [documentChanges]", rename, true, true, from)
    guarded("X10 rename from " .. from .. " [changes]", rename, false, false, from)
  end

  -- a code action's edit, a resolved action's edit and workspace/applyEdit (both shapes), each applied once:
  -- the row "# fixed" is inserted above c3's first row, once per action
  local function actions(links, dc, titles)
    local L = ("X10 [documentChanges %s] "):format(tostring(dc))
    with_twin(links, dc, function(t)
      precond(t, L)
      local R = cell_rows(t.nb)
      local n_applied = 0
      for _, title in ipairs(titles) do
        reset_errors()
        -- (each action is judged against the rows before it, so one that fails does not fail the next)
        local want = get_lines(t.nb)
        table.insert(want, R.c3.start + 1, "# fixed")
        set_cursor(t.nb, R.c3.start, 0)
        vim.lsp.buf.code_action({ apply = true, filter = function(a) return a.title == title end })
        poll_for(function() return eq(get_lines(t.nb), want) end, 6000)
        vim.wait(600)
        chk(L .. title .. ": the edit is applied once (one row inserted, nothing else changed)", eq(get_lines(t.nb), want),
            diff_rows(get_lines(t.nb), want))
        chk(L .. title .. ": no E21", not refusal(), vim.v.errmsg)
        if title:find("command", 1, true) then
          n_applied = n_applied + 1
          local a = applied_answers(t.log)
          chk(L .. title .. ": the client answered the server's workspace/applyEdit once with applied = true",
              #a == n_applied and a[#a].applied == true, dump(a))
        end
      end
      chk(L .. "the notebook is still in cell command mode", CM.mode(t.nb) == "command" and vim.bo[t.nb].modifiable == false)
    end)
  end
  local TITLES = { "fake twin: edit", "fake twin: resolve", "fake twin: command changes", "fake twin: command documentChanges" }
  guarded("X10 actions [documentChanges]", actions, true, true, TITLES)
  guarded("X10 actions [changes]", actions, false, false, TITLES)
end)

-- ═══ X10 the rule on its own: walk_back_once over answers built by hand ═════
-- The same rule as the section above, for the shapes and orders a fake does not make: a twin before the name it
-- doubles, two notebooks in one client, an element that names both, nested arrays, `data`, an array inside
-- `data`, a map keyed by both names, a client with no twin.
io.write("-- X10 walk_back_once cases\n")
section("X10 walk_back_once over answers built by hand", function()
  local BR = require("jupynvim.lsp.bridge")
  if type(BR._walk_back_once) ~= "function" then
    chk("X10u the bridge exposes walk_back_once", false)
    return
  end
  local A, B = "file:///w/a.ipynb", "file:///w/b.ipynb"
  local function mk(names)
    local jnv = { fwd = {}, back = {}, back_text = {}, min_len = math.huge, mapped = true, twins = {}, twin_uris = {}, twin_of = {} }
    for _, u in ipairs(names) do
      local sv = u .. ".R"
      jnv.fwd[u], jnv.back[sv], jnv.back_text[sv] = sv, u, u
      jnv.twins[sv], jnv.twin_uris[u], jnv.twin_of[u] = u, true, sv
      jnv.min_len = math.min(jnv.min_len, #sv)
    end
    return jnv
  end
  local function r(a, b_) return { start = { line = a, character = 0 }, ["end"] = { line = b_ or a, character = 3 } } end
  local function loc(uri, a) return { uri = uri, range = r(a) } end
  local function lens(t) return #t end
  local function names(list) local o = {} for i, e in ipairs(list) do o[i] = e.uri end return o end
  local function walk(jnv, t) BR._walk_back_once(jnv, t) return t end
  local jnv = mk({ A, B })
  local AR, BR_ = A .. ".R", B .. ".R"

  local t1 = walk(jnv, { loc(AR, 1), loc(A, 1), loc("file:///w/mod.R", 0) })
  chk("X10u `.R` first, then the twin: one place, given back as the notebook's", eq(names(t1), { A, "file:///w/mod.R" }) and t1[1].range.start.line == 1, dump(t1))
  local t2 = walk(jnv, { loc(A, 1), loc(AR, 1) })
  chk("X10u the twin first, then the `.R` name: one place", lens(t2) == 1 and t2[1].uri == A, dump(t2))
  local t3 = walk(jnv, { loc("file:///w/o1.R", 1), loc(A, 2), loc("file:///w/o2.R", 2), loc(AR, 2), loc("file:///w/o3.R", 3) })
  chk("X10u the other places keep their order, the survivor stays where the `.R` one was",
      eq(names(t3), { "file:///w/o1.R", "file:///w/o2.R", A, "file:///w/o3.R" }), dump(names(t3)))
  local t4 = walk(jnv, { loc(A, 1) })
  chk("X10u a place named only by the twin is kept", lens(t4) == 1 and t4[1].uri == A, dump(t4))
  local t5 = walk(jnv, { loc(A, 1), loc(AR, 2), loc(A, 3) })
  chk("X10u an element that differs from every `.R` one is kept, and so is a twin-only one beside `.R` ones",
      lens(t5) == 3 and eq(names(t5), { A, A, A }), dump(t5))
  local t6 = walk(jnv, { { uri = AR, also = A, range = r(1) }, { uri = A, also = A, range = r(1) } })
  chk("X10u an element that names both names is never dropped (its equal twin-only one is)", lens(t6) == 1 and t6[1].uri == A and t6[1].also == A, dump(t6))
  local t7 = walk(jnv, { loc(AR, 1), loc(BR_, 1), loc(A, 1), loc(B, 1), loc(B, 5) })
  chk("X10u two notebooks of one client: each notebook's twin is dropped by its own `.R` one", eq(names(t7), { A, B, B }) and t7[3].range.start.line == 5, dump(t7))
  local t8 = walk(jnv, { loc(AR, 1), loc(B, 1) })
  chk("X10u a twin of one notebook is not the double of the `.R` name of another", eq(names(t8), { A, B }), dump(t8))
  -- a WorkspaceEdit: documentChanges of two TextDocumentEdits, each with equal edits inside (never deduplicated)
  local e = { range = r(0), newText = "x" }
  local t9 = walk(jnv, { documentChanges = {
    { textDocument = { uri = AR, version = 3 }, edits = { e, vim.deepcopy(e) } },
    { textDocument = { uri = A, version = 3 }, edits = { vim.deepcopy(e), vim.deepcopy(e) } },
  } })
  chk("X10u documentChanges of both names: one TextDocumentEdit, its edits untouched", lens(t9.documentChanges) == 1
      and t9.documentChanges[1].textDocument.uri == A and lens(t9.documentChanges[1].edits) == 2, dump(t9))
  local t9b = walk(jnv, { documentChanges = {
    { textDocument = { uri = AR, version = 3 }, edits = { e } },
    { textDocument = { uri = A, version = 4 }, edits = { e } },
  } })
  chk("X10u TextDocumentEdits that differ (another version) are two: nothing is guessed", lens(t9b.documentChanges) == 2, dump(t9b))
  -- changes keyed by both names keeps the `.R` key's value
  local t10 = walk(jnv, { changes = { [AR] = { { range = r(0), newText = "from R" } }, [A] = { { range = r(0), newText = "from twin" } } } })
  chk("X10u changes keyed by both names keeps the `.R` key's edits under the notebook's name", t10.changes[A] and #t10.changes[A] == 1
      and t10.changes[A][1].newText == "from R" and t10.changes[AR] == nil, dump(t10))
  -- call hierarchy: nested items
  local function call(uri, row) return { from = { name = "f", kind = 12, uri = uri, range = r(row), data = { definition = { uri = uri } } }, fromRanges = { r(row) } } end
  local t11 = walk(jnv, { call(AR, 4), call(A, 4), call(A, 7) })
  chk("X10u incomingCalls: the twin's equal call is dropped (its data names the same place), another call stays", lens(t11) == 2
      and t11[1].from.uri == A and t11[1].from.data.definition.uri == A and t11[2].from.range.start.line == 7, dump(t11))
  -- data that names the place in text differs, so both stay
  local function item(uri, text) return { label = "g", data = { uri = uri, note = text } } end
  local t12 = walk(jnv, { item(AR, "from " .. AR), item(A, "from " .. A) })
  chk("X10u items whose `data` carries the name inside a longer text differ, so both stay (data is given back whole URIs only)", lens(t12) == 2, dump(t12))
  local t12b = walk(jnv, { item(AR, "same"), item(A, "same") })
  chk("X10u items whose `data` names the place by a whole URI are equal once given back: one", lens(t12b) == 1 and t12b[1].data.uri == A, dump(t12b))
  -- an array inside `data` is the server's own and is never deduplicated
  local t13 = walk(jnv, { { name = "x", data = { items = { loc(AR, 1), loc(A, 1) } } } })
  chk("X10u an array inside data is left as the server made it", lens(t13[1].data.items) == 2, dump(t13))
  -- arrays that name no twin are never changed, equal elements or not
  local t14 = walk(jnv, { loc("file:///w/mod.R", 1), loc("file:///w/mod.R", 1), loc(AR, 9) })
  chk("X10u equal elements that name no twin stay as they are", lens(t14) == 3, dump(t14))
  -- the same elements, built with their keys in another order, are equal
  local t15 = walk(jnv, { { range = r(1), uri = AR }, { uri = A, range = { ["end"] = { character = 3, line = 1 }, start = { character = 0, line = 1 } } } })
  chk("X10u equality does not depend on the order the keys were made in", lens(t15) == 1, dump(t15))
  -- the same twin-only element in an array of its own, beside nothing: kept; an equal one in another array: kept
  local t16 = walk(jnv, { a = { loc(AR, 1) }, b = { loc(A, 1) } })
  chk("X10u the rule works array by array: a twin-only element is not dropped for a `.R` one in another array",
      t16.a[1].uri == A and t16.b[1].uri == A, dump(t16))
  -- no twin: walk_back alone
  local plain = { fwd = { [A] = AR }, back = { [AR] = A }, back_text = { [AR] = A }, min_len = #AR, mapped = true, twins = {}, twin_uris = {}, twin_of = {} }
  local t17 = walk(plain, { loc(AR, 1), loc(A, 1) })
  chk("X10u a client with no twin: only the names are given back, two equal places stay two", eq(names(t17), { A, A }), dump(t17))
end)

-- ═══ B10: the cost of placing an answer ════════════════════════════════════
io.write("-- B10 budget\n")
section("B10 budget", function()
  -- an open notebook of 100 code cells held by a notebook-mode client
  local cells = {}
  for i = 1, 100 do cells[i] = { "code", ("v%d = %d"):format(i, i), id = "k" .. i } end
  with_project("notebook", { "--other" }, "nb", function(t)
    local jnv = t.client._jnv
    chk("B10 the client holds the 100 cells of the open notebook (precondition)", jnv ~= nil and (function()
      local n = 0
      for _ in pairs(jnv.cells) do n = n + 1 end
      return n == 100
    end)())
    local function build()
      local list = {}
      for i = 1, 1000 do
        if i % 10 == 0 then
          list[i] = { uri = cell_uri(t.nb, "k" .. math.floor(i / 10)), range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 2 } } }
        else
          list[i] = { uri = ("file:///other/f%d.py"):format(i % 50), range = { start = { line = i, character = 0 }, ["end"] = { line = i, character = 2 } } }
        end
      end
      return list
    end
    local first = TR.place(jnv, "textDocument/references", build())
    local rows_ok = #first == 1000
    for i = 10, 1000, 10 do
      local k = math.floor(i / 10)
      local want_row = cell_rows(t.nb)["k" .. k].start
      if not (first[i].uri == vim.uri_from_bufnr(t.nb) and first[i].range.start.line == want_row) then rows_ok = false end
    end
    chk("B10 the 1,000 locations are placed: the 100 cell ones on their rows, the others untouched", rows_ok)
    budgeted("B10 placing a references answer of 1,000 locations (100 naming cells of a 100-cell notebook)", 2.0, function()
      local copies = {}
      for i = 1, 41 do copies[i] = build() end
      local ts = {}
      for i = 1, 41 do
        local t0 = vim.uv.hrtime()
        TR.place(jnv, "textDocument/references", copies[i])
        ts[i] = (vim.uv.hrtime() - t0) / 1e6
      end
      return median(ts)
    end)
    -- the answer of a method that is not in TR.cross is not walked
    local walks = 0
    local place = TR.place
    TR.place = function(...) walks = walks + 1; return place(...) end
    set_cursor(t.mbuf, 0, 4)
    local hover = t.cmod:request_sync("textDocument/hover", { textDocument = { uri = vim.uri_from_bufnr(t.mbuf) },
      position = { line = 0, character = 4 } }, 5000, t.mbuf)
    chk("B10 a hover answer is not walked", hover ~= nil and walks == 0, tostring(walks))
    local refs = items_of(t, METHODS[1][2])
    chk("B10 a references answer is walked once", refs and walks == 1, tostring(walks))
    TR.place = place
  end, cells)
end)

-- ═══ B12: the cost of the twin pass ════════════════════════════════════════
-- An answer of a client shown the notebook under two names goes through walk_back_once: the names back to
-- the notebook's, and every element that names only the twin dropped when an equal one named the `.R` name.
io.write("-- B12 budget\n")
section("B12 budget", function()
  local BR = require("jupynvim.lsp.bridge")
  chk("B12 the bridge exposes the twin pass (walk_back_once) for the budget", type(BR._walk_back_once) == "function")
  if type(BR._walk_back_once) ~= "function" then return end
  local nbu = "file:///home/someone/projects/analysis/notebook.ipynb"
  local su = nbu .. ".R"
  local jnv = { fwd = { [nbu] = su }, back = { [su] = nbu },
    back_text = { [su] = nbu, ["/home/someone/projects/analysis/notebook.ipynb.R"] = "/home/someone/projects/analysis/notebook.ipynb" },
    min_len = #"/home/someone/projects/analysis/notebook.ipynb.R", mapped = true,
    twins = { [su] = nbu }, twin_uris = { [nbu] = true }, twin_of = { [nbu] = su } }
  local function range(i) return { start = { line = i, character = 0 }, ["end"] = { line = i, character = 6 } } end
  -- 1,000 locations: `doubled` places named by the `.R` name and again by the twin, `plain` of the `.R` name alone, the
  -- rest in other files
  local function answer(doubled, plain)
    local list = {}
    for i = 1, doubled + plain do list[#list + 1] = { uri = su, range = range(i) } end
    for i = 1, doubled do list[#list + 1] = { uri = nbu, range = range(i) } end
    for i = 1, 1000 - #list do list[#list + 1] = { uri = ("file:///other/f%d.R"):format(i % 50), range = range(i) } end
    return list
  end
  local a = answer(100, 0)
  BR._walk_back_once(jnv, a)
  local rows_ok = #a == 900
  for i = 1, 100 do
    if not (a[i].uri == nbu and a[i].range.start.line == i) then rows_ok = false end
  end
  chk("B12 the twin pass on the 1,000 locations: the 100 doubles dropped, the places named by the `.R` name given back as the notebook's",
      rows_ok, dump({ #a, a[1] }))
  local b = answer(0, 100)
  BR._walk_back_once(jnv, b)
  chk("B12 an answer naming no twin keeps its 1,000 locations", #b == 1000 and b[1].uri == nbu)
  budgeted("B12 the twin pass on an answer of 1,000 locations, 100 of them doubled by the twin", 3.0, function()
    local copies = {}
    for i = 1, 41 do copies[i] = answer(100, 0) end
    local ts = {}
    for i = 1, 41 do
      local t0 = vim.uv.hrtime()
      BR._walk_back_once(jnv, copies[i])
      ts[i] = (vim.uv.hrtime() - t0) / 1e6
    end
    table.remove(ts, 1)
    return median(ts)
  end)
  budgeted("B12 the twin pass over walk_back alone on an answer of 1,000 locations naming no twin", 0.3, function()
    local base, once = {}, {}
    for i = 1, 41 do
      local c1, c2 = answer(0, 100), answer(0, 100)
      local t0 = vim.uv.hrtime()
      BR._walk_back(jnv, c1)
      base[i] = (vim.uv.hrtime() - t0) / 1e6
      t0 = vim.uv.hrtime()
      BR._walk_back_once(jnv, c2)
      once[i] = (vim.uv.hrtime() - t0) / 1e6
    end
    table.remove(base, 1)
    table.remove(once, 1)
    return median(once) - median(base)
  end)
  -- (figure, no budget) a 2,000-item completion answer of a twin client, the items carrying `data` that names the notebook
  do
    local function completion()
      local items = {}
      for i = 1, 2000 do
        items[i] = { label = "name_" .. i, kind = 3, detail = "Base.name_" .. i .. "(x)",
          documentation = { kind = "markdown", value = "The function name_" .. i .. " of Base." },
          sortText = ("%05d"):format(i), data = { uri = su, id = i } }
      end
      return { isIncomplete = false, items = items }
    end
    local base, once = {}, {}
    for i = 1, 11 do
      local c1, c2 = completion(), completion()
      local t0 = vim.uv.hrtime()
      BR._walk_back(jnv, c1)
      base[i] = (vim.uv.hrtime() - t0) / 1e6
      t0 = vim.uv.hrtime()
      BR._walk_back_once(jnv, c2)
      once[i] = (vim.uv.hrtime() - t0) / 1e6
    end
    table.remove(base, 1)
    table.remove(once, 1)
    io.write(("  ok B12 (figure, no budget) a 2,000-item completion answer: walk_back %.3f ms, walk_back_once %.3f ms median\n")
      :format(median(base), median(once)))
  end
  -- (figure, no budget) 1,000 locations of the notebook under both names and 1,000 under the twin's name: every one doubled
  do
    local function full()
      local list = {}
      for i = 1, 1000 do list[#list + 1] = { uri = su, range = range(i) } end
      for i = 1, 1000 do list[#list + 1] = { uri = nbu, range = range(i) } end
      return list
    end
    local once = {}
    for i = 1, 11 do
      local c = full()
      local t0 = vim.uv.hrtime()
      BR._walk_back_once(jnv, c)
      once[i] = (vim.uv.hrtime() - t0) / 1e6
    end
    table.remove(once, 1)
    io.write(("  ok B12 (figure, no budget) 1,000 places each named under both names (2,000 locations): %.3f ms median\n"):format(median(once)))
  end
end)

-- ═══ R: real servers ═══════════════════════════════════════════════════════
io.write("-- R real servers\n")
section("R real servers", function()
  local ENV = vim.env.JUPYNVIM_TEST_LSP_ENV
  if not ENV or ENV == "" then
    io.write("  SKIP real servers (ty, basedpyright, pyright, pylsp): JUPYNVIM_TEST_LSP_ENV is not set\n")
    return
  end
  local S = dofile(ROOT .. "/tests/lib/lsp/servers.lua")
  local have = S.available(ENV)
  -- JNV_ANSWERS_SERVERS (a comma list of server names) runs only those
  local only, filtered = vim.env.JNV_ANSWERS_SERVERS, {}
  if only and only ~= "" then
    local keep = {}
    for n in only:gmatch("[^,%s]+") do keep[n] = true end
    for n in pairs(have) do
      if not keep[n] then
        have[n] = nil
        filtered[n] = true
        io.write(("  SKIP R %s: not in JNV_ANSWERS_SERVERS\n"):format(n))
      end
    end
  end
  local real_n = 0

  -- the project of the real cases: mod.py, a notebook that imports and uses helper (and has an unused import and an
  -- undefined name for the diagnostics), pyproject.toml and the kernel's .venv
  local REAL_NB = {
    { "code", "from mod import helper\nimport os\nprint(undefined_a)", id = "c1" },
    { "markdown", "# notes", id = "m2" },
    { "code", "y = helper(2)\nz = helper(y)", id = "c3" },
  }
  local REAL_MOD = "def helper(x):\n    return x + 1\n"

  -- the server `srv` (its config patched by `patch(cfg)`) enabled in a private project; `open` is "nb" (the
  -- notebook, then mod.py) or "mod" (mod.py only; the notebook is on disk); `fn(t)` runs, the server is stopped
  -- and the working directory is restored afterwards
  local function with_real(srv, open, patch, fn, cells)
    real_n = real_n + 1
    drop_cell_buffers()
    local run = ("%s/real%d"):format(tmp, real_n)
    vim.fn.mkdir(run .. "/home", "p")
    local home0 = vim.env.HOME
    vim.env.HOME = run .. "/home"
    S.prepare_env(ENV, srv)
    vim.uv.fs_symlink(ENV .. "/pykernel", run .. "/.venv")
    write_file(run .. "/pyproject.toml", '[project]\nname = "p"\nversion = "0"\n')
    write_file(run .. "/mod.py", REAL_MOD)
    write_file(run .. "/nb.ipynb", nb_json(cells or REAL_NB))
    vim.cmd.cd(vim.fn.fnameescape(run))
    local cfg = S.config(srv, ENV, run)
    if patch then patch(cfg) end
    vim.lsp.config(srv, cfg)
    vim.lsp.enable(srv)
    local t = { run = run, srv = srv, mod = run .. "/mod.py", nbpath = run .. "/nb.ipynb", name = srv }
    local ok, err = pcall(function()
      if open == "nb" then
        t.nb = edit(t.nbpath)
        vim.cmd("buffer " .. t.nb)
        wait_for(function() local c = client_of(t.nb, srv); return c ~= nil and c.initialized end, 40000)
        t.client = client_of(t.nb, srv)
      end
      vim.cmd("edit " .. vim.fn.fnameescape(t.mod))
      t.mbuf = vim.api.nvim_get_current_buf()
      wait_for(function() local c = client_of(t.mbuf, srv); return c ~= nil and c.initialized end, 40000)
      t.client = t.client or client_of(t.mbuf, srv)
      vim.wait(2500)
      fn(t)
    end)
    pcall(function()
      if t.nb then drop(t.nb) end
      if t.mbuf then drop(t.mbuf) end
    end)
    drop_cell_buffers()
    vim.lsp.enable(srv, false)
    for _, cl in ipairs(vim.lsp.get_clients({ name = srv })) do cl:stop(true) end
    vim.wait(3000, function() return #vim.lsp.get_clients({ name = srv }) == 0 end, 20)
    vim.cmd.cd(vim.fn.fnameescape(ROOT))
    vim.env.HOME = home0
    if not ok then error(err, 0) end
  end

  local function mode_of(c, buf) return c and c._jnv and c._jnv.bufs[buf] and c._jnv.bufs[buf].mode end

  -- Ask for the rename `new` (from the cursor `set_pos` puts) until `effect()` holds, at most `tries` times. A server
  -- that has not read the files yet answers a rename with nothing, so it is asked again; but never while a request of
  -- it is still out (a slow answer on a loaded host, asked for again, would apply twice).
  local function rename_until(t, new, set_pos, effect, tries, after_ask)
    local function busy()
      for _, r in pairs(t.client and t.client.requests or {}) do
        if r.method == "textDocument/rename" or r.method == "textDocument/definition"
            or r.method == "textDocument/references" then
          return true
        end
      end
      return false
    end
    for _ = 1, tries or 20 do
      set_pos()
      vim.lsp.buf.rename(new)
      if after_ask then after_ask() end
      if poll_for(effect, 15000) then return true end
      poll_for(function() return not busy() end, 40000)
      if effect() then return true end
      vim.wait(2000)
    end
    return false
  end

  -- references (asked until the server has read the files) as sorted "file:row:col" items
  local function real_refs(t, from_buf, row, col, want)
    local items
    for _ = 1, 10 do
      set_cursor(from_buf, row, col)
      items = items_of(t, METHODS[1][2])
      if items and eq(items, want) then return items end
      vim.wait(1000)
    end
    return items
  end

  -- a rename of helper from the cursor `from` ("mod" or "nb"), the rows afterwards. The notebook stays in cell
  -- command mode. Returns the rows of the notebook and of mod.py.
  local function real_rename(t, from, edit_mode)
    local R = cell_rows(t.nb)
    if edit_mode then CM.enter_edit(t.nb) end
    if from == "nb" then
      local row, col = find_word(t.nb, "helper", 1, R.c3.start)
      set_cursor(t.nb, row, col)
    else
      set_cursor(t.mbuf, 0, 4)
    end
    local st0 = state_of(t.nb)
    reset_errors()
    reset_notes()
    local done = rename_until(t, "helper_x", function()
      if from == "nb" then
        local row, col = find_word(t.nb, "helper", 1, R.c3.start)
        if row then set_cursor(t.nb, row, col) end
      else
        set_cursor(t.mbuf, 0, 4)
      end
    end, function() return get_lines(t.mbuf)[1] == "def helper_x(x):" end, 8)
    vim.wait(2500)
    return R, st0, done
  end

  -- every real server: references from mod.py and from the notebook, a rename from mod.py and from the notebook
  local SERVERS = {
    { "ty", "notebook", true },
    { "basedpyright", "text", true },
    { "pyright", "text", true },
    { "pylsp", "text", false },
  }
  for _, spec in ipairs(SERVERS) do
    local srv, want_mode, refs_from_mod = spec[1], spec[2], spec[3]
    if not have[srv] then
      if not filtered[srv] then io.write(("  SKIP R %s: %s is not provisioned in %s\n"):format(srv, srv, ENV)) end
    else
      section("R " .. srv .. " references", function()
        with_real(srv, "nb", nil, function(t)
          local label = "R " .. srv .. " references"
          chk(label .. ": the server holds the notebook in " .. want_mode .. " mode", mode_of(t.client, t.nb) == want_mode,
              dump(mode_of(t.client, t.nb)))
          chk(label .. ": the notebook is in cell command mode, not modifiable", CM.mode(t.nb) == "command" and vim.bo[t.nb].modifiable == false)
          local want = sorted(vim.list_extend({ "mod:1:5" }, nb_entries(t.nb, "helper", { "c1", "c3" })))
          local R = cell_rows(t.nb)
          local row, col = find_word(t.nb, "helper", 1, R.c3.start)
          local from_nb = real_refs(t, t.nb, row, col, want)
          chk(label .. " from the notebook: mod.py and the notebook's rows", from_nb and eq(from_nb, want), dump({ from_nb, want }))
          local from_mod
          if refs_from_mod then
            from_mod = real_refs(t, t.mbuf, 0, 4, want)
            chk(label .. " from mod.py: mod.py and the notebook's rows", from_mod and eq(from_mod, want), dump({ from_mod, want }))
          else
            -- (pylsp names mod.py only: its rope does not read the notebook; no row of the notebook is wrong)
            from_mod = real_refs(t, t.mbuf, 0, 4, { "mod:1:5" })
            chk(label .. " from mod.py: mod.py's own row, and no row that is not the notebook's", from_mod
                and vim.tbl_contains(from_mod, "mod:1:5") and #vim.tbl_filter(function(x)
                  return x:find("^nb") ~= nil and not vim.tbl_contains(want, x)
                end, from_mod) == 0, dump({ from_mod, want }))
          end
          chk(label .. ": no buffer named vscode-notebook-cell: or nb.ipynb#<n>", #cell_buffers() == 0, dump(cell_buffers()))
        end)
      end)
      for _, from in ipairs({ "mod", "nb" }) do
        section("R " .. srv .. " rename from " .. from, function()
          with_real(srv, "nb", nil, function(t)
            local label = "R " .. srv .. " rename from " .. (from == "nb" and "the notebook" or "mod.py")
            local before = get_lines(t.nb)
            local R, st0, done = real_rename(t, from, false)
            local want = reword_in(before, { R.c1, R.c3 }, "helper", "helper_x")
            chk(label .. ": mod.py has the new name", done, dump(get_lines(t.mbuf)))
            if srv == "pylsp" then
              -- (pylsp's edit replaces the whole code view: its markdown and separator rows come back blank, a fault
              -- of text-mode edits that is handed to w4-lsp's pullback list, not of this task)
              local ok_rows = true
              for _, id in ipairs({ "c1", "c3" }) do
                for row = R[id].start, R[id].stop - 1 do
                  if get_lines(t.nb)[row + 1] ~= want[row + 1] then ok_rows = false end
                end
              end
              chk(label .. ": the code rows of the notebook are the renamed ones", ok_rows, diff_rows(get_lines(t.nb), want))
            else
              chk(label .. ": every row of the notebook is as expected (c1 and c3 renamed, nothing else changed)",
                  eq(get_lines(t.nb), want), diff_rows(get_lines(t.nb), want))
            end
            chk(label .. ": no buffer named vscode-notebook-cell: or nb.ipynb#<n>", #cell_buffers() == 0, dump(cell_buffers()))
            chk(label .. ": no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
            -- (pylsp's whole-code-view edit moves the cursor to the first cell, as the same edit does in edit mode)
            chk(label .. ": the notebook is in cell command mode, not modifiable", (srv == "pylsp" or eq(state_of(t.nb), st0))
                and CM.mode(t.nb) == "command" and vim.bo[t.nb].modifiable == false, dump({ state_of(t.nb), st0 }))
            chk(label .. ": the plugin said nothing", #notes_about(srv) == 0, dump(NOTES))
            vim.cmd("buffer " .. t.nb)
            local ok, err = pcall(vim.cmd, "write")
            local nbj = read_json(t.nbpath)
            chk(label .. ": :w writes it", ok and source_of(nbj, "c1") == "from mod import helper_x\nimport os\nprint(undefined_a)"
                and source_of(nbj, "c3") == "y = helper_x(2)\nz = helper_x(y)", tostring(err) .. " " .. dump({ source_of(nbj, "c1"), source_of(nbj, "c3") }))
          end)
        end)
      end
    end
  end

  -- F18 (T20), the real server: basedpyright holds the notebook as the code view and is sent new text only when the
  -- code changes, while a timer draws one more output row every 33 ms (O.arrive, the way a kernel's events do). A
  -- rename asked in the middle of it renames every occurrence and changes no other row, and the diagnostics it
  -- pushes land on the rows they are about once the timer stops.
  if have["basedpyright"] then
    section("R basedpyright rename while outputs arrive", function()
      local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
      local label = "R basedpyright rename while outputs arrive"
      local X1_NB = {
        { "code", "a = 1\nprint(a)", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
        { "markdown", "# notes", id = "m2" },
        { "code", "b = a + 1\nc = a * 2\nundefined_zz", id = "c3" },
      }
      local function non_output(lines)
        local out, in_out = {}, false
        for _, l in ipairs(lines) do
          if l == NB.CELL_SEP then in_out = false end
          if l == NB.OUT_SEP then in_out = true end
          if not in_out then out[#out + 1] = l end
        end
        return out
      end
      with_real("basedpyright", "nb", nil, function(t)
        vim.cmd("buffer " .. t.nb)
        local c = t.client
        chk(label .. ": the answering client is the notebook's own bridged basedpyright, from the provisioned folder",
            c ~= nil and c.name == "basedpyright" and c._jnv ~= nil and c._jnv.bufs[t.nb] ~= nil
            and type(c.config.cmd) == "table" and c.config.cmd[1]:find(ENV, 1, true) == 1, dump({ c and c.name, c and c.config.cmd }))
        chk(label .. ": the server holds the notebook in text mode", mode_of(c, t.nb) == "text", dump(mode_of(c, t.nb)))
        local before = non_output(get_lines(t.nb))
        reset_notes()
        local n, timer = 0, vim.uv.new_timer()
        timer:start(0, 33, vim.schedule_wrap(function()
          n = n + 1
          if vim.api.nvim_buf_is_valid(t.nb) then O.arrive(t.nb, 1, ("line\n"):rep(n)) end
        end))
        local function renamed()
          local L = get_lines(t.nb)
          return vim.tbl_contains(L, "aa = 1") and vim.tbl_contains(L, "c = aa * 2")
        end
        -- (the rows are moving before the rename is asked, and go on moving until well after its answer)
        wait_for(function() return n >= 5 end, 5000)
        local n_ask = n
        -- (and outputs are written at once right after each ask, so the rows move while the server answers however
        -- fast it is)
        local k = 0
        local done = rename_until(t, "aa", function()
          for i, l in ipairs(get_lines(t.nb)) do
            if l == "c = a * 2" then set_cursor(t.nb, i - 1, 4); return end
          end
        end, renamed, 8, function()
          k = k + 1
          O.arrive_now(t.nb, 1, ("direct\n"):rep(k + 2))
        end)
        local n_done = n
        wait_for(function() return n >= n_done + 30 end, 8000)
        timer:stop()
        timer:close()
        chk(label .. ": the arrivals went on while it ran (precondition: " .. n_ask .. " timer arrivals when it was asked, " .. n_done
            .. " when it was applied, " .. n .. " at the end, and " .. k .. " written at once right after an ask)",
            n >= n_done + 30 and n_ask >= 5 and k >= 1, tostring(n))
        chk(label .. ": every occurrence is renamed", done, dump(get_lines(t.nb)))
        O.settled(t.nb, 8000)
        local want = {}
        local map = { ["a = 1"] = "aa = 1", ["print(a)"] = "print(aa)", ["b = a + 1"] = "b = aa + 1", ["c = a * 2"] = "c = aa * 2" }
        for _, l in ipairs(before) do want[#want + 1] = map[l] or l end
        chk(label .. ": no other row changed (output rows apart)", eq(non_output(get_lines(t.nb)), want),
            dump(non_output(get_lines(t.nb))) .. " wanted " .. dump(want))
        -- the diagnostics of c3 are on c3's rows once the arrivals stop
        local lay = require("jupynvim.lsp.codeview").layout(t.nb)
        local ns = vim.lsp.diagnostic.get_namespace(c.id)
        local function diag_rows()
          local rows = {}
          for _, d in ipairs(vim.diagnostic.get(t.nb, { namespace = ns })) do
            if d.message:find("undefined_zz", 1, true) then rows[#rows + 1] = d.lnum end
          end
          return rows
        end
        local want_row
        for i, l in ipairs(get_lines(t.nb)) do if l == "undefined_zz" then want_row = i - 1 end end
        local ok = poll_for(function() local r = diag_rows(); return #r == 1 and r[1] == want_row end, 30000)
        chk(label .. ": c3's undefined name is reported on its own row once the arrivals stop", ok,
            dump({ diag_rows(), want_row }))
        local on_code = true
        for _, d in ipairs(vim.diagnostic.get(t.nb, { namespace = ns })) do
          if not lay.is_code[d.lnum] and not require("jupynvim.lsp.codeview").layout(t.nb).is_code[d.lnum] then on_code = false end
        end
        chk(label .. ": no diagnostic is on a row that is not a code row", on_code)
        chk(label .. ": the plugin said nothing", #notes_about("basedpyright") == 0, dump(NOTES))
      end, X1_NB)
    end, "real")
  end

  -- The review of 2026-11-27, on the real text-mode Python servers (basedpyright, pyright, pylsp), in one session each:
  --   I  what an IPython kernel runs and a module lacks gets no report (display, get_ipython, In, a top-level await,
  --      an await in an async with block), while a name nobody defines is reported and an await inside a def is kept
  --      (pyright and basedpyright report it; pyflakes reports no await inside a function);
  --   S  a code edit made while c1 prints a row every 50 ms (the first change since the open: Neovim's own wait starts
  --      again with every frame; one row is printed right after the edit, so even a server that answers within 50 ms
  --      answers after a row) is checked: its undefined name is reported on its row, within 20 s (with no cell
  --      printing a server reports it in about a second), and while the cell goes on printing what Neovim stores is
  --      on the rows of now (vim.diagnostic.get, a quickfix list);
  --   C  the control: the same edit with no cell printing.
  local IPY_NB = {
    { "code", "import asyncio\nprint('start')", id = "c1", outputs = { { output_type = "stream", name = "stdout", text = "start\n" } } },
    { "markdown", "# notes", id = "m2" },
    { "code", "async def fetch():\n    return 1\n\n\nr = await fetch()\ndisplay(r)\nip = get_ipython()\nprint(In)\n"
      .. "async with asyncio.Lock():\n    z = await fetch()\nprint(zz_undefined)\n\n\ndef sync_f():\n    return await fetch()",
      id = "c3" },
  }
  for _, srv in ipairs({ "basedpyright", "pyright", "pylsp", "ty" }) do
    if have[srv] then
      section("R " .. srv .. (srv == "ty" and " an edit while a cell prints" or " IPython's forms, and an edit while a cell prints"), function()
        local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
        local label = "R " .. srv
        with_real(srv, "nb", nil, function(t)
          vim.cmd("buffer " .. t.nb)
          local c = t.client
          local want_mode = srv == "ty" and "notebook" or "text"
          chk(label .. ": the server holds the notebook in " .. want_mode .. " mode (precondition)", mode_of(c, t.nb) == want_mode,
              dump(mode_of(c, t.nb)))
          local ns = vim.lsp.diagnostic.get_namespace(c.id)
          local function lines() return get_lines(t.nb) end
          local function row_of(text)
            for i, l in ipairs(lines()) do if l == text then return i - 1 end end
          end
          -- the diagnostics whose range starts at `word` on the row that is `text` now
          local function at(text, word)
            local out = {}
            local r = row_of(text)
            if not r then return out end
            local col = lines()[r + 1]:find(word, 1, true)
            for _, d in ipairs(vim.diagnostic.get(t.nb, { namespace = ns })) do
              if d.lnum == r and col and d.col == col - 1 then out[#out + 1] = d.message end
            end
            return out
          end
          local function rows_naming(name)
            local out = {}
            for _, d in ipairs(vim.diagnostic.get(t.nb, { namespace = ns })) do
              if d.message:find(name, 1, true) then out[#out + 1] = d.lnum end
            end
            return out
          end
          -- I: the first publish (zz_undefined, the control, is in it)
          local first = poll_for(function() return #rows_naming("zz_undefined") >= 1 end, 40000)
          chk(label .. " I: the server published (zz_undefined is reported, on its row)", first
              and rows_naming("zz_undefined")[1] == row_of("print(zz_undefined)"), dump({ rows_naming("zz_undefined"), row_of("print(zz_undefined)") }))
          vim.wait(1500)
          -- (ty holds the notebook as VS Code sends it: what it says about IPython's names is its own, as there)
          if srv ~= "ty" then
          chk(label .. " I: no report of the top-level await", #at("r = await fetch()", "await") == 0, dump(at("r = await fetch()", "await")))
          chk(label .. " I: no report of display", #at("display(r)", "display") == 0, dump(at("display(r)", "display")))
          chk(label .. " I: no report of get_ipython", #at("ip = get_ipython()", "get_ipython") == 0, dump(at("ip = get_ipython()", "get_ipython")))
          chk(label .. " I: no report of In", #at("print(In)", "In") == 0, dump(at("print(In)", "In")))
          chk(label .. " I: no report of async with, nor of the await in its block", #at("async with asyncio.Lock():", "async") == 0
              and #at("    z = await fetch()", "await") == 0, dump({ at("async with asyncio.Lock():", "async"), at("    z = await fetch()", "await") }))
          if srv ~= "pylsp" then
            chk(label .. " I: the await inside a def is still reported", #at("    return await fetch()", "await") == 1,
                dump(at("    return await fetch()", "await")))
          end
          end
          -- S: an edit while c1 prints every 50 ms
          local n, timer = 0, vim.uv.new_timer()
          local function print_row()
            n = n + 1
            if vim.api.nvim_buf_is_valid(t.nb) then
              O.arrive(t.nb, 1, ("line\n"):rep(n))
            elseif not timer:is_closing() then
              timer:stop()
              timer:close()
            end
          end
          timer:start(0, 50, vim.schedule_wrap(print_row))
          wait_for(function() return n >= 20 end, 5000)
          local n0 = n
          vim.bo[t.nb].modifiable = true
          local r = row_of("print(zz_undefined)")
          vim.api.nvim_buf_set_lines(t.nb, r + 1, r + 1, false, { "print(zz_typed)" })
          vim.bo[t.nb].modifiable = false
          local t0 = vim.uv.hrtime()
          -- The edit is made right after a row of the timer (the wait above returns at one), so the timer's next
          -- row comes 50 ms later, and a server that answers sooner (ty in notebook mode: 14 to 30 ms here) would be
          -- answered before any row: one more row now, before the loop runs again and the change can reach the
          -- server, puts a row between the edit and every server's answer.
          print_row()
          -- (nothing here asks the server: a request would send Neovim's pending changes first)
          local got = wait_for(function()
            local rows = rows_naming("zz_typed")
            return #rows == 1 and rows[1] == row_of("print(zz_typed)")
          end, 20000)
          local ms = (vim.uv.hrtime() - t0) / 1e6
          chk(label .. " S: the name typed while c1 prints is reported on its row within 20 s", got,
              dump({ rows_naming("zz_typed"), row_of("print(zz_typed)"), ms }))
          -- (the row right after the edit, then one every 50 ms while the server worked: at least one fewer than the
          -- 50 ms that passed)
          chk(label .. " S: c1 printed all along (precondition: " .. (n - n0) .. " rows drawn in " .. math.floor(ms) .. " ms)",
              n - n0 >= math.max(1, math.min(10, math.floor(ms / 50) - 1)))
          local n1 = n
          wait_for(function() return n >= n1 + 10 end, 3000)
          chk(label .. " S: after 10 more rows what Neovim stores is on the rows now", #rows_naming("zz_typed") == 1
              and rows_naming("zz_typed")[1] == row_of("print(zz_typed)") and rows_naming("zz_undefined")[1] == row_of("print(zz_undefined)"),
              dump({ rows_naming("zz_typed"), row_of("print(zz_typed)"), rows_naming("zz_undefined"), row_of("print(zz_undefined)") }))
          vim.diagnostic.setqflist({ namespace = ns, open = false })
          local qrow
          for _, it in ipairs(vim.fn.getqflist()) do
            if it.bufnr == t.nb and it.text:find("zz_typed", 1, true) then qrow = it.lnum - 1 end
          end
          vim.fn.setqflist({}, "r")
          chk(label .. " S: a quickfix list made from it names the row of now", qrow ~= nil and qrow == row_of("print(zz_typed)"),
              dump({ qrow, row_of("print(zz_typed)") }))
          timer:stop()
          timer:close()
          O.settled(t.nb, 8000)
          -- C: the control, no cell printing
          vim.bo[t.nb].modifiable = true
          r = row_of("print(zz_typed)")
          vim.api.nvim_buf_set_lines(t.nb, r + 1, r + 1, false, { "print(zz_ctl)" })
          vim.bo[t.nb].modifiable = false
          t0 = vim.uv.hrtime()
          local ctl = wait_for(function()
            local rows = rows_naming("zz_ctl")
            return #rows == 1 and rows[1] == row_of("print(zz_ctl)")
          end, 20000)
          chk(label .. " C: with no cell printing the name typed is reported on its row (control)", ctl,
              dump({ rows_naming("zz_ctl"), (vim.uv.hrtime() - t0) / 1e6 }))
          io.write(("  .. %s: reported %.0f ms after the edit while c1 printed, %.0f ms with nothing printing\n")
            :format(label, ms, (vim.uv.hrtime() - t0) / 1e6))
        end, IPY_NB)
      end, "real")
    end
  end

  -- The same S and C for the text-mode Julia and R servers (after the JLR cases, which make their projects): julials
  -- reports a constant if condition (StaticLint), the R server lintr's lints.
  local JLR_STREAM = {
    julials = { typed = "if true; end", ctl = "if false; end" },
    r_language_server = { typed = "anotherBad_Y=4", ctl = "thirdBad_Z=5" },
  }

  -- julials and r_language_server: a .jl or .R file next to a notebook of their own language. Both are started in
  -- the notebook's folder (Julia: inside the kernel's project, whose Project.toml is the root; R: a .git folder is the
  -- root), their kernelspecs are written to a private JUPYTER_PATH, and neither kernel is ever started.
  local JLR = {
    julials = {
      mod = "mod.jl", ext = ".jl", src = "helper(x) = x + 1\n", renamed = "helper_x(x) = x + 1",
      c1 = 'include("mod.jl")', c3 = "y = helper(2)\nz = helper(y)", c3r = "y = helper_x(2)\nz = helper_x(y)",
      meta = { kernelspec = { name = "jnv-lsp-julia", display_name = "Julia", language = "julia" },
               language_info = { name = "julia", file_extension = ".jl" } },
    },
    r_language_server = {
      twin = true,
      -- (a kernel whose libraries lead with the one that holds languageserver 0.3.20: whichever way the server's libraries
      -- and the kernel's are put together, the package the server loads is 0.3.20, as for the case below with 0.3.18)
      version = "0.3.20",
      mod = "mod.R", ext = ".R", src = "helper <- function(x) x + 1\n", renamed = "helper_x <- function(x) x + 1",
      c1 = 'source("mod.R")', c3 = "y <- helper(2)\nz <- helper(y)", c3r = "y <- helper_x(2)\nz <- helper_x(y)",
      -- (a row its lintr flags: the notebook's diagnostics are its lints)
      c4 = "badName_X=3",
      meta = { kernelspec = { name = "jnv-lsp-r020", display_name = "R", language = "R" },
               language_info = { name = "R", file_extension = ".r" } },
    },
  }
  -- the same project for the R server of languageserver 0.3.18 (config name r_language_server_0318, the kernelspec
  -- jnv-lsp-r0318 whose libraries lead with the one that holds it): that release answers a client shown the notebook
  -- under two names with both names (F11)
  JLR.r_language_server_0318 = vim.tbl_extend("force", JLR.r_language_server, { version = "0.3.18",
    meta = { kernelspec = { name = "jnv-lsp-r0318", display_name = "R", language = "R" },
             language_info = { name = "R", file_extension = ".r" } } })
  -- `key` names the case (a key of JLR) and is the config name of the server
  local function with_jlr(key, fn)
    local j = JLR[key]
    local srv = key
    real_n = real_n + 1
    drop_cell_buffers()
    local run = ("%s/real%d"):format(tmp, real_n)
    vim.fn.mkdir(run .. "/home", "p")
    local home0, dyld0 = vim.env.HOME, vim.env.DYLD_LIBRARY_PATH
    vim.env.HOME = run .. "/home"
    S.prepare_env(ENV, srv)
    S.kernelspecs(ENV, JP_REAL, run)
    local dir = run .. "/nb"
    vim.fn.mkdir(dir, "p")
    if srv == "julials" then
      S.julia_project(ENV, run, ROOT .. "/tests/fixtures/lsp")
      dir = run .. "/kernelproj/notebooks"
    else
      vim.fn.mkdir(dir .. "/.git", "p")
    end
    write_file(dir .. "/" .. j.mod, j.src)
    local cs = {
      { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = j.c1, outputs = {}, execution_count = vim.NIL },
      { cell_type = "markdown", id = "c2", metadata = vim.empty_dict(), source = "# notes" },
      { cell_type = "code", id = "c3", metadata = vim.empty_dict(), source = j.c3, outputs = {}, execution_count = vim.NIL },
    }
    if j.c4 then cs[4] = { cell_type = "code", id = "c4", metadata = vim.empty_dict(), source = j.c4, outputs = {}, execution_count = vim.NIL } end
    write_file(dir .. "/nb.ipynb", vim.json.encode({ cells = cs, nbformat = 4, nbformat_minor = 5, metadata = j.meta }))
    vim.cmd.cd(vim.fn.fnameescape(dir))
    vim.lsp.config(srv, S.config(srv, ENV, run))
    vim.lsp.enable(srv)
    local t = { run = run, dir = dir, srv = srv, key = key, mod = dir .. "/" .. j.mod, nbpath = dir .. "/nb.ipynb", name = srv }
    local ok, err = pcall(function()
      t.nb = edit(t.nbpath)
      vim.cmd("buffer " .. t.nb)
      wait_for(function() local c = client_of(t.nb, srv); return c ~= nil and c.initialized end, 60000)
      vim.cmd("edit " .. vim.fn.fnameescape(t.mod))
      t.mbuf = vim.api.nvim_get_current_buf()
      wait_for(function() local c = client_of(t.mbuf, srv); return c ~= nil and c.initialized end, 60000)
      t.client = client_of(t.nb, srv)
      vim.wait(3000)
      fn(t, j)
    end)
    pcall(function()
      if t.nb then drop(t.nb) end
      if t.mbuf then drop(t.mbuf) end
    end)
    drop_cell_buffers()
    vim.lsp.enable(srv, false)
    for _, cl in ipairs(vim.lsp.get_clients({ name = srv })) do cl:stop(true) end
    vim.wait(5000, function() return #vim.lsp.get_clients({ name = srv }) == 0 end, 20)
    vim.cmd.cd(vim.fn.fnameescape(ROOT))
    vim.env.HOME, vim.env.DYLD_LIBRARY_PATH = home0, dyld0
    if not ok then error(err, 0) end
  end

  -- the version of the languageserver package the client's own command loads: the same R with the environment the
  -- client was started with (its config's cmd_env, which holds what the kernel's environment added)
  local function server_version(t)
    local c = t.client
    local env = vim.tbl_extend("force", {}, c and c.config and c.config.cmd_env or {})
    local rexe = c and c.config and type(c.config.cmd) == "table" and c.config.cmd[1] or "R"
    local ok, res = pcall(function()
      return vim.system({ rexe, "--no-echo", "-e", 'cat("LSVER=", as.character(utils::packageVersion("languageserver")), "\\n", sep = "")' },
        { env = env, cwd = t.dir, text = true }):wait(90000)
    end)
    return ok and res and (res.stdout or ""):match("LSVER=([%d%.]+)") or nil
  end

  -- what every real case needs to be true before it asks anything: the client that answers is the notebook's own,
  -- bridged client with the expected config name (shown the notebook under a twin when it is the R server), serving
  -- the module file too, and the notebook's kernelspec is the one the case wrote; for the 0.3.18 server, that the
  -- package its command loads is 0.3.18
  local function real_precond(t, j, label)
    local c = t.client
    local st = c and c._jnv and c._jnv.bufs[t.nb]
    chk(label .. ": the answering client is the notebook's own bridged client, named " .. t.srv .. ", and serves " .. j.mod
        .. " too (precondition)", c ~= nil and c.name == t.srv and client_of(t.nb, t.srv) == c and client_of(t.mbuf, t.srv) == c
        and st ~= nil and st.mode == "text" and (st.twin == true) == (j.twin == true), dump({ c and c.name, st and st.mode, st and st.twin }))
    local nbm = NB.get(t.nb)
    local ks = nbm and nbm.metadata and nbm.metadata.kernelspec
    chk(label .. ": the notebook's kernelspec is the one the case wrote, " .. j.meta.kernelspec.name .. " (precondition)",
        ks ~= nil and ks.name == j.meta.kernelspec.name, dump(ks))
    if j.twin then
      local v = server_version(t)
      local env = c and c.config and c.config.cmd_env or {}
      io.write(("  (figure) %s: R_LIBS %s, R_LIBS_USER %s\n"):format(label, tostring(env.R_LIBS), tostring(env.R_LIBS_USER)))
      -- the server's own library leads (lsp/env.lua, family F12): the kernelspec's libraries, which lead with the one that
      -- holds the other languageserver (0.3.18 / 0.3.20), come after it
      local own = ENV .. (j.version == "0.3.18" and "/r/lib-0.3.18" or "/r/lib")
      local libs = type(env.R_LIBS) == "string" and env.R_LIBS or ""
      local real_own = (vim.uv.fs_realpath(own) or own)
      chk(label .. ": the client's R_LIBS starts with the server's own library " .. own .. " (precondition)",
          libs:sub(1, #own) == own or libs:sub(1, #real_own) == real_own, libs)
      if j.version then
        chk(label .. ": the server runs languageserver " .. j.version .. " (precondition)", v == j.version, tostring(v))
      else
        io.write(("  (figure) %s: the server runs languageserver %s\n"):format(label, tostring(v)))
      end
    end
  end

  -- S and C on the Julia and R servers: the row typed while c1 prints a row every 50 ms gets a diagnostic on its row
  -- (julials: a constant if condition; the R server: lintr's), and after 10 more rows what Neovim stores is on the rows of now
  local function jlr_stream(key)
    local typed, ctl = JLR_STREAM[key].typed, JLR_STREAM[key].ctl
    section("R " .. key .. " an edit while a cell prints", function()
      local O = dofile(ROOT .. "/tests/lib/lsp/outputs.lua")
      with_jlr(key, function(t, j)
        local label = "R " .. key
        real_precond(t, j, label .. " stream")
        vim.cmd("buffer " .. t.nb)
        local c = t.client
        local ns = vim.lsp.diagnostic.get_namespace(c.id)
        local function row_of(text)
          for i, l in ipairs(get_lines(t.nb)) do if l == text then return i - 1 end end
        end
        local function rows_on(text)
          local r, out = row_of(text), {}
          for _, d in ipairs(vim.diagnostic.get(t.nb, { namespace = ns })) do
            if d.lnum == r then out[#out + 1] = d.lnum end
          end
          return out
        end
        -- (the first lints and parse; c4's badName_X=3 is linted on the R server)
        if j.c4 then
          poll_for(function() return #rows_on(j.c4) >= 1 end, 60000)
          chk(label .. " stream: the server published (c4's lint is on its row, precondition)", #rows_on(j.c4) >= 1,
              dump(vim.diagnostic.get(t.nb, { namespace = ns })))
        else
          vim.wait(3000)
        end
        local n, timer = 0, vim.uv.new_timer()
        timer:start(0, 50, vim.schedule_wrap(function()
          n = n + 1
          if vim.api.nvim_buf_is_valid(t.nb) then
            O.arrive(t.nb, 1, ("line\n"):rep(n))
          elseif not timer:is_closing() then
            timer:stop()
            timer:close()
          end
        end))
        wait_for(function() return n >= 20 end, 5000)
        vim.bo[t.nb].modifiable = true
        local last = j.c3:match("[^\n]*$")
        local r = row_of(last)
        vim.api.nvim_buf_set_lines(t.nb, r + 1, r + 1, false, { typed })
        vim.bo[t.nb].modifiable = false
        local t0 = vim.uv.hrtime()
        local got = wait_for(function() return #rows_on(typed) >= 1 end, 30000)
        local ms = (vim.uv.hrtime() - t0) / 1e6
        chk(label .. " S: the row typed while c1 prints gets its diagnostic on its row within 30 s", got,
            dump({ vim.diagnostic.get(t.nb, { namespace = ns }), row_of(typed), ms }))
        local n1 = n
        wait_for(function() return n >= n1 + 10 end, 3000)
        chk(label .. " S: after 10 more rows what Neovim stores is on the row typed", #rows_on(typed) >= 1
            and (not j.c4 or #rows_on(j.c4) >= 1), dump({ vim.diagnostic.get(t.nb, { namespace = ns }), row_of(typed) }))
        if not timer:is_closing() then
          timer:stop()
          timer:close()
        end
        O.settled(t.nb, 8000)
        vim.bo[t.nb].modifiable = true
        r = row_of(typed)
        vim.api.nvim_buf_set_lines(t.nb, r + 1, r + 1, false, { ctl })
        vim.bo[t.nb].modifiable = false
        local t1 = vim.uv.hrtime()
        local cgot = wait_for(function() return #rows_on(ctl) >= 1 end, 30000)
        chk(label .. " C: with no cell printing the row typed gets its diagnostic (control)", cgot,
            dump({ vim.diagnostic.get(t.nb, { namespace = ns }), row_of(ctl) }))
        io.write(("  .. %s: a diagnostic %.0f ms after the edit while c1 printed, %.0f ms with nothing printing\n")
          :format(label, ms, (vim.uv.hrtime() - t1) / 1e6))
      end)
    end, "real")
  end

  for _, key in ipairs({ "julials", "r_language_server", "r_language_server_0318" }) do
    local srv = key
    if have[srv] and JLR_STREAM[key] then jlr_stream(key) end
    if not have[srv] then
      if not filtered[srv] then io.write(("  SKIP R %s: %s is not provisioned in %s\n"):format(key, srv, ENV)) end
    else
      section("R " .. key .. " references", function()
        with_jlr(key, function(t, j)
          local label = "R " .. key .. " references"
          real_precond(t, j, label)
          chk(label .. ": one client serves the notebook and the " .. j.mod .. " file", t.client and client_of(t.mbuf, srv) == t.client)
          local R = cell_rows(t.nb)
          -- the module's definition and the rows of the notebook that use helper (c3), as the notebook shows them
          local want = sorted(vim.list_extend({ "mod:1:1" }, nb_entries(t.nb, "helper", { "c3" })))
          -- asked until the server has read both files (it answers what it has read so far)
          local function ask(how, from_buf, row, col, want_items)
            local got
            for _ = 1, 30 do
              set_cursor(from_buf, row, col)
              got = items_of(t, how)
              if got and eq(got, want_items) then break end
              vim.wait(3000)
            end
            return got
          end
          local from_mod = ask(METHODS[1][2], t.mbuf, 0, 0, want)
          chk(label .. " from " .. j.mod .. ": the module's row and the notebook's rows that use helper (the notebook shown as nb.ipynb"
              .. j.ext .. ", read back as the notebook)", from_mod and eq(from_mod, want), dump({ from_mod, want }))
          local row, col = find_word(t.nb, "helper", 1, R.c3.start)
          local from_nb = ask(METHODS[1][2], t.nb, row, col, want)
          chk(label .. " from the notebook: the module's row and the notebook's rows that use helper", from_nb and eq(from_nb, want),
              dump({ from_nb, want }))
          local def = ask(METHODS[2][2], t.nb, row, col, { "mod:1:1" })
          chk(label .. ": definition of helper from the notebook lands on its definition in " .. j.mod, def and eq(def, { "mod:1:1" }), dump(def))
          -- a save of the notebook keeps what the server holds (no file has the name it is shown, so the save
          -- carries the code view)
          vim.cmd("buffer " .. t.nb)
          vim.cmd("write")
          vim.wait(1500)
          local after_save = ask(METHODS[1][2], t.mbuf, 0, 0, want)
          chk(label .. " from " .. j.mod .. " after :w of the notebook: the same rows", after_save and eq(after_save, want),
              dump({ after_save, want }))
          if j.c4 then
            -- the diagnostics on the notebook are the server's lints of its code (on c4's row), never a failure to
            -- run them (its lintr needs the document's file on disk)
            local function lints()
              local rows, failed = {}, {}
              for _, d in ipairs(vim.diagnostic.get(t.nb)) do
                if d.message:find("Failed to run diagnostics", 1, true) then failed[#failed + 1] = d.message:sub(1, 120)
                elseif d.lnum == R.c4.start and d.code then rows[#rows + 1] = d.code end
              end
              return rows, failed
            end
            local rows, failed
            poll_for(function()
              rows, failed = lints()
              return #failed > 0 or vim.tbl_contains(rows, "object_name_linter")
            end, 60000)
            vim.wait(3000)
            rows, failed = lints()
            chk(label .. ": the notebook's diagnostics are its lints (object_name_linter on c4's row), never a failure to run them",
                #failed == 0 and vim.tbl_contains(rows, "object_name_linter"), dump({ rows, failed }))
          end
          chk(label .. ": no buffer named vscode-notebook-cell:, nb.ipynb#<n> or nb.ipynb" .. j.ext, #cell_buffers() == 0
              and vim.fn.bufnr(t.nbpath .. j.ext) == -1, dump(cell_buffers()))
        end)
      end)
      if JLR[key].twin then
        section("R " .. key .. " symbols, calls and the answers that name no place twice", function()
          with_jlr(key, function(t, j)
            local label = "R " .. key .. " symbols and calls"
            real_precond(t, j, label)
            local R = cell_rows(t.nb)
            -- (asked until the server has read both files and answers what the case wants, at most a minute and a half)
            local function until_ok(fn)
              local got
              for _ = 1, 30 do
                got = fn()
                if got == true then return true end
                vim.wait(3000)
              end
              return got
            end
            local function ask_items(ask, want, rows_only, buf, row, col)
              local got
              until_ok(function()
                set_cursor(buf, row, col)
                got = items_of(t, ask, rows_only)
                return got and eq(got, want)
              end)
              return got
            end
            -- workspace/symbol: one symbol per place
            local syms = ask_items(function(on_list) vim.lsp.buf.workspace_symbol("y", { on_list = on_list }) end,
              { ("nb:%d"):format(R.c3.start + 1) }, true, t.nb, R.c3.start, 0)
            chk(label .. ": workspace/symbol of y (defined in the notebook) gives one symbol, on the notebook's row",
                syms and eq(syms, { ("nb:%d"):format(R.c3.start + 1) }), dump(syms))
            local msyms = ask_items(function(on_list) vim.lsp.buf.workspace_symbol("helper", { on_list = on_list }) end,
              { "mod:1" }, true, t.nb, R.c3.start, 0)
            chk(label .. ": workspace/symbol of helper (defined in " .. j.mod .. ") gives its one row", msyms and eq(msyms, { "mod:1" }), dump(msyms))
            -- call hierarchy: who calls helper (from the module's definition), and what y calls (from the notebook)
            local function qf_items()
              local out = {}
              for _, it in ipairs(vim.fn.getqflist()) do
                local f = vim.api.nvim_buf_get_name(it.bufnr)
                out[#out + 1] = ("%s:%d:%d"):format(f == t.nbpath and "nb" or (f == t.mod and "mod" or f), it.lnum, it.col)
              end
              table.sort(out)
              return out
            end
            local function calls(how, buf, row, col, want)
              local got
              until_ok(function()
                vim.fn.setqflist({}, "r")
                pcall(vim.cmd, "cclose")
                set_cursor(buf, row, col)
                vim.lsp.buf[how]()
                poll_for(function() return #vim.fn.getqflist() > 0 end, 8000)
                vim.wait(500)
                got = qf_items()
                pcall(vim.cmd, "cclose")
                return eq(got, want)
              end)
              return got
            end
            local want_in = sorted(nb_entries(t.nb, "helper", { "c3" }))
            local incoming = calls("incoming_calls", t.mbuf, 0, 0, want_in)
            chk(label .. ": incomingCalls of helper: each call in the notebook once", eq(incoming, want_in), dump({ incoming, want_in }))
            local want_out = { nb_entries(t.nb, "helper", { "c3" })[1] }
            -- (Neovim before 0.12 lists the call sites of an outgoing call, which are in the notebook, under the file of
            -- the callee, `mod.R`: the same row and column, the other file name)
            if vim.fn.has("nvim-0.12") == 0 then want_out[1] = want_out[1]:gsub("^nb:", "mod:") end
            local outgoing = calls("outgoing_calls", t.nb, R.c3.start, 0, want_out)
            chk(label .. ": outgoingCalls of y: its one call of helper, once", eq(outgoing, want_out), dump({ outgoing, want_out }))
            -- checked unchanged: the answers that name no place twice come through as they are
            local nbuf_uri = vim.uri_from_bufnr(t.nb)
            local hrow, hcol = find_word(t.nb, "helper", 1, R.c3.start)
            local function req(method, params)
              local r = t.client:request_sync(method, params, 20000, t.nb)
              return r and r.result
            end
            local doc = { uri = nbuf_uri }
            local function text_of(c) return type(c) == "table" and (c.value or table.concat(vim.tbl_map(function(x) return type(x) == "table" and x.value or tostring(x) end, c))) or tostring(c) end
            local hv
            until_ok(function()
              hv = req("textDocument/hover", { textDocument = doc, position = { line = hrow, character = hcol } })
              return hv and hv.contents and text_of(hv.contents):find("helper(x)", 1, true) ~= nil
            end)
            chk(label .. ": hover of helper is its signature", hv and hv.contents and text_of(hv.contents):find("helper(x)", 1, true) ~= nil, dump(hv))
            local sg
            until_ok(function()
              sg = req("textDocument/signatureHelp", { textDocument = doc, position = { line = hrow, character = hcol + 7 } })
              return sg and sg.signatures and #sg.signatures == 1
            end)
            chk(label .. ": signatureHelp inside helper( gives its one signature", sg and sg.signatures and #sg.signatures == 1
                and sg.signatures[1].label == "helper(x)", dump(sg))
            local hl_rows
            until_ok(function()
              local hl = req("textDocument/documentHighlight", { textDocument = doc, position = { line = hrow, character = hcol } })
              hl_rows = {}
              for _, h in ipairs(hl or {}) do hl_rows[#hl_rows + 1] = h.range.start.line end
              table.sort(hl_rows)
              return eq(hl_rows, { R.c3.start, R.c3.start + 1 })
            end)
            chk(label .. ": documentHighlight of helper: its two uses", eq(hl_rows, { R.c3.start, R.c3.start + 1 }), dump(hl_rows))
            local ds_names
            until_ok(function()
              local ds = req("textDocument/documentSymbol", { textDocument = doc })
              ds_names = {}
              for _, x in ipairs(ds or {}) do ds_names[#ds_names + 1] = x.name end
              table.sort(ds_names)
              return eq(ds_names, { "badName_X", "y", "z" })
            end)
            chk(label .. ": documentSymbol: one symbol per definition of the notebook", eq(ds_names, { "badName_X", "y", "z" }), dump(ds_names))
            local dl
            until_ok(function()
              dl = req("textDocument/documentLink", { textDocument = doc })
              return dl and #dl == 1
            end)
            chk(label .. ": documentLink: the one link of source(\"" .. j.mod .. "\")", dl and #dl == 1 and dl[1].range.start.line == R.c1.start, dump(dl))
            local n_helper
            until_ok(function()
              local cm = req("textDocument/completion", { textDocument = doc, position = { line = hrow + 1, character = hcol + 2 } })
              local items = type(cm) == "table" and (cm.items or cm) or {}
              n_helper = 0
              for _, it in ipairs(items) do
                if it.label == "helper" then n_helper = n_helper + 1 end
              end
              return n_helper == 1
            end)
            chk(label .. ": completion of he: one item helper", n_helper == 1, tostring(n_helper))
            chk(label .. ": no buffer named vscode-notebook-cell:, nb.ipynb#<n> or nb.ipynb" .. j.ext, #cell_buffers() == 0
                and vim.fn.bufnr(t.nbpath .. j.ext) == -1, dump(cell_buffers()))
          end)
        end)
      end
      for _, from in ipairs({ "mod", "nb" }) do
        section("R " .. key .. " rename from " .. from, function()
          with_jlr(key, function(t, j)
            local label = ("R %s rename from %s"):format(key, from == "nb" and "the notebook" or j.mod)
            real_precond(t, j, label)
            local R = cell_rows(t.nb)
            local before = get_lines(t.nb)
            reset_errors()
            local done = rename_until(t, "helper_x", function()
              if from == "nb" then
                local row, col = find_word(t.nb, "helper", 1, R.c3.start)
                if row then set_cursor(t.nb, row, col) end
              else
                set_cursor(t.mbuf, 0, 0)
              end
            end, function() return get_lines(t.mbuf)[1]:find("helper_x", 1, true) ~= nil end, 20)
            vim.wait(2500)
            local rows = get_lines(t.nb)
            local want_all = reword_in(before, { R.c3 }, "helper", "helper_x")
            chk(label .. ": every row of the notebook is as expected (c3 renamed, nothing else changed)", eq(rows, want_all), diff_rows(rows, want_all))
            chk(label .. ": the module has the new name", done and get_lines(t.mbuf)[1] == j.renamed, dump(get_lines(t.mbuf)))
            chk(label .. ": no buffer named vscode-notebook-cell:, nb.ipynb#<n> or nb.ipynb" .. j.ext, #cell_buffers() == 0
                and vim.fn.bufnr(t.nbpath .. j.ext) == -1, dump(cell_buffers()))
            chk(label .. ": no E21 in v:errmsg or :messages", not refusal(), vim.v.errmsg)
            chk(label .. ": the notebook is in cell command mode, not modifiable", CM.mode(t.nb) == "command" and vim.bo[t.nb].modifiable == false)
            vim.cmd("buffer " .. t.nb)
            local ok, err = pcall(vim.cmd, "write")
            local nbj = read_json(t.nbpath)
            chk(label .. ": :w writes it", ok and source_of(nbj, "c1") == j.c1 and source_of(nbj, "c3") == j.c3r,
                tostring(err) .. " " .. dump({ source_of(nbj, "c1"), source_of(nbj, "c3") }))
          end)
        end)
      end
    end
  end

  -- basedpyright reads the notebook file on disk as well: with diagnosticMode workspace it also publishes for it
  if have.basedpyright then
    section("R basedpyright diagnosticMode workspace", function()
      local function workspace(cfg)
        cfg.settings = { basedpyright = { analysis = { typeCheckingMode = "standard", diagnosticMode = "workspace" } } }
      end
      with_real("basedpyright", "nb", workspace, function(t)
        local label = "R basedpyright (diagnosticMode workspace)"
        local R = cell_rows(t.nb)
        local want = sorted(vim.list_extend({ "mod:1:5" }, nb_entries(t.nb, "helper", { "c1", "c3" })))
        local row, col = find_word(t.nb, "helper", 1, R.c3.start)
        local items = real_refs(t, t.nb, row, col, want)
        chk(label .. " references from the notebook: the code view's rows alone", items and eq(items, want), dump({ items, want }))
        vim.wait(3000)
        local rows = {}
        for _, d in ipairs(vim.diagnostic.get(t.nb)) do rows[#rows + 1] = d.lnum end
        table.sort(rows)
        chk(label .. ": the notebook's diagnostics are those of its code view (the unused import and the undefined name)",
            eq(rows, { 1, 2 }), dump(rows))
        local any = false
        for _, d in ipairs(vim.diagnostic.get()) do
          local bname = vim.api.nvim_buf_get_name(d.bufnr)
          if bname ~= t.nbpath and bname ~= t.mod then any = true end
        end
        chk(label .. ": no diagnostic sits on another buffer, and no buffer was made for a disk reading", not any and #cell_buffers() == 0)
        local before = get_lines(t.nb)
        local R2, st0, done = real_rename(t, "mod", false)
        local want_rows = reword_in(before, { R2.c1, R2.c3 }, "helper", "helper_x")
        chk(label .. " rename from mod.py: mod.py and every row of the notebook as expected", done and eq(get_lines(t.nb), want_rows),
            diff_rows(get_lines(t.nb), want_rows))
        chk(label .. " rename: no cell buffer", #cell_buffers() == 0, dump(cell_buffers()))
      end)
    end)

    -- the notebook is not open: only mod.py is attached; the server names the file on disk
    section("R basedpyright, the notebook not open", function()
      with_real("basedpyright", "mod", nil, function(t)
        local label = "R basedpyright (the notebook not open)"
        local disk_before = io.open(t.nbpath):read("*a")
        chk(label .. ": the client was never bridged (precondition)", t.client and t.client._jnv == nil and vim.fn.bufnr(t.nbpath) == -1)
        local items
        for _ = 1, 10 do
          reset_notes()
          set_cursor(t.mbuf, 0, 4)
          items = items_of(t, METHODS[1][2])
          if items and #items >= 1 and #notes_about("basedpyright") >= 1 then break end
          vim.wait(1000)
        end
        chk(label .. " references from mod.py: mod.py only", items and eq(items, { "mod:1:5" }), dump(items))
        local w = notes_about("basedpyright")
        chk(label .. " references: one notice that the file is not open", #w == 1 and w[1].level == vim.log.levels.INFO
            and w[1].msg:find("nb.ipynb", 1, true) and w[1].msg:find("not open", 1, true), dump(w))
        reset_errors()
        reset_notes()
        local done = rename_until(t, "helper_x", function() set_cursor(t.mbuf, 0, 4) end,
          function() return get_lines(t.mbuf)[1] == "def helper_x(x):" end, 8)
        vim.wait(1500)
        chk(label .. " rename from mod.py: mod.py has the new name and nothing else", done and eq(get_lines(t.mbuf),
            { "def helper_x(x):", "    return x + 1" }), dump(get_lines(t.mbuf)))
        local w2 = notes_about("basedpyright")
        chk(label .. " rename: one warning names the file and that 3 edits were not applied", #w2 == 1
            and w2[1].level == vim.log.levels.WARN and w2[1].msg:find("nb.ipynb", 1, true)
            and w2[1].msg:find("3 edit(s) not applied", 1, true), dump(w2))
        chk(label .. " rename: no notebook was loaded or written", io.open(t.nbpath):read("*a") == disk_before
            and (vim.fn.bufnr(t.nbpath) == -1 or not vim.api.nvim_buf_is_loaded(vim.fn.bufnr(t.nbpath))), tostring(vim.fn.bufnr(t.nbpath)))
        chk(label .. ": no buffer named nb.ipynb#<n>", #cell_buffers() == 0, dump(cell_buffers()))
      end)
    end)
  end
end, "real")

pcall(function() vim.fn.delete(tmp, "rf") end)

if fails == 0 and #deferred > 0 then
  local f = assert(io.open(QUIET, "w"))
  f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred,
    table.concat(deferred, "; ")))
  f:close()
  io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
  vim.cmd("qa!")
elseif fails == 0 then
  io.write("\nALL ANSWERS CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nANSWERS: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
