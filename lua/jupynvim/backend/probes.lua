-- Answers of child processes the open path used to wait for, kept in a file
-- so that a second open, in this session or in the next, asks nobody:
--
--   site_paths(py, cb)   the site-packages directories of an interpreter
--   core_version(bin)    the version a jupynvim-core binary reports
--
-- An answer is kept for as long as what it was read from has not changed.
-- For an interpreter that is the interpreter itself (its lstat and stat, so a
-- replaced symlink or an upgraded binary both count), the pyvenv.cfg beside
-- it, one directory up and in its prefix, the user site directory (it joins
-- sys.path once it exists), and the environment Python reads (PYTHON*
-- variables and HOME). For a core it is the stat of the binary the name
-- resolves to. A probe that failed gives nothing to keep, and a core run that
-- finds no version drops what was kept for that binary.
--
-- An answer is kept per machine. One home directory, and with it this file
-- and the plugin's own build, can be shared by machines that do not run the
-- same files (x86_64 and aarch64 hosts on one network home, or hosts with
-- different C libraries); each machine asks once for itself. A machine is
-- named by its host name, system, release and processor and by the C library
-- its programs are loaded with: a container shares the first four with the
-- machine it runs on (Apptainer keeps the host's name and binds the home,
-- Docker does with --network host) but not its C library.
--
-- The file is read once per session. It is written after a new entry, off the
-- caller's path, atomically (a temporary file renamed into place) and merged
-- with what another session wrote in the meantime.
local uv = vim.uv or vim.loop
local bit = require("bit")

local M = {}

M.PROBE_TIMEOUT_MS = 10000
-- entries kept per kind; the oldest go first
M.MAX_ENTRIES = 64
-- a file bigger than this is not read
M.MAX_FILE_BYTES = 1048576

M.stats = {
  probes = 0,       -- interpreter probe processes started
  hits = 0,         -- site_paths answered from the cache
  core_probes = 0,  -- jupynvim-core --version runs
  core_hits = 0,    -- core_version answered from the cache
  loads = 0,        -- the cache file read
  writes = 0,       -- the cache file written
}

-- How a path is looked at. A test stands in for these.
function M._stat(path) return uv.fs_stat(path) end
function M._lstat(path) return uv.fs_lstat(path) end

-- The machine this session runs on: its name, system, the system's release
-- and processor. On macOS the C library is part of the system and its release
-- names it. Read once per session. A test stands in for it.
function M._host()
  local u = uv.os_uname() or {}
  return ("%s %s %s %s"):format(uv.os_gethostname() or "", u.sysname or "", u.release or "", u.machine or "")
end

-- The dynamic loaders the ELF ABIs fix for glibc and musl on the processors
-- Linux runs on, and those of macOS and FreeBSD. Every dynamically linked
-- program here, a core built here or an interpreter, is loaded by one of
-- them, with the C library that comes with it.
M.LOADERS = {
  "/lib64/ld-linux-x86-64.so.2", "/lib/ld-linux-aarch64.so.1", "/lib/ld-linux-aarch64_be.so.1",
  "/lib/ld-linux-armhf.so.3", "/lib/ld-linux.so.3", "/lib/ld-linux.so.2", "/libx32/ld-linux-x32.so.2",
  "/lib64/ld64.so.2", "/lib64/ld64.so.1", "/lib/ld64.so.1", "/lib/ld.so.1", "/lib64/ld-linux.so.2",
  "/lib/ld-linux-riscv64-lp64d.so.1", "/lib64/ld-linux-loongarch-lp64d.so.1",
  "/lib/ld-musl-x86_64.so.1", "/lib/ld-musl-aarch64.so.1", "/lib/ld-musl-armhf.so.1", "/lib/ld-musl-arm.so.1",
  "/lib/ld-musl-i386.so.1", "/lib/ld-musl-powerpc64le.so.1", "/lib/ld-musl-riscv64.so.1", "/lib/ld-musl-s390x.so.1",
  "/lib/ld-musl-loongarch64.so.1", "/usr/lib/dyld", "/libexec/ld-elf.so.1",
}

-- Printed by the interpreter: every sys.path entry, its prefix and its user
-- site directory. Written as UTF-8 bytes whatever the locale, with the bytes
-- of a path that is not UTF-8 kept as they are.
local PROBE = table.concat({
  "import sys, site, json",
  "try:",
  "    us = site.getusersitepackages() if site.ENABLE_USER_SITE else None",
  "except Exception:",
  "    us = None",
  "s = json.dumps({'paths': [p for p in sys.path if p], 'prefix': sys.prefix, 'user_site': us}, ensure_ascii=False)",
  "sys.stdout.buffer.write(s.encode('utf-8', 'surrogateescape') + b'\\n')",
}, "\n")

-- ── what a path looks like now ──────────────────────────────────────────

-- "" for a path that is not there; otherwise what a change of the file shows
-- in: kind, inode, size, permissions and modification time.
local function sig_of(stat, path)
  local s = stat(path)
  if not s then return "" end
  local mt = s.mtime or {}
  return ("%s:%s:%s:%s:%s:%s"):format(s.type or "?", s.ino or 0, s.size or 0, s.mode or 0, mt.sec or 0, mt.nsec or 0)
end

-- The C library this session's programs are loaded with: the file each loader
-- that is here resolves to, and what that file looks like now. Read once per
-- session. A test stands in for it.
function M._libc()
  local out = {}
  for _, p in ipairs(M.LOADERS) do
    local real = uv.fs_realpath(p)
    if real then out[#out + 1] = p .. "=" .. real .. " " .. sig_of(uv.fs_stat, real) end
  end
  return table.concat(out, "\n")
end

-- The environment Python reads for sys.path: PYTHON* (PYTHONPATH, PYTHONHOME,
-- PYTHONUSERBASE, PYTHONNOUSERSITE and the rest) and HOME, which the user
-- site directory is under.
local function env_sig()
  local env = uv.os_environ()
  local keys = {}
  for k in pairs(env) do
    if k:sub(1, 6) == "PYTHON" then keys[#keys + 1] = k end
  end
  table.sort(keys)
  local out = { "HOME=" .. (env.HOME or "") }
  for _, k in ipairs(keys) do out[#out + 1] = k .. "=" .. env[k] end
  return table.concat(out, "\n")
end

-- An absolute path for a command: a name with a slash is taken as given, a
-- bare name is looked up on PATH. nil when there is no such command.
local function command_path(cmd)
  if type(cmd) ~= "string" or cmd == "" then return nil end
  if cmd:find("/", 1, true) or cmd:find("\\", 1, true) then
    return vim.fn.fnamemodify(cmd, ":p")
  end
  local p = vim.fn.exepath(cmd)
  return p ~= "" and p or nil
end

-- ── the file ────────────────────────────────────────────────────────────

function M.file()
  return vim.fn.stdpath("cache") .. "/jupynvim/probes.json"
end

local function good_site(e)
  if type(e) ~= "table" or type(e.lst) ~= "string" or type(e.st) ~= "string" or type(e.env) ~= "string"
    or type(e.paths) ~= "table" or type(e.watch) ~= "table" then
    return false
  end
  for _, p in ipairs(e.paths) do
    if type(p) ~= "string" then return false end
  end
  for _, w in ipairs(e.watch) do
    if type(w) ~= "table" or type(w[1]) ~= "string" or type(w[2]) ~= "string" then return false end
  end
  return true
end

local function good_core(e)
  return type(e) == "table" and type(e.sig) == "string" and type(e.version) == "string"
end

local function read_file(path)
  local fd = uv.fs_open(path, "r", 438)
  if not fd then return nil end
  local st = uv.fs_fstat(fd)
  local data
  if st and st.type == "file" and st.size <= M.MAX_FILE_BYTES then data = uv.fs_read(fd, st.size, 0) end
  uv.fs_close(fd)
  return data
end

-- The entries of the cache file that are well formed, or empty tables.
local function read_disk()
  local out = { site = {}, core = {} }
  local data = read_file(M.file())
  if not data then return out end
  local ok, j = pcall(vim.json.decode, data, { luanil = { object = true, array = true } })
  if not ok or type(j) ~= "table" or j.v ~= 1 then return out end
  for kind, good in pairs({ site = good_site, core = good_core }) do
    if type(j[kind]) == "table" then
      for k, e in pairs(j[kind]) do
        if type(k) == "string" and good(e) then out[kind][k] = e end
      end
    end
  end
  return out
end

-- What this session knows: the file as it was read, and what it added; the
-- machine it runs on (host, the part of every key, and tag, the part of the
-- name of a temporary file); and the core versions it found wrong, by key,
-- with the stat of the binary they were found wrong for, so that a merge with
-- the file does not bring them back.
local mem

-- src's entries into dst, the newer entry of a key staying
local function absorb(dst, src)
  for k, e in pairs(src) do
    local cur = dst[k]
    if cur == nil or (tonumber(e.at) or 0) > (tonumber(cur.at) or 0) then dst[k] = e end
  end
end

-- keep the newest MAX_ENTRIES
local function trim(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  local extra = #keys - M.MAX_ENTRIES
  if extra <= 0 then return end
  table.sort(keys, function(a, b)
    local ta, tb = tonumber(t[a].at) or 0, tonumber(t[b].at) or 0
    if ta ~= tb then return ta < tb end
    return a < b
  end)
  for i = 1, extra do t[keys[i]] = nil end
end

-- 16 hex digits that name a string: 32-bit FNV-1a over its bytes, then over
-- them backwards. It keeps a key short and is no security measure. (The
-- product h * 16777619 is taken as h * 2^24 + h * 403 so that it stays exact
-- in a double; vim.fn.sha256 would cost 2 ms on its first call, a self test.)
local function digest(s)
  local a, b = 0x811c9dc5, 0x811c9dc5
  local n = #s
  for i = 1, n do
    a = bit.bxor(a, s:byte(i))
    a = bit.tobit(bit.lshift(a, 24) + a * 403)
    b = bit.bxor(b, s:byte(n + 1 - i))
    b = bit.tobit(bit.lshift(b, 24) + b * 403)
  end
  return bit.tohex(a) .. bit.tohex(b)
end
M._digest = digest

-- The machine as the key and the temporary file name it: what _host gives
-- (control characters replaced), then the digest of its C library. The tag is
-- the start of that name in file name characters and a digest of all of it,
-- so two machines never share one however long the name.
local function machine()
  local okh, host = pcall(M._host)
  host = (okh and type(host) == "string" and host or "?"):gsub("%c", "?")
  local okl, libc = pcall(M._libc)
  libc = okl and type(libc) == "string" and libc or "?"
  local name = host .. " " .. digest(libc)
  local tag = (host:gsub("[^%w%.%-_]", "-")):sub(1, 32) .. "-" .. digest(name):sub(1, 12)
  return name, tag
end

local function load()
  if mem then return mem end
  local host, tag = machine()
  mem = { site = {}, core = {}, host = host, tag = tag, dropped = {} }
  M.stats.loads = M.stats.loads + 1
  local disk = read_disk()
  absorb(mem.site, disk.site)
  absorb(mem.core, disk.core)
  trim(mem.site)
  trim(mem.core)
  return mem
end

-- Forget what was read, as a new session would: the next call reads the file.
function M._reset_memory()
  mem = nil
end

-- The key of an interpreter or a binary in the file: this machine, then the
-- absolute path. The machine's name has no line break (machine replaces
-- control characters, and its C library part is hex digits), so the first
-- one ends it.
local function key(path)
  return load().host .. "\n" .. path
end
M._key = key

-- A write is scheduled once whatever number of entries come in, and one is
-- written at a time; entries that arrive during a write go out in the next.
local persist_pending, writing, dirty = false, false, false

function M._idle()
  return not (persist_pending or writing or dirty)
end

local schedule_persist

local function write_done(ok)
  vim.schedule(function()
    writing = false
    if ok then M.stats.writes = M.stats.writes + 1 end
    if dirty then
      dirty = false
      schedule_persist()
    end
  end)
end

-- the bytes of `data` to `fd` from `off`, then `cb(err)`
local function write_all(fd, data, off, cb)
  uv.fs_write(fd, data, off, function(err, n)
    if err or not n then return cb(err or "short write") end
    off = off + n
    if off >= #data then return cb(nil) end
    write_all(fd, data, off, cb)
  end)
end

local function persist()
  persist_pending = false
  if writing then
    dirty = true
    return
  end
  local path = M.file()
  local m = load()
  -- other sessions write too: what they added since the file was read joins
  -- this session's entries, the newer entry of a key staying
  local disk = read_disk()
  for k, s in pairs(m.dropped) do
    if disk.core[k] and disk.core[k].sig == s then disk.core[k] = nil end
  end
  absorb(m.site, disk.site)
  absorb(m.core, disk.core)
  trim(m.site)
  trim(m.core)
  local ok, data = pcall(vim.json.encode, { v = 1, site = m.site, core = m.core })
  if not ok then return end
  local dir = vim.fs.dirname(path)
  if not uv.fs_stat(dir) then pcall(vim.fn.mkdir, dir, "p") end
  -- named for the machine and the process: Neovims on two machines that
  -- share this directory can have the same process id
  local tmp = ("%s.%s.%d.tmp"):format(path, m.tag, uv.os_getpid())
  writing = true
  uv.fs_open(tmp, "w", 384, function(oerr, fd)
    if oerr or not fd then return write_done(false) end
    write_all(fd, data, 0, function(werr)
      uv.fs_close(fd, function(cerr)
        if werr or cerr then
          return uv.fs_unlink(tmp, function() write_done(false) end)
        end
        uv.fs_rename(tmp, path, function(rerr)
          if rerr then return uv.fs_unlink(tmp, function() write_done(false) end) end
          write_done(true)
        end)
      end)
    end)
  end)
end

schedule_persist = function()
  if persist_pending then return end
  persist_pending = true
  vim.schedule(function()
    -- a write that cannot be made is nothing to tell the user about
    if not pcall(persist) then
      persist_pending, writing = false, false
    end
  end)
end

-- ── the site directories of an interpreter ──────────────────────────────

-- Where the interpreter's own configuration may be: beside it, one directory
-- up, and the same for what it resolves to (a venv's python is a symlink to
-- the python it was made from).
local function config_candidates(exe)
  local out, seen = {}, {}
  local function add(p)
    if p and not seen[p] then
      seen[p] = true
      out[#out + 1] = p
    end
  end
  local function from(path)
    local dir = vim.fs.dirname(path)
    add(dir .. "/pyvenv.cfg")
    add(vim.fs.dirname(dir) .. "/pyvenv.cfg")
  end
  from(exe)
  local real = uv.fs_realpath(exe)
  if real and real ~= exe then from(real) end
  return out
end

local function site_valid(exe, e)
  if sig_of(M._lstat, exe) ~= e.lst then return false end
  if sig_of(M._stat, exe) ~= e.st then return false end
  if env_sig() ~= e.env then return false end
  for _, w in ipairs(e.watch) do
    if sig_of(M._stat, w[1]) ~= w[2] then return false end
  end
  return true
end

-- the probes under way, by interpreter: [exe] = { cbs = {...}, proc = <vim.system object> }
local inflight = {}

-- A process vim.system started is not stopped when Neovim exits (one jobstart
-- started is): it would go on running, past its timeout, which only this Neovim
-- enforced, and for good when it hangs. So a Neovim that exits while probes run
-- stops them with SIGKILL, as native.lua does its own probe. The autocmd is made
-- with the first probe.
local leave_hooked = false
local function hook_leave()
  if leave_hooked then return end
  leave_hooked = true
  pcall(vim.api.nvim_create_autocmd, "VimLeavePre", {
    group = vim.api.nvim_create_augroup("jupynvim_probes_leave", { clear = true }),
    callback = function()
      for _, fl in pairs(inflight) do
        if fl.proc then pcall(fl.proc.kill, fl.proc, "sigkill") end
      end
    end,
  })
end

local function call_all(cbs, paths, hit)
  for _, f in ipairs(cbs) do
    local ok, err = pcall(f, vim.list_slice(paths), hit)
    if not ok then
      pcall(function() require("jupynvim.log").error("probes: a site_paths callback failed: " .. tostring(err)) end)
    end
  end
end

-- The last line of the interpreter's output that is a JSON object, decoded.
local function parse(stdout)
  local line
  for l in (stdout or ""):gmatch("[^\r\n]+") do
    if l:match("^%s*{") then line = l end
  end
  if not line then return nil end
  local ok, j = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if ok and type(j) == "table" and type(j.paths) == "table" and type(j.prefix) == "string" then return j end
  return nil
end

-- The site directories a finished probe found, kept for next time when the
-- interpreter is still the one that was looked at.
local function digest(exe, pre, res)
  local j = res and res.code == 0 and (res.signal or 0) == 0 and parse(res.stdout) or nil
  if not j then return {} end
  local kept = {}
  for _, p in ipairs(j.paths) do
    if type(p) == "string" and (p:find("site-packages", 1, true) or p:find("dist-packages", 1, true)) then
      kept[#kept + 1] = p
    end
  end
  local user_site = type(j.user_site) == "string" and j.user_site or false
  -- Kept only when the interpreter is the one that was looked at before the
  -- probe: one replaced while it ran says nothing about the new one.
  if pre.lst ~= "" and pre.st ~= "" and sig_of(M._stat, exe) == pre.st then
    local watch = {}
    for _, w in ipairs(pre.watch) do watch[#watch + 1] = w end
    local seen = {}
    for _, w in ipairs(watch) do seen[w[1]] = true end
    local function add(p)
      if not seen[p] then
        seen[p] = true
        watch[#watch + 1] = { p, sig_of(M._stat, p) }
      end
    end
    add(j.prefix .. "/pyvenv.cfg")
    if user_site then add(user_site) end
    load().site[key(exe)] = {
      at = os.time(),
      paths = kept,
      prefix = j.prefix,
      user_site = user_site,
      lst = pre.lst,
      st = pre.st,
      env = pre.env,
      watch = watch,
    }
    schedule_persist()
  end
  return kept
end

local function finish(exe, fl, pre, res)
  if inflight[exe] == fl then inflight[exe] = nil end
  local ok, kept = pcall(digest, exe, pre, res)
  call_all(fl.cbs, ok and kept or {}, false)
end

-- `cb(paths, hit)` with the interpreter's site-packages and dist-packages
-- directories, in sys.path order. Answered at once from the cache when it is
-- still valid; otherwise one probe process runs, shared by every call made
-- while it runs, and `cb` runs on the main loop when it ends. A probe that
-- fails gives {} and is not kept.
function M.site_paths(py, cb)
  assert(type(cb) == "function", "site_paths needs a callback")
  local exe = command_path(py)
  if exe then
    local e = load().site[key(exe)]
    if e and site_valid(exe, e) then
      M.stats.hits = M.stats.hits + 1
      return cb(vim.list_slice(e.paths), true)
    end
  end
  local fl = exe and inflight[exe]
  if fl then
    fl.cbs[#fl.cbs + 1] = cb
    return
  end
  fl = { cbs = { cb } }
  if not exe or vim.fn.executable(exe) ~= 1 then
    vim.schedule(function() call_all(fl.cbs, {}, false) end)
    return
  end
  inflight[exe] = fl
  local pre = { lst = sig_of(M._lstat, exe), st = sig_of(M._stat, exe), env = env_sig(), watch = {} }
  for _, p in ipairs(config_candidates(exe)) do pre.watch[#pre.watch + 1] = { p, sig_of(M._stat, p) } end
  M.stats.probes = M.stats.probes + 1
  local started, proc = pcall(vim.system, { exe, "-c", PROBE }, { text = true, timeout = M.PROBE_TIMEOUT_MS }, function(res)
    vim.schedule(function() finish(exe, fl, pre, res) end)
  end)
  if started then
    fl.proc = proc
    hook_leave()
  else
    vim.schedule(function() finish(exe, fl, pre, nil) end)
  end
end

-- ── the version of a core binary ────────────────────────────────────────

local function real_command(bin)
  if type(bin) ~= "string" or bin == "" then return nil end
  local p = bin:find("/", 1, true) and bin or vim.fn.exepath(bin)
  if p == "" then return nil end
  return uv.fs_realpath(p)
end

-- The version `bin --version` reports, and the error line when it does not
-- run, like Install._run_version gives them. The answer is kept per machine
-- and binary (the file the name resolves to) for as long as that file is not
-- changed; only a found version is kept. `opts.fresh` runs it regardless (a
-- health check wants to see the binary run) and keeps what it finds. A run
-- that finds no version drops what was kept: the binary no longer runs here.
function M.core_version(bin, opts)
  local real = real_command(bin)
  local s = real and sig_of(M._stat, real) or ""
  local k = s ~= "" and key(real) or nil
  if k and not (opts and opts.fresh) then
    local e = load().core[k]
    if e and e.sig == s then
      M.stats.core_hits = M.stats.core_hits + 1
      return e.version, ""
    end
  end
  M.stats.core_probes = M.stats.core_probes + 1
  local r = require("jupynvim.backend.install")._run_version(bin)
  -- A run tells something about the binary only when it was not cut short
  -- and the binary is still the file that was looked at before it.
  if k and not r.transient and sig_of(M._stat, real) == s then
    local m = load()
    if r.version then
      m.core[k] = { sig = s, version = r.version, at = os.time() }
      m.dropped[k] = nil
    else
      m.core[k] = nil
      m.dropped[k] = s
    end
    schedule_persist()
  end
  return r.version, r.err
end

return M
