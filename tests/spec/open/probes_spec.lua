-- The probe cache (lua/jupynvim/backend/probes.lua): what opening a notebook
-- used to wait for a child process to tell it, the site-packages directories
-- of the kernel's interpreter and the version of the core binary, kept in a
-- file and asked for once.
--
-- The interpreter of the cases is a wrapper, $WORK/<case>/pyw (#!/bin/sh and
-- exec "$JNV_KERNEL_PYTHON" "$@"), so a case can touch or replace "the
-- interpreter" without touching the suite's own python. Probes are counted by
-- wrapping vim.system; vim.wait and vim.fn.system are counted too. What is
-- checked, by rule:
--   P1  a miss runs one process that nobody waits for; the callback comes
--       later, on the main loop, with the site-packages directories
--   P2  a hit runs nothing and calls back before site_paths returns
--   P3  touching the interpreter, replacing a symlink to it, retargeting it,
--       or changing only its lstat, makes the next call a miss
--   P4  a second Neovim with the same cache directory runs nothing; so does
--       this one after it forgot its memory; a different cache directory does
--   P5  a pyvenv.cfg beside the interpreter, one directory up or in its
--       prefix, a user site directory that appears or changes, and the
--       environment (PYTHONPATH, PYTHONNOUSERSITE, HOME) each invalidate; a
--       variable Python does not read does not
--   P6  concurrent calls share one process and each gets its own list
--   P7  core_version runs the binary once, then not, and again after the
--       binary is touched or replaced; only a found version is kept, and a
--       fresh run that finds none drops what was kept, also from the file
--   P8  neither vim.wait nor vim.fn.system is called by a miss, a hit or a
--       core_version hit
--   P9  Connect's _binary_version reads through the cache, and :checkhealth
--       still runs the binary
--   P10 the cache file: a corrupt, newer, oversized or half malformed file is
--       survived, entries of another session are merged in, the number of
--       entries is bounded, no temporary file is left
--   P11 what is not an interpreter, what fails, times out or prints nonsense
--       gives {} and is not kept; a bare name is looked up on PATH
--   P12 directories with CJK, combining marks, emoji and right-to-left names,
--       in any locale, come through byte for byte, also from the file
--   P13 an interpreter replaced while its probe runs is not kept
--   P14 one home and cache shared by two machines: each runs the core and
--       the interpreter itself and keeps its own answer, so a file one of
--       them cannot run fails there as it would with no cache; the
--       temporary file is named for the machine as well as the process. A
--       machine is its host name, system, release and processor and its C
--       library: a container and its host, which share the first four, are
--       two machines
--   P15 a probe that still runs when its Neovim quits is stopped with it, not
--       left running on its own
-- Run from the repo root through tests/lib/suite/test_env.sh.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local uv = vim.uv
local REPO = vim.fn.getcwd()

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
local function note(fmt, ...) io.write("  # " .. string.format(fmt, ...) .. "\n") end

local KP = vim.env.JNV_KERNEL_PYTHON
if not KP or KP == "" or vim.fn.executable(KP) ~= 1 then
  io.write("FAIL JNV_KERNEL_PYTHON names an interpreter (run through tests/lib/suite/test_env.sh)\n")
  vim.cmd("cquit 1")
end

-- ── what the module does is counted, not read ───────────────────────────

local real_system = vim.system
local real_wait = vim.wait
local sys_calls = {}   -- the command of every vim.system made through the wrapper
local sys_pids = {}    -- and its process id
local obj_waits = 0    -- :wait() called on those processes
local waits = 0        -- vim.wait
local fn_system = 0    -- vim.fn.system and vim.fn.systemlist
local counting = true  -- off while the spec itself waits for something

vim.system = function(cmd, opts, on_exit)
  local obj = real_system(cmd, opts, on_exit)
  if counting then
    sys_calls[#sys_calls + 1] = cmd
    sys_pids[#sys_calls] = obj.pid
    local real_obj_wait = obj.wait
    obj.wait = function(self, ...)
      obj_waits = obj_waits + 1
      return real_obj_wait(self, ...)
    end
  end
  return obj
end
vim.wait = function(...)
  if counting then waits = waits + 1 end
  return real_wait(...)
end
local real_fn_system, real_fn_systemlist = vim.fn.system, vim.fn.systemlist
vim.fn.system = function(...)
  if counting then fn_system = fn_system + 1 end
  return real_fn_system(...)
end
vim.fn.systemlist = function(...)
  if counting then fn_system = fn_system + 1 end
  return real_fn_systemlist(...)
end

-- the spec's own waiting, which the counters never see
local function pump(cond, ms)
  return real_wait(ms or 30000, cond, 5)
end
local function uncounted(f, ...)
  counting = false
  local ok, a, b = pcall(f, ...)
  counting = true
  if not ok then error(a, 0) end
  return a, b
end

-- ── a work folder, a cache folder of its own ────────────────────────────

local WORK = vim.fn.tempname()
vim.fn.mkdir(WORK, "p")
local CACHE = WORK .. "/cache"
vim.fn.mkdir(CACHE, "p")
vim.env.XDG_CACHE_HOME = CACHE

local Probes
do
  local ok, m = pcall(require, "jupynvim.backend.probes")
  if ok then Probes = m
  else io.write("FAIL jupynvim.backend.probes loads  -- " .. tostring(m) .. "\n"); fails = fails + 1 end
end
local Install = require("jupynvim.backend.install")

local function write(path, text, exec)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
  if exec then uv.fs_chmod(path, 493) end
end
local function slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
local clock = 1000000000
local function touch(path)
  clock = clock + 1000
  assert(uv.fs_utime(path, clock, clock))
end
local function cache_json()
  local s = slurp(Probes.file())
  local ok, j = pcall(vim.json.decode, s or "")
  return ok and type(j) == "table" and j or nil
end
-- the key of a path in the cache file, which names the machine too (a module
-- without _key keys by the path alone)
local function K(p)
  return Probes._key and Probes._key(p) or p
end
local function cache_tmp_files()
  return vim.fn.glob(vim.fs.dirname(Probes.file()) .. "/probes.json.*", false, true)
end

-- an interpreter that is the suite's, under a name of its own
local function mkpy(name, dir)
  local path = (dir or (WORK .. "/" .. name)) .. "/pyw"
  write(path, '#!/bin/sh\nexec "$JNV_KERNEL_PYTHON" "$@"\n', true)
  return path
end
-- an "interpreter" that prints a fixed answer, whatever it is asked
local function mkfake(name, stdout, status)
  local path = WORK .. "/" .. name .. "/pyw"
  write(path, "#!/bin/sh\nprintf '%s\\n' '" .. stdout .. "'\nexit " .. (status or 0) .. "\n", true)
  return path
end
local function has_site(paths)
  for _, p in ipairs(paths or {}) do
    if p:find("site-packages", 1, true) then return true end
  end
  return false
end
local function only_site(paths)
  for _, p in ipairs(paths or {}) do
    if not (p:find("site-packages", 1, true) or p:find("dist-packages", 1, true)) then return false end
  end
  return true
end
local function same_list(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end
local function with_env(vars, f)
  local old = {}
  for k, v in pairs(vars) do
    old[k] = vim.env[k]
    vim.env[k] = v == false and nil or v
  end
  local ok, err = pcall(f)
  for k in pairs(vars) do vim.env[k] = old[k] end
  if not ok then error(err, 0) end
end

-- site_paths once, with everything the call and its wait did
local function start(py)
  local r = { sys0 = #sys_calls, waits0 = waits, fn0 = fn_system, ow0 = obj_waits, returned = false, n = 0 }
  Probes.site_paths(py, function(paths, hit)
    r.n = r.n + 1
    if r.n == 1 then
      r.paths, r.hit, r.fast, r.sync = paths, hit, vim.in_fast_event(), not r.returned
    end
  end)
  r.returned = true
  return r
end
local function finish(r)
  pump(function() return r.n > 0 end)
  r.procs, r.waits, r.fn, r.objw = #sys_calls - r.sys0, waits - r.waits0, fn_system - r.fn0, obj_waits - r.ow0
  r.cmd = sys_calls[r.sys0 + 1]
  return r
end
local function site(py)
  return finish(start(py))
end
local function forget()
  if Probes then Probes._reset_memory() end
end
local function idle()
  if not Probes then return true end
  return pump(function() return Probes._idle() end, 10000)
end

local function child(mode, target, env)
  local cmd = { vim.v.progpath, "--headless", "-u", "NONE", "-l", REPO .. "/tests/lib/open/probes_child.lua",
    mode, REPO, target }
  local res = uncounted(function()
    return real_system(cmd, { text = true, env = env, timeout = 90000 }):wait(90000)
  end)
  local line
  for l in (res.stdout or ""):gmatch("[^\r\n]+") do
    if l:match("^{") then line = l end
  end
  local ok, j = pcall(vim.json.decode, line or "")
  if not ok or type(j) ~= "table" then return nil, (res.stdout or "") .. (res.stderr or "") end
  return j
end

-- a core binary: prints a version, and notes each run in its own log
local function mkcore(name, version, status)
  local path = WORK .. "/" .. name .. "/jupynvim-core"
  write(path, "#!/bin/sh\necho run >> '" .. WORK .. "/" .. name .. "/runs'\necho 'jupynvim-core " .. version
    .. "'\nexit " .. (status or 0) .. "\n", true)
  return path
end
local function runs(name)
  local s = slurp(WORK .. "/" .. name .. "/runs") or ""
  return select(2, s:gsub("run\n", ""))
end

-- ── P9 Connect and :checkhealth ─────────────────────────────────────────

do
  local J = require("jupynvim")
  local want = Install.source_version(J._plugin_root()) or "0.0.0"
  local bin = mkcore("p9", want)
  local v1 = J._binary_version(bin)
  local v2 = J._binary_version(bin)
  chk("P9 Connect's _binary_version reads through the cache: one run for two calls", v1 == want and v2 == want and runs("p9") == 1,
      vim.inspect({ v1, v2, runs("p9") }))
  J._binary_version(bin, true)
  chk("P9 and fresh runs the binary", runs("p9") == 2, runs("p9"))
  idle()
  -- :checkhealth reports what the binary says now, not what was kept
  local seen = {}
  local real_health = vim.health
  local rec = function(kind)
    return function(msg) seen[#seen + 1] = { kind, msg } end
  end
  vim.health = { start = rec("start"), ok = rec("ok"), info = rec("info"), warn = rec("warn"), error = rec("error") }
  local old_cfg = J.config
  J.config = vim.tbl_extend("force", J.config or {}, { core_path = bin })
  local nh = runs("p9")
  local ran1 = pcall(require("jupynvim.health").check)
  local ran2 = pcall(require("jupynvim.health").check)
  J.config = old_cfg
  vim.health = real_health
  local line
  for _, s in ipairs(seen) do
    if s[1] == "ok" and tostring(s[2]):find("jupynvim-core v" .. want .. " at " .. bin, 1, true) then line = s[2] end
  end
  chk("P9 :checkhealth ran twice", ran1 and ran2)
  chk("P9 :checkhealth names the binary's version and place", line ~= nil, vim.inspect(seen))
  chk("P9 and runs the binary each time it is asked, whatever was kept", runs("p9") == nh + 2, runs("p9") - nh)

  -- the two places locate_core asks for a version: the plugin's own build and
  -- a jupynvim-core on PATH; a second session (a second call here, with the
  -- memory forgotten) runs neither
  local root = WORK .. "/p9root"
  local manifest = '[package]\nname = "%s"\nversion = "9.9.9"\nedition = "2021"\n'
  write(root .. "/core/Cargo.toml", manifest:format("jupynvim-core"))
  write(root .. "/core/native/Cargo.toml", manifest:format("libjupynvim"))
  local real_root, real_bg = J._plugin_root, Install.run_lib_background
  local real_auto = J.config.auto_install
  J._plugin_root = function() return root end
  Install.run_lib_background = function() return false end
  J.config.auto_install = false
  local real_core_path = J.config.core_path
  J.config.core_path = nil
  local built = root .. "/core/target/release/jupynvim-core"
  vim.fn.mkdir(WORK .. "/p9built", "p")
  write(built, "#!/bin/sh\necho run >> '" .. WORK .. "/p9built/runs'\necho 'jupynvim-core 9.9.9'\n", true)
  local ok_a, got1 = pcall(J._locate_core)
  idle()
  forget()
  local ok_b, got2 = pcall(J._locate_core)
  chk("P9 locate_core finds the plugin's own build", ok_a and ok_b and got1 == built and got2 == built, vim.inspect({ got1, got2 }))
  chk("P9 and a second session's locate_core does not run it again", runs("p9built") == 1, runs("p9built"))
  assert(uv.fs_unlink(built))
  local pathdir = WORK .. "/p9path"
  write(pathdir .. "/jupynvim-core", "#!/bin/sh\necho run >> '" .. WORK .. "/p9path/runs'\necho 'jupynvim-core 9.9.9'\n", true)
  with_env({ PATH = pathdir .. ":" .. vim.env.PATH }, function()
    local ok_c, got3 = pcall(J._locate_core)
    idle()
    forget()
    local ok_d, got4 = pcall(J._locate_core)
    chk("P9 locate_core finds a jupynvim-core on PATH", ok_c and ok_d and got3 == "jupynvim-core" and got4 == "jupynvim-core", vim.inspect({ got3, got4 }))
    chk("P9 and runs it once, not once per session", runs("p9path") == 1, runs("p9path"))
  end)
  J._plugin_root, Install.run_lib_background = real_root, real_bg
  J.config.auto_install, J.config.core_path = real_auto, real_core_path
  J._reset_install_tried()
  idle()
end

if not Probes then
  -- every case below needs the module; each says so (P9 above reads Connect's
  -- version check, which is there with or without it)
  for _, id in ipairs({ "P1", "P2", "P3", "P4", "P5", "P6", "P7", "P8", "P10", "P11", "P12", "P13", "P14" }) do
    chk(id .. " the probe cache exists", false, "no module jupynvim.backend.probes")
  end
  vim.wait, vim.system = real_wait, real_system
  io.write("probes_spec: " .. fails .. " FAIL\n")
  vim.cmd("cquit 1")
end

-- ── P1 a miss: one process, never waited for ────────────────────────────

local P1PY = mkpy("p1")
do
  local before = Probes.stats.probes
  local r = site(P1PY)
  chk("P1 a miss starts one process", r.procs == 1, r.procs)
  chk("P1 it is the interpreter running -c", r.cmd and r.cmd[1] == P1PY and r.cmd[2] == "-c", vim.inspect(r.cmd and { r.cmd[1], r.cmd[2] }))
  chk("P1 the callback was not called before site_paths returned", r.sync == false)
  chk("P1 it ran on the main loop, not in a fast event", r.fast == false)
  chk("P1 it is told this is not a hit", r.hit == false)
  chk("P1 the process was never waited for", r.objw == 0, r.objw)
  chk("P1 no vim.wait and no vim.fn.system ran from the call to the callback", r.waits == 0 and r.fn == 0,
      ("waits %d, fn.system %d"):format(r.waits, r.fn))
  chk("P1 the list has site-packages", has_site(r.paths), vim.inspect(r.paths))
  chk("P1 and holds site-packages and dist-packages directories only", only_site(r.paths), vim.inspect(r.paths))
  chk("P1 stats.probes counted it", Probes.stats.probes == before + 1, Probes.stats.probes - before)
  idle()
end

-- ── P2 a hit: nothing runs, the callback comes first ────────────────────

do
  local first = site(P1PY)
  local hits0 = Probes.stats.hits
  local r = start(P1PY)
  chk("P2 a second call calls back before it returns", r.n == 1 and r.sync == true, vim.inspect({ r.n, r.sync }))
  chk("P2 it is told this is a hit", r.hit == true)
  chk("P2 it started no process", #sys_calls == r.sys0, #sys_calls - r.sys0)
  chk("P2 it gives the list of the first call", first.paths and same_list(r.paths, first.paths), vim.inspect(r.paths))
  chk("P2 stats.hits counted it", Probes.stats.hits == hits0 + 1, Probes.stats.hits - hits0)
  r.paths[#r.paths + 1] = "/changed/site-packages"
  local again = start(P1PY)
  chk("P2 the list is a copy: a caller that changes it changes nothing kept", same_list(again.paths, first.paths),
      vim.inspect(again.paths))
  chk("P2 many calls in a row start nothing", (function()
    for _ = 1, 50 do start(P1PY) end
    return #sys_calls == r.sys0
  end)())
end

-- ── P3 a changed interpreter is a miss ──────────────────────────────────

do
  local py = mkpy("p3")
  site(py)
  idle()
  chk("P3 unchanged, the next call is a hit", start(py).hit == true)
  touch(py)
  local r = site(py)
  chk("P3 touching the interpreter gives one probe", r.procs == 1 and r.hit == false, vim.inspect({ r.procs, r.hit }))
  chk("P3 its answer is again the site-packages list", has_site(r.paths))
  chk("P3 and the call after it is a hit", start(py).hit == true)

  -- a symlink to an interpreter (a venv's python is one)
  local link = WORK .. "/p3link/python"
  vim.fn.mkdir(WORK .. "/p3link", "p")
  local a, b = mkpy("p3a"), mkpy("p3b")
  assert(uv.fs_symlink(a, link))
  site(link)
  idle()
  chk("P3 a symlink to an interpreter is a hit once probed", start(link).hit == true)
  touch(a)
  chk("P3 touching what the symlink points at (its stat, not its lstat) is a miss", site(link).procs == 1)
  chk("P3 and then a hit", start(link).hit == true)
  assert(uv.fs_unlink(link))
  assert(uv.fs_symlink(b, link))
  chk("P3 pointing the symlink at another interpreter is a miss", site(link).procs == 1)
  chk("P3 and then a hit", start(link).hit == true)

  -- the lstat alone, standing in for a link replaced by an equal one
  local lstat_of = Probes._lstat
  Probes._lstat = function(path)
    local s = lstat_of(path)
    if s and path == link then s.mtime = { sec = s.mtime.sec + 5, nsec = s.mtime.nsec } end
    return s
  end
  local rl = site(link)
  Probes._lstat = lstat_of
  chk("P3 a changed lstat alone is a miss", rl.procs == 1, rl.procs)
  chk("P3 and with the real lstat back it is a miss again, then a hit", site(link).procs == 1 and start(link).hit == true)

  -- the stat alone
  local stat_of = Probes._stat
  Probes._stat = function(path)
    local s = stat_of(path)
    if s and path == b then s.size = s.size + 1 end
    return s
  end
  local rs = site(b)
  chk("P3 a first probe under a stubbed stat is kept as probed", rs.procs == 1)
  chk("P3 the next call under the same stub is a hit", start(b).hit == true)
  Probes._stat = stat_of
  chk("P3 a changed stat alone is a miss", site(b).procs == 1)
  idle()
end

-- ── P4 a second session, and a forgotten memory ─────────────────────────

do
  local py = mkpy("p4")
  local r = site(py)
  idle()
  chk("P4 the first probe is written to the cache file", cache_json() and cache_json().v == 1, slurp(Probes.file()))
  chk("P4 the file is the plugin's cache directory, under XDG_CACHE_HOME",
      Probes.file() == vim.fn.stdpath("cache") .. "/jupynvim/probes.json" and vim.startswith(Probes.file(), CACHE .. "/"), Probes.file())
  chk("P4 no temporary file is left", #cache_tmp_files() == 0, vim.inspect(cache_tmp_files()))
  local j, why = child("site", py)
  chk("P4 a Neovim with the same cache directory ran", j ~= nil, why)
  if j then
    chk("P4 it runs no process", j.procs == 0, j.procs)
    chk("P4 it is told this is a hit", j.hit == true)
    chk("P4 it gets the same list", j.paths and same_list(j.paths, r.paths), vim.inspect(j.paths))
  end
  local jo = child("site", py, { XDG_CACHE_HOME = WORK .. "/cache-other" })
  chk("P4 with another cache directory it runs the probe (so the 0 above is the file's)",
      jo ~= nil and jo.procs == 1 and jo.hit == false, vim.inspect(jo))
  chk("P4 a cache directory that is not there yet is made, and the file written into it",
      (slurp(WORK .. "/cache-other/nvim/jupynvim/probes.json") or ""):find('"v":1', 1, true) ~= nil)
  Probes._reset_memory()
  local loads0 = Probes.stats.loads
  local rr = start(py)
  chk("P4 a session that forgot its memory answers from the file, calling back before it returns",
      rr.n == 1 and rr.sync == true and rr.hit == true and #sys_calls == rr.sys0, vim.inspect({ rr.n, rr.hit }))
  chk("P4 reading the file once", Probes.stats.loads == loads0 + 1)
  start(py)
  start(py)
  chk("P4 and only once for all the calls of a session", Probes.stats.loads == loads0 + 1, Probes.stats.loads - loads0)
  local jc = child("core", mkcore("p4core", "7.7.7"))
  chk("P4 a core version is kept for a Neovim of its own: the first runs it", jc ~= nil and jc.procs == 1 and jc.version == "7.7.7", vim.inspect(jc))
  local jc2 = child("core", WORK .. "/p4core/jupynvim-core")
  chk("P4 and the second does not", jc2 ~= nil and jc2.procs == 0 and jc2.version == "7.7.7", vim.inspect(jc2))
end

-- ── P5 what else invalidates ────────────────────────────────────────────

do
  -- a pyvenv.cfg one directory up (where a venv has it) and beside the interpreter
  local venv = WORK .. "/p5venv"
  local py = mkpy("p5venv", venv .. "/bin")
  site(py)
  idle()
  chk("P5 no pyvenv.cfg: a hit", start(py).hit == true)
  write(venv .. "/pyvenv.cfg", "home = /usr/bin\n")
  chk("P5 a pyvenv.cfg that appears one directory up is a miss", site(py).procs == 1)
  chk("P5 then a hit", start(py).hit == true)
  touch(venv .. "/pyvenv.cfg")
  chk("P5 a pyvenv.cfg that is touched is a miss", site(py).procs == 1)
  chk("P5 then a hit", start(py).hit == true)
  write(venv .. "/bin/pyvenv.cfg", "home = /usr/bin\n")
  chk("P5 a pyvenv.cfg that appears beside the interpreter is a miss", site(py).procs == 1)
  touch(venv .. "/bin/pyvenv.cfg")
  chk("P5 and when it is touched", site(py).procs == 1)
  chk("P5 then a hit", start(py).hit == true)
  assert(uv.fs_unlink(venv .. "/pyvenv.cfg"))
  chk("P5 a pyvenv.cfg that goes is a miss", site(py).procs == 1)
  chk("P5 then a hit", start(py).hit == true)
  idle()
end

do
  -- a symlink to a venv's python (a launcher in ~/bin): Python finds the venv
  -- beside what the link resolves to
  local venv = WORK .. "/p5real/venv"
  local target = mkpy("p5real", venv .. "/bin")
  local link = WORK .. "/p5real/links/python"
  vim.fn.mkdir(WORK .. "/p5real/links", "p")
  assert(uv.fs_symlink(target, link))
  site(link)
  idle()
  chk("P5 a symlink to a venv's python: a hit while nothing changed", start(link).hit == true)
  write(venv .. "/pyvenv.cfg", "home = /usr/bin\n")
  chk("P5 a pyvenv.cfg that appears where the symlink resolves to is a miss", site(link).procs == 1)
  touch(venv .. "/pyvenv.cfg")
  chk("P5 and when it is touched", site(link).procs == 1)
  chk("P5 then a hit", start(link).hit == true)
  idle()
end

do
  -- the prefix's pyvenv.cfg, a place the case must not write to: its stat is stubbed
  local py = mkpy("p5prefix")
  site(py)
  idle()
  local prefix = cache_json().site[K(py)].prefix
  local cfg = prefix .. "/pyvenv.cfg"
  local stat_of = Probes._stat
  local fake
  Probes._stat = function(path)
    if path == cfg then return fake end
    return stat_of(path)
  end
  fake = nil
  Probes._reset_memory()
  site(py)
  chk("P5 prefix: no pyvenv.cfg there, then a hit", start(py).hit == true)
  fake = { type = "file", ino = 7, size = 20, mode = 33188, mtime = { sec = 1, nsec = 0 } }
  chk("P5 prefix: a pyvenv.cfg that appears is a miss", site(py).procs == 1)
  chk("P5 prefix: then a hit", start(py).hit == true)
  fake = { type = "file", ino = 7, size = 20, mode = 33188, mtime = { sec = 2, nsec = 0 } }
  chk("P5 prefix: a pyvenv.cfg that changes is a miss", site(py).procs == 1)
  fake = nil
  chk("P5 prefix: a pyvenv.cfg that goes is a miss", site(py).procs == 1)
  chk("P5 prefix: then a hit", start(py).hit == true)
  Probes._stat = stat_of
  idle()
end

do
  -- the user site directory: absent, created, filled
  local ub = WORK .. "/p5ub"
  with_env({ PYTHONUSERBASE = ub }, function()
    local py = mkpy("p5user")
    local res = uncounted(function()
      return real_system({ py, "-c", "import site; print(site.getusersitepackages())" }, { text = true }):wait(30000)
    end)
    local us = vim.trim(res.stdout or "")
    local r1 = site(py)
    idle()
    chk("P5 user site: the premise, a user site directory that is not there is not in the list",
        us ~= "" and not vim.tbl_contains(r1.paths, us), us .. " " .. vim.inspect(r1.paths))
    chk("P5 user site: absent, the next call is a hit", start(py).hit == true)
    vim.fn.mkdir(us, "p")
    local r2 = site(py)
    chk("P5 user site: one that appears is a miss", r2.procs == 1, r2.procs)
    chk("P5 user site: and the new answer lists it", vim.tbl_contains(r2.paths, us), vim.inspect(r2.paths))
    chk("P5 user site: then a hit", start(py).hit == true)
    write(us .. "/extra.pth", "/somewhere\n")
    touch(us)
    chk("P5 user site: a file added to it (a .pth joins sys.path) is a miss", site(py).procs == 1)
    chk("P5 user site: then a hit", start(py).hit == true)
    with_env({ PYTHONNOUSERSITE = "1" }, function()
      local r3 = site(py)
      chk("P5 PYTHONNOUSERSITE is a miss, and its answer has no user site", r3.procs == 1 and not vim.tbl_contains(r3.paths, us),
          vim.inspect(r3))
      chk("P5 PYTHONNOUSERSITE: then a hit", start(py).hit == true)
    end)
    chk("P5 PYTHONNOUSERSITE gone is a miss again", site(py).procs == 1)
    chk("P5 user site: then a hit", start(py).hit == true)
    vim.fn.delete(us, "rf")
    local r4 = site(py)
    chk("P5 user site: one that goes is a miss, and the new answer no longer lists it", r4.procs == 1 and not vim.tbl_contains(r4.paths, us),
        vim.inspect(r4))
    idle()
  end)
end

do
  -- the environment
  local py = mkpy("p5env")
  local pp1 = WORK .. "/p5pp1/site-packages"
  local pp2 = WORK .. "/p5pp2/site-packages"
  vim.fn.mkdir(pp1, "p")
  vim.fn.mkdir(pp2, "p")
  site(py)
  idle()
  chk("P5 env: a hit with the environment as it was", start(py).hit == true)
  with_env({ PYTHONPATH = pp1 }, function()
    local r = site(py)
    chk("P5 env: a PYTHONPATH that is set is a miss", r.procs == 1, r.procs)
    chk("P5 env: and the answer has its directory", vim.tbl_contains(r.paths, pp1), vim.inspect(r.paths))
    chk("P5 env: then a hit", start(py).hit == true)
  end)
  with_env({ PYTHONPATH = pp2 }, function()
    local r = site(py)
    chk("P5 env: a PYTHONPATH that changes is a miss", r.procs == 1, r.procs)
    chk("P5 env: and the answer has the new directory only", vim.tbl_contains(r.paths, pp2) and not vim.tbl_contains(r.paths, pp1),
        vim.inspect(r.paths))
  end)
  local back = site(py)
  chk("P5 env: a PYTHONPATH that is unset is a miss", back.procs == 1 and not vim.tbl_contains(back.paths, pp2), vim.inspect(back))
  chk("P5 env: then a hit", start(py).hit == true)
  with_env({ PYTHONHOME = false, PYTHONSAFEPATH = "1" }, function()
    chk("P5 env: any other PYTHON* variable is a miss", site(py).procs == 1)
  end)
  site(py)
  with_env({ JNV_PROBES_SPEC_NOISE = "x", LC_MESSAGES = "C" }, function()
    chk("P5 env: a variable Python does not read is not", start(py).hit == true)
  end)
  local home = vim.env.HOME
  with_env({ HOME = WORK .. "/p5home" }, function()
    chk("P5 env: another HOME (the user site is under it) is a miss", site(py).procs == 1)
  end)
  chk("P5 env: HOME back is a miss again", site(py).procs == 1 and vim.env.HOME == home)
  idle()
end

-- ── P6 concurrent calls ─────────────────────────────────────────────────

do
  local py = mkpy("p6")
  local sys0 = #sys_calls
  local got = {}
  for i = 1, 3 do
    Probes.site_paths(py, function(paths, hit) got[#got + 1] = { i = i, paths = paths, hit = hit, fast = vim.in_fast_event() } end)
  end
  chk("P6 nothing was called back before the three calls returned", #got == 0, #got)
  pump(function() return #got >= 3 end)
  chk("P6 three concurrent calls made one process", #sys_calls - sys0 == 1, #sys_calls - sys0)
  chk("P6 each callback ran once, in the order of the calls", #got == 3 and got[1].i == 1 and got[2].i == 2 and got[3].i == 3,
      vim.inspect(got))
  chk("P6 each on the main loop and each told it is not a hit", got[1].fast == false and got[2].fast == false and got[3].fast == false
      and got[1].hit == false and got[3].hit == false)
  chk("P6 each got the list", has_site(got[1].paths) and same_list(got[1].paths, got[2].paths) and same_list(got[2].paths, got[3].paths))
  got[1].paths[#got[1].paths + 1] = "/changed"
  chk("P6 each got a list of its own", #got[2].paths == #got[3].paths and #got[1].paths == #got[2].paths + 1)
  chk("P6 the call after them is a hit", start(py).hit == true)
  idle()

  -- another interpreter at the same time is another process
  local a, b = mkpy("p6a"), mkpy("p6b")
  local n0, done = #sys_calls, 0
  Probes.site_paths(a, function() done = done + 1 end)
  Probes.site_paths(b, function() done = done + 1 end)
  Probes.site_paths(a, function() done = done + 1 end)
  pump(function() return done >= 3 end)
  chk("P6 two interpreters at once are two processes", #sys_calls - n0 == 2, #sys_calls - n0)

  -- a probe that fails is shared as well, and every caller gets {}
  local bad = mkfake("p6bad", "nonsense", 3)
  local n1, fl = #sys_calls, {}
  for _ = 1, 3 do Probes.site_paths(bad, function(paths) fl[#fl + 1] = paths end) end
  pump(function() return #fl >= 3 end)
  chk("P6 a failing probe shared by three calls is one process", #sys_calls - n1 == 1, #sys_calls - n1)
  chk("P6 and each gets {}", #fl == 3 and #fl[1] == 0 and #fl[2] == 0 and #fl[3] == 0)
  idle()
  -- a callback that raises does not strand the others
  local p2 = mkpy("p6raise")
  local ran = 0
  Probes.site_paths(p2, function() error("a callback that fails") end)
  Probes.site_paths(p2, function() ran = ran + 1 end)
  pump(function() return ran > 0 end)
  chk("P6 a callback that raises does not stop the next one", ran == 1, ran)
  idle()
  -- a failure inside the module while it digests the answer still calls back
  local p3 = mkpy("p6inner")
  local told
  Probes.site_paths(p3, function(paths) told = paths end)
  local stat_of = Probes._stat
  Probes._stat = function() error("a stat that fails") end
  pump(function() return told ~= nil end)
  Probes._stat = stat_of
  chk("P6 an error inside the module still calls the callback, with {}", told ~= nil and #told == 0, vim.inspect(told))
  chk("P6 and keeps nothing of that probe", site(p3).procs == 1)
  idle()
end

-- ── P7 the version of a core ────────────────────────────────────────────

do
  local bin = mkcore("p7", "1.2.3")
  local n0 = #sys_calls
  local v, err = Probes.core_version(bin)
  chk("P7 core_version runs the binary once and gives its version", v == "1.2.3" and runs("p7") == 1 and #sys_calls - n0 == 1,
      vim.inspect({ v, err, runs("p7"), #sys_calls - n0 }))
  local v2, err2 = Probes.core_version(bin)
  chk("P7 the second call runs nothing and gives the same", v2 == "1.2.3" and runs("p7") == 1 and #sys_calls - n0 == 1,
      vim.inspect({ v2, runs("p7"), #sys_calls - n0 }))
  chk("P7 the error is \"\" as for a run (install's own check reads it)", err == "" and err2 == "", vim.inspect({ err, err2 }))
  chk("P7 stats count the run and the hit", Probes.stats.core_probes >= 1 and Probes.stats.core_hits >= 1)
  idle()
  -- a copy of the binary, touched
  local copy = WORK .. "/p7copy/jupynvim-core"
  vim.fn.mkdir(WORK .. "/p7copy", "p")
  assert(uv.fs_copyfile(bin, copy))
  Probes.core_version(copy)
  Probes.core_version(copy)
  chk("P7 a copy of the binary is a binary of its own: run once", runs("p7") == 2, runs("p7"))
  touch(copy)
  Probes.core_version(copy)
  chk("P7 touching the copy runs it again", runs("p7") == 3, runs("p7"))
  Probes.core_version(copy)
  chk("P7 and once only", runs("p7") == 3, runs("p7"))
  -- replaced by a binary that reports another version (the same size)
  write(copy, "#!/bin/sh\necho run >> '" .. WORK .. "/p7/runs'\necho 'jupynvim-core 1.2.4'\n", true)
  chk("P7 a replaced binary gives the new version", Probes.core_version(copy) == "1.2.4")
  -- through a symlink: the file it resolves to is the key
  local link = WORK .. "/p7link"
  assert(uv.fs_symlink(bin, link))
  local nr = runs("p7")
  chk("P7 a symlink to a binary already seen runs nothing", Probes.core_version(link) == "1.2.3" and runs("p7") == nr, runs("p7") - nr)
  -- a name on PATH
  local bindir = WORK .. "/p7path"
  write(bindir .. "/jnv-probes-spec-core", slurp(bin), true)
  with_env({ PATH = bindir .. ":" .. vim.env.PATH }, function()
    local nr2 = runs("p7")
    local pv = Probes.core_version("jnv-probes-spec-core")
    Probes.core_version("jnv-probes-spec-core")
    chk("P7 a bare name is looked up on PATH and kept once", pv == "1.2.3" and runs("p7") == nr2 + 1, runs("p7") - nr2)
  end)
  -- fresh runs it
  local nf = runs("p7")
  Probes.core_version(bin, { fresh = true })
  chk("P7 fresh runs the binary again", runs("p7") == nf + 1, runs("p7") - nf)
  Probes.core_version(bin)
  chk("P7 and it is kept after that", runs("p7") == nf + 1)
  idle()
end

do
  -- only a found version is kept
  local failing = mkcore("p7fail", "0.0.1", 1)
  local nf = runs("p7fail")
  local v, err = Probes.core_version(failing)
  Probes.core_version(failing)
  chk("P7 a binary that exits 1 gives no version and is run each time", v == nil and runs("p7fail") == nf + 2, vim.inspect({ v, err, runs("p7fail") }))
  local garbage = WORK .. "/p7garbage/jupynvim-core"
  write(garbage, "#!/bin/sh\necho 'something else 1.0'\n", true)
  chk("P7 output that is no version line gives nothing", Probes.core_version(garbage) == nil)
  local v0, err0 = Probes.core_version(WORK .. "/p7nowhere/jupynvim-core")
  chk("P7 a binary that is not there gives nil and the reason, as _run_version does", v0 == nil and type(err0) == "string" and err0 ~= "",
      vim.inspect({ v0, err0 }))
  chk("P7 nil and \"\" are no binary", select(1, Probes.core_version("")) == nil and select(1, Probes.core_version(nil)) == nil)

  -- a run that says nothing about the binary (killed by the wait) is not kept
  local ok_bin = mkcore("p7transient", "4.4.4")
  local real_run = Install._run_version
  local calls = 0
  Install._run_version = function(bin)
    calls = calls + 1
    return { err = "no answer within 5s", transient = true }
  end
  Probes.core_version(ok_bin)
  Probes.core_version(ok_bin)
  Install._run_version = real_run
  chk("P7 a run that timed out is not kept", calls == 2, calls)
  chk("P7 core_version calls Install._run_version on a miss, unchanged", (function()
    local seen
    Install._run_version = function(b)
      seen = b
      return real_run(b)
    end
    local bn = mkcore("p7seam", "5.5.5")
    local got = Probes.core_version(bn)
    Install._run_version = real_run
    return seen == bn and got == "5.5.5"
  end)())
  -- the binary changed while it ran
  local racing = mkcore("p7race", "6.6.6")
  Install._run_version = function(b)
    local r = real_run(b)
    touch(b)
    return r
  end
  local rv = Probes.core_version(racing)
  Install._run_version = real_run
  local nr = runs("p7race")
  Probes.core_version(racing)
  chk("P7 a binary touched while it ran is not kept", rv == "6.6.6" and runs("p7race") == nr + 1, runs("p7race") - nr)
  idle()
end

do
  -- A binary that stops running while its file stays the same (a library it
  -- needs was removed; here JNV_SPEC_CORE_BROKEN stands for that). A fresh
  -- run, the one :checkhealth makes, that finds no version drops what was
  -- kept: the next call runs the binary, in this session and the next.
  local gone = WORK .. "/p7gone/jupynvim-core"
  write(gone, "#!/bin/sh\necho run >> '" .. WORK .. "/p7gone/runs'\n"
    .. "if [ -n \"$JNV_SPEC_CORE_BROKEN\" ]; then echo 'error while loading shared libraries: libjnvspec.so.1' >&2; exit 127; fi\n"
    .. "echo 'jupynvim-core 7.1.0'\n", true)
  local real_gone = uv.fs_realpath(gone)
  Probes.core_version(gone)
  idle()
  chk("P7 a version is kept, in the file too", Probes.core_version(gone) == "7.1.0" and runs("p7gone") == 1
      and (cache_json().core[K(real_gone)] or {}).version == "7.1.0", runs("p7gone"))
  with_env({ JNV_SPEC_CORE_BROKEN = "1" }, function()
    local fv, ferr = Probes.core_version(gone, { fresh = true })
    chk("P7 a fresh run of a binary that no longer runs gives no version and its error",
        fv == nil and tostring(ferr):find("libjnvspec", 1, true) ~= nil and runs("p7gone") == 2, vim.inspect({ fv, ferr }))
    local v2, e2 = Probes.core_version(gone)
    chk("P7 and drops the kept version: the next call runs the binary and gets the error",
        v2 == nil and runs("p7gone") == 3 and tostring(e2):find("libjnvspec", 1, true) ~= nil, vim.inspect({ v2, e2, runs("p7gone") }))
    idle()
    chk("P7 and the file no longer has it", cache_json() and cache_json().core[K(real_gone)] == nil,
        vim.inspect(cache_json() and cache_json().core[K(real_gone)]))
    Probes.core_version(gone)
    chk("P7 the write did not bring it back to this session: it runs again", runs("p7gone") == 4, runs("p7gone"))
    idle()
    forget()
    local v3 = Probes.core_version(gone)
    chk("P7 nor to a new session", v3 == nil and runs("p7gone") == 5, vim.inspect({ v3, runs("p7gone") }))
  end)
  local n4 = runs("p7gone")
  local v4 = Probes.core_version(gone)
  Probes.core_version(gone)
  chk("P7 once it runs again its version is kept again", v4 == "7.1.0" and runs("p7gone") == n4 + 1, runs("p7gone") - n4)
  idle()
  -- a fresh run cut short says nothing about the binary: what was kept stays
  local keep = mkcore("p7keep", "7.2.0")
  Probes.core_version(keep)
  local real_run = Install._run_version
  Install._run_version = function() return { err = "no answer within 5s", transient = true } end
  Probes.core_version(keep, { fresh = true })
  Install._run_version = real_run
  chk("P7 a fresh run that timed out keeps the version", Probes.core_version(keep) == "7.2.0" and runs("p7keep") == 1, runs("p7keep"))
  idle()
end

-- ── P8 no wait, no vim.fn.system ────────────────────────────────────────

do
  local py = mkpy("p8")
  local w0, f0 = waits, fn_system
  local r = site(py)                                  -- a miss, call and callback
  chk("P8 a miss calls neither vim.wait nor vim.fn.system", waits == w0 and fn_system == f0,
      ("waits %d, fn.system %d"):format(waits - w0, fn_system - f0))
  w0, f0 = waits, fn_system
  for _ = 1, 20 do start(py) end                      -- hits
  chk("P8 hits call neither", waits == w0 and fn_system == f0, ("waits %d, fn.system %d"):format(waits - w0, fn_system - f0))
  local bin = mkcore("p8", "8.8.8")
  Probes.core_version(bin)
  idle()
  w0, f0 = waits, fn_system
  for _ = 1, 20 do Probes.core_version(bin) end       -- core hits
  chk("P8 core_version hits call neither", waits == w0 and fn_system == f0, ("waits %d, fn.system %d"):format(waits - w0, fn_system - f0))
  w0, f0 = waits, fn_system
  local bad = mkfake("p8bad", "x", 1)
  site(bad)
  site(WORK .. "/p8nowhere/pyw")
  idle()                                              -- the write after it
  chk("P8 a failed probe, a missing interpreter and the file write call neither", waits == w0 and fn_system == f0,
      ("waits %d, fn.system %d"):format(waits - w0, fn_system - f0))
  local src = slurp(REPO .. "/lua/jupynvim/backend/probes.lua") or ""
  chk("P8 the module's source names none of them", not src:find("vim.fn.system", 1, true) and not src:find("vim.wait", 1, true)
      and not src:find(":wait(", 1, true))
  note("a hit costs %.0f us (site_paths), %.0f us (core_version) on this machine", (function()
    local t = uv.hrtime()
    for _ = 1, 200 do start(py) end
    return (uv.hrtime() - t) / 1e3 / 200
  end)(), (function()
    local t = uv.hrtime()
    for _ = 1, 200 do Probes.core_version(bin) end
    return (uv.hrtime() - t) / 1e3 / 200
  end)())
end

-- ── P10 the file ────────────────────────────────────────────────────────

do
  local dir = vim.fs.dirname(Probes.file())
  vim.fn.mkdir(dir, "p")
  local py = mkpy("p10")
  local bin = mkcore("p10core", "10.1.0")
  Probes._reset_memory()
  write(Probes.file(), "{this is not json")
  local r = site(py)
  idle()
  chk("P10 a corrupt file is survived: the probe runs", r.procs == 1 and has_site(r.paths))
  chk("P10 and the file is valid again", cache_json() and cache_json().v == 1 and cache_json().site[K(py)] ~= nil, slurp(Probes.file()))
  Probes.core_version(bin)
  idle()
  chk("P10 a core's version is in the file", cache_json().core[K(vim.uv.fs_realpath(bin))] ~= nil and runs("p10core") == 1)

  -- a file of another version
  local other = vim.deepcopy(cache_json())
  other.v = 2
  write(Probes.file(), vim.json.encode(other))
  Probes._reset_memory()
  local ro = site(py)
  Probes.core_version(bin)
  chk("P10 a file of another version is not read", ro.procs == 1 and runs("p10core") == 2, vim.inspect({ ro.procs, runs("p10core") }))
  idle()
  chk("P10 and it is replaced by one of this version", cache_json().v == 1 and cache_json().site[K(py)] ~= nil)

  -- an entry that is not well formed is dropped, the others are kept
  local damaged = vim.deepcopy(cache_json())
  damaged.site[K(py)].paths = "not a list"
  write(Probes.file(), vim.json.encode(damaged))
  Probes._reset_memory()
  local rd = site(py)
  local nr = runs("p10core")
  Probes.core_version(bin)
  chk("P10 an entry with the wrong shape is a miss", rd.procs == 1 and rd.hit == false)
  chk("P10 and the well formed entries of the file are kept", runs("p10core") == nr, runs("p10core") - nr)
  idle()

  -- entries of other kinds of damage
  local d2 = vim.deepcopy(cache_json())
  d2.core[K(vim.uv.fs_realpath(bin))].version = 5
  d2.site = "x"
  write(Probes.file(), vim.json.encode(d2))
  Probes._reset_memory()
  nr = runs("p10core")
  Probes.core_version(bin)
  chk("P10 a version that is not a string, and a site table that is not one, are no entries", runs("p10core") == nr + 1, runs("p10core") - nr)
  idle()

  -- a file bigger than the limit
  Probes._reset_memory()
  local limit = Probes.MAX_FILE_BYTES
  local size = #(slurp(Probes.file()) or "")
  Probes.MAX_FILE_BYTES = size - 1
  local nbig = runs("p10core")
  Probes.core_version(bin)
  Probes.MAX_FILE_BYTES = limit
  chk("P10 a file over the size limit is not read", runs("p10core") == nbig + 1, runs("p10core") - nbig)
  idle()

  -- another session wrote an entry after this one read the file
  Probes._reset_memory()
  local py2 = mkpy("p10b")
  local foreign_bin = mkcore("p10foreign", "3.2.1")
  local started = start(py2)           -- reads the file now
  local jf = child("core", foreign_bin)  -- a Neovim of its own adds its entry
  chk("P10 the other session ran the binary and wrote its entry", jf ~= nil and jf.version == "3.2.1" and runs("p10foreign") == 1, vim.inspect(jf))
  finish(started)
  idle()
  local merged = cache_json()
  chk("P10 an entry another session wrote meanwhile is in the file after this one's write",
      merged and merged.core[K(vim.uv.fs_realpath(foreign_bin))] ~= nil and merged.site[K(py2)] ~= nil,
      vim.inspect(merged and vim.tbl_keys(merged.core)))
  chk("P10 and the entries the file had are still there", merged and merged.core[K(vim.uv.fs_realpath(bin))] ~= nil)
  chk("P10 the entry of the other session is this session's too: its binary is not run again",
      Probes.core_version(foreign_bin) == "3.2.1" and runs("p10foreign") == 1, runs("p10foreign"))

  -- an entry that arrives while a write is under way goes out in the next
  local real_rename, held = uv.fs_rename, false
  uv.fs_rename = function(from, to, cb)
    held = true
    vim.defer_fn(function() real_rename(from, to, cb) end, 1000)
  end
  local bx, by = mkcore("p10x", "1.1.1"), mkcore("p10y", "1.1.2")
  local w0 = Probes.stats.writes
  Probes.core_version(bx)
  pump(function() return held end, 5000)
  Probes.core_version(by)
  idle()
  uv.fs_rename = real_rename
  local both = cache_json()
  chk("P10 an entry that came in during a write is in the file after it", both and both.core[K(vim.uv.fs_realpath(bx))] ~= nil
      and both.core[K(vim.uv.fs_realpath(by))] ~= nil, vim.inspect(both and vim.tbl_keys(both.core)))
  chk("P10 it took a second write, and none was lost", Probes.stats.writes == w0 + 2 and #cache_tmp_files() == 0,
      ("%d writes, %s"):format(Probes.stats.writes - w0, vim.inspect(cache_tmp_files())))

  -- the number of entries is bounded, the oldest go
  local real_time, tick = os.time, 2000000000
  os.time = function() tick = tick + 1; return tick end
  local max = Probes.MAX_ENTRIES
  Probes.MAX_ENTRIES = 3
  local bins = {}
  for i = 1, 5 do
    bins[i] = mkcore("p10cap" .. i, "1.0." .. i)
    Probes.core_version(bins[i])
  end
  idle()
  Probes.MAX_ENTRIES = max
  os.time = real_time
  local n = 0
  for _ in pairs(cache_json().core) do n = n + 1 end
  chk("P10 the file keeps MAX_ENTRIES entries of a kind", n == 3, n)
  local keep = {}
  for i = 3, 5 do keep[K(vim.uv.fs_realpath(bins[i]))] = true end
  local newest = true
  for k in pairs(cache_json().core) do newest = newest and keep[k] == true end
  chk("P10 and they are the newest", newest, vim.inspect(vim.tbl_keys(cache_json().core)))
  local before = runs("p10cap1")
  Probes.core_version(bins[1])
  chk("P10 the oldest is gone from memory too: it runs again", runs("p10cap1") == before + 1)
  chk("P10 no temporary file was ever left", #cache_tmp_files() == 0, vim.inspect(cache_tmp_files()))
  chk("P10 the file is private to its user", (uv.fs_stat(Probes.file()).mode % 512) == 384, string.format("%o", uv.fs_stat(Probes.file()).mode))
  -- a cache directory that cannot be written is no error
  local ro = WORK .. "/readonly"
  vim.fn.mkdir(ro, "p")
  uv.fs_chmod(ro, 365)
  with_env({ XDG_CACHE_HOME = ro .. "/nested" }, function()
    Probes._reset_memory()
    local ok_call = pcall(site, mkpy("p10ro"))
    local ok_idle = idle()
    chk("P10 a cache directory that cannot be made is no error, and the answer comes", ok_call and ok_idle)
  end)
  uv.fs_chmod(ro, 493)
  Probes._reset_memory()
end

-- ── P11 what is not an interpreter, and what fails ──────────────────────

do
  local n0 = #sys_calls
  local r = site(WORK .. "/p11nowhere/python")
  chk("P11 an interpreter that is not there gives {} later, on the main loop, with no process",
      r.sync == false and r.fast == false and #r.paths == 0 and #sys_calls == n0 and r.hit == false, vim.inspect(r))
  local plain = WORK .. "/p11plain/python"
  write(plain, "#!/bin/sh\nexit 0\n", false)
  chk("P11 a file that is not executable gives {}", #site(plain).paths == 0 and #sys_calls == n0)
  chk("P11 a directory gives {}", #site(WORK).paths == 0 and #sys_calls == n0)
  chk("P11 nil and an empty name give {}", #site(nil).paths == 0 and #site("").paths == 0 and #sys_calls == n0)
  -- an interpreter that was probed and then went, or lost its execute bit
  local gone = mkpy("p11gone")
  site(gone)
  idle()
  uv.fs_chmod(gone, 420)
  local rg = site(gone)
  chk("P11 an interpreter that lost its execute bit gives {}, starts nothing and is not a hit",
      #rg.paths == 0 and rg.procs == 0 and rg.hit == false and rg.sync == false, vim.inspect({ rg.paths, rg.procs, rg.hit }))
  uv.fs_chmod(gone, 493)
  chk("P11 and with it back the old answer is valid again: nothing it came from changed", start(gone).hit == true)
  assert(uv.fs_unlink(gone))
  local rgo = site(gone)
  chk("P11 an interpreter that was probed and then deleted gives {} and starts nothing",
      #rgo.paths == 0 and rgo.procs == 0 and rgo.hit == false and rgo.sync == false, vim.inspect({ rgo.paths, rgo.procs, rgo.hit }))
  local failing = mkfake("p11exit", '{"paths":["/a/site-packages"],"prefix":"/p","user_site":null}', 1)
  local f1, f2 = site(failing), site(failing)
  chk("P11 a probe that exits non-zero gives {} each time and is never kept", #f1.paths == 0 and #f2.paths == 0 and f1.procs == 1 and f2.procs == 1,
      vim.inspect({ f1.paths, f2.procs }))
  local junk = mkfake("p11junk", "this is not json")
  local j1, j2 = site(junk), site(junk)
  chk("P11 output that is not JSON gives {} and is not kept", #j1.paths == 0 and j1.procs == 1 and j2.procs == 1)
  local shapes = { '{"paths":"x","prefix":"/p"}', '{"paths":[],"prefix":5}', '[1,2]', '{"prefix":"/p"}', '' }
  for i, s in ipairs(shapes) do
    local py = mkfake("p11shape" .. i, s)
    local a, b = site(py), site(py)
    chk("P11 a JSON answer of the wrong shape (" .. (s == "" and "empty" or s) .. ") gives {} and is not kept",
        #a.paths == 0 and a.procs == 1 and b.procs == 1)
  end
  local noisy = mkfake("p11noisy", '{"paths":["/n/lib/python3/site-packages","/n/lib/python3/dist-packages","/n/lib/python3"],"prefix":"/n","user_site":null}')
  write(WORK .. "/p11noisy/pyw", "#!/bin/sh\necho 'a banner a sitecustomize prints'\nprintf '%s\\n' '{\"paths\":[\"/n/lib/python3/site-packages\",\"/n/lib/python3/dist-packages\",\"/n/lib/python3\",\"\"],\"prefix\":\"/n\",\"user_site\":null}'\necho trailing\n", true)
  local nz = site(noisy)
  chk("P11 a banner before and a line after the JSON are skipped; only site-packages and dist-packages directories are kept",
      same_list(nz.paths, { "/n/lib/python3/site-packages", "/n/lib/python3/dist-packages" }), vim.inspect(nz.paths))
  local none = mkfake("p11none", '{"paths":["/m/lib/python3","/m/lib/python3/lib-dynload"],"prefix":"/m","user_site":null}')
  local n1 = site(none)
  idle()
  local n2 = start(none)
  chk("P11 an interpreter with no site directories gives {} and that is kept", #n1.paths == 0 and n2.hit == true and #n2.paths == 0 and #sys_calls == n1.sys0 + 1)
  -- a probe that does not end
  local slow = WORK .. "/p11slow/pyw"
  write(slow, "#!/bin/sh\nexec sleep 29.37\n", true)
  local t0 = uv.hrtime()
  local old = Probes.PROBE_TIMEOUT_MS
  Probes.PROBE_TIMEOUT_MS = 300
  local sl = site(slow)
  local took = (uv.hrtime() - t0) / 1e6
  chk("P11 a probe that does not end is stopped at the timeout and gives {}", #sl.paths == 0 and took > 250 and took < 10000, ("%.0f ms"):format(took))
  chk("P11 and is not kept: the next call runs it again", site(slow).procs == 1)
  Probes.PROBE_TIMEOUT_MS = old
  local pid = sys_pids[sl.sys0 + 1]
  local function gone() return uv.kill(pid, 0) == nil end
  pump(gone, 5000)
  chk("P11 the process that did not end is gone", pid ~= nil and gone(), tostring(pid))
  -- a name with no slash is looked up on PATH, and the answer is the absolute path's
  local bindir = WORK .. "/p11bin"
  mkpy("p11bin", bindir)
  write(bindir .. "/jnv-probes-spec-py", slurp(bindir .. "/pyw"), true)
  with_env({ PATH = bindir .. ":" .. vim.env.PATH }, function()
    local b1 = site("jnv-probes-spec-py")
    chk("P11 a bare name is looked up on PATH and probed", b1.procs == 1 and has_site(b1.paths), vim.inspect(b1.paths))
    chk("P11 and it is a hit under its absolute path", start(bindir .. "/jnv-probes-spec-py").hit == true)
    chk("P11 and under the bare name", start("jnv-probes-spec-py").hit == true)
  end)
  chk("P11 a bare name that is on no PATH gives {}", #site("jnv-probes-spec-no-such-python").paths == 0)
  -- a relative path with a slash is taken from the current directory
  local cwd = vim.fn.getcwd()
  vim.fn.mkdir(WORK .. "/p11rel/bin", "p")
  mkpy("p11rel", WORK .. "/p11rel/bin")
  vim.cmd("cd " .. vim.fn.fnameescape(WORK .. "/p11rel"))
  local rr = site("bin/pyw")
  chk("P11 a relative path with a slash is probed from the current directory", rr.procs == 1 and has_site(rr.paths), vim.inspect(rr.paths))
  chk("P11 and kept: the next call is a hit", start("bin/pyw").hit == true)
  vim.cmd("cd " .. vim.fn.fnameescape(cwd))
  idle()
end

-- ── P12 names in any script, in any locale ──────────────────────────────

do
  local function U(...)
    local t = {}
    for _, c in ipairs({ ... }) do t[#t + 1] = vim.fn.nr2char(c) end
    return table.concat(t)
  end
  local names = {
    cjk = U(0x6797, 0x6A8E) .. " " .. U(0x65E5, 0x672C, 0x8A9E) .. "/site-packages",
    marks = "cafe" .. U(0x301) .. " n" .. U(0x303) .. "/site-packages",
    emoji = "pkg " .. U(0x1F600, 0x1F468, 0x200D, 0x1F469) .. "/site-packages",
    rtl = U(0x5E2, 0x5D1, 0x5E8, 0x5D9, 0x5EA) .. " " .. U(0x645, 0x631, 0x62D, 0x628, 0x627) .. "/dist-packages",
  }
  local expected, dirs = {}, {}
  for k, v in pairs(names) do
    local d = WORK .. "/p12/" .. v
    vim.fn.mkdir(d, "p")
    dirs[#dirs + 1] = d
    expected[k] = d
  end
  table.sort(dirs)
  local pythonpath = table.concat(dirs, ":")
  local function probe_with(extra_env, py)
    local got
    with_env(vim.tbl_extend("force", { PYTHONPATH = pythonpath }, extra_env or {}), function()
      got = site(py)
    end)
    return got
  end
  local function has_all(paths)
    for _, d in ipairs(dirs) do
      if not vim.tbl_contains(paths, d) then return false, d end
    end
    return true
  end
  local py = mkpy("p12utf8")
  local r = probe_with({}, py)
  local okall, missing = has_all(r.paths)
  chk("P12 CJK, combining marks, emoji (a ZWJ sequence) and right-to-left directories come through byte for byte", okall, tostring(missing) .. " in " .. vim.inspect(r.paths))
  idle()
  Probes._reset_memory()
  local again
  with_env({ PYTHONPATH = pythonpath }, function() again = start(py) end)
  chk("P12 and out of the file in the next session", again.hit == true and same_list(again.paths, r.paths), vim.inspect(again.paths))
  local pyc = mkpy("p12c")
  local rc = probe_with({ LC_ALL = "C", LANG = "C", LC_CTYPE = false }, pyc)
  local okc, missc = has_all(rc.paths)
  chk("P12 the same in the C locale", okc, tostring(missc) .. " in " .. vim.inspect(rc.paths))
  local pyl = mkpy("p12l")
  local rl = probe_with({ LC_ALL = "en_US.ISO8859-1", LANG = "en_US.ISO8859-1" }, pyl)
  local okl, missl = has_all(rl.paths)
  chk("P12 and in a Latin-1 locale", okl, tostring(missl) .. " in " .. vim.inspect(rl.paths))
  -- a path with bytes that are not UTF-8 is kept as it is
  local bad = WORK .. "/p12bad\255/site-packages"
  local pyb = mkpy("p12bad")
  local rb
  with_env({ PYTHONPATH = bad }, function() rb = site(pyb) end)
  chk("P12 a path with a byte that is not UTF-8 comes through as it is", vim.tbl_contains(rb.paths, bad), vim.inspect(rb.paths))
  -- JSON escapes of a fixed answer: BMP and a surrogate pair, raw and escaped
  local esc = mkfake("p12esc", '{"paths":["/u/\\u6797/site-packages","/u/\\ud83d\\ude00/site-packages","/u/' .. U(0x1F600) .. '/site-packages"],"prefix":"/p","user_site":null}')
  local re = site(esc)
  local lin, grin = vim.fn.nr2char(0x6797), vim.fn.nr2char(0x1F600)
  chk("P12 escaped and raw forms of CJK and of an emoji beyond the BMP decode to the same text",
      same_list(re.paths, { "/u/" .. lin .. "/site-packages", "/u/" .. grin .. "/site-packages", "/u/" .. grin .. "/site-packages" }), vim.inspect(re.paths))
  idle()
end

-- ── P13 an interpreter replaced while its probe runs ────────────────────

do
  local py = WORK .. "/p13/pyw"
  write(py, '#!/bin/sh\nsleep 0.4\nexec "$JNV_KERNEL_PYTHON" "$@"\n', true)
  local r = start(py)
  touch(py)
  finish(r)
  chk("P13 the answer is given", r.n == 1 and has_site(r.paths), vim.inspect(r.paths))
  idle()
  chk("P13 but it is not kept: the next call probes again", site(py).procs == 1)
  idle()
  chk("P13 and that one, with nothing changed meanwhile, is kept", start(py).hit == true)
end

-- ── P14 one home, two machines ──────────────────────────────────────────

do
  -- One home directory, and with it this cache and the plugin's own build,
  -- shared by two machines that do not run the same files (an x86_64 login
  -- node and an aarch64 GPU node on one network home). Machine A is this one
  -- under another name; machine B is this one under a third name with
  -- JNV_SPEC_MACHINE_B set, where the files below fail the way a binary of
  -- another architecture does. What one machine was told is never the
  -- other's answer, and each keeps its own.
  local real_host, real_libc = Probes._host, Probes._libc
  local here = type(real_host) == "function" and real_host() or ""
  local u = uv.os_uname()
  chk("P14 a machine is named by its host name, system, release and processor",
      here == ("%s %s %s %s"):format(uv.os_gethostname(), u.sysname, u.release, u.machine)
      and u.sysname ~= "" and u.release ~= "" and u.machine ~= "", here)
  -- and by its C library: the file each dynamic loader the ABIs fix resolves
  -- to, and what that file looks like (this list is the spec's own: the
  -- loaders of the systems the suite runs on)
  local libc_here = type(real_libc) == "function" and real_libc() or ""
  local found = 0
  for _, ld in ipairs({ "/usr/lib/dyld", "/lib64/ld-linux-x86-64.so.2", "/lib/ld-linux-aarch64.so.1",
                        "/lib/ld-musl-x86_64.so.1", "/lib/ld-musl-aarch64.so.1" }) do
    local real = uv.fs_realpath(ld)
    local st = real and uv.fs_stat(real)
    if st then
      found = found + 1
      chk("P14 the C library names the loader " .. ld .. ": the file it resolves to and its size and time",
          libc_here:find(ld .. "=" .. real .. " file:", 1, true) ~= nil
          and libc_here:find(":" .. st.size .. ":", 1, true) ~= nil and libc_here:find(":" .. st.mtime.sec .. ":", 1, true) ~= nil,
          libc_here)
    end
  end
  chk("P14 this system has a loader the C library is named by", found > 0, libc_here)
  -- what the loader resolves to now: touched, retargeted or gone, the C
  -- library is another
  local real_loaders = Probes.LOADERS
  local ldir = WORK .. "/p14ld"
  write(ldir .. "/libc-1.so", "one\n")
  write(ldir .. "/libc-2.so", "two\n")
  assert(uv.fs_symlink(ldir .. "/libc-1.so", ldir .. "/ld.so"))
  Probes.LOADERS = { ldir .. "/ld.so", ldir .. "/not-here.so" }
  local l1 = Probes._libc and Probes._libc() or ""
  touch(ldir .. "/libc-1.so")
  local l2 = Probes._libc and Probes._libc() or ""
  assert(uv.fs_unlink(ldir .. "/ld.so"))
  assert(uv.fs_symlink(ldir .. "/libc-2.so", ldir .. "/ld.so"))
  local l3 = Probes._libc and Probes._libc() or ""
  assert(uv.fs_unlink(ldir .. "/ld.so"))
  local l4 = Probes._libc and Probes._libc() or "?"
  Probes.LOADERS = real_loaders
  chk("P14 a loader touched, retargeted or gone is another C library",
      l1:find(uv.fs_realpath(ldir .. "/libc-1.so"), 1, true) ~= nil and not l1:find("not-here", 1, true)
      and l2 ~= l1 and l3 ~= l2 and l3:find(uv.fs_realpath(ldir .. "/libc-2.so"), 1, true) ~= nil and l4 == "",
      vim.inspect({ l1, l2, l3, l4 }))
  -- the C library is named in a key by a digest of it: 32-bit FNV-1a, then
  -- the same backwards; near names never share one
  local dg = Probes._digest or function() return "" end
  chk("P14 the digest is FNV-1a (published values of the first half)",
      dg(""):sub(1, 8) == "811c9dc5" and dg("a"):sub(1, 8) == "e40c292c" and dg("foobar"):sub(1, 8) == "bf9cf968"
      and #dg("foobar") == 16 and dg("foobar"):match("^%x+$") ~= nil, vim.inspect({ dg(""), dg("a"), dg("foobar") }))
  local seen_d, clash = {}, nil
  for i = 1, 2000 do
    local name = ("/lib/ld-linux-aarch64.so.1=/usr/lib/ld-linux-aarch64.so.1 file:%d:201344:33261:%d:0"):format(589357 + i, 1782769072 + i % 7)
    local d = dg(name)
    if seen_d[d] then clash = { seen_d[d], name } end
    seen_d[d] = name
  end
  chk("P14 and 2000 C libraries that differ in an inode or a time have 2000 digests", clash == nil, vim.inspect(clash))
  -- costarring and liquid are a published 32-bit FNV-1a collision: the first
  -- half agrees (so it is computed exactly), the second tells them apart
  chk("P14 two names with one 32-bit FNV-1a (costarring, liquid) have two digests",
      dg("costarring"):sub(1, 8) == dg("liquid"):sub(1, 8) and dg("costarring") ~= dg("liquid"),
      vim.inspect({ dg("costarring"), dg("liquid") }))
  local A, B = "jnv-spec-a Linux x86_64", "jnv-spec-b Linux aarch64"
  -- on(machine) stands for a machine with this system's C library,
  -- on(machine, libc) for one with that C library
  local function on(machine, libc)
    Probes._host = function() return machine end
    Probes._libc = libc and function() return libc end or real_libc
    Probes._reset_memory()
  end
  local function on_b(f) with_env({ JNV_SPEC_MACHINE_B = "1" }, f) end
  local ONLY_A = "if [ -n \"$JNV_SPEC_MACHINE_B\" ]; then echo 'cannot execute binary file: Exec format error' >&2; exit 126; fi\n"

  -- the core: built on A, it does not run on B
  local only_a = WORK .. "/p14a/jupynvim-core"
  write(only_a, "#!/bin/sh\necho run >> '" .. WORK .. "/p14a/runs'\n" .. ONLY_A .. "echo 'jupynvim-core 1.4.0'\n", true)
  on(A)
  local va = Probes.core_version(only_a)
  idle()
  chk("P14 machine A runs the core once and keeps its version", va == "1.4.0" and runs("p14a") == 1, vim.inspect({ va, runs("p14a") }))
  on(B)
  local vb, eb
  on_b(function() vb, eb = Probes.core_version(only_a) end)
  chk("P14 machine B, sharing the cache, runs the core itself and gets its error, not A's version",
      vb == nil and runs("p14a") == 2 and tostring(eb):find("Exec format error", 1, true) ~= nil, vim.inspect({ vb, eb, runs("p14a") }))
  on_b(function() vb = Probes.core_version(only_a) end)
  chk("P14 and nothing is kept for B: it runs it again", vb == nil and runs("p14a") == 3, vim.inspect({ vb, runs("p14a") }))
  idle()
  on(A)
  local na = runs("p14a")
  chk("P14 A's version is still A's: A runs nothing", Probes.core_version(only_a) == "1.4.0" and runs("p14a") == na, runs("p14a") - na)

  -- the same with a Neovim of its own on each machine
  local nc = runs("p14a")
  local jb = child("core", only_a, { JNV_PROBES_SPEC_HOST = B, JNV_SPEC_MACHINE_B = "1" })
  chk("P14 a Neovim on B runs the core and gets no version", jb ~= nil and jb.procs == 1 and jb.version == nil and runs("p14a") == nc + 1,
      vim.inspect({ jb, runs("p14a") - nc }))
  nc = runs("p14a")
  local ja = child("core", only_a, { JNV_PROBES_SPEC_HOST = A })
  chk("P14 a Neovim on A runs nothing and gets A's version", ja ~= nil and ja.procs == 0 and ja.version == "1.4.0" and runs("p14a") == nc,
      vim.inspect({ ja, runs("p14a") - nc }))

  -- what a user on B meets: the plugin's own build, which A ran and kept,
  -- does not run on B, and locate_core says so, as it does with no cache.
  -- on_a and on_b_ put the session on the two machines; name is the case's.
  local J = require("jupynvim")
  local function locate_on(name, on_a, on_b_)
    local root = WORK .. "/" .. name .. "root"
    local manifest = '[package]\nname = "%s"\nversion = "1.4.0"\nedition = "2021"\n'
    write(root .. "/core/Cargo.toml", manifest:format("jupynvim-core"))
    write(root .. "/core/native/Cargo.toml", manifest:format("libjupynvim"))
    local built = root .. "/core/target/release/jupynvim-core"
    vim.fn.mkdir(WORK .. "/" .. name .. "built", "p")
    write(built, "#!/bin/sh\necho run >> '" .. WORK .. "/" .. name .. "built/runs'\n" .. ONLY_A .. "echo 'jupynvim-core 1.4.0'\n", true)
    local real_root, real_bg = J._plugin_root, Install.run_lib_background
    local real_auto, real_core_path = J.config.auto_install, J.config.core_path
    J._plugin_root = function() return root end
    Install.run_lib_background = function() return false end
    J.config.auto_install, J.config.core_path = false, nil
    local ok_a, got_a, ok_b, got_b
    -- no jupynvim-core on PATH, so the plugin's build is the only one
    with_env({ PATH = "/usr/bin:/bin" }, function()
      on_a()
      ok_a, got_a = pcall(J._locate_core)
      idle()
      on_b_()
      on_b(function() ok_b, got_b = pcall(J._locate_core) end)
    end)
    J._plugin_root, Install.run_lib_background = real_root, real_bg
    J.config.auto_install, J.config.core_path = real_auto, real_core_path
    J._reset_install_tried()
    idle()
    return ok_a, got_a, ok_b, got_b, built, runs(name .. "built")
  end
  local ok_a, got_a, ok_b, got_b, built, nbuilt = locate_on("p14", function() on(A) end, function() on(B) end)
  chk("P14 on A locate_core returns the plugin's build", ok_a and got_a == built, vim.inspect({ ok_a, got_a }))
  chk("P14 on B locate_core runs the build and finds that it does not run here, and why",
      not ok_b and tostring(got_b):find("does not run here (cannot execute binary file: Exec format error)", 1, true) ~= nil
      and nbuilt == 2, vim.inspect({ ok_b, got_b, nbuilt }))

  -- a core both machines run: once on each, then kept on each
  local both = mkcore("p14both", "1.4.1")
  on(A); Probes.core_version(both); idle()
  on(B); Probes.core_version(both); idle()
  on(A); local hb_a = Probes.core_version(both)
  on(B); local hb_b = Probes.core_version(both)
  chk("P14 a core both machines run is run once on each and then kept on each",
      hb_a == "1.4.1" and hb_b == "1.4.1" and runs("p14both") == 2, runs("p14both"))
  local jf = cache_json()
  on(A); local ka = K(uv.fs_realpath(both))
  on(B); local kb = K(uv.fs_realpath(both))
  chk("P14 the file has an entry for each machine", jf and ka ~= kb and jf.core[ka] ~= nil and jf.core[kb] ~= nil,
      vim.inspect(jf and vim.tbl_keys(jf.core)))

  -- the interpreter: one in the shared home that runs on A only
  local py_a = WORK .. "/p14py/pyw"
  write(py_a, "#!/bin/sh\n" .. ONLY_A .. 'exec "$JNV_KERNEL_PYTHON" "$@"\n', true)
  on(A)
  local ra = site(py_a)
  idle()
  chk("P14 machine A probes its interpreter", ra.procs == 1 and has_site(ra.paths), vim.inspect(ra.paths))
  on(B)
  local rb
  on_b(function() rb = site(py_a) end)
  chk("P14 machine B probes it itself: it does not run there, so no directories",
      rb.procs == 1 and rb.hit == false and #rb.paths == 0, vim.inspect({ rb.procs, rb.hit, rb.paths }))
  idle()
  on(A)
  local ra2 = site(py_a)
  chk("P14 and A's answer is still A's", ra2.procs == 0 and ra2.hit == true and same_list(ra2.paths, ra.paths), vim.inspect({ ra2.procs, ra2.paths }))
  -- one both machines run: probed once on each, then kept on each
  local py_both = mkpy("p14pyboth")
  on(A); local s1 = site(py_both); idle()
  on(B); local s2 = site(py_both); idle()
  on(A); local s3 = site(py_both)
  on(B); local s4 = site(py_both)
  chk("P14 an interpreter both machines run is probed once on each, then kept on each",
      s1.procs == 1 and s2.procs == 1 and s3.procs == 0 and s4.procs == 0 and s3.hit and s4.hit and same_list(s1.paths, s2.paths),
      vim.inspect({ s1.procs, s2.procs, s3.procs, s4.procs }))

  -- One host name, system and processor, two C libraries: a container and
  -- the machine it runs on (Apptainer keeps the host's name and binds the
  -- home; Docker does with --network host). A core built in the container
  -- needs its newer C library and does not load on the host; each asks for
  -- itself, as two machines do, and keeps its own answer.
  local H = "jnv-spec-same Linux aarch64"
  local LX = "/lib/ld-linux-aarch64.so.1=/usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1 file:11:201344:33261:1782769072:0"
  local LY = "/lib/ld-linux-aarch64.so.1=/usr/lib64/ld-linux-aarch64.so.1 file:22:187776:33261:1788445204:0"
  local only_x = WORK .. "/p14x/jupynvim-core"
  write(only_x, "#!/bin/sh\necho run >> '" .. WORK .. "/p14x/runs'\n" .. ONLY_A .. "echo 'jupynvim-core 1.4.0'\n", true)
  on(H, LX)
  local vx = Probes.core_version(only_x)
  idle()
  chk("P14 in the container the core runs once and its version is kept", vx == "1.4.0" and runs("p14x") == 1, vim.inspect({ vx, runs("p14x") }))
  on(H, LY)
  local vy, ey
  on_b(function() vy, ey = Probes.core_version(only_x) end)
  chk("P14 on its host, same name, system and processor but another C library, it runs itself and gets its error",
      vy == nil and runs("p14x") == 2 and tostring(ey):find("Exec format error", 1, true) ~= nil, vim.inspect({ vy, ey, runs("p14x") }))
  on_b(function() vy = Probes.core_version(only_x) end)
  chk("P14 and nothing is kept for the host: it runs it again", vy == nil and runs("p14x") == 3, vim.inspect({ vy, runs("p14x") }))
  idle()
  on(H, LX)
  local nx = runs("p14x")
  chk("P14 the container's version is still the container's: it runs nothing",
      Probes.core_version(only_x) == "1.4.0" and runs("p14x") == nx, runs("p14x") - nx)
  nx = runs("p14x")
  local jy = child("core", only_x, { JNV_PROBES_SPEC_HOST = H, JNV_PROBES_SPEC_LIBC = LY, JNV_SPEC_MACHINE_B = "1" })
  chk("P14 a Neovim on the host runs the core and gets no version",
      jy ~= nil and jy.procs == 1 and jy.version == nil and runs("p14x") == nx + 1, vim.inspect({ jy, runs("p14x") - nx }))
  nx = runs("p14x")
  local jx = child("core", only_x, { JNV_PROBES_SPEC_HOST = H, JNV_PROBES_SPEC_LIBC = LX })
  chk("P14 a Neovim in the container runs nothing and gets its version",
      jx ~= nil and jx.procs == 0 and jx.version == "1.4.0" and runs("p14x") == nx, vim.inspect({ jx, runs("p14x") - nx }))
  local okx, gotx, oky, goty, builtx, nbx = locate_on("p14c", function() on(H, LX) end, function() on(H, LY) end)
  chk("P14 in the container locate_core returns the plugin's build", okx and gotx == builtx, vim.inspect({ okx, gotx }))
  chk("P14 on its host locate_core runs the build and finds that it does not run here, and why",
      not oky and tostring(goty):find("does not run here (cannot execute binary file: Exec format error)", 1, true) ~= nil
      and nbx == 2, vim.inspect({ oky, goty, nbx }))
  -- the interpreter, the same way
  local py_x = WORK .. "/p14pyx/pyw"
  write(py_x, "#!/bin/sh\n" .. ONLY_A .. 'exec "$JNV_KERNEL_PYTHON" "$@"\n', true)
  on(H, LX)
  local rx = site(py_x)
  idle()
  on(H, LY)
  local ry
  on_b(function() ry = site(py_x) end)
  idle()
  on(H, LX)
  local rx2 = site(py_x)
  chk("P14 an interpreter in the container is probed there, and on its host again: it does not run there",
      rx.procs == 1 and has_site(rx.paths) and ry.procs == 1 and ry.hit == false and #ry.paths == 0
      and rx2.procs == 0 and rx2.hit == true and same_list(rx2.paths, rx.paths),
      vim.inspect({ rx.procs, ry.procs, ry.hit, ry.paths, rx2.procs }))
  on(H, LX); local kx = K("/x")
  on(H, LY); local ky = K("/x")
  on(H, ""); local kn = K("/x")
  chk("P14 the keys of one path on the two differ, and from one with no loader", kx ~= ky and kn ~= kx and kn ~= ky,
      vim.inspect({ kx, ky, kn }))

  -- the temporary file of a write names the machine and the process, so two
  -- machines whose Neovims have the same process id never write the same one
  local real_rename, tmp_name = uv.fs_rename, nil
  uv.fs_rename = function(from, to, cb)
    tmp_name = from
    return real_rename(from, to, cb)
  end
  local function tmp_on(...)
    on(...)
    tmp_name = nil
    Probes.core_version(mkcore("p14tmp", "1.4.2"))
    idle()
    return tmp_name
  end
  local tmp_a = tmp_on(A)
  local tmp_x, tmp_y = tmp_on(H, LX), tmp_on(H, LY)
  local long = ("n"):rep(80)
  local tmp_l1, tmp_l2 = tmp_on(long .. "1 Linux aarch64", LX), tmp_on(long .. "2 Linux aarch64", LX)
  uv.fs_rename = real_rename
  local base = tmp_a and vim.fs.basename(tmp_a) or ""
  chk("P14 the temporary file is named for the machine and the process",
      base:find("jnv-spec-a", 1, true) ~= nil and base:find("." .. uv.os_getpid() .. ".tmp", 1, true) ~= nil
      and vim.fs.dirname(tmp_a) == vim.fs.dirname(Probes.file()), tmp_a)
  chk("P14 two machines that differ only in their C library, or late in a long name, name it apart",
      tmp_x and tmp_y and tmp_x ~= tmp_y and tmp_l1 and tmp_l2 and tmp_l1 ~= tmp_l2
      and vim.fs.basename(tmp_x):find("jnv-spec-same", 1, true) ~= nil,
      vim.inspect({ tmp_x, tmp_y, tmp_l1, tmp_l2 }))
  chk("P14 and it is gone after the write", #cache_tmp_files() == 0, vim.inspect(cache_tmp_files()))

  -- the machine's part of a key ends at its first line break, whatever the name
  on("jnv\nspec Linux x86_64")
  local kk = K("/x")
  chk("P14 a machine name with a line break in it cannot end its part of a key early",
      select(2, kk:gsub("\n", "")) == 1 and kk:sub(-3) == "\n/x", vim.inspect(kk))
  -- a machine that cannot be named is still answered
  Probes._host = function() error("no name") end
  Probes._reset_memory()
  local ok_n, vn = pcall(Probes.core_version, both)
  chk("P14 a machine that cannot be named is still answered", ok_n and vn == "1.4.1", vim.inspect({ ok_n, vn }))
  idle()
  -- and so is one whose C library cannot be named
  Probes._host = real_host
  Probes._libc = function() error("no loader") end
  Probes._reset_memory()
  local ok_l, vl = pcall(Probes.core_version, both)
  chk("P14 a machine whose C library cannot be named is still answered", ok_l and vl == "1.4.1", vim.inspect({ ok_l, vl }))
  idle()

  Probes._host, Probes._libc = real_host, real_libc
  Probes._reset_memory()
end

-- ── P15 a probe that still runs when its Neovim quits ───────────────────
-- A Neovim of its own asks an interpreter that answers only after 30 s and quits
-- at once. A process vim.system started outlives the Neovim that started it
-- unless the plugin stops it: the probe must be gone right after the quit.

do
  local slow = WORK .. "/p15/pyw"
  write(slow, "#!/bin/sh\nexec perl -e 'alarm 60; select(undef, undef, undef, 30)'\n", true)
  local pidfile = WORK .. "/p15/pid"
  local code = table.concat({
    "vim.opt.runtimepath:prepend(" .. ("%q"):format(REPO) .. ")",
    "package.path = " .. ("%q"):format(REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;") .. " .. package.path",
    "local real = vim.system",
    "local pid",
    "vim.system = function(...) local o = real(...) pid = pid or o.pid return o end",
    "require('jupynvim.backend.probes').site_paths(" .. ("%q"):format(slow) .. ", function() end)",
    "local f = assert(io.open(" .. ("%q"):format(pidfile) .. ", 'w')) f:write(tostring(pid)) f:close()",
    "vim.cmd('qa!')",
  }, "\n")
  local res = uncounted(function()
    return real_system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "--cmd", "lua " .. code },
      { text = true, env = { XDG_CACHE_HOME = WORK .. "/p15/cache" }, timeout = 60000 }):wait(60000)
  end)
  local pid = tonumber(slurp(pidfile) or "")
  chk("P15 the Neovim of its own started the probe and quit", res.code == 0 and pid ~= nil,
      vim.inspect({ res.code, pid, res.stderr }))
  local function alive() return pid ~= nil and uv.kill(pid, 0) == 0 end
  -- a killed probe is reaped by the process that inherits it, at once
  local gone = pump(function() return not alive() end, 3000)
  chk("P15 the probe is stopped with the Neovim that started it, not left to run", gone, "pid " .. tostring(pid))
  if alive() then uv.kill(pid, "sigkill") end
end

-- the stand-ins are put back, the work folder is removed
vim.system, vim.wait, vim.fn.system, vim.fn.systemlist = real_system, real_wait, real_fn_system, real_fn_systemlist
vim.fn.delete(WORK, "rf")

io.write(fails == 0 and "probes_spec: all ok\n" or ("probes_spec: " .. fails .. " FAIL\n"))
vim.cmd(fails == 0 and "qa!" or "cquit 1")
