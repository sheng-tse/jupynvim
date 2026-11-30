-- The kernel's environment reaches every language server of a notebook.
--
-- A server attached to a local notebook resolves names against the notebook
-- kernel's environment, at start and after the kernel changes (family F6,
-- lua/jupynvim/lsp/env.lua): Python servers get the interpreter and its
-- site-packages in the keys each reads, a Julia server the kernel's project (the
-- first script argument LanguageServer.jl's choose_env() reads, workspace
-- folders, JULIA_LOAD_PATH), an R server its own libraries and then the
-- kernel's (R_LIBS, family F12). The kernel's environment comes from its
-- kernelspec, asked of the notebook's backend and then of the kernel's own
-- Julia or R without blocking (an R server's own R is asked the same way, at
-- the same time); a kernel that changes it restarts the server; a remote
-- notebook gets none of it.
--
-- Every server is a process of its own (never in-process): tests/lib/lsp/
-- fake_server.py logs its argv and environment, run under the names julia,
-- julia-lsp and R by tests/lib/lsp/fake_ls.sh in a private bin dir. The kernel
-- tools the probe runs are tests/lib/lsp/fake_julia.sh and fake_r.sh (a
-- kernelspec's argv[1]), which answer from their argv, environment and working
-- folder, as the real ones do, and log each run. The kernelspecs are in the
-- run's Jupyter path. J.start_kernel is stubbed (E7 and the real-start case run
-- the real one), but the open carries its kernel's start in the backend, which
-- launches the kernelspec's argv[1] (the stand-in, which exits at once): only a
-- run with the probe's flags counts as a probe (probe_runs). A kernel that comes
-- up is landed at one of the places the plugin marks a kernel up (kernel_up
-- below): the backend's note (J._kernel_up), the reply of a start or of a
-- restart (the plugin's own code against a backend that answers).
--
--   E1  Python settings per server name (pyright, basedpyright, pylsp, ty, ruff,
--       another python server) at start, and the payload after the kernel
--       changes its interpreter
--   E2  Julia: --project=<dir> with nvim-lspconfig's cmd (argv ends with the
--       dir, workspace folders are the root and the dir, JULIA_PROJECT never
--       set); a path dependency outside the project is a workspace folder, one
--       inside it is not listed again; --project=@. with and without a
--       Project.toml above; Mason's julia-lsp gets the dir as its argument; a
--       function cmd sees julia_env_path; JULIA_LOAD_PATH=/a:/b reaches the
--       server as /a:/b:; a kernel on another project restarts the server (a
--       new process whose argv ends with the new dir, no julia/ method in the
--       log); a second notebook in the folder with another project gets its
--       own server
--   E3  R: R_LIBS passed (the server's own libraries first), a restart when
--       the paths change, a second notebook with other libraries gets its own
--       server
--   E4  a remote notebook gets no probe and no injection
--   E5  a probe that fails or runs too long starts the server without
--       injection and logs one warn line
--   E9  a probe that still runs when its Neovim quits is stopped with it, not
--       left running on its own
--   E11 no server is started once Neovim is leaving, and a server the
--       notebook started that has not answered its initialize is stopped with
--       Neovim
--   E10 setup's lsp_env_timeout_ms is the probe's limit (10000 by default): a
--       Julia that answers after 10.5 s is used with 15000 and not with the
--       default; a value that is not a positive number is refused (the default
--       is used, the log and :checkhealth jupynvim say why)
--   E8  the R server keeps its own packages (family F12): its R's .libPaths()
--       under its own cmd_env and root lead R_LIBS and the kernel's libraries
--       follow, only when the kernel runs the same R (home, version, platform);
--       the config's own R_LIBS leads; another R hands over nothing (one INFO
--       line); the server's R is cmd[1] when it is an R or an Rscript (bare or
--       absolute), else PATH's R (Mason's wrapper); a kernel switch restarts the
--       server only when R_LIBS changes; a probe of either R that fails or runs
--       too long gives no R_LIBS and one warn line; the two probes run at once;
--       with the real R (JUPYNVIM_TEST_LSP_ENV): a kernel library that holds
--       another languageserver (the stub fixture) is not the one the server runs
--   E6  budget B5 (M.attach returns in <= 5 ms while a probe runs, a Julia one
--       and an R one with both probes) and a source
--       check: no vim.fn.system and no :wait( in lua/jupynvim/lsp/env.lua
--   P   the probes: what they are run with (argv, working folder, env), what
--       they are cached by, and the real Julia and R when this machine has
--       them
--   E7  no kernel start runs a process on the main loop (family F15): the open of
--       a Python notebook through its start reply, a restart and a switch to
--       another Python kernelspec, on a real kernel: vim.fn.system,
--       vim.fn.systemlist and every :wait() on a vim.system object are
--       counted, 0 of them; the server holds the kernel's interpreter and gets
--       exactly one didChangeConfiguration per interpreter change
--   R   real servers: tests/lib/lsp/matrix.lua (checks C3 for pylsp and ty, C10
--       for r_language_server and julials, as built and with MATRIX_LOOSE=1) is
--       run on them by hand, in the environment tests/lib/lsp/provision.sh built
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
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/env_spec.lua" -c 'cquit 3'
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

local function dump(t) return vim.inspect(t):gsub("%s+", " ") end
local function eq(a, b) return vim.deep_equal(a, b) end
local function section(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name .. " ran to the end", false, tostring(err)) end
end
local function poll_for(fn, ms)
  local deadline = vim.uv.hrtime() / 1e6 + (ms or 8000)
  while true do
    local v = fn()
    if v then return v end
    if vim.uv.hrtime() / 1e6 > deadline then return false end
    vim.wait(20)
  end
end

-- ── the run's private world ─────────────────────────────────────────────────
local FAKE = ROOT .. "/tests/lib/lsp/fake_server.py"
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local PROBE_BIN, SRV_BIN = tmp .. "/probe-bin", tmp .. "/srv-bin"
vim.fn.mkdir(PROBE_BIN, "p")
vim.fn.mkdir(SRV_BIN, "p")
-- the kernel's tools (argv[1] of a kernelspec) and the servers, by the names the real ones have
for dst, src in pairs({
  [PROBE_BIN .. "/julia"] = "fake_julia.sh", [PROBE_BIN .. "/R"] = "fake_r.sh", [PROBE_BIN .. "/Rscript"] = "fake_r.sh",
  [SRV_BIN .. "/julia"] = "fake_ls.sh", [SRV_BIN .. "/julia-lsp"] = "fake_ls.sh", [SRV_BIN .. "/R"] = "fake_ls.sh",
  [SRV_BIN .. "/Rscript"] = "fake_ls.sh", [SRV_BIN .. "/r-languageserver"] = "fake_ls.sh",
}) do
  assert(vim.uv.fs_symlink(ROOT .. "/tests/lib/lsp/" .. src, dst))
end
local JUPYTER = tmp .. "/jupyter"
vim.fn.mkdir(JUPYTER .. "/kernels", "p")
vim.env.JUPYTER_PATH = JUPYTER .. ((vim.env.JUPYTER_PATH and vim.env.JUPYTER_PATH ~= "") and (":" .. vim.env.JUPYTER_PATH) or "")
-- nothing of the host's reaches the probes or the servers
vim.env.JULIA_PROJECT, vim.env.JULIA_LOAD_PATH, vim.env.R_LIBS, vim.env.R_LIBS_USER = nil, nil, nil, nil
local HOME0 = tmp .. "/home0"
vim.fn.mkdir(HOME0, "p")

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local LSP = require("jupynvim.lsp")
local have_ev, EV = pcall(require, "jupynvim.lsp.env")
if not have_ev then EV = nil end
local Log = require("jupynvim.log")
J.setup({ log_level = "warn" })
-- The backend starts now, with the host's home (the python of a real kernel keeps its packages
-- in its user site); then an empty home for this Neovim: nothing of the host's (~/.julia,
-- ~/.Rprofile) is read by the plugin or by a probe it runs.
local HOME_REAL = vim.env.HOME
J._ensure_client()
vim.env.HOME = HOME0
local REAL_START = J.start_kernel
-- The plugin starts no kernel of its own here (E7 and the real-start cases run the real J.start_kernel). What a
-- start marks first stays: a start the open carried is in flight, so a Python server waits for the interpreter
-- its kernel's start names (M._after_paint), as it does for a real one, however late the backend says it.
local function no_start(buf, _, opts)
  local nb = NB.get(buf)
  if nb and type(opts) == "table" and opts.carried then nb.kernel_starting = true end
end
J.start_kernel = no_start
vim.cmd("filetype plugin on")

local function write(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end
local function read(path)
  local f = io.open(path)
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
local function lines_of(path)
  local out = {}
  local s = read(path)
  if not s then return out end
  for l in s:gmatch("[^\n]+") do out[#out + 1] = l end
  return out
end
-- The runs of the plugin's own probe in a stand-in tool's log. The open carries the kernel's start, so the
-- backend also launches the kernelspec's argv[1], the same stand-in, as the notebook's kernel (and logs that
-- run): only a run with the probe's flags (Julia's --startup-file=no, R's --no-echo) is a probe.
local function probe_runs(path)
  local out = {}
  for _, l in ipairs(lines_of(path)) do
    local ok, rec = pcall(vim.json.decode, l)
    if ok and type(rec) == "table" and type(rec.argv) == "table"
       and (vim.tbl_contains(rec.argv, "--startup-file=no") or vim.tbl_contains(rec.argv, "--no-echo")) then
      out[#out + 1] = l
    end
  end
  return out
end

-- ── kernelspecs, notebooks, servers ─────────────────────────────────────────
local function kernelspec(name, spec)
  write(JUPYTER .. "/kernels/" .. name .. "/kernel.json", vim.json.encode(spec))
end
local function julia_kernel(name, flags, env, display)
  local argv = { PROBE_BIN .. "/julia", "-i", "--color=yes" }
  vim.list_extend(argv, flags or {})
  vim.list_extend(argv, { "kernel.jl", "{connection_file}" })
  kernelspec(name, { argv = argv, display_name = display or name, language = "julia", env = env or vim.empty_dict() })
end
local function r_kernel(name, env, bin)
  kernelspec(name, { argv = { bin or (PROBE_BIN .. "/R"), "--slave", "-e", "IRkernel::main()", "--args", "{connection_file}" },
                     display_name = name, language = "R", env = env or vim.empty_dict() })
end

local function write_nb(path, lang, kernel)
  write(path, vim.json.encode({
    cells = { { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "x = 1",
                execution_count = vim.NIL, outputs = {} } },
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = lang, language = lang, name = kernel },
                 language_info = { name = lang } },
  }))
  return path
end

-- a server config that is a stand-in process; cmd_env tells the stand-in where to log
local function server(name, filetypes, cmd, log, root, init_delay, extra_env)
  vim.lsp.config(name, { cmd = cmd, filetypes = filetypes, root_dir = root,
                         cmd_env = vim.tbl_extend("force", { JNV_FAKE_LOG = log, JNV_FAKE_NAME = name,
                                                             JNV_FAKE_INIT_DELAY = init_delay and tostring(init_delay) or "" }, extra_env or {}) })
  for n in pairs(vim.lsp._enabled_configs) do
    if n ~= name then vim.lsp.enable(n, false) end
  end
  vim.lsp.enable(name)
end
local JULIA_SCRIPT = "using LanguageServer; LanguageServer.runserver()"
local LSPCONFIG_JULIA = { SRV_BIN .. "/julia", "--startup-file=no", "--history-file=no", "-e", JULIA_SCRIPT }
local R_CMD = { SRV_BIN .. "/R", "--no-echo", "-e", "languageserver::run()" }

local function records(log)
  local out = {}
  for _, line in ipairs(lines_of(log)) do
    local ok, rec = pcall(vim.json.decode, line)
    if ok and type(rec) == "table" then out[#out + 1] = rec end
  end
  return out
end
-- one header per server process: its argv and environment
local function headers(log)
  local out = {}
  for _, r in ipairs(records(log)) do if r.seq == 0 then out[#out + 1] = r end end
  return out
end
local function methods(log, prefix)
  local out = {}
  for _, r in ipairs(records(log)) do
    if r.dir == "in" and r.msg and r.msg.method and (not prefix or r.msg.method:find(prefix, 1, true) == 1) then
      out[#out + 1] = r.msg
    end
  end
  return out
end
local function initializes(log)
  local out = {}
  for _, m in ipairs(methods(log)) do if m.method == "initialize" then out[#out + 1] = m.params end end
  return out
end
-- the k-th initialize a server of that log received (it follows the server's first line by a moment)
local function init_of(log, k)
  poll_for(function() return #initializes(log) >= k end, 6000)
  return initializes(log)[k] or {}
end
local function folders_of(init)
  local out = {}
  for _, f in ipairs(init.workspaceFolders or {}) do out[#out + 1] = vim.uri_to_fname(f.uri) end
  return out
end
local function rp(p) return vim.uv.fs_realpath(p) or p end
local function last(list) return list[#list] end
-- a null of a JSON log reads as vim.NIL
local function isnil(v) return v == nil or v == vim.NIL end
-- what follows the "--" of a stand-in's argv: the command line the plugin started the server with
local function cmdline(h)
  for i, a in ipairs(h.argv) do
    if a == "--" then return vim.list_slice(h.argv, i + 1) end
  end
  return h.argv
end

local function open(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local buf = vim.fn.bufnr(path)
  vim.wait(8000, function() return NB.get(buf) ~= nil and vim.b[buf].jupynvim_filetype ~= nil end, 20)
  return buf
end

local function clients_of(buf, name)
  return vim.lsp.get_clients({ bufnr = buf, name = name })
end
-- the first client of that name attached to the buffer: a client is attached once it has
-- initialized, a moment after its process has started
local function client_of(buf, name, pred)
  local found
  poll_for(function()
    for _, c in ipairs(clients_of(buf, name)) do
      if c.initialized and (not pred or pred(c)) then found = c; return true end
    end
  end, 8000)
  return found
end

-- Every client stopped, and gone within `ms`: those still starting too (get_clients() alone skips a client whose
-- server has not answered initialize, and a slow machine's fake server may not have yet). A client that is still
-- there counts as the notebook's one client of its name, and the plugin starts no second one beside it.
local function stop_all(ms)
  local all = { _uninitialized = true }
  for _, c in ipairs(vim.lsp.get_clients(all)) do pcall(c.stop, c, true) end
  return poll_for(function() return #vim.lsp.get_clients(all) == 0 end, ms)
end

-- every notebook wiped, every server stopped, every answer forgotten
local function reset()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and NB.get(b) then
      pcall(vim.cmd, "bwipeout! " .. b)
      if NB.get(b) then NB.remove(b) end
    end
  end
  stop_all(1500)
  vim.env.HOME = HOME0
  -- (timeout_ms nil: the probe's limit is setup's lsp_env_timeout_ms, 10000 by default; E5 sets one of its own)
  if EV then EV.timeout_ms, EV.ttl_ms = nil, 30000; EV._reset() end
end

-- the backend answers list_kernels with `list` (an error string: that error) while fn runs, so a spec
-- that needs "no kernelspec" or an exact list does not depend on what the host has installed
local function with_kernels(list, fn)
  local live = J._live_client
  J._live_client = function(nb)
    local cl = live(nb)
    if not cl then return cl end
    return setmetatable({
      call = function(self, method, params, cb)
        if method == "list_kernels" then
          vim.schedule(function()
            if type(list) == "string" then cb(list) else cb(nil, list) end
          end)
          return
        end
        return cl:call(method, params, cb)
      end,
    }, { __index = cl })
  end
  local ok, err = pcall(fn)
  J._live_client = live
  if not ok then error(err, 0) end
end

-- how many list_kernels calls the backend gets from the notebooks while fn runs
local function count_list_kernels(fn)
  local n = 0
  local live = J._live_client
  J._live_client = function(nb)
    local cl = live(nb)
    if not cl then return cl end
    return setmetatable({
      call = function(self, method, params, cb)
        if method == "list_kernels" then n = n + 1 end
        return cl:call(method, params, cb)
      end,
    }, { __index = cl })
  end
  local ok, err = pcall(fn)
  J._live_client = live
  if not ok then error(err, 0) end
  return n
end

-- how many warn lines of the environment layer the log holds
local function env_warns()
  local n = 0
  for _, l in ipairs(lines_of(Log.path())) do
    if l:find("[warn]", 1, true) and l:find("lsp env:", 1, true) then n = n + 1 end
  end
  return n
end

-- a notebook of `lang` in `D/nb`, a server config and the log it writes: opened and settled
local function jl(label, o)
  o = o or {}
  local D = tmp .. "/" .. label
  local ks = "jnv-" .. label
  julia_kernel(ks, o.flags, o.env)
  local nbpath = write_nb(D .. "/nb/n.ipynb", "julia", ks)
  local log = D .. "/server.log"
  server(o.name or "julials", { "julia" }, o.cmd or LSPCONFIG_JULIA, log, D .. "/nb", o.init_delay)
  local buf = open(nbpath)
  return { D = D, ks = ks, log = log, buf = buf, nb = NB.get(buf), path = nbpath }
end
local function wait_servers(log, n, ms)
  return poll_for(function() return #headers(log) >= n end, ms or 10000)
end
local function manifest(deps)
  local s = 'julia_version = "1.12.1"\nmanifest_format = "2.0"\n'
  for _, d in ipairs(deps) do
    s = s .. ("\n[[deps.%s]]\n"):format(d[1])
    if d[2] then s = s .. ('path = "%s"\n'):format(d[2]) else s = s .. 'version = "1.0.0"\n' end
  end
  return s
end
local function project(dir, deps)
  write(dir .. "/Project.toml", 'name = "Proj"\n')
  if deps then write(dir .. "/Manifest.toml", manifest(deps)) end
end

-- ═══ E1: Python settings per server name ════════════════════════════════════
io.write("-- E1 Python settings\n")
local SITE1 = { "/fake/py1/lib/site-packages", "/fake/py1/lib/dist-packages" }
local SITE2 = { "/fake/py2/lib/site-packages" }
-- a Python that prints the given site-packages directories and notes each run in PATH.runs
local function fake_python(path, sites)
  local paths = { "/not/a/package/dir" }
  vim.list_extend(paths, sites)
  -- the one JSON line backend/probes.lua reads from an interpreter (its sys.path, prefix and user site)
  local json = vim.json.encode({ paths = paths, prefix = vim.fs.dirname(vim.fs.dirname(path)), user_site = vim.NIL })
  write(path, "#!/bin/sh\necho run >> '" .. path .. ".runs'\nprintf '%s\\n' '" .. json .. "'\n")
  vim.uv.fs_chmod(path, tonumber("755", 8))
end
local function runs_of(path) return #lines_of(path .. ".runs") end
local PY_CAPS = vim.json.encode({ textDocumentSync = { openClose = true, change = 1 } })
local function didchange(log)
  local out = {}
  for _, m in ipairs(methods(log, "workspace/didChangeConfiguration")) do out[#out + 1] = m.params end
  return out
end
local function py_server_cfg(name, log, root)
  local cmd = { "python3", "-I", FAKE, "--log", log, "--caps", PY_CAPS, "--name", name }
  vim.lsp.config(name, { cmd = cmd, filetypes = { "python" }, root_dir = root })
  for n in pairs(vim.lsp._enabled_configs) do
    if n ~= name then vim.lsp.enable(n, false) end
  end
  vim.lsp.enable(name)
end

-- The places the plugin lands a kernel that came up (family F15; E7 walks them all):
--   "note"     the backend's note that a kernel started (J._kernel_up, which api/kernel.lua calls)
--   "start"    the reply of a start (J.start_kernel: the open's start, the start key, :JupynvimStart, the
--              API, the picker's switch and a recovery's start all end there)
--   "restart"  the reply of J.restart_kernel
-- The last two run the plugin's own code against a backend that answers `info`, as the real one does.
local function stand_in_backend(info)
  local cl = { job = 1 }
  function cl.call(_, method, _, cb)
    vim.schedule(function()
      if not cb then return end
      if method == "start_kernel" or method == "restart_kernel" then cb(nil, info) else cb(nil, vim.NIL) end
    end)
  end
  cl.call_checked = function(self, method, params, cb) return self.call(self, method, params, cb) end
  cl.call_now = cl.call
  return cl
end
local function kernel_up(site, nb, info)
  if site == "note" then
    J._kernel_up(nb, info)
    return "ok"
  end
  local real, done = J._ensure_client, nil
  J._ensure_client = function() return stand_in_backend(info) end
  local ok, err = pcall(function()
    local function on_done(e) done = e == nil and "ok" or tostring(e) end
    if site == "start" then REAL_START(nb.buf, info.kernel_name, { quiet = true, on_done = on_done })
    else J.restart_kernel(nb.buf, { on_done = on_done }) end
    poll_for(function() return done end, 8000)
  end)
  J._ensure_client = real
  if not ok then error(err, 0) end
  return done
end

for _, name in ipairs({ "pyright", "basedpyright", "pylsp", "ty", "ruff", "pyfoo" }) do
  section("E1 " .. name, function()
    reset()
    local D = tmp .. "/e1-" .. name
    local PY1, PY2 = D .. "/nb/.venv/bin/python", D .. "/py2/bin/python"
    fake_python(PY1, SITE1)
    fake_python(PY2, SITE2)
    local nbpath = write_nb(D .. "/nb/n.ipynb", "python", "python3")
    local log = D .. "/server.log"
    py_server_cfg(name, log, D .. "/nb")
    local buf = open(nbpath)
    local nb = NB.get(buf)
    local c = client_of(buf, name)
    poll_for(function() return #methods(log, "textDocument/didOpen") > 0 end, 6000)
    vim.wait(300)
    chk("E1 " .. name .. ": the notebook knows the kernel's interpreter and its site-packages",
        nb and nb.kernel_python_path == PY1 and eq(nb.kernel_extra_paths, SITE1), dump({ nb and nb.kernel_python_path, nb and nb.kernel_extra_paths }))
    local dcs = didchange(log)
    local init = init_of(log, 1)
    local first = dcs[1] and dcs[1].settings or {}
    local has = function(s) return type(s) == "table" and s end
    if name == "pylsp" then
      local j = ((((has(first.pylsp) or {}).plugins) or {}).jedi) or {}
      chk("E1 pylsp: pylsp.plugins.jedi.environment is the interpreter and extra_paths its site-packages, at start",
          j.environment == PY1 and eq(j.extra_paths, SITE1), dump(first))
      chk("E1 pylsp: the pyright keys are not sent", first.python == nil, dump(first))
    elseif name == "ty" then
      local e = (((has(first.ty) or {}).configuration) or {}).environment or {}
      chk("E1 ty: ty.configuration.environment.python is the interpreter and extra-paths its site-packages, at start",
          e.python == PY1 and eq(e["extra-paths"], SITE1), dump(first))
      chk("E1 ty: the pyright keys are not sent", first.python == nil, dump(first))
    elseif name == "ruff" then
      chk("E1 ruff: it is given no interpreter (it reads none)",
          first.python == nil and first.pylsp == nil and first.ty == nil
          and (init.initializationOptions == nil or ((init.initializationOptions or {}).settings or {}).python == nil), dump({ first, init.initializationOptions }))
    else
      local fs = first
      chk(name .. ": python.pythonPath and python.analysis.extraPaths at start",
          ((fs.python or {}).pythonPath == PY1) and eq((fs.python or {}).analysis and fs.python.analysis.extraPaths, SITE1), dump(first))
      chk(name .. ": basedpyright.analysis.extraPaths at start", eq(((fs.basedpyright or {}).analysis or {}).extraPaths, SITE1), dump(first))
      local io_ = (init.initializationOptions or {}).settings or {}
      chk(name .. ": the same in initializationOptions.settings",
          (io_.python or {}).pythonPath == PY1 and eq(((io_.basedpyright or {}).analysis or {}).extraPaths, SITE1), dump(init.initializationOptions))
    end
    if name ~= "ruff" then
      chk("E1 " .. name .. ": one didChangeConfiguration at start (the attach does not send the same settings again)", #dcs == 1, tostring(#dcs))
    end
    local n0 = #dcs
    -- the kernel that starts runs the interpreter the notebook was opened with: it is not run again
    local r1 = runs_of(PY1)
    chk("E1 " .. name .. ": the reply of a start is landed", kernel_up("start", nb, { kernel_name = "python3", language = "python", argv = { PY1, "-m", "ipykernel_launcher" } }) == "ok")
    vim.wait(500)
    chk("E1 " .. name .. ": a kernel on the interpreter the notebook opened with runs nothing again and sends nothing",
        runs_of(PY1) == r1 and #didchange(log) == n0, dump({ runs_of(PY1), r1, #didchange(log), n0 }))
    -- the kernel changes its interpreter
    kernel_up("start", nb, { kernel_name = "python3", language = "python", argv = { PY2, "-m", "ipykernel_launcher", "-f", "{connection_file}" } })
    if name == "ruff" then
      vim.wait(600)
      chk("E1 ruff: a kernel change sends it nothing", #didchange(log) == n0, dump(didchange(log)))
    else
      local got = poll_for(function() return #didchange(log) > n0 end, 6000)
      local p = last(didchange(log))
      chk("E1 " .. name .. ": a kernel on another interpreter sends one didChangeConfiguration", got and #didchange(log) == n0 + 1, tostring(#didchange(log)))
      if name == "pylsp" then
        local j = p and p.settings and p.settings.pylsp and p.settings.pylsp.plugins.jedi or {}
        chk("E1 pylsp: it takes the new interpreter inline", j.environment == PY2 and eq(j.extra_paths, SITE2), dump(p))
      elseif name == "ty" then
        local e = p and p.settings and p.settings.ty and p.settings.ty.configuration.environment or {}
        chk("E1 ty: it takes the new interpreter inline", e.python == PY2 and eq(e["extra-paths"], SITE2), dump(p))
      else
        chk("E1 " .. name .. ": settings null (the server fetches them again) and client.settings is the new interpreter",
            p and p.settings == vim.NIL and c.settings.python.pythonPath == PY2 and eq(c.settings.python.analysis.extraPaths, SITE2),
            dump({ p, c and c.settings }))
      end
      chk("E1 " .. name .. ": the notebook knows the new interpreter, which was run once without blocking", nb.kernel_python_path == PY2 and eq(nb.kernel_extra_paths, SITE2) and runs_of(PY2) == 1,
          dump({ nb.kernel_python_path, nb.kernel_extra_paths, runs_of(PY2) }))
      -- the reply and the note of one start: nothing more is sent for the same interpreter
      kernel_up("note", nb, { kernel_name = "python3", language = "python" })
      kernel_up("start", nb, { kernel_name = "python3", language = "python", argv = { PY2 } })
      vim.wait(500)
      chk("E1 " .. name .. ": the same kernel again sends nothing more", #didchange(log) == n0 + 1, tostring(#didchange(log)))
      -- the plugin's own push of an interpreter (start_kernel, the attach of a client) goes the same way
      local PY3 = D .. "/py3/bin/python"
      J._sync_lsp_python_path(buf, PY3, { "/fake/py3/lib/site-packages" })
      local got3 = poll_for(function() return #didchange(log) > n0 + 1 end, 4000)
      local p3 = last(didchange(log))
      if name == "pylsp" then
        chk("E1 pylsp: _sync_lsp_python_path sends the jedi settings", got3 and p3.settings.pylsp.plugins.jedi.environment == PY3, dump(p3))
      elseif name == "ty" then
        chk("E1 ty: _sync_lsp_python_path sends the ty settings", got3 and p3.settings.ty.configuration.environment.python == PY3, dump(p3))
      else
        chk("E1 " .. name .. ": _sync_lsp_python_path sends settings null and sets client.settings",
            got3 and p3.settings == vim.NIL and c.settings.python.pythonPath == PY3, dump({ p3, c.settings and c.settings.python }))
      end
      -- the reply of a restart lands the interpreter of the kernel that came up the same way
      local PY4 = D .. "/py4/bin/python"
      fake_python(PY4, SITE2)
      local n3 = #didchange(log)
      kernel_up("restart", nb, { kernel_name = "python3", language = "python", argv = { PY4, "-m", "ipykernel_launcher" } })
      local got4 = poll_for(function() return #didchange(log) > n3 end, 6000)
      chk("E1 " .. name .. ": the reply of a restart on another interpreter sends one didChangeConfiguration",
          got4 and #didchange(log) == n3 + 1, dump({ n3, #didchange(log) }))
      chk("E1 " .. name .. ": the notebook knows the interpreter of the restarted kernel, run once",
          nb.kernel_python_path == PY4 and eq(nb.kernel_extra_paths, SITE2) and runs_of(PY4) == 1,
          dump({ nb.kernel_python_path, nb.kernel_extra_paths, runs_of(PY4) }))
    end
  end)
end

section("E1 a kernel of another language gives no interpreter", function()
  reset()
  local D = tmp .. "/e1-lang"
  local PY1 = D .. "/nb/.venv/bin/python"
  fake_python(PY1, SITE1)
  local nbpath = write_nb(D .. "/nb/n.ipynb", "python", "python3")
  local log = D .. "/server.log"
  py_server_cfg("pyright", log, D .. "/nb")
  local buf = open(nbpath)
  local nb = NB.get(buf)
  poll_for(function() return #methods(log, "textDocument/didOpen") > 0 end, 6000)
  vim.wait(300)
  local n0 = #didchange(log)
  -- at every place a kernel is landed: the note, the reply of a start and the reply of a restart
  for _, site in ipairs({ "note", "start", "restart" }) do
    kernel_up(site, nb, { kernel_name = "julia-1.12", language = "julia", argv = { "/usr/bin/julia", "-i" } })
    vim.wait(600)
    chk("E1 a Julia kernel's argv[1] is never handed to pyright as its python (" .. site .. ")",
        #didchange(log) == n0 and nb.kernel_python_path == PY1, dump({ #didchange(log), n0, nb.kernel_python_path }))
  end
end)

section("E1 a kernel that really starts, or restarts, reaches the language servers (on_kernel)", function()
  reset()
  local D = tmp .. "/e1-real"
  local nbpath = write_nb(D .. "/nb/n.ipynb", "python", "python3")
  local log = D .. "/server.log"
  py_server_cfg("pyright", log, D .. "/nb")
  local buf = open(nbpath)
  local nb = NB.get(buf)
  local calls = {}
  local on_kernel = LSP.on_kernel
  LSP.on_kernel = function(b, n, info)
    calls[#calls + 1] = { buf = b, same = n == nb, info = vim.deepcopy(info) }
    return on_kernel(b, n, info)
  end
  local ok, err = pcall(function()
    local done
    REAL_START(buf, nil, { quiet = true, on_done = function(e) done = e == nil and "ok" or tostring(e) end })
    poll_for(function() return done end, 30000)
    chk("E1 the kernel starts (the test's own ipykernel)", done == "ok", tostring(done))
    local with_argv
    for _, c in ipairs(calls) do if type(c.info.argv) == "table" and c.info.argv[1] then with_argv = c end end
    chk("E1 start_kernel's reply reaches on_kernel with the notebook, its language and the interpreter",
        with_argv and with_argv.buf == buf and with_argv.same and with_argv.info.language == "python" and vim.fn.executable(with_argv.info.argv[1]) == 1,
        dump(calls))
    local n = #calls
    local rdone
    J.restart_kernel(buf, { on_done = function(e) rdone = e == nil and "ok" or tostring(e) end })
    poll_for(function() return rdone end, 30000)
    chk("E1 the kernel restarts", rdone == "ok", tostring(rdone))
    chk("E1 a restart reaches on_kernel too", #calls > n, tostring(#calls))
    pcall(J.stop_kernel, buf)
  end)
  LSP.on_kernel = on_kernel
  if not ok then error(err, 0) end
end)

-- ═══ E2: Julia ══════════════════════════════════════════════════════════════
io.write("-- E2 Julia\n")
section("E2 --project=<dir> with nvim-lspconfig's cmd; path dependencies", function()
  reset()
  local D = tmp .. "/e2a"
  local proj = D .. "/proj"
  vim.fn.mkdir(D .. "/outside", "p")
  vim.fn.mkdir(proj .. "/vendor/Inside", "p")
  project(proj, { { "Inside", "vendor/Inside" }, { "Outside", "../outside" }, { "Registered" } })
  local t = jl("e2a", { flags = { "--project=" .. proj } })
  chk("E2 one server starts", wait_servers(t.log, 1))
  local h = headers(t.log)[1] or { argv = {}, env = {} }
  chk("E2 argv ends with the project dir and is the config's command before it",
      eq(cmdline(h), { "--startup-file=no", "--history-file=no", "-e", JULIA_SCRIPT, proj }), dump(cmdline(h)))
  chk("E2 JULIA_PROJECT is never set", isnil(h.env.JULIA_PROJECT), dump(h.env))
  chk("E2 JULIA_LOAD_PATH is left alone when the kernelspec sets none", isnil(h.env.JULIA_LOAD_PATH), dump(h.env))
  local init = init_of(t.log, 1)
  chk("E2 workspace folders are the root, the project, and the dependency outside the project (not the one inside)",
      eq(folders_of(init), { t.D .. "/nb", proj, D .. "/outside" }), dump(folders_of(init)))
  local c = client_of(t.buf, "julials")
  chk("E2 the client carries the launch project", c and c.config._jnv_env == proj, c and dump(c.config._jnv_env))
end)

section("E2 --project=@. with and without a Project.toml above", function()
  reset()
  local D = tmp .. "/e2b"
  write(D .. "/Project.toml", 'name = "Above"\n')
  julia_kernel("jnv-e2b", { "--project=@." })
  local nbpath = write_nb(D .. "/sub/nb/n.ipynb", "julia", "jnv-e2b")
  local log = D .. "/server.log"
  server("julials", { "julia" }, LSPCONFIG_JULIA, log, D .. "/sub/nb")
  local buf = open(nbpath)
  chk("E2 @. with a Project.toml above: a server starts", wait_servers(log, 1))
  local h = headers(log)[1] or { argv = {} }
  chk("E2 @. with a Project.toml above: argv ends with that folder (as the probe's working folder spells it)", last(h.argv) == rp(D), dump(cmdline(h)))
  local init = init_of(log, 1)
  chk("E2 @. with a Project.toml above: the folders are the root and that folder", eq(folders_of(init), { D .. "/sub/nb", rp(D) }), dump(folders_of(init)))

  reset()
  local D2 = tmp .. "/e2c"
  julia_kernel("jnv-e2c", { "--project=@." })
  local nbpath2 = write_nb(D2 .. "/sub/nb/n.ipynb", "julia", "jnv-e2c")
  local log2 = D2 .. "/server.log"
  server("julials", { "julia" }, LSPCONFIG_JULIA, log2, D2 .. "/sub/nb")
  local buf2 = open(nbpath2)
  chk("E2 @. with none above: a server starts", wait_servers(log2, 1))
  local h2 = headers(log2)[1] or { argv = {} }
  chk("E2 @. with none above: no project is passed (the command is the config's)",
      eq(cmdline(h2), { "--startup-file=no", "--history-file=no", "-e", JULIA_SCRIPT }), dump(cmdline(h2)))
  local init2 = init_of(log2, 1)
  chk("E2 @. with none above: the only folder is the root", eq(folders_of(init2), { D2 .. "/sub/nb" }), dump(folders_of(init2)))
  local c2 = client_of(buf2, "julials")
  chk("E2 @. with none above: the client is marked as started without a project", c2 and c2.config._jnv_env == "", c2 and dump(c2.config._jnv_env))
end)

section("E2 workspace folders a config names itself stay", function()
  reset()
  local D = tmp .. "/e2w"
  local proj = D .. "/proj"
  project(proj)
  local extra = D .. "/extra"
  vim.fn.mkdir(extra, "p")
  vim.lsp.config("jlown", { workspace_folders = { { uri = vim.uri_from_fname(extra), name = "extra" }, { uri = vim.uri_from_fname(proj), name = "dup" } } })
  local t = jl("e2w", { flags = { "--project=" .. proj }, name = "jlown" })
  chk("E2 own folders: a server starts", wait_servers(t.log, 1))
  chk("E2 own folders: the root and the project come first, the config's own follow, none twice",
      eq(folders_of(init_of(t.log, 1)), { t.D .. "/nb", proj, extra }), dump(folders_of(init_of(t.log, 1))))
end)

section("E2 a project with an older manifest (no manifest_format)", function()
  reset()
  local D = tmp .. "/e2old"
  local proj = D .. "/proj"
  vim.fn.mkdir(D .. "/dep", "p")
  write(proj .. "/Project.toml", 'name = "Old"\n')
  write(proj .. "/Manifest.toml", '[[Dep]]\npath = "../dep"\n\n[[Reg]]\nuuid = "x"\n')
  local t = jl("e2old", { flags = { "--project=" .. proj } })
  chk("E2 old manifest: a server starts", wait_servers(t.log, 1))
  local init = init_of(t.log, 1)
  chk("E2 old manifest: its path dependency is a workspace folder", eq(folders_of(init), { t.D .. "/nb", proj, D .. "/dep" }), dump(folders_of(init)))
end)

section("E2 the project comes from the kernelspec's JULIA_PROJECT", function()
  reset()
  local D = tmp .. "/e2env"
  local proj = D .. "/proj"
  project(proj)
  local t = jl("e2env", { env = { JULIA_PROJECT = proj } })
  chk("E2 JULIA_PROJECT of the kernel: a server starts", wait_servers(t.log, 1))
  local h = headers(t.log)[1] or { argv = {}, env = {} }
  chk("E2 JULIA_PROJECT of the kernel: argv ends with that project and the server's environment holds none",
      last(h.argv) == proj and isnil(h.env.JULIA_PROJECT), dump(h))
end)

section("E2 Mason's julia-lsp, a function cmd", function()
  reset()
  local D = tmp .. "/e2d"
  local proj = D .. "/proj"
  project(proj)
  local t = jl("e2d", { flags = { "--project=" .. proj }, cmd = { SRV_BIN .. "/julia-lsp", "/an/old/env" } })
  chk("E2 julia-lsp: a server starts", wait_servers(t.log, 1))
  local h = headers(t.log)[1] or { argv = {} }
  chk("E2 julia-lsp: its argument is the project (a path it had is replaced)", eq(cmdline(h), { proj }), dump(cmdline(h)))

  reset()
  local D2 = tmp .. "/e2e"
  local proj2 = D2 .. "/proj"
  project(proj2)
  local seen
  local fcmd = function(dispatchers, config)
    seen = config.julia_env_path
    local argv = { SRV_BIN .. "/julia-lsp" }
    if config.julia_env_path then argv[#argv + 1] = config.julia_env_path end
    return vim.lsp.rpc.start(argv, dispatchers, { cwd = config.cmd_cwd, env = config.cmd_env })
  end
  local t2 = jl("e2e", { flags = { "--project=" .. proj2 }, cmd = fcmd })
  chk("E2 function cmd: a server starts", wait_servers(t2.log, 1))
  chk("E2 function cmd: it sees config.julia_env_path = the project", seen == proj2, tostring(seen))
  chk("E2 function cmd: and the server it starts has it as its argument", last((headers(t2.log)[1] or { argv = {} }).argv) == proj2)
end)

section("E2 julia-lsp without a project keeps the newest ~/.julia/environments/v*", function()
  reset()
  local D = tmp .. "/e2g"
  vim.fn.mkdir(D .. "/home/.julia/environments/v1.99", "p")
  vim.env.HOME = D .. "/home"
  local t = jl("e2g", { cmd = { SRV_BIN .. "/julia-lsp" } })
  chk("E2 guess: a server starts", wait_servers(t.log, 1))
  local h = headers(t.log)[1] or { argv = {} }
  chk("E2 guess: with no project known julia-lsp gets the newest environment of the home", eq(cmdline(h), { D .. "/home/.julia/environments/v1.99" }), dump(cmdline(h)))
  reset()
  vim.env.HOME = D .. "/home"
  local seenfn
  local fcmd2 = function(dispatchers, config)
    seenfn = config.julia_env_path
    return vim.lsp.rpc.start({ SRV_BIN .. "/julia-lsp", config.julia_env_path or "none" }, dispatchers, { env = config.cmd_env })
  end
  local tf = jl("e2g3", { cmd = fcmd2 })
  chk("E2 guess: a function cmd's server starts", wait_servers(tf.log, 1))
  chk("E2 guess: with no project known a function cmd sees the newest environment of the home as julia_env_path",
      seenfn == D .. "/home/.julia/environments/v1.99", tostring(seenfn))
  reset()
  local t2 = jl("e2g2", { cmd = LSPCONFIG_JULIA })
  chk("E2 guess: a server starts (nvim-lspconfig's cmd)", wait_servers(t2.log, 1))
  chk("E2 guess: nvim-lspconfig's own command is never replaced by julia-lsp",
      eq(cmdline(headers(t2.log)[1] or { argv = {} }), { "--startup-file=no", "--history-file=no", "-e", JULIA_SCRIPT }))
end)

section("E2 JULIA_LOAD_PATH", function()
  reset()
  local D = tmp .. "/e2h"
  local proj = D .. "/proj"
  project(proj)
  local t = jl("e2h", { flags = { "--project=" .. proj }, env = { JULIA_LOAD_PATH = "/a:/b" } })
  chk("E2 load path: a server starts", wait_servers(t.log, 1))
  local h = headers(t.log)[1] or { env = {} }
  chk("E2 JULIA_LOAD_PATH=/a:/b reaches the server as /a:/b:", h.env.JULIA_LOAD_PATH == "/a:/b:", dump(h.env))
  chk("E2 JULIA_PROJECT is still not set", isnil(h.env.JULIA_PROJECT))
  reset()
  local t2 = jl("e2i", { flags = { "--project=" .. proj }, env = { JULIA_LOAD_PATH = "/a:/b:" } })
  chk("E2 load path with its colon: a server starts", wait_servers(t2.log, 1))
  chk("E2 JULIA_LOAD_PATH=/a:/b: stays /a:/b:", (headers(t2.log)[1] or { env = {} }).env.JULIA_LOAD_PATH == "/a:/b:", dump((headers(t2.log)[1] or { env = {} }).env))
end)

section("E2 any config whose filetypes hold julia", function()
  reset()
  local D = tmp .. "/e2j"
  local proj = D .. "/proj"
  project(proj)
  local t = jl("e2j", { flags = { "--project=" .. proj }, name = "jlfoo" })
  chk("E2 another name: a server starts", wait_servers(t.log, 1))
  chk("E2 a config named jlfoo with filetypes julia gets the project too", last((headers(t.log)[1] or { argv = {} }).argv) == proj)
  reset()
  -- a config with no filetypes is no language's server: nothing is probed for it
  local D2 = tmp .. "/e2k"
  julia_kernel("jnv-e2k", { "--project=" .. proj }, { JNV_PROBE_LOG = D2 .. "/probe.log" })
  local nbpath = write_nb(D2 .. "/nb/n.ipynb", "julia", "jnv-e2k")
  local log = D2 .. "/server.log"
  vim.lsp.config("anyfoo", { cmd = { SRV_BIN .. "/julia", "--startup-file=no", "-e", "x" }, root_dir = D2 .. "/nb",
                             cmd_env = { JNV_FAKE_LOG = log, JNV_FAKE_NAME = "anyfoo" } })
  for n in pairs(vim.lsp._enabled_configs) do if n ~= "anyfoo" then vim.lsp.enable(n, false) end end
  vim.lsp.enable("anyfoo")
  local buf = open(nbpath)
  chk("E2 a config with no filetypes: a server starts", wait_servers(log, 1))
  vim.wait(300)
  chk("E2 a config with no filetypes is started as it is and nothing is probed for it",
      eq(cmdline(headers(log)[1] or { argv = {} }), { "--startup-file=no", "-e", "x" }) and #probe_runs(D2 .. "/probe.log") == 0,
      dump({ cmdline(headers(log)[1] or { argv = {} }), #probe_runs(D2 .. "/probe.log") }))
  vim.lsp.config("anyfoo", { cmd = { "true" } })
  vim.lsp.enable("anyfoo", false)
end)

section("E2 a kernel on another project restarts the server", function()
  reset()
  local D = tmp .. "/e2m"
  local p1, p2 = D .. "/p1", D .. "/p2"
  project(p1)
  project(p2)
  local t = jl("e2m", { flags = { "--project=" .. p1 } })
  chk("E2 restart: the first server starts", wait_servers(t.log, 1))
  local c1 = client_of(t.buf, "julials")
  chk("E2 restart: it was started for the first project", last((headers(t.log)[1] or { argv = {} }).argv) == p1)
  -- the kernel of the notebook is another one now: on the second project
  julia_kernel("jnv-e2m-2", { "--project=" .. p2 })
  J._kernel_up(t.nb, { kernel_name = "jnv-e2m-2", language = "julia" })
  chk("E2 restart: a second server process starts", wait_servers(t.log, 2))
  local hs = headers(t.log)
  chk("E2 restart: its argv ends with the new project", last((hs[2] or { argv = {} }).argv) == p2, dump(hs[2] and cmdline(hs[2])))
  local initB = init_of(t.log, 2)
  chk("E2 restart: its workspace folders are the root and the new project", eq(folders_of(initB), { D .. "/nb", p2 }), dump(folders_of(initB)))
  poll_for(function() return c1:is_stopped() end, 4000)
  chk("E2 restart: the first client is stopped", c1:is_stopped())
  client_of(t.buf, "julials", function(c) return c.config._jnv_env == p2 end)
  local cs = clients_of(t.buf, "julials")
  chk("E2 restart: the notebook has one server, started for the new project", #cs == 1 and cs[1].config._jnv_env == p2 and cs[1].id ~= c1.id,
      dump(vim.tbl_map(function(c) return { c.id, c.config._jnv_env } end, cs)))
  local julia_methods = {}
  for _, r in ipairs(records(t.log)) do
    if r.msg and type(r.msg.method) == "string" and r.msg.method:find("^julia/") then julia_methods[#julia_methods + 1] = r.msg.method end
  end
  chk("E2 restart: no julia/ method is ever sent", #julia_methods == 0, dump(julia_methods))
  -- a kernel whose probe fails does not take the running server away
  julia_kernel("jnv-e2m-3", { "--project=" .. p1 }, { JNV_PROBE_RC = "1" })
  J._kernel_up(t.nb, { kernel_name = "jnv-e2m-3", language = "julia" })
  vim.wait(900)
  chk("E2 restart: a kernel whose probe fails leaves the running server as it is (one warn line, no restart)",
      #headers(t.log) == 2 and #clients_of(t.buf, "julials") == 1 and clients_of(t.buf, "julials")[1].config._jnv_env == p2,
      dump({ #headers(t.log), #clients_of(t.buf, "julials") }))
  -- the note and the reply of the same start: nothing more happens
  J._kernel_up(t.nb, { kernel_name = "jnv-e2m-2", language = "julia" })
  J._kernel_up(t.nb, { kernel_name = "jnv-e2m-2", language = "julia", argv = { PROBE_BIN .. "/julia" } })
  vim.wait(700)
  chk("E2 restart: the same kernel again starts no third server", #headers(t.log) == 2, tostring(#headers(t.log)))
end)

section("E2 a kernel that starts while the open's probe is still running", function()
  reset()
  local D = tmp .. "/e2p"
  local p1, p2 = D .. "/p1", D .. "/p2"
  project(p1)
  project(p2)
  -- the notebook names a kernelspec whose probe is slow; the kernel that starts is another one
  local t = jl("e2p", { flags = { "--project=" .. p1 }, env = { JNV_PROBE_SLEEP = "1.2" } })
  julia_kernel("jnv-e2p-2", { "--project=" .. p2 })
  J._kernel_up(t.nb, { kernel_name = "jnv-e2p-2", language = "julia" })
  chk("E2 early kernel: the server starts", wait_servers(t.log, 1, 12000))
  vim.wait(1800)
  local hs = headers(t.log)
  chk("E2 early kernel: it starts once, with the project of the kernel that started (not the slow probe's)",
      #hs == 1 and last(hs[1].argv) == p2, dump({ #hs, hs[1] and last(hs[1].argv) }))
  local c = client_of(t.buf, "julials")
  chk("E2 early kernel: its client carries that project", c and c.config._jnv_env == p2)
end)

section("E2 a kernel that starts while the server is still initializing", function()
  reset()
  local D = tmp .. "/e2q"
  local p1, p2 = D .. "/p1", D .. "/p2"
  project(p1)
  project(p2)
  -- the server takes 1.5 s to answer initialize: started, not attached to the buffer yet
  local t = jl("e2q", { flags = { "--project=" .. p1 }, init_delay = 1500 })
  chk("E2 initializing: the first server's process starts", wait_servers(t.log, 1))
  chk("E2 initializing: it is not attached yet (the case)", #clients_of(t.buf, "julials") == 0, tostring(#clients_of(t.buf, "julials")))
  julia_kernel("jnv-e2q-2", { "--project=" .. p2 })
  J._kernel_up(t.nb, { kernel_name = "jnv-e2q-2", language = "julia" })
  chk("E2 initializing: a second server starts for the kernel's project", wait_servers(t.log, 2, 12000))
  chk("E2 initializing: its argv ends with that project", last((headers(t.log)[2] or { argv = {} }).argv) == p2)
  local c = client_of(t.buf, "julials", function(x) return x.config._jnv_env == p2 end)
  vim.wait(2200)
  local cs = clients_of(t.buf, "julials")
  chk("E2 initializing: the notebook ends with the one server, for the kernel's project, and none left for the first",
      c and #cs == 1 and cs[1].config._jnv_env == p2 and #headers(t.log) == 2, dump(vim.tbl_map(function(x) return x.config._jnv_env end, cs)))
end)

section("E2 a notebook with no Julia or R server asks the backend nothing at a kernel start", function()
  reset()
  for n in pairs(vim.lsp._enabled_configs) do vim.lsp.enable(n, false) end
  local D = tmp .. "/e2r"
  julia_kernel("jnv-e2r", { "--project=" .. D .. "/p" })
  local nbpath = write_nb(D .. "/nb/n.ipynb", "julia", "jnv-e2r")
  local buf = open(nbpath)
  local nb = NB.get(buf)
  local n = count_list_kernels(function()
    J._kernel_up(nb, { kernel_name = "jnv-e2r", language = "julia" })
    J._kernel_up(nb, { kernel_name = "jnv-e2r", language = "julia", argv = { PROBE_BIN .. "/julia" } })
    vim.wait(500)
  end)
  chk("E2 a Julia notebook with no server: a kernel start calls no list_kernels", n == 0, tostring(n))
  -- a Python notebook with no server: the interpreter is not run either
  local PY1, PY2 = D .. "/pnb/.venv/bin/python", D .. "/py2/bin/python"
  fake_python(PY1, SITE1)
  fake_python(PY2, SITE2)
  local pbuf = open(write_nb(D .. "/pnb/n.ipynb", "python", "python3"))
  local pnb = NB.get(pbuf)
  local n2 = count_list_kernels(function()
    J._kernel_up(pnb, { kernel_name = "python3", language = "python" })
    J._kernel_up(pnb, { kernel_name = "python3", language = "python", argv = { PY2, "-m", "ipykernel_launcher" } })
    vim.wait(500)
  end)
  chk("E2 a Python notebook with no server: a kernel start calls no list_kernels and runs no interpreter", n2 == 0 and runs_of(PY2) == 0,
      dump({ n2, runs_of(PY2) }))
end)

section("E2 a second notebook in the folder with another project gets its own server", function()
  reset()
  local D = tmp .. "/e2n"
  local p1, p2 = D .. "/p1", D .. "/p2"
  project(p1)
  project(p2)
  local t = jl("e2n", { flags = { "--project=" .. p1 } })
  chk("E2 two notebooks: the first server starts", wait_servers(t.log, 1))
  julia_kernel("jnv-e2n-2", { "--project=" .. p2 })
  local path2 = write_nb(D .. "/nb/second.ipynb", "julia", "jnv-e2n-2")
  local buf2 = open(path2)
  chk("E2 two notebooks: a second server starts for the second notebook", wait_servers(t.log, 2))
  local c1, c2 = client_of(t.buf, "julials"), client_of(buf2, "julials")
  chk("E2 two notebooks: each notebook has its own server, for its own project",
      c1 and c2 and c1.id ~= c2.id and c1.config._jnv_env == p1 and c2.config._jnv_env == p2,
      dump({ c1 and c1.config._jnv_env, c2 and c2.config._jnv_env }))
  chk("E2 two notebooks: the second server's argv ends with the second project", last((headers(t.log)[2] or { argv = {} }).argv) == p2)
  -- a third notebook on the first project shares the first server
  local path3 = write_nb(D .. "/nb/third.ipynb", "julia", t.ks)
  local buf3 = open(path3)
  vim.wait(900)
  local c3 = client_of(buf3, "julials")
  chk("E2 two notebooks: a third notebook on the first project shares the first server (no third process)",
      c3 and c3.id == c1.id and #headers(t.log) == 2, dump({ c3 and c3.id, c1.id, #headers(t.log) }))
end)

section("E2 a server two notebooks share stays for the one whose kernel did not change", function()
  reset()
  local D = tmp .. "/e2o"
  local p1, p2 = D .. "/p1", D .. "/p2"
  project(p1)
  project(p2)
  local t = jl("e2o", { flags = { "--project=" .. p1 } })
  chk("E2 shared: the server starts", wait_servers(t.log, 1))
  local bufB = open(write_nb(D .. "/nb/second.ipynb", "julia", t.ks))
  local c = client_of(t.buf, "julials")
  vim.wait(900)
  local cB = client_of(bufB, "julials")
  chk("E2 shared: both notebooks use one server (one process)", c and cB and c.id == cB.id and #headers(t.log) == 1, dump({ c and c.id, cB and cB.id, #headers(t.log) }))
  julia_kernel("jnv-e2o-2", { "--project=" .. p2 })
  J._kernel_up(t.nb, { kernel_name = "jnv-e2o-2", language = "julia" })
  chk("E2 shared: the notebook whose kernel changed gets a server of its own", wait_servers(t.log, 2))
  local cA = client_of(t.buf, "julials", function(x) return x.config._jnv_env == p2 end)
  vim.wait(300)
  chk("E2 shared: the first server is not stopped and still serves the other notebook",
      not c:is_stopped() and clients_of(bufB, "julials")[1] and clients_of(bufB, "julials")[1].id == c.id and cA and cA.id ~= c.id,
      dump({ c:is_stopped(), cA and cA.id }))
  chk("E2 shared: the changed notebook is no longer on the first server", c.attached_buffers[t.buf] == nil and #clients_of(t.buf, "julials") == 1)
  chk("E2 shared: no third process", #headers(t.log) == 2, tostring(#headers(t.log)))
end)

-- ═══ E3: R ══════════════════════════════════════════════════════════════════
io.write("-- E3 R\n")
local function rn(label, o)
  o = o or {}
  local D = tmp .. "/" .. label
  local ks = "jnv-" .. label
  r_kernel(ks, o.env, o.bin)
  local nbpath = write_nb(D .. "/nb/n.ipynb", "R", ks)
  if o.libpaths then write(D .. "/nb/.jnv-libpaths", o.libpaths) end
  local log = D .. "/server.log"
  -- (vim.lsp.config(name, ...) merges into what an earlier case set, its cmd_env too: start from nothing)
  vim.lsp.config[o.name or "r_language_server"] = {}
  server(o.name or "r_language_server", { "r" }, o.cmd or R_CMD, log, o.root or (D .. "/nb"), nil, o.server_env)
  local buf = open(nbpath)
  return { D = D, ks = ks, log = log, buf = buf, nb = NB.get(buf), path = nbpath }
end
local function r_libs(h) return h and h.env and h.env.R_LIBS end

section("E3 R_LIBS", function()
  reset()
  local t = rn("e3a", { env = { R_LIBS = "/k/lib" } })
  chk("E3 a server starts", wait_servers(t.log, 1))
  local h = headers(t.log)[1]
  chk("E3 the server's own libraries come first, then the kernelspec's R_LIBS",
      r_libs(h) == "/fake/R/library:/k/lib", tostring(r_libs(h)))
  local c = client_of(t.buf, "r_language_server")
  chk("E3 the client carries the libraries it was started with", c and c.config._jnv_env == "/fake/R/library:/k/lib")
  chk("E3 the command is the config's own", eq(cmdline(h), { "--no-echo", "-e", "languageserver::run()" }), dump(cmdline(h)))

  reset()
  local t2 = rn("e3b", { env = { R_LIBS_USER = "/u/lib" } })
  chk("E3 (user libs) a server starts", wait_servers(t2.log, 1))
  chk("E3 the kernelspec's R_LIBS_USER comes after the server's own library", r_libs(headers(t2.log)[1]) == "/fake/R/library:/u/lib", tostring(r_libs(headers(t2.log)[1])))

  reset()
  local t3 = rn("e3c", { libpaths = "/proj/renv/library\n", env = { R_LIBS = "/k/lib" } })
  chk("E3 (project libs) a server starts", wait_servers(t3.log, 1))
  chk("E3 a project's own libraries (renv: its startup file runs in the root, the notebook's folder, for both R) come first",
      r_libs(headers(t3.log)[1]) == "/proj/renv/library:/fake/R/library:/k/lib", tostring(r_libs(headers(t3.log)[1])))

  reset()
  local t4 = rn("e3d", { env = { R_LIBS = "/k/lib", JNV_PROBE_NOISE = "- Project '~/p' loaded. [renv 1.0]" } })
  chk("E3 (startup noise) a server starts", wait_servers(t4.log, 1))
  chk("E3 what a startup file prints before the libraries is not a library", r_libs(headers(t4.log)[1]) == "/fake/R/library:/k/lib", tostring(r_libs(headers(t4.log)[1])))

  reset()
  local t5 = rn("e3e", { env = { R_LIBS = "/k/lib" }, bin = PROBE_BIN .. "/Rscript" })
  chk("E3 (Rscript) a server starts", wait_servers(t5.log, 1))
  chk("E3 an Rscript at argv[1] is the kernel's R too", r_libs(headers(t5.log)[1]) == "/fake/R/library:/k/lib", tostring(r_libs(headers(t5.log)[1])))
end)

section("E3 a kernel with other libraries restarts the server", function()
  reset()
  local t = rn("e3f", { env = { R_LIBS = "/k/lib" } })
  chk("E3 restart: the first server starts", wait_servers(t.log, 1))
  local c1 = client_of(t.buf, "r_language_server")
  r_kernel("jnv-e3f-2", { R_LIBS = "/k2/lib" })
  J._kernel_up(t.nb, { kernel_name = "jnv-e3f-2", language = "R" })
  chk("E3 restart: a second server process starts", wait_servers(t.log, 2))
  chk("E3 restart: it has the new libraries", r_libs(headers(t.log)[2]) == "/fake/R/library:/k2/lib", tostring(r_libs(headers(t.log)[2])))
  poll_for(function() return c1:is_stopped() end, 4000)
  client_of(t.buf, "r_language_server", function(c) return c.config._jnv_env == "/fake/R/library:/k2/lib" end)
  local cs = clients_of(t.buf, "r_language_server")
  chk("E3 restart: the first client is stopped and the notebook has the new one", c1:is_stopped() and #cs == 1 and cs[1].id ~= c1.id)
  J._kernel_up(t.nb, { kernel_name = "jnv-e3f-2", language = "R" })
  vim.wait(700)
  chk("E3 restart: the same kernel again starts no third server", #headers(t.log) == 2)
  -- a kernel with the same libraries again: no restart
  r_kernel("jnv-e3f-3", { R_LIBS = "/k2/lib" })
  J._kernel_up(t.nb, { kernel_name = "jnv-e3f-3", language = "R" })
  vim.wait(900)
  chk("E3 restart: another kernelspec with the same libraries keeps the server", #headers(t.log) == 2, tostring(#headers(t.log)))
end)

-- Every place that lands a kernel (kernel_up: the note, the reply of a start, the reply of a restart)
-- tells the Julia and R servers: a kernel on another project or with other libraries restarts them.
for _, site in ipairs({ "note", "start", "restart" }) do
  section("E2 E3 a kernel landed by the " .. site .. " restarts a Julia or an R server on a changed environment", function()
    reset()
    local D = tmp .. "/e2s-" .. site
    local p1, p2 = D .. "/p1", D .. "/p2"
    project(p1)
    project(p2)
    local t = jl("e2s-" .. site, { flags = { "--project=" .. p1 } })
    chk("E2 " .. site .. ": the first Julia server starts", wait_servers(t.log, 1))
    local c1 = client_of(t.buf, "julials")
    julia_kernel("jnv-e2s-" .. site .. "-2", { "--project=" .. p2 })
    chk("E2 " .. site .. ": the kernel is landed", kernel_up(site, t.nb, { kernel_name = "jnv-e2s-" .. site .. "-2", language = "julia" }) == "ok")
    chk("E2 " .. site .. ": a second Julia server starts, on the new project", wait_servers(t.log, 2)
        and last((headers(t.log)[2] or { argv = {} }).argv) == p2, dump(headers(t.log)[2] and cmdline(headers(t.log)[2])))
    poll_for(function() return c1:is_stopped() end, 4000)
    chk("E2 " .. site .. ": the first Julia server is stopped", c1:is_stopped())
    kernel_up(site, t.nb, { kernel_name = "jnv-e2s-" .. site .. "-2", language = "julia" })
    vim.wait(700)
    chk("E2 " .. site .. ": the same kernel again starts no third server", #headers(t.log) == 2, tostring(#headers(t.log)))
    reset()
    local r = rn("e3s-" .. site, { env = { R_LIBS = "/k/lib" } })
    chk("E3 " .. site .. ": the first R server starts", wait_servers(r.log, 1))
    local r1 = client_of(r.buf, "r_language_server")
    r_kernel("jnv-e3s-" .. site .. "-2", { R_LIBS = "/k2/lib" })
    chk("E3 " .. site .. ": the kernel is landed", kernel_up(site, r.nb, { kernel_name = "jnv-e3s-" .. site .. "-2", language = "R" }) == "ok")
    chk("E3 " .. site .. ": a second R server starts, with the new libraries",
        wait_servers(r.log, 2) and r_libs(headers(r.log)[2]) == "/fake/R/library:/k2/lib", tostring(r_libs(headers(r.log)[2])))
    poll_for(function() return r1:is_stopped() end, 4000)
    chk("E3 " .. site .. ": the first R server is stopped", r1:is_stopped())
  end)
end

section("E3 a second notebook with other libraries gets its own server", function()
  reset()
  local t = rn("e3g", { env = { R_LIBS = "/k/lib" } })
  chk("E3 two notebooks: the first server starts", wait_servers(t.log, 1))
  r_kernel("jnv-e3g-2", { R_LIBS = "/k2/lib" })
  local buf2 = open(write_nb(t.D .. "/nb/second.ipynb", "R", "jnv-e3g-2"))
  chk("E3 two notebooks: a second server starts", wait_servers(t.log, 2))
  local c1, c2 = client_of(t.buf, "r_language_server"), client_of(buf2, "r_language_server")
  chk("E3 two notebooks: each has its own server and libraries",
      c1 and c2 and c1.id ~= c2.id and r_libs(headers(t.log)[1]) == "/fake/R/library:/k/lib" and r_libs(headers(t.log)[2]) == "/fake/R/library:/k2/lib",
      dump({ c1 and c1.id, c2 and c2.id, r_libs(headers(t.log)[1]), r_libs(headers(t.log)[2]) }))
  local buf3 = open(write_nb(t.D .. "/nb/third.ipynb", "R", t.ks))
  vim.wait(900)
  local c3 = client_of(buf3, "r_language_server")
  chk("E3 two notebooks: a third notebook with the first libraries shares the first server", c3 and c3.id == c1.id and #headers(t.log) == 2)
end)

section("E3 a server of another plugin is shared as before", function()
  reset()
  local D = tmp .. "/e3h"
  r_kernel("jnv-e3h", { R_LIBS = "/k/lib" })
  local nbpath = write_nb(D .. "/nb/n.ipynb", "R", "jnv-e3h")
  local log = D .. "/server.log"
  server("r_language_server", { "r" }, R_CMD, log, D .. "/nb")
  -- a client of the same name and root that nothing here started (a legacy setup())
  local foreign = vim.lsp.start({ name = "r_language_server", cmd = { SRV_BIN .. "/R", "--no-echo" }, root_dir = D .. "/nb",
                                  cmd_env = { JNV_FAKE_LOG = D .. "/foreign.log", JNV_FAKE_NAME = "foreign" } }, { attach = false })
  local buf = open(nbpath)
  client_of(buf, "r_language_server")
  vim.wait(1200)
  local cs = clients_of(buf, "r_language_server")
  chk("E3 a client nothing here started, same name and root: the notebook shares it and none is started beside it",
      foreign ~= nil and #cs == 1 and cs[1].id == foreign and #headers(log) == 0, dump({ foreign, #cs, #headers(log) }))
end)

-- ═══ E8: the R server's own libraries, then the kernel's (family F12) ═══════
io.write("-- E8 the R server's own libraries\n")
-- The R that runs the language server loads languageserver and its dependencies from its own libraries (its
-- .libPaths() under its own cmd_env, in the server's root): the config's `R_LIBS` and `R_LIBS_USER` and the
-- libraries of its R. The kernel's libraries follow, and only when the kernel runs the same R (the same R.home(), the same
-- major.minor and platform); another R hands over nothing. The R of the server is the config's cmd[1] when that is an R or an
-- Rscript, else the first R on the launch PATH (Mason's r-languageserver wrapper). Each fake R answers from its own
-- environment (FAKE_R_HOME, FAKE_R_VER, FAKE_R_LIBRARY in a kernelspec's env or a server's cmd_env) and logs its runs.
local function rec_all(path)
  local out = {}
  for _, l in ipairs(lines_of(path)) do
    local ok, rec = pcall(vim.json.decode, l)
    if ok and type(rec) == "table" then out[#out + 1] = rec end
  end
  return out
end
-- the INFO lines of the log that hold `needle`
local function info_lines(needle)
  local out = {}
  for _, l in ipairs(lines_of(Log.path())) do
    if l:find("[info]", 1, true) and l:find(needle, 1, true) then out[#out + 1] = l end
  end
  return out
end
local HANDOVER = "the kernel's libraries are not given to the server"
local function srv_cmd(extra) return vim.list_extend({ SRV_BIN .. "/R", "--no-echo", "-e", "languageserver::run()" }, extra or {}) end
-- a bin dir whose R is the fake R that answers the probe (what Mason's wrapper finds on PATH)
local function fake_r_bin(dir)
  vim.fn.mkdir(dir, "p")
  vim.uv.fs_symlink(ROOT .. "/tests/lib/lsp/fake_r.sh", dir .. "/R")
  return dir
end
Log.set_level("info")

section("E8 the server's own libraries lead, the kernel's follow (same R)", function()
  reset()
  local D = tmp .. "/e8a"
  local slog = D .. "/srv-probe.log"
  local i0 = #info_lines(HANDOVER)
  local t = rn("e8a", { env = { R_LIBS = "/k/lib" }, server_env = { R_LIBS_USER = "/s/lib", JNV_PROBE_LOG = slog } })
  chk("E8 same R: a server starts", wait_servers(t.log, 1))
  local h = headers(t.log)[1]
  chk("E8 same R: R_LIBS is the server's own libraries, then the kernel's that are not among them",
      r_libs(h) == "/s/lib:/fake/R/library:/k/lib", tostring(r_libs(h)))
  local c = client_of(t.buf, "r_language_server")
  chk("E8 same R: the client carries the libraries it was started with", c and c.config._jnv_env == "/s/lib:/fake/R/library:/k/lib",
      tostring(c and c.config._jnv_env))
  local sr = rec_all(slog)
  chk("E8 the server's own R was asked once", #sr == 1, tostring(#sr))
  local q = sr[1] or { argv = {}, env = {} }
  chk("E8 it was run as the config's own R: --no-echo --no-restore -e <script>, in the server's root",
      q.bin == SRV_BIN .. "/R" and q.argv[1] == "--no-echo" and q.argv[2] == "--no-restore" and q.argv[3] == "-e" and #q.argv == 4
      and q.cwd and rp(q.cwd) == rp(D .. "/nb"), dump(q))
  chk("E8 with the config's own cmd_env (its R_LIBS_USER) and none of the kernel's R_LIBS", q.env.R_LIBS_USER == "/s/lib" and isnil(q.env.R_LIBS), dump(q.env))
  chk("E8 the same R gives no INFO line", #info_lines(HANDOVER) == i0, tostring(#info_lines(HANDOVER) - i0))
  -- the kernel's libraries the server holds already change nothing (order unchanged)
  reset()
  local t2 = rn("e8b", { env = { R_LIBS_USER = "/s/lib" }, server_env = { R_LIBS_USER = "/s/lib" } })
  chk("E8 (kernel paths among the server's) a server starts", wait_servers(t2.log, 1))
  chk("E8 a kernel whose libraries the server holds already: R_LIBS is the server's own, in its own order",
      r_libs(headers(t2.log)[1]) == "/s/lib:/fake/R/library", tostring(r_libs(headers(t2.log)[1])))
  -- the server's own libraries come from its root: the project library the notebook's folder holds (the kernel's,
  -- renv's startup file runs in the notebook's folder) is the kernel's own, so it is appended
  reset()
  local D3 = tmp .. "/e8c"
  local slog3 = D3 .. "/srv-probe.log"
  local t3 = rn("e8c", { libpaths = "/proj/renv/library\n", env = { R_LIBS = "/k/lib" }, root = D3, server_env = { JNV_PROBE_LOG = slog3 } })
  chk("E8 (root above the notebook's folder) a server starts", wait_servers(t3.log, 1))
  chk("E8 the server's R is asked in its root, not in the notebook's folder: the project's libraries are the kernel's own, appended",
      r_libs(headers(t3.log)[1]) == "/fake/R/library:/proj/renv/library:/k/lib", tostring(r_libs(headers(t3.log)[1])))
  local q3 = rec_all(slog3)[1] or {}
  chk("E8 the server's probe ran in the root", q3.cwd and rp(q3.cwd) == rp(D3), tostring(q3.cwd))
end)

section("E8 the config's own cmd_env.R_LIBS leads", function()
  reset()
  local D = tmp .. "/e8d"
  local slog = D .. "/srv-probe.log"
  local t = rn("e8d", { env = { R_LIBS = "/k/lib" }, server_env = { R_LIBS = "/s/own", JNV_PROBE_LOG = slog } })
  chk("E8 (cmd_env.R_LIBS) a server starts", wait_servers(t.log, 1))
  chk("E8 the config's own R_LIBS leads, then its R's libraries, then the kernel's",
      r_libs(headers(t.log)[1]) == "/s/own:/fake/R/library:/k/lib", tostring(r_libs(headers(t.log)[1])))
  local q = rec_all(slog)[1] or { env = {} }
  chk("E8 the server's R was asked with the config's R_LIBS, never the kernel's", q.env.R_LIBS == "/s/own", dump(q.env))
end)

-- another R: nothing is handed over (it could fail to load packages built for the one the server runs)
for _, other in ipairs({
  { "home", { FAKE_R_HOME = "/opt/conda/lib/R" }, "/opt/conda/lib/R" },
  { "version", { FAKE_R_VER = "4 3.3 x86_64-fake-linux-gnu" }, "/fake/R/home" },
  { "platform", { FAKE_R_VER = "4 5.1 aarch64-fake-linux-gnu" }, "/fake/R/home" },
}) do
  section("E8 another R (" .. other[1] .. ") gets no libraries of the kernel", function()
    reset()
    local i0 = #info_lines(HANDOVER)
    local t = rn("e8e-" .. other[1], { env = vim.tbl_extend("force", { R_LIBS = "/k/lib" }, other[2]) })
    chk("E8 another R (" .. other[1] .. "): the server starts", wait_servers(t.log, 1))
    local h = headers(t.log)[1] or { env = {} }
    chk("E8 another R (" .. other[1] .. "): no R_LIBS", isnil(r_libs(h)), tostring(r_libs(h)))
    local c = client_of(t.buf, "r_language_server")
    chk("E8 another R (" .. other[1] .. "): the client's key names the kernel's R", c and c.config._jnv_env == "other-r:" .. other[3],
        tostring(c and c.config._jnv_env))
    vim.wait(300)
    local ls = info_lines(HANDOVER)
    chk("E8 another R (" .. other[1] .. "): one INFO line, naming both Rs",
        #ls - i0 == 1 and ls[#ls]:find("the R kernel runs " .. other[3], 1, true) and ls[#ls]:find("the R language server /fake/R/home", 1, true) ~= nil,
        dump(vim.list_slice(ls, i0 + 1)))
    -- the same kernel again, and a second notebook of the same kernel: no second line for the first, no restart
    J._kernel_up(t.nb, { kernel_name = t.ks, language = "R" })
    vim.wait(600)
    chk("E8 another R (" .. other[1] .. "): the same kernel again says nothing more and starts no second server",
        #info_lines(HANDOVER) - i0 == 1 and #headers(t.log) == 1, dump({ #info_lines(HANDOVER) - i0, #headers(t.log) }))
  end)
end

-- the server's own R: cmd[1] when it is an R or an Rscript (bare or absolute), else the first R on the launch PATH
section("E8 which R is the server's", function()
  local PATH0 = vim.env.PATH
  local variants = {
    -- label, cmd, extra cmd_env (PATH is added by the variant), the probe's argv, the library its R holds
    { "absolute R", srv_cmd(), nil, { "--no-echo", "--no-restore", "-e" }, "/abs/library" },
    { "bare R", { "R", "--no-echo", "-e", "languageserver::run()" }, SRV_BIN, { "--no-echo", "--no-restore", "-e" }, "/bare/library" },
    { "absolute Rscript", { SRV_BIN .. "/Rscript", "-e", "languageserver::run()" }, nil, { "-e" }, "/rscript/library" },
    { "bare Rscript", { "Rscript", "-e", "languageserver::run()" }, SRV_BIN, { "-e" }, "/barescript/library" },
    { "Mason's r-languageserver wrapper (PATH of the config)", { SRV_BIN .. "/r-languageserver" }, "WRAP", nil, "/wrap/library" },
    { "the wrapper with Neovim's own PATH", { SRV_BIN .. "/r-languageserver" }, "NVIM", nil, "/nvimpath/library" },
  }
  for i, v in ipairs(variants) do
    reset()
    local label = "E8 " .. v[1]
    local D = tmp .. "/e8f" .. i
    local slog = D .. "/srv-probe.log"
    local env = { JNV_PROBE_LOG = slog, FAKE_R_LIBRARY = v[5] }
    local wrap = fake_r_bin(D .. "/wrap-bin")
    if v[3] == "WRAP" then env.PATH = wrap .. ":" .. PATH0
    elseif v[3] == "NVIM" then vim.env.PATH = wrap .. ":" .. PATH0
    elseif v[3] then env.PATH = v[3] .. ":" .. PATH0 end
    local ok, err = pcall(function()
      local t = rn("e8f" .. i, { env = { R_LIBS = "/k/lib" }, cmd = v[2], server_env = env })
      chk(label .. ": a server starts", wait_servers(t.log, 1))
      chk(label .. ": its R's libraries lead, the kernel's follow",
          r_libs(headers(t.log)[1]) == v[5] .. ":/k/lib:/fake/R/library", tostring(r_libs(headers(t.log)[1])))
      local runs = rec_all(slog)
      local q = runs[1] or { argv = {}, env = {} }
      chk(label .. ": its R was asked once", #runs == 1, tostring(#runs))
      if v[4] then
        chk(label .. ": run with " .. table.concat(v[4], " ") .. " <script>", #q.argv == #v[4] + 1 and eq(vim.list_slice(q.argv, 1, #v[4]), v[4]), dump(q.argv[1]))
      else
        chk(label .. ": the R asked is the first on the PATH", q.bin == wrap .. "/R", tostring(q.bin))
      end
    end)
    vim.env.PATH = PATH0
    if not ok then error(err, 0) end
  end
end)

section("E8 a kernel switch restarts the server only when its libraries change", function()
  reset()
  local D = tmp .. "/e8g"
  local i0 = #info_lines(HANDOVER)
  local t = rn("e8g", { env = { R_LIBS = "/k/lib" } })
  chk("E8 switch: the first server starts", wait_servers(t.log, 1))
  chk("E8 switch: with the same R's libraries", r_libs(headers(t.log)[1]) == "/fake/R/library:/k/lib", tostring(r_libs(headers(t.log)[1])))
  local function land(name, env)
    r_kernel(name, env)
    J._kernel_up(t.nb, { kernel_name = name, language = "R" })
  end
  -- another R: a restart, with no libraries
  land("jnv-e8g-2", { R_LIBS = "/k/lib", FAKE_R_HOME = "/opt/conda/lib/R" })
  chk("E8 switch: a kernel on another R restarts the server", wait_servers(t.log, 2))
  chk("E8 switch: the new server has no R_LIBS", isnil(r_libs(headers(t.log)[2])), tostring(r_libs(headers(t.log)[2])))
  -- another R again, with other libraries but the same home: nothing to hand over either way, no restart
  land("jnv-e8g-3", { R_LIBS = "/other/lib", FAKE_R_HOME = "/opt/conda/lib/R" })
  vim.wait(900)
  chk("E8 switch: another kernel of the same other R keeps the server", #headers(t.log) == 2, tostring(#headers(t.log)))
  -- the same R with a library of its own: a restart
  land("jnv-e8g-4", { R_LIBS = "/k4/lib" })
  chk("E8 switch: back to the server's R with a library of its own restarts it", wait_servers(t.log, 3))
  chk("E8 switch: and the server gets that library after its own", r_libs(headers(t.log)[3]) == "/fake/R/library:/k4/lib", tostring(r_libs(headers(t.log)[3])))
  -- the same libraries in another order and by another variable: the same R_LIBS, no restart
  land("jnv-e8g-5", { R_LIBS_USER = "/k4/lib" })
  vim.wait(900)
  chk("E8 switch: a kernel that gives the same R_LIBS keeps the server", #headers(t.log) == 3, tostring(#headers(t.log)))
  land("jnv-e8g-6", { R_LIBS = "/k4/lib:/fake/R/library" })
  vim.wait(900)
  chk("E8 switch: so does the same libraries in the kernel's own order", #headers(t.log) == 3, tostring(#headers(t.log)))
  chk("E8 switch: one INFO line for the other R, none more", #info_lines(HANDOVER) - i0 == 1, tostring(#info_lines(HANDOVER) - i0))
  local live = 0
  for _, c in ipairs(clients_of(t.buf, "r_language_server")) do if not c:is_stopped() then live = live + 1 end end
  chk("E8 switch: one server serves the notebook", live == 1, tostring(live))
end)

section("E8 a probe that fails hands nothing over and says so once", function()
  -- the server's R fails the probe
  reset()
  local D = tmp .. "/e8h"
  local w0 = env_warns()
  local t = rn("e8h", { env = { R_LIBS = "/k/lib" }, server_env = { JNV_PROBE_RC = "1" } })
  chk("E8 (server probe fails) the server starts", wait_servers(t.log, 1))
  chk("E8 (server probe fails) with no R_LIBS", isnil(r_libs(headers(t.log)[1])), tostring(r_libs(headers(t.log)[1])))
  local c = client_of(t.buf, "r_language_server")
  chk("E8 (server probe fails) the client's key is empty", c and c.config._jnv_env == "", tostring(c and c.config._jnv_env))
  vim.wait(300)
  chk("E8 (server probe fails) exactly one warn line", env_warns() - w0 == 1, tostring(env_warns() - w0))
  local ls = {}
  for _, l in ipairs(lines_of(Log.path())) do if l:find("[warn]", 1, true) and l:find("lsp env:", 1, true) then ls[#ls + 1] = l end end
  chk("E8 (server probe fails) it names the server's R and says the server starts without the kernel's libraries",
      ls[#ls] and ls[#ls]:find("R language server", 1, true) and ls[#ls]:find("without the kernel's libraries", 1, true) ~= nil, tostring(ls[#ls]))
  J._kernel_up(t.nb, { kernel_name = t.ks, language = "R" })
  vim.wait(600)
  chk("E8 (server probe fails) the failure is remembered: no second line, no restart", env_warns() - w0 == 1 and #headers(t.log) == 1,
      dump({ env_warns() - w0, #headers(t.log) }))
  -- the kernel's R fails the probe
  reset()
  local w1 = env_warns()
  local t2 = rn("e8i", { env = { R_LIBS = "/k/lib", JNV_PROBE_RC = "1" } })
  chk("E8 (kernel probe fails) the server starts", wait_servers(t2.log, 1))
  chk("E8 (kernel probe fails) with no R_LIBS", isnil(r_libs(headers(t2.log)[1])), tostring(r_libs(headers(t2.log)[1])))
  vim.wait(300)
  chk("E8 (kernel probe fails) exactly one warn line", env_warns() - w1 == 1, tostring(env_warns() - w1))
  -- a later kernel whose probes answer brings the libraries
  r_kernel("jnv-e8i-2", { R_LIBS = "/k2/lib" })
  J._kernel_up(t2.nb, { kernel_name = "jnv-e8i-2", language = "R" })
  chk("E8 (kernel probe fails) a later kernel whose probe answers restarts the server with the libraries", wait_servers(t2.log, 2)
      and r_libs(headers(t2.log)[2]) == "/fake/R/library:/k2/lib", tostring(r_libs(headers(t2.log)[2])))
  -- the server's R runs past the time out
  reset()
  EV.timeout_ms = 400
  local w2 = env_warns()
  local t0 = vim.uv.hrtime()
  local t3 = rn("e8j", { env = { R_LIBS = "/k/lib" }, server_env = { JNV_PROBE_SLEEP = "3" } })
  chk("E8 (time out) the server starts after the time out", wait_servers(t3.log, 1, 6000))
  local took = (vim.uv.hrtime() - t0) / 1e9
  chk("E8 (time out) it did not wait for the probe's own end", took < 2.8, ("%.2f s"):format(took))
  chk("E8 (time out) with no R_LIBS", isnil(r_libs(headers(t3.log)[1] or {})), tostring(r_libs(headers(t3.log)[1] or {})))
  vim.wait(300)
  chk("E8 (time out) exactly one warn line", env_warns() - w2 == 1, tostring(env_warns() - w2))
  -- the server's R is not there
  reset()
  local w3 = env_warns()
  local got, gerr, done
  EV.server_r({ cmd = { tmp .. "/e8k/nope/R", "--no-echo", "-e", "languageserver::run()" }, cmd_env = {} }, tmp .. "/e8k", function(res, e)
    got, gerr, done = res, e, true
  end)
  poll_for(function() return done end, 4000)
  vim.wait(200)
  chk("E8 (no such R) no answer and an error", done and got == nil and type(gerr) == "string", dump({ got, gerr }))
  chk("E8 (no such R) one warn line", env_warns() - w3 == 1, tostring(env_warns() - w3))
end)

section("E8 the server's probe and the kernel's run at once", function()
  reset()
  local D = tmp .. "/e8l"
  local klog, slog = D .. "/kernel-probe.log", D .. "/srv-probe.log"
  local t = rn("e8l", { env = { R_LIBS = "/k/lib", JNV_PROBE_SLEEP = "1", JNV_PROBE_LOG = klog },
                        server_env = { JNV_PROBE_SLEEP = "1", JNV_PROBE_LOG = slog } })
  chk("E8 both 1 s probes: the server starts", wait_servers(t.log, 1, 12000))
  local k, s = probe_runs(klog)[1], rec_all(slog)[1]
  k = k and vim.json.decode(k)
  chk("E8 both R were asked", k ~= nil and s ~= nil, dump({ k ~= nil, s ~= nil }))
  if k and s then
    chk("E8 the two probes overlap (the second started well before the first could end)", math.abs(k.t - s.t) < 0.8, ("%.2f s apart"):format(math.abs(k.t - s.t)))
  end
  chk("E8 and the libraries are the hand-over's", r_libs(headers(t.log)[1] or {}) == "/fake/R/library:/k/lib", tostring(r_libs(headers(t.log)[1] or {})))
end)
Log.set_level("warn")

-- ═══ E4: a remote notebook ══════════════════════════════════════════════════
io.write("-- E4 remote\n")
section("E4 a remote notebook gets no probe and no injection", function()
  reset()
  local D = tmp .. "/e4"
  local proj = D .. "/proj"
  project(proj)
  local probe_log = D .. "/probe.log"
  julia_kernel("jnv-e4", { "--project=" .. proj }, { JNV_PROBE_LOG = probe_log, JULIA_LOAD_PATH = "/a:/b" })
  local nbpath = write_nb(D .. "/nb/n.ipynb", "julia", "jnv-e4")
  local log = D .. "/server.log"
  -- (the server answers initialize 800 ms late, as a loaded machine's does: the client is stopped while it still
  -- starts, and the notebook's one client of the name, which keeps a second from starting, must be gone with it)
  server("julials", { "julia" }, LSPCONFIG_JULIA, log, D .. "/nb", 800)
  local buf = open(nbpath)
  wait_servers(log, 1)
  stop_all(3000)
  local first_probes = #probe_runs(probe_log)
  chk("E4 (control) the local notebook was probed", first_probes == 1, tostring(first_probes))
  -- the same notebook, now a remote one
  local nb = NB.get(buf)
  nb.alias = "stub"
  EV._reset()
  local n0 = #headers(log)
  local t0 = vim.uv.hrtime()
  LSP.attach(buf, "julia")
  poll_for(function() return #headers(log) > n0 end, 6000)
  vim.wait(300)
  local h = last(headers(log)) or { argv = {}, env = {} }
  chk("E4 a remote notebook: its server starts", #headers(log) == n0 + 1)
  chk("E4 no probe is run for it", #probe_runs(probe_log) == first_probes, tostring(#probe_runs(probe_log)))
  chk("E4 it is started with the config's own command, no project, no JULIA_LOAD_PATH",
      eq(cmdline(h), { "--startup-file=no", "--history-file=no", "-e", JULIA_SCRIPT }) and isnil(h.env.JULIA_LOAD_PATH), dump(h))
  local init = init_of(log, n0 + 1)
  chk("E4 its workspace folder is the root only", eq(folders_of(init), { D .. "/nb" }), dump(folders_of(init)))
  -- a kernel that starts changes nothing for it
  local n1 = #headers(log)
  J._kernel_up(nb, { kernel_name = "jnv-e4", language = "julia" })
  vim.wait(700)
  chk("E4 a kernel start of a remote notebook probes nothing and restarts nothing",
      #probe_runs(probe_log) == first_probes and #headers(log) == n1, dump({ #probe_runs(probe_log), #headers(log), n1 }))
  nb.alias = nil
end)

-- ═══ E5: a probe that fails ═════════════════════════════════════════════════
io.write("-- E5 a probe that fails\n")
section("E5 the probe exits 1", function()
  reset()
  local D = tmp .. "/e5a"
  local proj = D .. "/proj"
  project(proj)
  local w0 = env_warns()
  local plog = D .. "/probe.log"
  local t = jl("e5a", { flags = { "--project=" .. proj }, env = { JNV_PROBE_RC = "1", JULIA_LOAD_PATH = "/a:/b", JNV_PROBE_LOG = plog } })
  chk("E5 the server starts anyway", wait_servers(t.log, 1))
  local h = headers(t.log)[1] or { argv = {}, env = {} }
  chk("E5 without injection: the config's own command, no JULIA_LOAD_PATH",
      eq(cmdline(h), { "--startup-file=no", "--history-file=no", "-e", JULIA_SCRIPT }) and isnil(h.env.JULIA_LOAD_PATH), dump(h))
  vim.wait(300)
  chk("E5 exactly one warn line in the log", env_warns() - w0 == 1, tostring(env_warns() - w0))
  local lines = {}
  for _, l in ipairs(lines_of(Log.path())) do if l:find("lsp env:", 1, true) then lines[#lines + 1] = l end end
  chk("E5 the line names the probe and says the server starts without the kernel's environment",
      lines[#lines] and lines[#lines]:find("julia probe", 1, true) and lines[#lines]:find("without the kernel's environment", 1, true) ~= nil, tostring(lines[#lines]))
  -- the same failing kernelspec again (a kernel start): not asked again, no second warn line
  J._kernel_up(t.nb, { kernel_name = t.ks, language = "julia" })
  vim.wait(500)
  chk("E5 the failure is remembered: the same kernelspec is neither probed nor warned about again",
      #probe_runs(plog) == 1 and env_warns() - w0 == 1 and #headers(t.log) == 1, dump({ #probe_runs(plog), env_warns() - w0, #headers(t.log) }))
  -- and the next kernel start that the probe answers brings the environment
  local ks2 = "jnv-e5a-2"
  julia_kernel(ks2, { "--project=" .. proj })
  J._kernel_up(t.nb, { kernel_name = ks2, language = "julia" })
  chk("E5 a later kernel whose probe answers restarts the server with the environment", wait_servers(t.log, 2))
  chk("E5 and that server has the project", last((headers(t.log)[2] or { argv = {} }).argv) == proj)
end)

section("E5 the probe runs too long", function()
  reset()
  EV.timeout_ms = 400
  local D = tmp .. "/e5b"
  local proj = D .. "/proj"
  project(proj)
  local w0 = env_warns()
  local t0 = vim.uv.hrtime()
  local t = jl("e5b", { flags = { "--project=" .. proj }, env = { JNV_PROBE_SLEEP = "3" } })
  chk("E5 (time out) the server starts after the time out", wait_servers(t.log, 1, 6000))
  local took = (vim.uv.hrtime() - t0) / 1e9
  chk("E5 (time out) it did not wait for the probe's own end", took < 2.8, ("%.2f s"):format(took))
  local h = headers(t.log)[1] or { argv = {} }
  chk("E5 (time out) it starts without injection", eq(cmdline(h), { "--startup-file=no", "--history-file=no", "-e", JULIA_SCRIPT }), dump(cmdline(h)))
  vim.wait(300)
  chk("E5 (time out) exactly one warn line", env_warns() - w0 == 1, tostring(env_warns() - w0))
end)

-- A Neovim of its own asks an R that answers only after 30 s (the probe of an R
-- server's own R, EV.server_r) and quits at once. A process vim.system started
-- outlives the Neovim that started it unless the plugin stops it: the probe must
-- be gone right after the quit.
section("E9 a probe that still runs when its Neovim quits is stopped with it", function()
  local D = tmp .. "/e9"
  local slow = D .. "/bin/R"
  write(slow, "#!/bin/sh\nexec perl -e 'alarm 60; select(undef, undef, undef, 30)'\n")
  vim.fn.setfperm(slow, "rwxr-xr-x")
  local pidfile = D .. "/pid"
  local code = table.concat({
    "vim.opt.runtimepath:prepend(" .. ("%q"):format(ROOT) .. ")",
    "package.path = " .. ("%q"):format(ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;") .. " .. package.path",
    "local real = vim.system",
    "local pid",
    "vim.system = function(...) local o = real(...) pid = pid or o.pid return o end",
    "require('jupynvim.lsp.env').server_r({ cmd = { " .. ("%q"):format(slow) .. " } }, "
      .. ("%q"):format(D) .. ", function() end)",
    "local f = assert(io.open(" .. ("%q"):format(pidfile) .. ", 'w')) f:write(tostring(pid)) f:close()",
    "vim.cmd('qa!')",
  }, "\n")
  local res = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "--cmd", "lua " .. code },
    { text = true, timeout = 60000 }):wait(60000)
  local pid = tonumber(read(pidfile) or "")
  chk("E9 the Neovim of its own started the probe and quit", res.code == 0 and pid ~= nil, dump({ res.code, pid, res.stderr }))
  local function alive() return pid ~= nil and vim.uv.kill(pid, 0) == 0 end
  -- a killed probe is reaped by the process that inherits it, at once
  chk("E9 the probe is stopped with the Neovim that started it, not left to run",
      poll_for(function() return not alive() end, 3000), "pid " .. tostring(pid))
  if alive() then vim.uv.kill(pid, "sigkill") end
end)

-- lsp_env_timeout_ms, setup's limit of a probe, as setup() leaves it in J.config. A Julia that answers after 10.5 s:
-- with the default (10000) its probe is stopped and gives nothing; with 15000 its answer is used. The limit is read
-- when each probe starts, and what reaches vim.system is the limit (a fraction dropped). A value that is not a
-- positive number is refused as the plugin's other number options are: the default is what a probe gets, the log
-- says why once for each value, and :checkhealth jupynvim warns with the same reason.
section("E10 lsp_env_timeout_ms reaches the probe, and a value that is not a positive number is refused", function()
  reset()
  local cfg0 = J.config.lsp_env_timeout_ms
  local function limit_now() return EV.timeout and EV.timeout() or EV.timeout_ms end
  local function problem() return EV.timeout_problem and EV.timeout_problem() or nil end
  local function health(rec)
    local H = require("jupynvim.health")
    if not H._lsp then rec[#rec + 1] = "no language servers section"; return end
    H._lsp({ start = function() end, ok = function(m) rec[#rec + 1] = "ok " .. m end,
             warn = function(m) rec[#rec + 1] = "warn " .. m end, info = function() end })
  end
  chk("E10 the default in setup's config is 10000", cfg0 == 10000 and limit_now() == 10000, dump({ cfg0, limit_now() }))
  local D = tmp .. "/e10"
  local pa, pb = D .. "/pa", D .. "/pb"
  project(pa)
  project(pb)
  julia_kernel("jnv-e10a", { "--project=" .. pa }, { JNV_PROBE_SLEEP = "10.5" })
  julia_kernel("jnv-e10b", { "--project=" .. pb }, { JNV_PROBE_SLEEP = "10.5" })
  -- (and one that answers at once, for the probes started under a refused value)
  local pc = D .. "/pc"
  project(pc)
  julia_kernel("jnv-e10c", { "--project=" .. pc })
  -- what each probe's vim.system is given, by the kernelspec's project (the open of a notebook may start its own
  -- probe, which the explicit one below then joins: each project's every probe is counted)
  local real_system, limits = vim.system, {}
  vim.system = function(cmd, opts, on_exit)
    if type(cmd) == "table" and type(cmd[1]) == "string" and cmd[1]:find("/julia$") and vim.tbl_contains(cmd, "-e") then
      for _, a in ipairs(cmd) do
        local proj = type(a) == "string" and a:match("^%-%-project=(.*)$")
        if proj then limits[proj] = limits[proj] or {}; table.insert(limits[proj], opts and opts.timeout) end
      end
    end
    return real_system(cmd, opts, on_exit)
  end
  local ok, err = pcall(function()
    local ga, ea, gb, eb
    -- A's probe starts with the default in place, B's once lsp_env_timeout_ms is 15000
    local bufa = open(write_nb(D .. "/a/n.ipynb", "julia", "jnv-e10a"))
    EV.probe(NB.get(bufa), "julia", function(res, e) ga, ea = res, e or false end)
    poll_for(function() return limits[pa] ~= nil end, 8000)
    J.config.lsp_env_timeout_ms = 15000
    local bufb = open(write_nb(D .. "/b/n.ipynb", "julia", "jnv-e10b"))
    EV.probe(NB.get(bufb), "julia", function(res, e) gb, eb = res, e or false end)
    poll_for(function() return limits[pb] ~= nil end, 8000)
    local t0 = vim.uv.hrtime()
    poll_for(function() return (ga or ea ~= nil) and (gb or eb ~= nil) end, 25000)
    local s = (vim.uv.hrtime() - t0) / 1e9
    chk("E10 each probe got the limit of the moment it started (10000 for A, 15000 for B)",
        eq(limits[pa], { 10000 }) and eq(limits[pb], { 15000 }), dump(limits))
    chk("E10 with the default a Julia that answers after 10.5 s is stopped and gives nothing",
        ga == nil and ea == "no answer in 10000 ms", dump({ ga, ea }))
    chk("E10 with lsp_env_timeout_ms = 15000 its answer is used", gb and gb.project == pb, dump({ gb, eb, s }))
    local bufc = open(write_nb(D .. "/c/n.ipynb", "julia", "jnv-e10c"))
    -- what is accepted: a number, a numeric string (as the plugin's other number options take it), a fraction dropped
    for _, c in ipairs({ { 30000, 30000 }, { "20000", 20000 }, { 1500.7, 1500 }, { 1, 1 } }) do
      J.config.lsp_env_timeout_ms = c[1]
      chk(("E10 lsp_env_timeout_ms = %s gives a limit of %d ms"):format(vim.inspect(c[1]), c[2]),
          limit_now() == c[2] and problem() == nil, dump({ limit_now(), problem() }))
    end
    -- what is refused
    for _, v in ipairs({ 0, -5, 0.5, "abc", "", false, true, {}, 0 / 0, math.huge }) do
      J.config.lsp_env_timeout_ms = v
      local w0 = env_warns()
      local first, second = limit_now(), limit_now()
      local why = problem() or ""
      local warns = {}
      health(warns)
      local label = ("E10 lsp_env_timeout_ms = %s is refused"):format(vim.inspect(v))
      chk(label .. ": the probe gets the default, 10000", first == 10000 and second == 10000, dump({ first, second }))
      chk(label .. ": the reason names the option and the default",
          why:find("lsp_env_timeout_ms = ", 1, true) ~= nil and why:find("not a positive number", 1, true) ~= nil
            and why:find("10000", 1, true) ~= nil, why)
      vim.wait(200)
      chk(label .. ": the log says it once", env_warns() - w0 == 1, tostring(env_warns() - w0))
      chk(label .. ": :checkhealth jupynvim warns with that reason", #warns == 1 and warns[1] == "warn " .. why, dump(warns))
      -- and a probe started now is given the default
      limits[pc] = nil
      local got
      EV._reset()
      EV.probe(NB.get(bufc), "julia", function(res, e) got = res or e or false end)
      poll_for(function() return got ~= nil end, 8000)
      chk(label .. ": a probe started now gets 10000, and answers", eq(limits[pc], { 10000 }) and type(got) == "table"
          and got.project == pc, dump({ limits[pc], got }))
      EV._reset()
    end
    J.config.lsp_env_timeout_ms = cfg0
    local oks = {}
    health(oks)
    chk("E10 with the default :checkhealth jupynvim says the limit", #oks == 1 and oks[1]:find("^ok ") ~= nil
        and oks[1]:find("10000 ms", 1, true) ~= nil, dump(oks))
  end)
  vim.system = real_system
  J.config.lsp_env_timeout_ms = cfg0
  if not ok then error(err, 0) end
end)

-- A Neovim of its own opens a Julia notebook whose server waits for the kernel's probe (its Julia answers after
-- 1.5 s) and quits at once, with a VimLeavePre of another plugin's that waits (as conform's does; jupynvim's own tmux
-- hooks wait too), which runs the loop after vim.lsp's exit handler has stopped every client it had. The probe's
-- answer then comes inside the exit: the start it lets through must start nothing, since a server started then is
-- one vim.lsp never stops, its process detached and never told the client's process id (a pyright-langserver of
-- the fast-open screen was left so on CI). The server is a stand-in that notes its pid and never answers. The
-- control: the same Neovim quitting after the probe answered starts the server, which is stopped at the exit: a
-- client that has not finished its initialize is one vim.lsp's exit handler leaves out (get_clients() skips it).
section("E11 no server is started once Neovim is leaving, and one started before is stopped with it", function()
  local D = tmp .. "/e11"
  local proj = D .. "/proj"
  project(proj)
  julia_kernel("jnv-e11", { "--project=" .. proj }, { JNV_PROBE_SLEEP = "1.5" })
  local nbpath = write_nb(D .. "/nb/n.ipynb", "julia", "jnv-e11")
  local function run(label, quit_ms)
    local pidfile = D .. "/" .. label .. ".pid"
    local standin = D .. "/" .. label .. "-server"
    write(standin, "#!/bin/sh\necho $$ > '" .. pidfile .. "'\nexec perl -e 'alarm 30; sleep 30'\n")
    vim.fn.setfperm(standin, "rwxr-xr-x")
    local code = table.concat({
      "vim.opt.runtimepath:prepend(" .. ("%q"):format(ROOT) .. ")",
      "package.path = " .. ("%q"):format(ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;") .. " .. package.path",
      "require('jupynvim').setup({ log_level = 'warn', auto_install = false, auto_venv = false })",
      "vim.lsp.config('jnv_e11', { cmd = { " .. ("%q"):format(standin) .. " }, filetypes = { 'julia' }, root_dir = "
        .. ("%q"):format(D .. "/nb") .. " })",
      "vim.lsp.enable('jnv_e11')",
      "vim.cmd('edit ' .. vim.fn.fnameescape(" .. ("%q"):format(nbpath) .. "))",
      "vim.api.nvim_create_autocmd('VimLeavePre', { callback = function() vim.wait(4000, function() return false end, 20) end })",
      "vim.defer_fn(function() vim.cmd('qa!') end, " .. quit_ms .. ")",
    }, "\n")
    local res = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-c", "lua " .. code },
      { text = true, timeout = 60000, env = { JNV_PROBE_TAG = label } }):wait(60000)
    local pid = tonumber(read(pidfile) or "")
    local function alive() return pid ~= nil and vim.uv.kill(pid, 0) == 0 end
    local gone = poll_for(function() return not alive() end, 3000)
    if alive() then vim.uv.kill(pid, "sigkill") end
    return res, pid, gone
  end
  local res, pid = run("quit", 300)
  chk("E11 the Neovim that quits while the probe runs exits", res.code == 0, dump({ res.code, res.stderr }))
  chk("E11 the start the probe's answer lets through during the exit starts no server", pid == nil, "pid " .. tostring(pid))
  local res2, pid2, gone2 = run("control", 4000)
  chk("E11 control: the Neovim that quits after the probe answered exits", res2.code == 0, dump({ res2.code, res2.stderr }))
  chk("E11 control: its server was started", pid2 ~= nil, "no pid")
  chk("E11 control: and it is stopped with the Neovim (it never answered its initialize, so vim.lsp's own exit handler "
      .. "passes it over)", gone2, "pid " .. tostring(pid2))
end)

-- A Neovim of its own opens a Julia notebook whose server answers its initialize and then takes 1 s to end once it is
-- told to exit (or its input ends), as pyright-langserver does on a loaded machine, and quits once the client is up.
-- vim.lsp's exit handler asks the server to shut down and does not wait for it (exit_timeout false), so the server,
-- detached, ran on after Neovim: the fast-open screen's section ended on CI with one still running. The exit waits
-- for the server the plugin started: when the Neovim has exited, the server has too, after its shutdown and exit.
section("E12 a server the notebook started has ended when Neovim has, also one that takes a second to end", function()
  local D = tmp .. "/e12"
  local proj = D .. "/proj"
  project(proj)
  julia_kernel("jnv-e12", { "--project=" .. proj })
  local nbpath = write_nb(D .. "/nb/n.ipynb", "julia", "jnv-e12")
  local pidfile, log = D .. "/server.pid", D .. "/server.log"
  local standin = D .. "/server"
  write(standin, "#!/bin/sh\necho $$ > '" .. pidfile .. "'\nexec python3 -I '" .. ROOT .. "/tests/lib/lsp/fake_server.py' --log '"
    .. log .. "' --name jnv_e12 --exit-delay 1000\n")
  vim.fn.setfperm(standin, "rwxr-xr-x")
  local code = table.concat({
    "vim.opt.runtimepath:prepend(" .. ("%q"):format(ROOT) .. ")",
    "package.path = " .. ("%q"):format(ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;") .. " .. package.path",
    "require('jupynvim').setup({ log_level = 'warn', auto_install = false, auto_venv = false })",
    "vim.lsp.config('jnv_e12', { cmd = { " .. ("%q"):format(standin) .. " }, filetypes = { 'julia' }, root_dir = "
      .. ("%q"):format(D .. "/nb") .. " })",
    "vim.lsp.enable('jnv_e12')",
    "vim.cmd('edit ' .. vim.fn.fnameescape(" .. ("%q"):format(nbpath) .. "))",
    -- (a timer that looks, not a wait: the open finishes its start only once the startup has)
    "local t = vim.uv.new_timer(); t:start(50, 50, vim.schedule_wrap(function() if vim.lsp.get_clients({ name = 'jnv_e12' })[1] "
      .. "then t:stop(); vim.cmd('qa!') end end)); vim.defer_fn(function() vim.cmd('qa!') end, 30000)",
  }, "\n")
  local res = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-c", "lua " .. code },
    { text = true, timeout = 60000 }):wait(60000)
  local pid = tonumber(read(pidfile) or "")
  local alive = pid ~= nil and vim.uv.kill(pid, 0) == 0
  if alive then poll_for(function() return vim.uv.kill(pid, 0) ~= 0 end, 5000) end
  if pid and vim.uv.kill(pid, 0) == 0 then vim.uv.kill(pid, "sigkill") end
  local seen = {}
  for _, line in ipairs(lines_of(log)) do
    local ok, rec = pcall(vim.json.decode, line)
    if ok and type(rec) == "table" and rec.dir == "in" and type(rec.msg) == "table" and rec.msg.method then seen[rec.msg.method] = true end
  end
  chk("E12 the Neovim exits", res.code == 0, dump({ res.code, res.stderr }))
  chk("E12 its server was started and answered its initialize", pid ~= nil and seen.initialize == true, dump({ pid, seen }))
  chk("E12 the server had ended when the Neovim had (it takes 1 s to end)", pid ~= nil and not alive, "pid " .. tostring(pid))
  chk("E12 it was asked to shut down and told to exit before it ended", seen.shutdown == true and seen.exit == true, dump(seen))
end)

section("E5 no kernelspec, an error from the backend, and a tool that is not there", function()
  reset()
  local D = tmp .. "/e5c"
  local nbpath = write_nb(D .. "/nb/n.ipynb", "julia", "jnv-e5c-nope")
  local log = D .. "/server.log"
  server("julials", { "julia" }, LSPCONFIG_JULIA, log, D .. "/nb")
  local w0 = env_warns()
  with_kernels({}, function()
    local buf = open(nbpath)
    chk("E5 (no kernelspec) the server starts", wait_servers(log, 1))
    vim.wait(200)
  end)
  chk("E5 (no kernelspec) with the config's own command and one warn line",
      eq(cmdline(headers(log)[1] or { argv = {} }), { "--startup-file=no", "--history-file=no", "-e", JULIA_SCRIPT }) and env_warns() - w0 == 1,
      tostring(env_warns() - w0))

  reset()
  local D1 = tmp .. "/e5e"
  local nbpath1 = write_nb(D1 .. "/nb/n.ipynb", "julia", "jnv-e5e")
  local log1 = D1 .. "/server.log"
  server("julials", { "julia" }, LSPCONFIG_JULIA, log1, D1 .. "/nb")
  local wa = env_warns()
  with_kernels("backend is gone", function()
    local buf = open(nbpath1)
    chk("E5 (list_kernels fails) the server starts", wait_servers(log1, 1))
    vim.wait(200)
  end)
  chk("E5 (list_kernels fails) with the config's own command", eq(cmdline(headers(log1)[1] or { argv = {} }), { "--startup-file=no", "--history-file=no", "-e", JULIA_SCRIPT }))

  reset()
  local D2 = tmp .. "/e5d"
  julia_kernel("jnv-e5d")
  local spec = vim.json.decode(read(JUPYTER .. "/kernels/jnv-e5d/kernel.json"))
  spec.argv[1] = D2 .. "/nope/julia"
  write(JUPYTER .. "/kernels/jnv-e5d/kernel.json", vim.json.encode(spec))
  local nbpath2 = write_nb(D2 .. "/nb/n.ipynb", "julia", "jnv-e5d")
  local log2 = D2 .. "/server.log"
  server("julials", { "julia" }, LSPCONFIG_JULIA, log2, D2 .. "/nb")
  local w1 = env_warns()
  local buf2 = open(nbpath2)
  chk("E5 (no such tool) the server starts", wait_servers(log2, 1))
  vim.wait(200)
  chk("E5 (no such tool) it starts with the config's own command and one warn line",
      eq(cmdline(headers(log2)[1] or { argv = {} }), { "--startup-file=no", "--history-file=no", "-e", JULIA_SCRIPT }) and env_warns() - w1 == 1,
      tostring(env_warns() - w1))
end)

-- ═══ P: the probes ══════════════════════════════════════════════════════════
io.write("-- P the probes\n")
section("P what the probe is run with", function()
  reset()
  local D = tmp .. "/pa"
  local proj = D .. "/proj"
  project(proj)
  local probe_log = D .. "/probe.log"
  local t = jl("pa", { flags = { "--project=" .. proj }, env = { JNV_PROBE_LOG = probe_log, JNV_PROBE_TAG = "tag-a" } })
  chk("P a server starts", wait_servers(t.log, 1))
  local runs = {}
  for _, l in ipairs(probe_runs(probe_log)) do runs[#runs + 1] = vim.json.decode(l) end
  local r = runs[1] or { argv = {}, env = {} }
  chk("P one probe ran for the open", #runs == 1, tostring(#runs))
  chk("P Julia: --startup-file=no --history-file=no, the kernelspec's --project flag and no other, then -e <script>",
      r.argv[1] == "--startup-file=no" and r.argv[2] == "--history-file=no" and r.argv[3] == "--project=" .. proj and r.argv[4] == "-e" and #r.argv == 5,
      dump(vim.list_slice(r.argv, 1, 4)))
  chk("P it ran in the notebook's folder", r.cwd and vim.uv.fs_realpath(r.cwd) == vim.uv.fs_realpath(D .. "/nb"), tostring(r.cwd))
  chk("P with the kernelspec's environment", r.env.JNV_PROBE_TAG == "tag-a", dump(r.env))
  chk("P the script asks for the project, the load path and the path dependencies",
      r.argv[5] and r.argv[5]:find("Base.active_project()", 1, true) and r.argv[5]:find("Base.load_path()", 1, true) and r.argv[5]:find("parsed_toml", 1, true) ~= nil)
  -- the answer, as the probe parses it
  local got
  EV.probe(t.nb, "julia", function(res) got = res end)
  poll_for(function() return got end, 4000)
  chk("P the answer: project, load path and path dependencies", got and got.project == proj and eq(got.load_path, { "@", "@v1.12", "@stdlib" }) and eq(got.deps, {}), dump(got))
  chk("P a probe asked again within the minute is answered from memory (still one run)", #probe_runs(probe_log) == 1, tostring(#probe_runs(probe_log)))
  -- a second notebook in another folder: another cwd, another probe
  local buf2 = open(write_nb(D .. "/other/m.ipynb", "julia", t.ks))
  vim.wait(900)
  chk("P another folder is another probe (the cache key holds the working folder)", #probe_runs(probe_log) == 2, tostring(#probe_runs(probe_log)))
  local buf3 = open(write_nb(D .. "/other/k.ipynb", "julia", t.ks))
  vim.wait(900)
  chk("P the same folder and kernelspec again is not", #probe_runs(probe_log) == 2, tostring(#probe_runs(probe_log)))
  -- the answer is forgotten after a while
  EV.ttl_ms = 0
  local buf4 = open(write_nb(D .. "/other/j.ipynb", "julia", t.ks))
  vim.wait(900)
  chk("P an answer older than its life is asked again", #probe_runs(probe_log) == 3, tostring(#probe_runs(probe_log)))
  EV.ttl_ms = 30000
  -- R
  local rlog = D .. "/rprobe.log"
  r_kernel("jnv-pa-r", { JNV_PROBE_LOG = rlog, R_LIBS = "/k/lib" })
  local rbuf = open(write_nb(D .. "/r/n.ipynb", "R", "jnv-pa-r"))
  local rr
  EV.probe(NB.get(rbuf), "r", function(res) rr = res end)
  poll_for(function() return rr end, 4000)
  local rruns = {}
  for _, l in ipairs(probe_runs(rlog)) do rruns[#rruns + 1] = vim.json.decode(l) end
  local q = rruns[1] or { argv = {} }
  chk("P R: --no-echo --no-restore -e <script>, in the notebook's folder",
      q.argv[1] == "--no-echo" and q.argv[2] == "--no-restore" and q.argv[3] == "-e" and #q.argv == 4
      and q.cwd and vim.uv.fs_realpath(q.cwd) == vim.uv.fs_realpath(D .. "/r"), dump(q))
  chk("P R: the answer is the libraries", rr and rr.kind == "r" and eq(rr.paths, { "/k/lib", "/fake/R/library" }), dump(rr))
end)

section("P the kernelspec is the started kernel's, else the notebook's", function()
  reset()
  local D = tmp .. "/pb"
  local p1, p2 = D .. "/p1", D .. "/p2"
  project(p1)
  project(p2)
  julia_kernel("jnv-pb", { "--project=" .. p1 })
  julia_kernel("jnv-pb-other", { "--project=" .. p2 })
  -- a version-tolerant name: the metadata says jnv-pb-old, which resolves to the spec that starts with it and a dash
  julia_kernel("jnv-pb-old-1.2", { "--project=" .. p2 })
  local buf = open(write_nb(D .. "/nb/a.ipynb", "julia", "jnv-pb-old"))
  local got
  EV.probe(NB.get(buf), "julia", function(res) got = res end)
  poll_for(function() return got end, 4000)
  chk("P the notebook's own kernelspec name resolves as the backend does (name-<suffix>)", got and got.project == p2, dump(got))
  local nb = NB.get(buf)
  nb._jnv_kernel_name = "jnv-pb"
  got = nil
  EV.probe(nb, "julia", function(res) got = res end)
  poll_for(function() return got end, 4000)
  chk("P the started kernel's name wins over the notebook's", got and got.project == p1, dump(got))
  -- a metadata name that is nowhere falls to the first kernelspec of the language
  local buf2 = open(write_nb(D .. "/nb/b.ipynb", "julia", "no-such-kernel"))
  local got2
  local specs = vim.json.decode(read(JUPYTER .. "/kernels/jnv-pb-other/kernel.json"))
  specs.name, specs.language = "something-else", "Julia"
  with_kernels({ { name = "python3", language = "python", argv = { "python" } }, specs }, function()
    EV.probe(NB.get(buf2), "julia", function(res) got2 = res end)
    poll_for(function() return got2 end, 4000)
  end)
  chk("P a name nobody has falls back to the first kernelspec of the language (any case)", got2 and got2.project == p2, dump(got2))
end)

-- the real tools, when this machine has them (a probe with no stand-in)
section("P the real Julia", function()
  local julia = vim.fn.exepath("julia")
  if julia == "" then io.write("  SKIP P the real Julia: julia is not on PATH\n") return end
  reset()
  local D = tmp .. "/real-jl"
  local proj = D .. "/proj"
  vim.fn.mkdir(D .. "/outside", "p")
  vim.fn.mkdir(proj .. "/vendor/Inside", "p")
  project(proj, { { "Inside", "vendor/Inside" }, { "Outside", "../outside" }, { "Registered" } })
  kernelspec("jnv-real-jl", { argv = { julia, "-i", "--project=" .. proj, "kernel.jl", "{connection_file}" }, display_name = "real", language = "julia",
                              env = { JULIA_DEPOT_PATH = D .. "/depot", JULIA_LOAD_PATH = "@:@stdlib" } })
  local buf = open(write_nb(D .. "/nb/n.ipynb", "julia", "jnv-real-jl"))
  local got, err
  EV.probe(NB.get(buf), "julia", function(res, e) got, err = res, e end)
  poll_for(function() return got or err end, 30000)
  chk("P real Julia: the active project's directory, the load path and the manifest's path dependencies",
      got and got.project == proj and #got.load_path == 2 and eq(got.deps, { D .. "/outside", proj .. "/vendor/Inside" }),
      dump({ got, err }))
  -- JULIA_LOAD_PATH of the kernelspec reaches the probe: the load path holds the project and the stdlib only
  chk("P real Julia: the load path is the kernelspec's (the project first)", got and got.load_path[1] == proj .. "/Project.toml", dump(got and got.load_path))
  reset()
  local D2 = tmp .. "/real-jl2"
  write(D2 .. "/Project.toml", 'name = "Above"\n')
  kernelspec("jnv-real-jl2", { argv = { julia, "--project=@." }, display_name = "real", language = "julia", env = { JULIA_DEPOT_PATH = D2 .. "/depot" } })
  local buf2 = open(write_nb(D2 .. "/sub/nb/n.ipynb", "julia", "jnv-real-jl2"))
  local got2, err2
  EV.probe(NB.get(buf2), "julia", function(res, e) got2, err2 = res, e end)
  poll_for(function() return got2 or err2 end, 30000)
  chk("P real Julia: --project=@. finds the Project.toml above the notebook", got2 and got2.project == rp(D2), dump({ got2, err2 }))
  reset()
  local D3 = tmp .. "/real-jl3"
  kernelspec("jnv-real-jl3", { argv = { julia }, display_name = "real", language = "julia", env = { JULIA_DEPOT_PATH = D3 .. "/depot" } })
  local buf3 = open(write_nb(D3 .. "/nb/n.ipynb", "julia", "jnv-real-jl3"))
  local got3, err3
  EV.probe(NB.get(buf3), "julia", function(res, e) got3, err3 = res, e end)
  poll_for(function() return got3 or err3 end, 30000)
  chk("P real Julia: no --project flag gives no project (the default environment is the server's own fallback)",
      got3 and got3.project == "" and eq(got3.deps, {}), dump({ got3, err3 }))
  reset()
  local D4 = tmp .. "/real-jl4"
  kernelspec("jnv-real-jl4", { argv = { julia, "--project=@." }, display_name = "real", language = "julia", env = { JULIA_DEPOT_PATH = D4 .. "/depot" } })
  local buf4 = open(write_nb(D4 .. "/nb/n.ipynb", "julia", "jnv-real-jl4"))
  local got4, err4
  EV.probe(NB.get(buf4), "julia", function(res, e) got4, err4 = res, e end)
  poll_for(function() return got4 or err4 end, 30000)
  chk("P real Julia: --project=@. with no Project.toml above gives no project either", got4 and got4.project == "", dump({ got4, err4 }))
  reset()
  local D5 = tmp .. "/real-jl5"
  vim.fn.mkdir(D5 .. "/depot/environments/shared", "p")
  write(D5 .. "/depot/environments/shared/Project.toml", 'name = "Shared"\n')
  kernelspec("jnv-real-jl5", { argv = { julia, "--project=@shared" }, display_name = "real", language = "julia", env = { JULIA_DEPOT_PATH = D5 .. "/depot" } })
  local buf5 = open(write_nb(D5 .. "/nb/n.ipynb", "julia", "jnv-real-jl5"))
  local got5, err5
  EV.probe(NB.get(buf5), "julia", function(res, e) got5, err5 = res, e end)
  poll_for(function() return got5 or err5 end, 30000)
  chk("P real Julia: a named shared environment (--project=@shared) is the kernel's project", got5 and got5.project == D5 .. "/depot/environments/shared", dump({ got5, err5 }))
end)

section("P the real R", function()
  local R = vim.fn.exepath("R")
  if R == "" then io.write("  SKIP P the real R: R is not on PATH\n") return end
  reset()
  local D = tmp .. "/real-r"
  vim.fn.mkdir(D .. "/nb/renvlib", "p")
  vim.fn.mkdir(D .. "/klib", "p")
  -- a project's own startup file: it runs because the probe's working folder is the notebook's
  write(D .. "/nb/.Rprofile", ('.libPaths(c("%s", .libPaths()))\n'):format(D .. "/nb/renvlib"))
  kernelspec("jnv-real-r", { argv = { R, "--slave", "-e", "IRkernel::main()", "--args", "{connection_file}" }, display_name = "real", language = "R",
                             env = { R_LIBS = D .. "/klib", R_ENVIRON_USER = "" } })
  local buf = open(write_nb(D .. "/nb/n.ipynb", "R", "jnv-real-r"))
  local got, err
  EV.probe(NB.get(buf), "r", function(res, e) got, err = res, e end)
  poll_for(function() return got or err end, 60000)
  local function real(p) return vim.uv.fs_realpath(p) or p end
  chk("P real R: .libPaths() of the kernel, the project's startup file first, then R_LIBS",
      got and got.paths[1] == real(D .. "/nb/renvlib") and got.paths[2] == real(D .. "/klib"), dump({ got, err }))
end)

-- The real R and the real language server: a kernel whose library holds another languageserver (the stub, whose run()
-- stops at once, found first among the kernel's libraries) must not be the one the server runs, and the kernel's other
-- libraries still reach it (hover on jnv_marker, a package only the kernel's library holds, answers).
section("E8 real R: a kernel library that holds another languageserver, and one that holds the package the notebook uses", function()
  local ENV = vim.env.JUPYNVIM_TEST_LSP_ENV
  if not ENV or ENV == "" then io.write("  SKIP E8 real R: JUPYNVIM_TEST_LSP_ENV is not set (bash tests/lib/lsp/provision.sh <dir> makes the folder)\n") return end
  local S = dofile(ROOT .. "/tests/lib/lsp/servers.lua")
  if not S.available(ENV).r_language_server then io.write("  SKIP E8 real R: r_language_server is not provisioned in " .. ENV .. "\n") return end
  reset()
  local D = tmp .. "/e8r"
  local cfg = S.config("r_language_server", ENV, D)
  local rexe = cfg.cmd[1]
  -- the stub, installed into a scratch library (a copy of the fixture: nothing is built in the repository)
  local stublib, src = D .. "/stub-lib", D .. "/stub-src"
  vim.fn.mkdir(stublib, "p")
  vim.fn.mkdir(D, "p")
  assert(vim.fn.system({ "cp", "-R", ROOT .. "/tests/fixtures/lsp/r/languageserver-stub", src }) ~= nil and vim.v.shell_error == 0)
  local inst = vim.system({ rexe, "CMD", "INSTALL", "--no-test-load", "--library=" .. stublib, src }, { text = true, env = { R_LIBS = "", R_LIBS_USER = "" } }):wait(180000)
  chk("E8 real R: the stub languageserver is installed in a scratch library", inst.code == 0 and vim.fn.isdirectory(stublib .. "/languageserver") == 1,
      tostring(inst.code) .. " " .. (inst.stderr or ""):sub(-300))
  kernelspec("jnv-e8r", { argv = { rexe, "--slave", "-e", "IRkernel::main()", "--args", "{connection_file}" }, display_name = "R (stub)", language = "R",
                          env = { R_LIBS = stublib .. ":" .. ENV .. "/r/kernel-lib" } })
  local nbj = vim.json.decode(read(ROOT .. "/tests/fixtures/lsp/notebooks/cells_r.ipynb"))
  nbj.metadata.kernelspec.name = "jnv-e8r"
  local nbpath = D .. "/nb/n.ipynb"
  write(nbpath, vim.json.encode(nbj))
  vim.fn.mkdir(D .. "/nb/.git", "p")
  vim.lsp.config["r_language_server"] = {}
  vim.lsp.config("r_language_server", cfg)
  for n in pairs(vim.lsp._enabled_configs) do
    if n ~= "r_language_server" then vim.lsp.enable(n, false) end
  end
  vim.lsp.enable("r_language_server")
  local buf = open(nbpath)
  local c, seen = nil, false
  poll_for(function()
    local all = vim.lsp.get_clients({ name = "r_language_server" })
    seen = seen or #all > 0
    for _, x in ipairs(clients_of(buf, "r_language_server")) do
      if x.initialized then c = x return true end
    end
    -- a server that ended before it initialized (the stub's run() stops at once) is no reason to wait
    return seen and #all == 0
  end, 90000)
  chk("E8 real R: the server initializes (the languageserver it runs is the one its own libraries hold, not the kernel library's stub)", c ~= nil,
      "no client initialized for the notebook")
  local libs = c and c.config.cmd_env and c.config.cmd_env.R_LIBS or ""
  chk("E8 real R: its R_LIBS starts with its own library", libs:sub(1, #(rp(ENV) .. "/r/lib")) == rp(ENV) .. "/r/lib" and libs:find(stublib, 1, true) ~= nil
      and libs:find(ENV .. "/r/kernel-lib", 1, true) ~= nil, libs)
  if c then
    local row, col
    for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      local a = l:find("jnv_marker()", 1, true)
      if a then row, col = i - 1, a + 1 break end
    end
    local text = ""
    local function ask()
      local r = c:request_sync("textDocument/hover", { textDocument = { uri = vim.uri_from_bufnr(buf) }, position = { line = row or 0, character = col or 0 } }, 30000, buf)
      local h = r and r.result
      if type(h) ~= "table" then return "" end
      local cont = h.contents or h
      if type(cont) == "string" then return cont end
      if cont.value then return cont.value end
      local out = {}
      for _, x in ipairs(cont) do out[#out + 1] = type(x) == "string" and x or (x.value or "") end
      return table.concat(out, "\n")
    end
    chk("E8 real R: the notebook has the call to jnv_marker", row ~= nil)
    poll_for(function()
      text = ask()
      return text:find("JNV_MARKER_DOC", 1, true) ~= nil
    end, 90000)
    chk("E8 real R: hover on jnv_marker answers with its docstring, from the kernel's library", text:find("JNV_MARKER_DOC", 1, true) ~= nil, text:sub(1, 160))
  end
end)

-- ═══ E6: budget B5 and the source check ═════════════════════════════════════
io.write("-- E6 budget\n")
section("E6 budget B5", function()
  reset()
  local cpus = vim.uv.available_parallelism()
  local function load1() return (vim.uv.loadavg()) end
  local function budgeted(label, limit, measure)
    -- the limit held at this machine's speed: times the run's machine factor (tests/lib/suite/machine_factor.lua)
    limit = (package.loaded.jnv_machine_factor or dofile((vim.env.JNV_REPO or vim.fn.getcwd())
      .. "/tests/lib/suite/machine_factor.lua")).limit(limit)
    local lastv
    for _ = 1, 4 do
      local before = load1()
      local v = measure()
      local after_ = load1()
      lastv = v
      local over = v > limit or FORCE_OVER
      if not over then
        chk(("%s: %.3f ms <= %.1f ms"):format(label, v, limit), true)
        return
      end
      if QUIET ~= "" then
        io.write(("  DEFERRED beside other sections (run again alone): %s: %.3f ms > %.1f ms%s (load %.1f/%.1f on %d CPUs)\n")
          :format(label, v, limit, FORCE_OVER and " (JNV_COALESCE_FORCE_OVER=1)" or "", before, after_, cpus))
        deferred[#deferred + 1] = label
        return
      end
      if before <= cpus and after_ <= cpus then
        chk(("%s: %.3f ms <= %.1f ms"):format(label, v, limit), false, ("load %.1f/%.1f on %d CPUs"):format(before, after_, cpus))
        return
      end
    end
    if DECIDE then
      chk(label, false, ("UNDECIDED (JNV_COALESCE_DECIDE=1): load %.1f on %d CPUs, last %.3f ms"):format(load1(), cpus, lastv))
    else
      io.write(("  ok %s UNDECIDED (load %.1f on %d CPUs), last %.3f ms\n"):format(label, load1(), cpus, lastv))
    end
  end
  local D = tmp .. "/e6"
  local proj = D .. "/proj"
  project(proj)
  local probe_log = D .. "/probe.log"
  local t = jl("e6", { flags = { "--project=" .. proj }, env = { JNV_PROBE_SLEEP = "1", JNV_PROBE_LOG = probe_log } })
  chk("E6 the server starts only after the 1 s probe", wait_servers(t.log, 1, 12000))
  local function median(list) table.sort(list); return list[math.ceil(#list / 2)] end
  budgeted("E6 B5 M.attach returns while a probe runs (median of 7 calls)", 5, function()
    local times = {}
    EV._reset()
    for i = 1, 7 do
      local t0 = vim.uv.hrtime()
      LSP.attach(t.buf, "julia")
      times[i] = (vim.uv.hrtime() - t0) / 1e6
    end
    io.write(("    M.attach with the probe running: %s ms\n"):format(table.concat(vim.tbl_map(function(x) return ("%.2f"):format(x) end, times), " ")))
    return median(times)
  end)
  -- the calls above started probes of 1 s: they are done before the next case
  vim.wait(1800)
  -- an R server waits for two probes, the kernel's R and its own, which run at once
  local rk, rs = D .. "/r-kernel-probe.log", D .. "/r-server-probe.log"
  local tr = rn("e6r", { env = { JNV_PROBE_SLEEP = "1", JNV_PROBE_LOG = rk }, server_env = { JNV_PROBE_SLEEP = "1", JNV_PROBE_LOG = rs } })
  chk("E6 R: the server starts only after the 1 s probes", wait_servers(tr.log, 1, 12000))
  budgeted("E6 B5 M.attach returns while the kernel's R and the server's R are asked (median of 7 calls)", 5, function()
    local times = {}
    EV._reset()
    for i = 1, 7 do
      local t0 = vim.uv.hrtime()
      LSP.attach(tr.buf, "r")
      times[i] = (vim.uv.hrtime() - t0) / 1e6
    end
    io.write(("    M.attach with both R probes running: %s ms\n"):format(table.concat(vim.tbl_map(function(x) return ("%.2f"):format(x) end, times), " ")))
    return median(times)
  end)
  vim.wait(1800)
  local src = read(ROOT .. "/lua/jupynvim/lsp/env.lua") or ""
  local noc = src:gsub("%-%-[^\n]*", "")
  chk("E6 lsp/env.lua has no vim.fn.system", not noc:find("vim.fn.system", 1, true))
  chk("E6 lsp/env.lua never waits (no :wait( and no vim.wait)", not noc:find(":wait(", 1, true) and not noc:find("vim.wait", 1, true))
  chk("E6 lsp/env.lua starts every process with a callback (vim.system with a function)", noc:find("vim.system", 1, true) ~= nil)
  -- one Python path (family F15): a Python server learns the interpreter from init.lua (M._after_paint at the
  -- attach, the replies of a start and of a restart), whose site directories come from backend/probes.lua
  chk("E6 lsp/env.lua has no second way to read an interpreter's sys.path and no Python branch in on_kernel",
      not noc:find("sys_path", 1, true) and not noc:find('ft == "python"', 1, true), "sys_path or a Python branch is back")
end)


-- ═══ E7: no kernel start blocks the main loop (family F15) ══════════════════
io.write("-- E7 no kernel start blocks\n")
-- Every process a kernel start runs on the main loop is a stall the user feels
-- (the interpreter of a conda env takes 0.05 to 0.5 s and more to print its
-- sys.path). The counter wraps what blocks: vim.fn.system, vim.fn.systemlist and the
-- wait() of every object vim.system returned. It runs inside the plugin's own
-- calls (the wrappers are looked up at each call), and each count names the
-- caller.
local function block_counter()
  local c = { n = 0, at = {} }
  local real = { system = vim.fn.system, systemlist = vim.fn.systemlist, vsystem = vim.system }
  local function note(what)
    c.n = c.n + 1
    c.at[#c.at + 1] = what .. " from " .. (debug.traceback("", 3):gsub("%s*\n%s*", " < "):sub(1, 300))
  end
  vim.fn.system = function(...) note("vim.fn.system"); return real.system(...) end
  vim.fn.systemlist = function(...) note("vim.fn.systemlist"); return real.systemlist(...) end
  vim.system = function(...)
    local obj = real.vsystem(...)
    if type(obj) == "table" then
      local wait = obj.wait
      obj.wait = function(self, ...) note("vim.system():wait"); return wait(self, ...) end
    end
    return obj
  end
  -- what was counted since the last take: "N: where || where"
  function c.take()
    local out = ("%d: %s"):format(c.n, table.concat(c.at, " || "))
    local n = c.n
    c.n, c.at = 0, {}
    return n, out
  end
  function c.stop()
    vim.fn.system, vim.fn.systemlist, vim.system = real.system, real.systemlist, real.vsystem
  end
  return c
end

section("E7 the open's start, a restart and a switch of kernelspec block nothing", function()
  reset()
  local real_py = vim.env.JNV_KERNEL_PYTHON
  chk("E7 the suite's kernel python is set (this spec runs inside tests/lib/suite/test_env.sh)",
      type(real_py) == "string" and vim.fn.executable(real_py) == 1, tostring(real_py))
  if not (type(real_py) == "string" and vim.fn.executable(real_py) == 1) then return end
  local D = tmp .. "/e7"
  -- two interpreters that are the suite's python under paths of their own, each the
  -- argv[1] of a kernelspec: a kernel on either really starts
  local PYA, PYB = D .. "/a/bin/python", D .. "/b/bin/python"
  for _, p in ipairs({ PYA, PYB }) do
    write(p, "#!/bin/sh\nexec '" .. real_py .. "' \"$@\"\n")
    vim.uv.fs_chmod(p, tonumber("755", 8))
  end
  for ks, py in pairs({ ["jnv-e7-a"] = PYA, ["jnv-e7-b"] = PYB }) do
    kernelspec(ks, { argv = { py, "-m", "ipykernel_launcher", "-f", "{connection_file}" },
                     display_name = ks, language = "python", env = vim.empty_dict() })
  end
  local nbpath = write_nb(D .. "/nb/n.ipynb", "python", "jnv-e7-a")
  local log = D .. "/server.log"
  py_server_cfg("pylsp", log, D .. "/nb")
  local counter = block_counter()
  local calls = 0
  local on_kernel = LSP.on_kernel
  LSP.on_kernel = function(...) calls = calls + 1; return on_kernel(...) end
  -- the open starts the kernel itself (the backend carries the start), so the real start runs here
  J.start_kernel = REAL_START
  local ok, err = pcall(function()
    local buf = open(nbpath)
    local nb = NB.get(buf)
    local up = poll_for(function() return nb and nb.kernel_started == true end, 60000)
    chk("E7 the kernel of the open started", up, dump({ nb and nb.kernel_started, nb and nb.kernel_error }))
    vim.wait(2000)
    local c = client_of(buf, "pylsp")
    chk("E7 the server is attached", c ~= nil)
    if not c then return end
    local function held(client)
      local ok2, ans = pcall(vim.lsp.handlers["workspace/configuration"], nil,
        { items = { { section = "pylsp" } } }, { client_id = client.id })
      local a = ok2 and type(ans) == "table" and ans[1] or nil
      return type(a) == "table" and (((a.plugins or {}).jedi) or {}).environment or nil
    end
    local function dcs() return #didchange(log) end
    local n_open, where_open = counter.take()
    chk("E7 the open's start ran no process on the main loop (0 vim.fn.system, vim.fn.systemlist or :wait())",
        n_open == 0, where_open)
    chk("E7 the server answers workspace/configuration with the interpreter of the kernel that started",
        held(c) == PYA and nb.kernel_python_path == PYA, dump({ held(c), nb.kernel_python_path }))
    chk("E7 one didChangeConfiguration for that interpreter", dcs() == 1, tostring(dcs()))
    -- a restart: the same interpreter
    local rdone
    J.restart_kernel(buf, { on_done = function(e) rdone = e == nil and "ok" or tostring(e) end })
    poll_for(function() return rdone end, 60000)
    chk("E7 the kernel restarts", rdone == "ok", tostring(rdone))
    vim.wait(2000)
    local n_restart, where_restart = counter.take()
    chk("E7 a restart ran no process on the main loop", n_restart == 0, where_restart)
    chk("E7 a restart on the same interpreter sends nothing more", dcs() == 1 and held(c) == PYA, dump({ dcs(), held(c) }))
    -- a switch to another Python kernelspec (what the picker does)
    local sdone
    J.start_kernel(buf, "jnv-e7-b", { quiet = true, on_done = function(e) sdone = e == nil and "ok" or tostring(e) end })
    poll_for(function() return sdone end, 60000)
    chk("E7 the switch to the second kernelspec starts", sdone == "ok", tostring(sdone))
    poll_for(function() return dcs() >= 2 end, 6000)
    vim.wait(2000)
    local n_switch, where_switch = counter.take()
    chk("E7 a switch of kernelspec ran no process on the main loop", n_switch == 0, where_switch)
    local p = last(didchange(log))
    local env_sent = p and p.settings and p.settings.pylsp and p.settings.pylsp.plugins.jedi.environment
    chk("E7 the other interpreter reaches the server in one didChangeConfiguration",
        dcs() == 2 and env_sent == PYB and held(c) == PYB and nb.kernel_python_path == PYB,
        dump({ dcs(), env_sent, held(c), nb.kernel_python_path }))
    chk("E7 the language layer was told of every kernel start", calls >= 3, tostring(calls))
    pcall(J.stop_kernel, buf)
  end)
  counter.stop()
  LSP.on_kernel = on_kernel
  J.start_kernel = no_start
  if not ok then error(err, 0) end
end)


-- Every other place the plugin lands a kernel that came up, run on the real backend and a real kernel: the
-- start key, :JupynvimRestart and the restart key, the API's start and the handle's restart, the kernel
-- picker's switch and a recovery's start (the backend killed, the notebook restored with the kernelspec it
-- had). Each is one kernel coming up: the language layer is told once by the reply (and once by the
-- backend's note when the API holds the notebook, which comes before it), no process runs on the main loop,
-- and the Python server gets its interpreter in one didChangeConfiguration when it changed, none when not.
section("E7 the start key, the restart keys, the API, the picker and a recovery land the kernel once and block nothing", function()
  reset()
  local real_py = vim.env.JNV_KERNEL_PYTHON
  if not (type(real_py) == "string" and vim.fn.executable(real_py) == 1) then
    chk("E7 the suite's kernel python is set", false, tostring(real_py))
    return
  end
  local D = tmp .. "/e7m"
  local PYA, PYB = D .. "/a/bin/python", D .. "/b/bin/python"
  for _, p in ipairs({ PYA, PYB }) do
    write(p, "#!/bin/sh\nexec '" .. real_py .. "' \"$@\"\n")
    vim.uv.fs_chmod(p, tonumber("755", 8))
  end
  for ks, py in pairs({ ["jnv-e7m-a"] = PYA, ["jnv-e7m-b"] = PYB }) do
    kernelspec(ks, { argv = { py, "-m", "ipykernel_launcher", "-f", "{connection_file}" },
                     display_name = ks, language = "python", env = vim.empty_dict() })
  end
  local nbpath = write_nb(D .. "/nb/n.ipynb", "python", "jnv-e7m-a")
  local log = D .. "/server.log"
  py_server_cfg("pylsp", log, D .. "/nb")
  local counter = block_counter()
  local calls = {}
  local on_kernel = LSP.on_kernel
  LSP.on_kernel = function(b, n, info)
    calls[#calls + 1] = { buf = b, nb = n, argv = type(info) == "table" and type(info.argv) == "table" and info.argv[1] or nil }
    return on_kernel(b, n, info)
  end
  local real_select = vim.ui.select
  J.start_kernel = REAL_START
  local ok, err = pcall(function()
    local buf = open(nbpath)
    local nb = NB.get(buf)
    chk("E7 members: the kernel of the open started", poll_for(function() return nb and nb.kernel_started == true end, 60000))
    vim.wait(1500)
    local c = client_of(buf, "pylsp")
    chk("E7 members: the server is attached", c ~= nil)
    if not c then return end
    local function held()
      local ok2, ans = pcall(vim.lsp.handlers["workspace/configuration"], nil,
        { items = { { section = "pylsp" } } }, { client_id = c.id })
      local a = ok2 and type(ans) == "table" and ans[1] or nil
      return type(a) == "table" and (((a.plugins or {}).jedi) or {}).environment or nil
    end
    local function dcs() return #didchange(log) end
    local expect_py, expect_dcs = PYA, dcs()
    chk("E7 members: the server holds the first kernel's interpreter, one didChangeConfiguration",
        held() == PYA and expect_dcs == 1, dump({ held(), expect_dcs }))
    counter.take()
    calls = {}
    local function running() return nb.kernel_started == true and nb.kernel_starting == nil end
    -- the kernel that `trigger` brings is up: its start's reply reached the language layer (a call with the
    -- kernel's argv) and the notebook runs it. Not `running()` alone: the kernel of the member before still runs
    -- when a trigger first waits on the backend (the picker lists the kernelspecs first, and its stop and start
    -- come after the answer: 2 s and more on a 3-vCPU CI VM), so the kernel up then is the old one.
    local function landed()
      for _, call in ipairs(calls) do if call.argv then return running() end end
      return false
    end
    -- a member: `trigger` makes a kernel come up, `py` is the interpreter the kernel it brings runs
    local function member(label, trigger, py, expect_calls, ready)
      calls = {}
      counter.take()
      trigger()
      chk("E7 " .. label .. ": a kernel is up", poll_for(ready or landed, 90000), dump({ nb.kernel_started, nb.kernel_starting, nb.kernel_error }))
      vim.wait(2000)
      local n_block, where = counter.take()
      chk("E7 " .. label .. ": no process ran on the main loop", n_block == 0, where)
      if py ~= expect_py then expect_dcs = expect_dcs + 1; expect_py = py end
      chk("E7 " .. label .. ": the server holds the interpreter of that kernel, sent in one didChangeConfiguration at most",
          held() == py and dcs() == expect_dcs and nb.kernel_python_path == py, dump({ held(), py, dcs(), expect_dcs, nb.kernel_python_path }))
      local with_argv, without = 0, 0
      for _, call in ipairs(calls) do
        if call.argv then with_argv = with_argv + 1 else without = without + 1 end
        chk("E7 " .. label .. ": the language layer is told of this notebook", call.buf == buf and call.nb == nb)
      end
      chk("E7 " .. label .. ": the reply of the kernel's start is landed once (and the backend's note at most once)",
          with_argv == 1 and without <= (expect_calls or 0), dump({ with_argv, without, calls }))
    end
    local function stopped()
      J.stop_kernel(buf)
      poll_for(function() return nb.kernel_started == false end, 5000)
      vim.wait(500)
    end
    local function key(name)
      local lhs = require("jupynvim.notebook.keymaps").lhs_for(name, J.config)
      local map = vim.api.nvim_buf_call(buf, function() return vim.fn.maparg(lhs, "n", false, true) end)
      chk("E7 the key of " .. name .. " is mapped on the notebook (" .. tostring(lhs) .. ")", type(map) == "table" and map.callback ~= nil, dump(map))
      return function() vim.api.nvim_buf_call(buf, function() map.callback() end) end
    end

    -- the start key of a notebook with no kernel
    stopped()
    member("the start key", key("start_kernel"), PYA)
    -- the restart key and :JupynvimRestart
    member("the restart key", key("restart_kernel"), PYA)
    member(":JupynvimRestart", function() vim.api.nvim_buf_call(buf, function() vim.cmd("JupynvimRestart") end) end, PYA)
    -- the API: a script starts the notebook's kernel, then restarts it through the handle
    stopped()
    local handle
    member("the API's start", function()
      require("jupynvim.api").kernel.start({ notebook = buf }, function(e, k) handle = k end)
    end, PYA, 1)
    chk("E7 the API gave a handle", handle ~= nil)
    if handle then
      member("the API handle's restart", function() handle:restart(function() end) end, PYA, 1)
    end
    -- the picker's switch to the other kernelspec
    member("the picker's switch", function()
      vim.ui.select = function(items, _, on_choice)
        for _, k in ipairs(items) do if k.name == "jnv-e7m-b" then return on_choice(k) end end
        on_choice(nil)
      end
      J.kernel_picker(buf)
    end, PYB, handle and 1 or 0)
    vim.ui.select = real_select
    -- a recovery: the backend dies, a new one is started and the notebook restored with the kernelspec it had
    -- (its request names the other kernelspec: the server follows the kernel the recovery started)
    nb._kernel_req = { name = "jnv-e7m-a" }
    member("a recovery's start", function()
      -- the backend of this Neovim (the plugin started it); the recovery replaces it, and the backend it
      -- starts gets the home the first one had (a python's packages may live in its user site)
      vim.env.HOME = HOME_REAL
      vim.uv.kill(J.client.pid, "sigkill")
    end, PYA, handle and 1 or 0, function()
      -- the restore's own start replied (the kernel of the dead backend was not the one that is up now)
      for _, call in ipairs(calls) do if call.argv then return running() and nb.detached == nil end end
    end)
    pcall(J.stop_kernel, buf)
  end)
  vim.env.HOME = HOME0
  counter.stop()
  LSP.on_kernel = on_kernel
  vim.ui.select = real_select
  J.start_kernel = no_start
  if not ok then error(err, 0) end
end)

pcall(function() reset() end)
pcall(function() vim.fn.delete(tmp, "rf") end)

if fails == 0 and #deferred > 0 then
  local f = assert(io.open(QUIET, "w"))
  f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred,
    table.concat(deferred, "; ")))
  f:close()
  io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
  vim.cmd("qa!")
elseif fails == 0 then
  io.write("\nALL ENV CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nENV: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
