-- The real-server matrix: one language server, one notebook fixture, checks
-- C1 to C11 (below), printed as CHECK lines.
--
--   source tests/lib/suite/test_env.sh || exit 1
--   MATRIX_SERVER=pyright MATRIX_ENV=<dir made by provision.sh> \
--     [MATRIX_TREE=<plugin root>] [MATRIX_CORE=<jupynvim-core binary>] \
--     [MATRIX_OUT=<file>] [MATRIX_STRICT=1] [MATRIX_CWD=nb|<dir>] \
--     nvim --headless -u NONE -i NONE -c "luafile tests/lib/lsp/matrix.lua" -c "cquit 3"
--
-- MATRIX_SERVER is one of pyright, basedpyright, pylsp, ruff, ty, julials,
-- r_language_server. MATRIX_TREE is the plugin tree to test (default: the
-- repo this file is in), so the same matrix runs on the tree before a change
-- and after it. MATRIX_CORE is the backend binary (default: the tree's own
-- build, else this repo's). MATRIX_STRICT=1 makes a FAIL exit 1. MATRIX_INJECT=1
-- is a positive control for the Julia and R servers: the kernel's library (R_LIBS) is
-- put in the server's environment, or the kernel's project is made the server's
-- active project and a workspace folder (Julia), the way the plugin is meant to,
-- so a check that fails without it can be seen to pass. MATRIX_LOOSE=1 (Julia)
-- opens the notebook outside the kernel's project, so only the plugin's own
-- hand-over of the project can make the server know it.
-- MATRIX_CWD is the folder Neovim is started in. By default it is a generated
-- foreign checkout, <run>/cwdrepo (.git/, pyproject.toml, Project.toml,
-- DESCRIPTION and 2,000 small .R files), the way a user starts Neovim in one
-- project and opens a notebook that lives in another; nb starts it in the
-- notebook's own folder (what this matrix did before C11 existed); any other
-- value is a folder to start in (read only: nothing is written there).
-- For debugging: MATRIX_FIXTURE=<name> opens another fixture first, MATRIX_WAIT_FIRST
-- sets the seconds to wait for the attach (the server's answer to initialize) and then
-- for its first diagnostics, MATRIX_LSPLOG=1 keeps Neovim's LSP
-- log in <MATRIX_OUT>.lsplog, MATRIX_HARD_TIMEOUT sets the hard stop (default 1700 s),
-- MATRIX_INDEX_WAIT the seconds the Julia run waits for the server's indexing (default 480).
--
-- The notebook is opened the way a user opens it: the open starts its kernel
-- (the backend carries the start), a Python server is attached by the
-- plugin's own path with the interpreter that start names (the notebook's
-- .venv), and the run ends the plugin's backend the way quitting Neovim does,
-- so the kernels are shut down and their connection files removed. Output lines:
--
--   INFO <server> <what>      (MATRIX_PULL=0: the client advertises no pull)
--   CHECK <server> <id> ok|FAIL|n/a <detail>
--   DIAG <server> <cell>:<row> <code> <message>      (every diagnostic seen)
--   DONE <server> <ok>/<total>                        (n/a checks not counted)
--
-- Checks (fixtures in tests/fixtures/lsp/notebooks, rows named in the plan):
--   C1  no undefined-name diagnostic in c3 for the c1 import and definition
--   C2  the use above its import (c4) is flagged; no_import.ipynb c1 too
--   C3  hover on the c3 use of the c1 import names the module (R: jnv_marker)
--   C4  completion at the c8 / c7 / c4 target offers arange / norm / median
--   C5  definition of helper from c3 lands on c1's definition row, and the
--       definition of the c1 import's name is not empty
--   C6  references of np (R, Julia: helper) from c3 include a c1 row
--   C7  no diagnostic on a magic, help, %%bash or Pkg-mode row
--   C8  no unused-expression warning on c3's last row (x)
--   C9  after typing a markdown line and after the output rows change, no
--       diagnostic on a markdown or output row and the code rows' diagnostics
--       are what they were
--   C10 (Julia, R) hover on jnv_marker shows its docstring, which only the
--       kernel's project or library holds
--   C11 (F8) every client the run started on the notebook has config.root_dir
--       and its first workspace folder in the notebook's own project (its folder;
--       the kernel project's folder for Julia), never Neovim's working directory

local here = debug.getinfo(1, "S").source:gsub("^@", "")
local libdir = vim.fn.fnamemodify(here, ":p:h")
local repo = vim.fn.fnamemodify(libdir, ":h:h:h")
local SERVER = assert(vim.env.MATRIX_SERVER, "MATRIX_SERVER")
local DIR = vim.fn.fnamemodify(assert(vim.env.MATRIX_ENV, "MATRIX_ENV"), ":p"):gsub("/$", "")
local TREE = vim.fn.fnamemodify(vim.env.MATRIX_TREE or repo, ":p"):gsub("/$", "")
local FIX = repo .. "/tests/fixtures/lsp/notebooks"
local STRICT = vim.env.MATRIX_STRICT == "1"
local OUT = vim.env.MATRIX_OUT

local S = dofile(libdir .. "/servers.lua")
-- Every wait of this matrix for a server (its attach, its first analysis, an answer to a request) ends at the event
-- it waits for, and its ceiling is held at the run's machine factor (tests/lib/suite/machine_factor.lua): on the
-- clamped 3 vCPU macOS VM of CI (x4.1), beside the other runs of lsp_servers_spec, pyright took 47 s to its first
-- diagnostics and 30 s was too little for its first completion, and the R server initialized after 65 s and had
-- published nothing 120 s after its start. HELD(x) is x (s or ms) held at the factor, a whole number.
local MF = dofile(repo .. "/tests/lib/suite/machine_factor.lua")
local function HELD(x) return math.floor(MF.limit(x) + 0.5) end

-- ---------- output ----------
local outf = OUT and io.open(OUT, "w") or nil
local function emit(line)
  io.stdout:write(line .. "\n")
  io.stdout:flush()
  if outf then outf:write(line .. "\n"); outf:flush() end
end
local function oneline(s, n)
  s = tostring(s):gsub("[\r\n]+", " "):gsub("%s+", " ")
  if #s > (n or 300) then s = s:sub(1, n or 300) .. "..." end
  return s
end
local function info(s) emit("INFO " .. SERVER .. " " .. oneline(s, 600)) end

local counts = { ok = 0, fail = 0, na = 0 }
local function check(id, status, detail)
  counts[status == "ok" and "ok" or status == "FAIL" and "fail" or "na"] =
    counts[status == "ok" and "ok" or status == "FAIL" and "fail" or "na"] + 1
  emit(("CHECK %s %s %s %s"):format(SERVER, id, status, oneline(detail or "")))
end

-- Every process this run started (the servers, their wrappers and workers, the
-- plugin's backend with the notebooks' kernels and its guard) is a descendant
-- of this Neovim.
local function descendants(root)
  local pids = {}
  local function walk(pid)
    for _, c in ipairs(vim.api.nvim_get_proc_children(pid)) do
      walk(c)
      pids[#pids + 1] = c
    end
  end
  walk(root)
  return pids
end

-- The plugin's backends end first, the way quitting Neovim ends them (the
-- plugin's VimLeavePre, lua/jupynvim/backend/commands.lua): nothing is
-- recovered from then on, and each backend gets a SIGTERM, on which it shuts
-- the notebooks' kernels down and exits, and its guard removes its runtime
-- folder with the kernels' connection files. Waits up to `ms` for each backend
-- and every process it had started to be gone; says so when one is not.
local function stop_backends(ms)
  local J = package.loaded["jupynvim"]
  if type(J) ~= "table" then return end
  J._leaving = true
  local list, procs = {}, {}
  for _, c in pairs(J.clients or {}) do
    if type(c) == "table" and c.pid and not c.dead then
      list[#list + 1] = c
      for _, p in ipairs(descendants(c.pid)) do procs[#procs + 1] = p end
    end
  end
  if #list == 0 then return end
  for _, c in ipairs(list) do pcall(function() c:stop() end) end
  local function alive(pid) return vim.uv.kill(pid, 0) == 0 end
  local t0 = vim.uv.hrtime()
  local gone = vim.wait(ms, function()
    for _, c in ipairs(list) do if not c.dead then return false end end
    for _, p in ipairs(procs) do if alive(p) then return false end end
    return true
  end, 20)
  info(("backend stop: %d backend(s) and %d process(es) under them %s after %d ms"):format(
    #list, #procs, gone and "gone" or "NOT gone", (vim.uv.hrtime() - t0) / 1e6))
end

-- Then what is left: the servers, their wrappers and workers. A server that is
-- busy never answers shutdown, so they are stopped by pid, children before
-- their parents.
local function reap()
  stop_backends(20000)
  for _, pid in ipairs(descendants(vim.fn.getpid())) do pcall(vim.uv.kill, pid, "sigkill") end
end

-- a hard stop for a run that hangs (the outer timeout only kills Neovim)
local HARD = tonumber(vim.env.MATRIX_HARD_TIMEOUT) or HELD(1700)
vim.defer_fn(function()
  io.stdout:write(("FATAL %s the matrix ran past %d s\n"):format(SERVER, HARD))
  reap()
  vim.cmd("cquit 4")
end, HARD * 1000)

local function finish()
  if vim.env.MATRIX_LSPLOG and OUT then
    pcall(function() vim.fn.writefile(vim.fn.readfile(vim.lsp.log.get_filename()), OUT .. ".lsplog") end)
  end
  local total = counts.ok + counts.fail
  emit(("DONE %s %d/%d"):format(SERVER, counts.ok, total))
  reap()
  if outf then outf:close() end
  if STRICT and counts.fail > 0 then vim.cmd("cquit 1") end
  vim.cmd("qa!")
end

-- ---------- the run's private world ----------
local avail = S.available(DIR)
if not avail[SERVER] then
  emit("SKIP " .. SERVER .. ": not provisioned in " .. DIR)
  if outf then outf:close() end
  vim.cmd("qa!")
  return
end

local run = vim.fn.tempname()
vim.fn.mkdir(run .. "/home", "p")
vim.fn.mkdir(run .. "/nb", "p")
-- nothing of the user's home reaches the servers, the backend or the kernel
-- lookup; the plugin and the servers see an empty home
vim.env.HOME = run .. "/home"
S.prepare_env(DIR, SERVER)
local jp = run .. "/jupyter"
S.kernelspecs(DIR, jp, run)
vim.env.JUPYTER_PATH = jp .. (vim.env.JUPYTER_PATH and (":" .. vim.env.JUPYTER_PATH) or "")

package.path = TREE .. "/lua/?.lua;" .. TREE .. "/lua/?/init.lua;" .. package.path
local core = vim.env.MATRIX_CORE
if not core then
  local own = TREE .. "/core/target/release/jupynvim-core"
  core = vim.fn.executable(own) == 1 and own or (repo .. "/core/target/release/jupynvim-core")
end

vim.notify = function() end
local J = require("jupynvim")
local NB = require("jupynvim.notebook")
J.setup({ log_level = "warn", core_path = core, auto_install = false })
-- The kernel the open starts is the plugin's own start, as for a user: a Python
-- server waits for the interpreter it names (M._after_paint), and its reply
-- reaches the language layer. stop_backends() shuts it down at the end.

if vim.env.MATRIX_LSPLOG then vim.lsp.set_log_level("debug") end
local cfg = S.config(SERVER, DIR, run)
-- MATRIX_PULL=0: the client does not advertise pull diagnostics, so the server
-- pushes (what the plugin's own clients will do). Default: Neovim's own client,
-- which advertises pull.
local PULL = vim.env.MATRIX_PULL ~= "0"
if not PULL then
  cfg.before_init = function(params) params.capabilities.textDocument.diagnostic = nil end
end
vim.lsp.config(SERVER, cfg)
vim.lsp.enable(SERVER)

local FIXTURE = vim.env.MATRIX_FIXTURE or ({ julials = "cells_jl", r_language_server = "cells_r" })[SERVER] or "cells_py"
local LANG = ({ julials = "julia", r_language_server = "r" })[SERVER] or "python"
local WAIT_FIRST = tonumber(vim.env.MATRIX_WAIT_FIRST) or HELD(({ julials = 300, r_language_server = 120 })[SERVER] or 60)
local QUIET = ({ julials = 6, r_language_server = 4 })[SERVER] or 2.5
local QUIET_MAX = HELD(({ julials = 90, r_language_server = 40 })[SERVER] or 20)

-- Julia: the notebook sits in a folder of the kernel's project (a private copy)
local NBDIR = run .. "/nb"
if SERVER == "julials" then
  S.julia_project(DIR, run, repo .. "/tests/fixtures/lsp")
  -- LanguageServer.jl 6.x gives a notebook the project that holds it, so by default
  -- the notebook sits inside the kernel's project. MATRIX_LOOSE=1 puts it outside
  -- (<run>/nb): the kernel's project then reaches the server only if the plugin
  -- hands it over (the case the kernel's environment, AP-04, is for).
  if vim.env.MATRIX_LOOSE ~= "1" then NBDIR = run .. "/kernelproj/notebooks" end
end
local function copy_fixture(name)
  local src = io.open(FIX .. "/" .. name .. ".ipynb", "rb")
  local data = src:read("*a")
  src:close()
  local dst = NBDIR .. "/" .. name .. ".ipynb"
  local f = io.open(dst, "wb")
  f:write(data)
  f:close()
  return dst
end
-- the notebook's interpreter: the kernel venv with ipykernel and numpy. Only a
-- Python notebook gets one: the R and Julia servers walk their workspace folder.
if LANG == "python" then vim.uv.fs_symlink(DIR .. "/pykernel", run .. "/nb/.venv") end

-- ---------- diagnostics bookkeeping ----------
local pubs = {} -- client id -> number of publishDiagnostics messages seen
local pulls = {} -- client id -> list of "uri-tail:kind:items" of textDocument/diagnostic answers
local wrapped = {}
vim.api.nvim_create_autocmd("LspAttach", {
  callback = function(a)
    local c = vim.lsp.get_client_by_id(a.data.client_id)
    if not c or c.name ~= SERVER or wrapped[c.id] then return end
    wrapped[c.id] = true
    c.handlers = c.handlers or {}
    local orig = c.handlers["textDocument/publishDiagnostics"] or vim.lsp.handlers["textDocument/publishDiagnostics"]
    c.handlers["textDocument/publishDiagnostics"] = function(err, res, ctx, cfg)
      pubs[c.id] = (pubs[c.id] or 0) + 1
      return orig(err, res, ctx, cfg)
    end
    -- every pull Neovim (or the plugin) sends, and what the server answered
    -- the client's own request function: the plugin's bridge has wrapped it by now
    -- (it translates every request about a notebook), so this logger sits on top of it
    local class_request = c.request
    c.request = function(self, method, params, handler, bufnr)
      if method == "textDocument/diagnostic" then
        local uri = (params.textDocument or {}).uri or "?"
        local wrapped_handler = function(err, res, ctx, cfg)
          local list = pulls[c.id] or {}
          pulls[c.id] = list
          list[#list + 1] = ("%s:%s:%s"):format(uri:match("[^/#]*$") or uri,
            err and "error" or (res and res.kind) or "nil", res and res.items and #res.items or "-")
          local h = handler or c.handlers[method] or vim.lsp.handlers[method]
          if h then return h(err, res, ctx, cfg) end
        end
        return class_request(self, method, params, wrapped_handler, bufnr)
      end
      return class_request(self, method, params, handler, bufnr)
    end
  end,
})

local function ranges_of(buf)
  local CellMode = require("jupynvim.notebook.cellmode")
  local nb = NB.get(buf)
  local rs = CellMode.ranges(buf)
  local out = {}
  for i, r in ipairs(rs) do
    local cell = nb.cells[i]
    out[i] = { id = cell and cell.id, type = cell and cell.cell_type, start = r.start, stop = r.stop,
               out_sep = r.out_sep, out_stop = r.out_stop }
  end
  return out
end

local function cell_by_id(buf, id)
  for _, r in ipairs(ranges_of(buf)) do if r.id == id then return r end end
end

-- the cell and the row inside it of a buffer row; kind is "code", "markdown",
-- or "other" (a separator or an output row)
local function locate(buf, row)
  for _, r in ipairs(ranges_of(buf)) do
    if row >= r.start and row < r.stop then
      return { id = r.id, rel = row - r.start, kind = r.type == "code" and "code" or "markdown" }
    end
  end
  return { id = "-", rel = row, kind = "other" }
end

local function client_ns(client)
  local nss = {}
  for ns, i in pairs(vim.diagnostic.get_namespaces()) do
    if i.name:find("lsp%." .. SERVER:gsub("%p", "%%%0") .. "%." .. client.id, 1) then nss[#nss + 1] = ns end
  end
  return nss
end

local function diags_of(buf, client)
  local seen, list = {}, {}
  for _, ns in ipairs(client_ns(client)) do
    for _, d in ipairs(vim.diagnostic.get(buf, { namespace = ns })) do
      local key = ("%d:%d:%s:%s"):format(d.lnum, d.col, tostring(d.code), d.message)
      if not seen[key] then seen[key] = true; list[#list + 1] = d end
    end
  end
  table.sort(list, function(a, b) return a.lnum < b.lnum or (a.lnum == b.lnum and a.col < b.col) end)
  return list
end

local function dsig(buf, client)
  local sig = {}
  for _, d in ipairs(diags_of(buf, client)) do
    local l = locate(buf, d.lnum)
    sig[#sig + 1] = ("%s:%d:%s:%s"):format(l.id, l.rel, tostring(d.code), d.message)
  end
  table.sort(sig)
  return sig
end

local function wait_ready(buf, client, first, quiet, quiet_max, expect_diag)
  -- Ready: the server has answered at least once, has produced a diagnostic when
  -- the fixture is made to have one (a Python fixture always does, so an empty
  -- first publish is not the analysis), and then stayed quiet for `quiet` seconds.
  local t0 = vim.uv.hrtime()
  local function secs() return (vim.uv.hrtime() - t0) / 1e9 end
  local function seen() return (pubs[client.id] or 0) + #diags_of(buf, client) end
  vim.wait(first * 1000, function()
    return client:is_stopped() or (expect_diag and #diags_of(buf, client) > 0)
      or (not expect_diag and seen() > 0)
  end, 100)
  if client:is_stopped() then return false, "the server exited" end
  if seen() == 0 then
    return false, ("nothing published within %d s (%d publishes)"):format(first, pubs[client.id] or 0)
  end
  if expect_diag and #diags_of(buf, client) == 0 then
    return false, ("no diagnostic within %d s (%d publishes)"):format(first, pubs[client.id] or 0)
  end
  local last, last_change = seen(), secs()
  local t_first = secs()
  vim.wait(quiet_max * 1000, function()
    local n = seen()
    if n ~= last then last = n; last_change = secs() end
    return secs() - last_change >= quiet
  end, 100)
  return true, ("first answer after %.1f s, settled after %.1f s"):format(t_first, secs())
end

local function dump_diags(buf, client, label)
  for _, d in ipairs(diags_of(buf, client)) do
    local l = locate(buf, d.lnum)
    emit(("DIAG %s%s %s:%d %s %s"):format(SERVER, label or "", l.id, l.rel, tostring(d.code), oneline(d.message, 160)))
  end
end

-- ---------- open ----------
-- The plugin's buffers have buftype "acwrite", for which vim.fs.root() looks
-- upward from the working directory, not from the file. A user starts nvim in
-- a project, often not the notebook's: by default so does the matrix, in a
-- generated foreign checkout. MATRIX_CWD=nb starts it in the notebook's own
-- folder, MATRIX_CWD=<dir> in that folder.
local function make_checkout(dir)
  vim.fn.mkdir(dir .. "/.git", "p")
  vim.fn.mkdir(dir .. "/R", "p")
  local function put(path, text)
    local f = assert(io.open(path, "w"))
    f:write(text)
    f:close()
  end
  put(dir .. "/pyproject.toml", '[project]\nname = "cwdrepo"\nversion = "0.0.1"\n')
  put(dir .. "/Project.toml", 'name = "CwdRepo"\nuuid = "6f1a3c1e-0b1f-4c1e-9a53-5d8d6a4b0c01"\nversion = "0.0.1"\n')
  put(dir .. "/DESCRIPTION", "Package: cwdrepo\nVersion: 0.0.1\nTitle: A checkout the notebook is not in\n")
  for i = 1, 2000 do
    local rows = {}
    for r = 1, 50 do rows[r] = ("f%d_%d <- function(x) x + %d"):format(i, r, r) end
    put(("%s/R/f%04d.R"):format(dir, i), table.concat(rows, "\n") .. "\n")
  end
end
local CWD_MODE = vim.env.MATRIX_CWD
local CWD
if CWD_MODE == "nb" then
  CWD = NBDIR
elseif CWD_MODE and CWD_MODE ~= "" then
  assert(vim.fn.isdirectory(CWD_MODE) == 1, "MATRIX_CWD is not a folder: " .. CWD_MODE)
  CWD = CWD_MODE
else
  CWD = run .. "/cwdrepo"
  make_checkout(CWD)
end
vim.cmd("cd " .. vim.fn.fnameescape(CWD))
info("Neovim's working directory: " .. CWD)
local function open(name)
  local path = copy_fixture(name)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local buf = vim.fn.bufnr(path)
  vim.wait(HELD(15000), function() return NB.get(buf) ~= nil and vim.b[buf].jupynvim_filetype ~= nil end, 20)
  return buf
end

local buf = open(FIXTURE)
local nb = NB.get(buf)
if not nb then
  check("OPEN", "FAIL", "the notebook did not open")
  return finish()
end
if vim.bo[buf].filetype ~= LANG then
  info(("filetype is %q, wanted %q"):format(vim.bo[buf].filetype, LANG))
end

-- The attach is the server's answer to initialize, waited for up to WAIT_FIRST seconds. The plugin starts the
-- server first (its client is on the buffer from then on, not yet initialized: a Julia or R server once the
-- kernel's probe has answered, at most lsp_env_timeout_ms, a Python one once the kernel has named its
-- interpreter; a kernel on another environment restarts it), and the answer can take long: LanguageServer.jl
-- loads its packages before it reads a message (3 s alone on an M-series Mac, 12 s alone on its efficiency
-- cores, 49 s there beside the other runs of lsp_servers_spec), the R server languageserver's (18 s there), and
-- on the CI runners beside the other sections of the suite both took past the 30 s this waited before.
local client
local t_attach = vim.uv.hrtime()
local function attach_secs() return (vim.uv.hrtime() - t_attach) / 1e9 end
local started_ids, t_started = {}, nil
vim.wait(WAIT_FIRST * 1000, function()
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf, name = SERVER, _uninitialized = true })) do
    if not started_ids[c.id] then
      started_ids[c.id] = c
      t_started = t_started or attach_secs()
    end
  end
  client = vim.lsp.get_clients({ bufnr = buf, name = SERVER })[1]
  return client ~= nil
end, 50)
if not client then
  local n, live = 0, 0
  for _, c in pairs(started_ids) do
    n = n + 1
    if not c:is_stopped() then live = live + 1 end
  end
  check("ATTACH", "FAIL", n == 0 and ("%s did not attach: the plugin started no client within %d s"):format(SERVER, WAIT_FIRST)
    or ("%s did not attach: %d client(s) started (the first after %.1f s), %d still running, none initialized within %d s")
      :format(SERVER, n, t_started, live, WAIT_FIRST))
  return finish()
end
info(("attach: the client started after %.1f s and initialized after %.1f s"):format(t_started or 0, attach_secs()))
local caps = client.server_capabilities or {}
info(("client %d attached (pull %s); notebookDocumentSync=%s sync=%s incr=%s pull=%s"):format(client.id, PULL and "advertised" or "not advertised",
  tostring(caps.notebookDocumentSync ~= nil), vim.inspect(caps.textDocumentSync and (type(caps.textDocumentSync) == "table"
    and caps.textDocumentSync.change or caps.textDocumentSync)):gsub("%s+", ""),
  tostring((client.flags or {}).allow_incremental_sync), tostring(caps.diagnosticProvider ~= nil)))
if caps.notebookDocumentSync then
  info("path today: notebookDocument protocol (lsp/notebook.lua), textDocument messages for the buffer dropped")
elseif (client.flags or {}).allow_incremental_sync == false then
  info("path today: textDocument, full sync forced, the cleaned buffer text (lsp/init.lua)")
else
  info("path today: textDocument, the server's own sync kind, the raw buffer text")
end
local settings = client.settings or {}
info("settings.python.pythonPath=" .. tostring((settings.python or {}).pythonPath)
  .. " nb.kernel_python_path=" .. tostring(nb.kernel_python_path))

local EXPECT_DIAG = LANG == "python"
local ok_ready, ready_detail = wait_ready(buf, client, WAIT_FIRST, QUIET, QUIET_MAX, EXPECT_DIAG)
info("ready: " .. tostring(ok_ready) .. " " .. ready_detail)
info(("publishes=%d pulls=%s"):format(pubs[client.id] or 0, table.concat(pulls[client.id] or {}, " ")))

-- ---------- helpers for the checks ----------
local BUFURI = vim.uri_from_bufnr(buf)

local function request(method, params, timeout)
  local r, err = client:request_sync(method, params, HELD(timeout or 30000), buf)
  if not r then return nil, "no answer: " .. tostring(err) end
  if r.err then return nil, "error: " .. oneline(r.err.message or vim.inspect(r.err), 120) end
  return r.result
end

local function pos_params(row, col)
  return { textDocument = { uri = BUFURI }, position = { line = row, character = col } }
end

local function find_in_cell(id, text, plain_from)
  local r = cell_by_id(buf, id)
  local lines = vim.api.nvim_buf_get_lines(buf, r.start, r.stop, false)
  for i, l in ipairs(lines) do
    local s = l:find(text, plain_from or 1, true)
    if s then return r.start + i - 1, s - 1 end
  end
end

local function flat_text(h)
  if type(h) ~= "table" then return tostring(h or "") end
  local c = h.contents or h
  if type(c) == "string" then return c end
  if c.value then return c.value end
  local out = {}
  for _, x in ipairs(c) do out[#out + 1] = type(x) == "string" and x or (x.value or "") end
  return table.concat(out, "\n")
end

local function locs(res)
  if not res then return {} end
  if res.uri or res.targetUri then res = { res } end
  local out = {}
  for _, l in ipairs(res) do
    local rg = l.range or l.targetSelectionRange or l.targetRange or { start = { line = -1 } }
    out[#out + 1] = { uri = l.uri or l.targetUri, line = rg.start.line }
  end
  return out
end

local function loc_text(list)
  local t = {}
  for i, l in ipairs(list) do
    if i > 3 then t[#t + 1] = "..."; break end
    local u = l.uri or ""
    if u == BUFURI then u = "buf" elseif u:find("^vscode%-notebook%-cell:") then u = "cell:" .. (u:match("#(.*)$") or "?")
    else u = vim.fn.fnamemodify(u:gsub("^file://", ""), ":t") end
    t[#t + 1] = u .. ":" .. l.line
  end
  return #t == 0 and "empty" or table.concat(t, " ")
end

local UNDEF = { "is not defined", "undefined name", "is unbound", "used when not defined", "possibly unbound",
  "no visible binding", "no visible global", "missing reference", "undefined variable", "unresolved reference",
  "unresolved%-reference", "unresolved%-import", "is not a known" }
local function is_undef(d)
  local m = d.message:lower()
  if tostring(d.code) == "F821" or tostring(d.code) == "reportUndefinedVariable" then return true end
  for _, p in ipairs(UNDEF) do if m:find(p) then return true end end
  return false
end
local function is_unused_expr(d)
  local m = d.message:lower()
  return tostring(d.code) == "reportUnusedExpression" or tostring(d.code) == "B018"
    or m:find("expression value is unused", 1, true) ~= nil or m:find("useless expression", 1, true) ~= nil
    or m:find("unused%-expression") ~= nil or m:find("unused expression", 1, true) ~= nil
end

local function diags_on(cellid, relfilter)
  local out = {}
  for _, d in ipairs(diags_of(buf, client)) do
    local l = locate(buf, d.lnum)
    if l.id == cellid and l.kind == "code" and (not relfilter or relfilter(l.rel)) then out[#out + 1] = { d = d, l = l } end
  end
  return out
end
local function dtext(list)
  local t = {}
  for i, x in ipairs(list) do
    if i > 3 then t[#t + 1] = "..."; break end
    t[#t + 1] = ("%s:%d %s"):format(x.l.id, x.l.rel, oneline(x.d.message, 70))
  end
  return table.concat(t, "; ")
end

local TARGET = ({ julials = { id = "c7", text = "nor", want = "norm" },
                  r_language_server = { id = "c4", text = "med", want = "median" } })[SERVER]
                or { id = "c8", text = "np.ar", want = "arange" }
local IMPORT_NAME = ({ julials = "norm", r_language_server = "jnv_marker" })[SERVER] or "np"
local IMPORT_CELL_USE = ({ julials = "norm", r_language_server = "jnv_marker" })[SERVER] or "np.arange"
local HELPER_DEF_REL = ({ julials = 1, r_language_server = 1 })[SERVER] or 1 -- row of the definition inside c1

-- LanguageServer.jl indexes the project's packages in the background after its
-- first (empty) publish: it is ready when hover on norm, from the standard
-- library, answers.
if SERVER == "julials" then
  local row, col = find_in_cell("c3", "norm")
  local t0, got = vim.uv.hrtime(), false
  local index_wait = tonumber(vim.env.MATRIX_INDEX_WAIT) or HELD(480)
  while (vim.uv.hrtime() - t0) / 1e9 < index_wait do
    if flat_text(request("textDocument/hover", pos_params(row, col + 1), 15000)) ~= "" then got = true break end
    vim.wait(3000)
  end
  info(("indexing: hover on norm %s after %.0f s"):format(got and "answers" or "never answered", (vim.uv.hrtime() - t0) / 1e9))
  if got then vim.wait(8000) end
end

-- ---------- C1 ----------
local function run_check(id, fn)
  local ok, status, detail = pcall(fn)
  if not ok then return check(id, "FAIL", "check error: " .. tostring(status)) end
  check(id, status, detail)
end

run_check("C1", function()
  if not ok_ready then return "FAIL", "no analysis to read: " .. ready_detail end
  local bad = diags_on("c3", nil)
  local undef = vim.tbl_filter(function(x) return is_undef(x.d) end, bad)
  if #undef > 0 then return "FAIL", "undefined-name reports in c3: " .. dtext(undef) end
  return "ok", ("c3 has %d diagnostics, none for a name defined in c1"):format(#bad)
end)

-- ---------- C2 ----------
local no_import_detail
run_check("C2", function()
  if not ok_ready then return "FAIL", "no analysis to read: " .. ready_detail end
  local c4 = vim.tbl_filter(function(x) return is_undef(x.d) end, diags_on("c4", nil))
  local first = #c4 > 0 and ("c4 use above its import flagged (" .. oneline(c4[1].d.message, 70) .. ")") or nil
  if SERVER == "julials" or SERVER == "r_language_server" then
    if SERVER == "r_language_server" then
      return "n/a", "cells_r.ipynb has no use above an import; c4 holds only the completion target " .. TARGET.text
    end
    -- LanguageServer.jl 6.0.1 lints no missing reference by default: a plain .jl file
    -- with undefined names publishes nothing, so there is nothing to check
    return "n/a", "LanguageServer.jl 6.0.1 reports no undefined name, not even in a plain .jl file; no_import.ipynb is Python only"
  end
  if not first then return "FAIL", "c4 pd above its import is not flagged" end
  -- the second notebook: no import anywhere
  local buf2 = open("no_import")
  local c2
  vim.wait(HELD(30000), function() c2 = vim.lsp.get_clients({ bufnr = buf2, name = SERVER })[1]; return c2 ~= nil end, 50)
  if not c2 then return "FAIL", first .. "; no_import.ipynb got no server" end
  do
    local t = {}
    for _, c in ipairs(vim.lsp.get_clients()) do
      local ab = {}
      for b in pairs(c.attached_buffers or {}) do ab[#ab + 1] = tostring(b) end
      t[#t + 1] = ("%s#%d bufs=%s stopped=%s root=%s"):format(c.name, c.id, table.concat(ab, ","), tostring(c:is_stopped()), tostring(c.config.root_dir))
    end
    info("clients: " .. table.concat(t, " | ") .. " buf=" .. buf .. " buf2=" .. buf2)
  end
  local ready2, d2 = wait_ready(buf2, c2, HELD(40), QUIET, QUIET_MAX, true)
  info("no_import.ipynb ready: " .. tostring(ready2) .. " " .. d2)
  if not ready2 then return "FAIL", first .. "; no_import.ipynb: " .. d2 end
  local hit
  for _, d in ipairs(diags_of(buf2, c2)) do if is_undef(d) then hit = d break end end
  info(("no_import.ipynb: client %d (cells_py client %d), %d diagnostics"):format(c2.id, client.id, #diags_of(buf2, c2)))
  dump_diags(buf2, c2, "[no_import]")
  vim.api.nvim_set_current_buf(buf)
  if not hit then return "FAIL", first .. "; no_import.ipynb c1 np is not flagged" end
  no_import_detail = oneline(hit.message, 70)
  return "ok", first .. "; no_import.ipynb c1 flagged (" .. no_import_detail .. ")"
end)

-- ---------- C3 ----------
local function provider(cap, id)
  -- ruff advertises hover, but only to explain a noqa comment; the plan counts it
  -- among the servers with no hover, definition or references (C3 to C6)
  if SERVER == "ruff" and id == "C3" then
    check(id, "n/a", "ruff's hover explains noqa comments only, it names no module")
    return false
  end
  if not caps[cap] then
    check(id, "n/a", ("%s advertises no %s"):format(SERVER, cap))
    return false
  end
  return true
end

if provider("hoverProvider", "C3") then run_check("C3", function()
  local row, col
  if SERVER == "r_language_server" then row, col = find_in_cell("c3", "jnv_marker") col = col + 2
  elseif SERVER == "julials" then row, col = find_in_cell("c3", "norm") col = col + 1
  else row, col = find_in_cell("c3", "np") col = col + 1 end
  local res, err = request("textDocument/hover", pos_params(row, col))
  if err then return "FAIL", "hover " .. err end
  local text = flat_text(res)
  if text == "" then return "FAIL", ("hover on %s at c3:%d answered nothing"):format(IMPORT_NAME, row) end
  local want = ({ julials = "norm", r_language_server = "jnv_marker" })[SERVER] or "numpy"
  if not text:lower():find(want:lower(), 1, true) then return "FAIL", "hover has no " .. want .. ": " .. oneline(text, 120) end
  return "ok", oneline(text, 100)
end) end

-- ---------- C4 ----------
if provider("completionProvider", "C4") then run_check("C4", function()
  local row, col = find_in_cell(TARGET.id, TARGET.text)
  col = col + #TARGET.text
  local res, err = request("textDocument/completion", pos_params(row, col))
  if err then return "FAIL", "completion " .. err end
  local items = res and (res.items or res) or {}
  local labels = {}
  for _, it in ipairs(items) do
    local l = vim.trim(it.label or "")
    labels[#labels + 1] = l
    if l == TARGET.want or l:find("^" .. TARGET.want .. "[^%w_]") or (it.filterText and it.filterText == TARGET.want) then
      return "ok", ("%s offered among %d items"):format(TARGET.want, #items)
    end
  end
  return "FAIL", ("%s not offered at %s:%d (%d items: %s)"):format(TARGET.want, TARGET.id, row, #items,
    table.concat(vim.list_slice(labels, 1, 5), ","))
end) end

-- ---------- C5 ----------
-- Julia: LanguageServer.jl 6.x answers the definition of a standard library
-- function only when the method's file, as its symbol store recorded it, exists
-- on this machine (JuliaWorkspaces layer_references.jl, `safe_isfile(m.file)`).
-- A Julia whose standard library methods were recorded at a build folder (the
-- Homebrew one) has no such file, so the answer is empty for any document, a
-- plain .jl file included, and says nothing about the plugin. The run's julia is
-- asked once for that file of LinearAlgebra.norm(::Vector{Float64}). It is
-- the method's own `file`, not `functionloc`, which maps a standard library path
-- to the installed sources and so says "exists" where the server finds nothing.
-- When julia cannot be asked, the half is asked: a broken probe never weakens
-- the check. The helper half is always asserted.
local norm_file_probe
local function julia_norm_file()
  if norm_file_probe then return norm_file_probe end
  norm_file_probe = { exists = true }
  local julia = vim.fn.exepath("julia")
  if julia == "" then return norm_file_probe end
  local done = vim.system({ julia, "--startup-file=no", "--history-file=no", "-e",
    'using LinearAlgebra; m = which(norm, (Vector{Float64},)); println(isfile(string(m.file))); println(m.file)' },
    { text = true, timeout = 120000, env = {
      JULIA_DEPOT_PATH = run .. "/jdepot:" .. DIR .. "/julia/depot", JULIA_PKG_OFFLINE = "true" } }):wait()
  local lines = vim.split(vim.trim(done.stdout or ""), "\n")
  if done.code == 0 and (lines[1] == "true" or lines[1] == "false") then
    norm_file_probe = { exists = lines[1] == "true", file = lines[2] or "" }
  end
  return norm_file_probe
end

if provider("definitionProvider", "C5") then run_check("C5", function()
  local c1 = cell_by_id(buf, "c1")
  local want_row = c1.start + HELPER_DEF_REL
  local row, col = find_in_cell("c3", "helper")
  local res, err = request("textDocument/definition", pos_params(row, col + 1))
  if err then return "FAIL", "definition of helper " .. err end
  local list = locs(res)
  local landed
  for _, l in ipairs(list) do if l.uri == BUFURI and l.line == want_row then landed = true end end
  if not landed then
    return "FAIL", ("definition of helper from c3:%d should be buf:%d (c1's definition), got %s"):format(row, want_row, loc_text(list))
  end
  if SERVER == "julials" then
    local nf = julia_norm_file()
    if not nf.exists then
      return "ok", ("helper -> buf:%d; norm n/a: this Julia records LinearAlgebra.norm at %s, which is no file here, so LanguageServer.jl gives no definition for any document")
        :format(want_row, nf.file)
    end
  end
  local r2, c2 = find_in_cell("c3", IMPORT_CELL_USE)
  local res2, err2 = request("textDocument/definition", pos_params(r2, c2 + 1))
  if err2 then return "FAIL", "definition of " .. IMPORT_NAME .. " " .. err2 end
  local l2 = locs(res2)
  if #l2 == 0 then return "FAIL", ("helper lands on buf:%d, but the definition of %s from c3 is empty"):format(want_row, IMPORT_NAME) end
  return "ok", ("helper -> buf:%d; %s -> %s"):format(want_row, IMPORT_NAME, loc_text(l2))
end) end

-- ---------- C6 ----------
if provider("referencesProvider", "C6") then run_check("C6", function()
  local c1 = cell_by_id(buf, "c1")
  local function refs_include_c1(sym, startcol)
    local row, col = find_in_cell("c3", sym)
    local res, err = request("textDocument/references",
      vim.tbl_extend("force", pos_params(row, col + (startcol or 1)), { context = { includeDeclaration = true } }))
    if err then return false, sym .. " " .. err end
    local list = locs(res)
    for _, l in ipairs(list) do
      if l.uri == BUFURI and l.line >= c1.start and l.line < c1.stop then return true, sym .. " -> " .. loc_text(list) end
    end
    return false, ("references of %s from c3:%d have no c1 row: %s"):format(sym, row, loc_text(list))
  end
  local detail, all = {}, true
  local syms = SERVER == "julials" and { "helper" } or SERVER == "r_language_server" and { "helper" } or { "np", "helper" }
  for _, s in ipairs(syms) do
    local good, msg = refs_include_c1(s)
    detail[#detail + 1] = msg
    all = all and good
  end
  return all and "ok" or "FAIL", table.concat(detail, "; ")
end) end

-- ---------- C7 ----------
run_check("C7", function()
  if not ok_ready then return "FAIL", "no analysis to read: " .. ready_detail end
  local rows
  if SERVER == "julials" then rows = { { "c6", { 0 } } }
  elseif SERVER == "r_language_server" then return "n/a", "R has no magic, help or package-mode cell rows" -- luacheck: ignore
  else rows = { { "c6", { 0, 1, 2 } }, { "c7", { 0, 1 } } } end
  local bad = {}
  for _, spec in ipairs(rows) do
    for _, x in ipairs(diags_on(spec[1], function(rel) return vim.tbl_contains(spec[2], rel) end)) do bad[#bad + 1] = x end
  end
  if #bad > 0 then return "FAIL", ("%d diagnostics on magic, help or Pkg rows: %s"):format(#bad, dtext(bad)) end
  return "ok", "no diagnostic on the magic, shell, help, %%bash or Pkg-mode rows"
end)

-- ---------- C8 ----------
run_check("C8", function()
  if SERVER == "julials" or SERVER == "r_language_server" then
    return "n/a", SERVER .. " has no unused-expression rule"
  end
  if not ok_ready then return "FAIL", "no analysis to read: " .. ready_detail end
  local bad = vim.tbl_filter(function(x) return is_unused_expr(x.d) end,
    diags_on("c3", function(rel) return rel == 2 end))
  if #bad > 0 then return "FAIL", "unused-expression report on c3's last row: " .. dtext(bad) end
  return "ok", "no unused-expression diagnostic on c3's last row (x)"
end)

-- ---------- C9 ----------
run_check("C9", function()
  if not ok_ready then return "FAIL", "no analysis to read: " .. ready_detail end
  local function quiet_after_edit()
    local n0 = pubs[client.id] or 0
    vim.wait(HELD(15000), function() return (pubs[client.id] or 0) > n0 end, 100)
    local last, t = pubs[client.id] or 0, vim.uv.hrtime()
    vim.wait(QUIET_MAX * 1000, function()
      local n = pubs[client.id] or 0
      if n ~= last then last = n; t = vim.uv.hrtime() end
      return (vim.uv.hrtime() - t) / 1e9 >= QUIET
    end, 100)
  end
  local before = dsig(buf, client)
  local c2 = cell_by_id(buf, "c2")
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, c2.stop, c2.stop, false, { "for x in y: words" })
  pcall(vim.cmd, "doautocmd TextChanged")
  quiet_after_edit()
  local after_md = dsig(buf, client)
  local c1 = nb.cells[1]
  c1.outputs = { { output_type = "execute_result", execution_count = 2, data = { ["text/plain"] = { "42" } }, metadata = vim.empty_dict() } }
  J._apply_output_sync(nb, { [c1.id] = true })
  pcall(vim.cmd, "doautocmd TextChanged")
  quiet_after_edit()
  local after_out = dsig(buf, client)
  local bad = {}
  for _, d in ipairs(diags_of(buf, client)) do
    local l = locate(buf, d.lnum)
    if l.kind ~= "code" then bad[#bad + 1] = ("%s:%d %s"):format(l.id, l.rel, oneline(d.message, 60)) end
  end
  if #bad > 0 then return "FAIL", ("diagnostics on markdown, output or separator rows: %s"):format(table.concat(vim.list_slice(bad, 1, 3), "; ")) end
  local function diff(a, b)
    local set = {}
    for _, x in ipairs(a) do set[x] = (set[x] or 0) + 1 end
    local gone, new = {}, {}
    for _, x in ipairs(b) do if (set[x] or 0) > 0 then set[x] = set[x] - 1 else new[#new + 1] = x end end
    for x, n in pairs(set) do for _ = 1, n do gone[#gone + 1] = x end end
    return gone, new
  end
  local g1, n1 = diff(before, after_md)
  local g2, n2 = diff(after_md, after_out)
  if #g1 + #n1 + #g2 + #n2 > 0 then
    return "FAIL", ("code-row diagnostics changed: after typing -%d +%d (%s), after output change -%d +%d (%s)"):format(
      #g1, #n1, oneline(table.concat(vim.list_extend(vim.list_slice(g1, 1, 1), vim.list_slice(n1, 1, 1)), " | "), 90),
      #g2, #n2, oneline(table.concat(vim.list_extend(vim.list_slice(g2, 1, 1), vim.list_slice(n2, 1, 1)), " | "), 90))
  end
  return "ok", ("no diagnostic outside code rows; %d code diagnostics unchanged by a markdown line and by an output change"):format(#before)
end)

-- ---------- C10 ----------
if SERVER == "julials" or SERVER == "r_language_server" then
  if provider("hoverProvider", "C10") then run_check("C10", function()
    local id = SERVER == "julials" and "c8" or "c3"
    local row, col = find_in_cell(id, "jnv_marker")
    local res, err = request("textDocument/hover", pos_params(row, col + 2))
    if err then return "FAIL", "hover " .. err end
    local text = flat_text(res)
    if not text:find("JNV_MARKER_DOC", 1, true) then
      return "FAIL", ("hover on jnv_marker at %s:%d has no docstring: %s"):format(id, row, text == "" and "empty answer" or oneline(text, 100))
    end
    return "ok", "the docstring from the kernel's environment: " .. oneline(text, 80)
  end) end
else
  check("C10", "n/a", "Python servers: no kernel-only package fixture (Julia and R only)")
end

-- ---------- C11 ----------
-- The root of every client the run started on the notebook is the notebook's
-- own project: its folder (the folder of the kernel's project for Julia, whose
-- Project.toml is above the notebook), never the working directory.
run_check("C11", function()
  local want = (SERVER == "julials" and vim.env.MATRIX_LOOSE ~= "1") and (run .. "/kernelproj") or NBDIR
  local function real(p) return p and (vim.uv.fs_realpath(p) or p) or nil end
  local list = {}
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    if c.name ~= "jupynvim_kernel" then list[#list + 1] = c end
  end
  if #list == 0 then return "FAIL", "no client on the notebook" end
  local bad = {}
  for _, c in ipairs(list) do
    local wf = c.workspace_folders and c.workspace_folders[1]
    local wfp = wf and wf.uri and vim.uri_to_fname(wf.uri) or nil
    if real(c.config.root_dir) ~= real(want) or real(wfp) ~= real(want) then
      bad[#bad + 1] = ("%s root_dir=%s workspace_folders[1]=%s"):format(c.name, tostring(c.config.root_dir), tostring(wfp))
    end
  end
  if #bad > 0 then
    return "FAIL", ("wanted the notebook's project %s, the working directory is %s: %s"):format(want, CWD, table.concat(bad, "; "))
  end
  return "ok", ("%d client(s) rooted in %s, not in the working directory %s"):format(#list, want, CWD)
end)

dump_diags(buf, client)
finish()
