-- The plugin's log files stay bounded: lua.log (lua/jupynvim/log.lua) and
-- core.log (the backend and its kernel guard process).
--
-- Each log has a 5 MiB cap. A write that would take the log past it first
-- copies the newest lines (at most the cap, from a line start) to <log>.1
-- and empties the log in place, so every process that has it open keeps
-- writing to the same file. A line over 65536 bytes is cut and says how
-- much was cut. New files are private (0600). A log path that is there and
-- is not a regular file (a FIFO, a directory, a device) is never opened:
-- that process logs to no file.
--
-- Every case has a cache or log dir of its own under this run's temp dir,
-- so no case reads another's log and the user's logs are never touched.
-- The cases that need a second process start a Neovim of the same build
-- (nvim -l) or the real backend (core/target/release/jupynvim-core), each
-- under an alarm.
--
-- Timings use the low-load limit when the 1-minute load is at most 8 and
-- five times it otherwise, and print which one applied; either is held at the
-- run's machine factor (tests/lib/suite/machine_factor.lua: 1.00 on the M3 Max
-- the limits were set on). On a GitHub runner a B18 cost over its limit but
-- within 3 times it is reported (a REPORT line) and passes (MF.report).

local fails = 0
-- A FAIL line starts on a line of its own, so run_all.sh's spec_out finds it.
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("\nFAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
-- A case whose code throws is a failure, and the cases after it still run.
local function case(name, fn)
  local t0 = vim.uv.hrtime()
  local ok, err = pcall(fn)
  if not ok then chk(name, false, tostring(err)) end
  io.write(("  time %s: %.2f s\n"):format(name:match("^L%d+") or name, (vim.uv.hrtime() - t0) / 1e9))
end

local REPO = vim.fn.getcwd()
local uv = vim.uv
local bit = require("bit")
local LOG_LUA = REPO .. "/lua/jupynvim/log.lua"
local CORE = REPO .. "/core/target/release/jupynvim-core"
local NVIM = vim.v.progpath
local CAP = 5 * 1024 * 1024
local CACHE0 = vim.env.XDG_CACHE_HOME

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

local function read_file(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local s = f:read("*a"); f:close()
  return s
end
local function write_file(p, s)
  local f = assert(io.open(p, "wb")); f:write(s); f:close()
end
local function exists(p) return uv.fs_stat(p) ~= nil end
local function size_of(p) return (uv.fs_stat(p) or {}).size end
local function mode_of(p)
  local st = uv.fs_stat(p)
  return st and ("%o"):format(bit.band(st.mode, 511)) or "no file"
end
local function kind_of(p) return (uv.fs_lstat(p) or {}).type end
local function ms_since(t0) return (uv.hrtime() - t0) / 1e6 end
local function loadavg()
  local a, b, c = uv.loadavg()
  return ("%.2f %.2f %.2f"):format(a, b, c)
end
local MF = dofile(REPO .. "/tests/lib/suite/machine_factor.lua")
local function limit(ms)
  local l = (uv.loadavg())
  local f = MF.limit(ms)
  if l <= 8 then return f, ("low-load limit %g ms%s"):format(f, MF.note()) end
  return f * 5, ("limit %g ms, five times %g ms%s at load %.2f"):format(f * 5, f, MF.note(), l)
end
local function median(t)
  table.sort(t)
  return t[math.floor((#t + 1) / 2)]
end

-- A cache dir of its own for the next lua.log: stdpath("cache") follows
-- XDG_CACHE_HOME, and log.lua reads it when it loads.
local ncase = 0
local function fresh()
  ncase = ncase + 1
  local dir = ("%s/c%d"):format(tmp, ncase)
  vim.env.XDG_CACHE_HOME = dir
  local logdir = vim.fn.stdpath("cache") .. "/jupynvim"
  vim.fn.mkdir(logdir, "p")
  return dir, logdir .. "/lua.log"
end
local function load_log() return dofile(LOG_LUA) end
local function set_cap(Log, n)
  if type(Log._set_cap) == "function" then Log._set_cap(n) end
end

-- A message that makes the written line, "[HH:MM:SS] [info] <message>" and
-- its newline, exactly 100 bytes.
local function msg(tag, i) return ("%s line %06d "):format(tag, i) .. ("x"):rep(67) end
local LINE_PAT = "^%[%d%d:%d%d:%d%d%] %[info%] (%u) line (%d%d%d%d%d%d) x+$"
-- An older log: n such lines, numbered from 1.
local function prefill(path, n)
  local t = {}
  for i = 1, n do t[i] = "[00:00:00] [info] " .. msg("O", i) .. "\n" end
  write_file(path, table.concat(t))
end
-- The lines of a log as { tag, number } pairs, and its size; nil and why
-- when a line is not whole: the file must end at a line end and each line
-- must be one 100-byte numbered line.
local function parse(path)
  local s = read_file(path)
  if not s then return nil, "no file" end
  local out = {}
  if s ~= "" and s:sub(-1) ~= "\n" then return nil, "the file does not end at a line end" end
  local pos = 1
  while pos <= #s do
    local nl = s:find("\n", pos, true)
    local line = s:sub(pos, nl - 1)
    local tag, num = line:match(LINE_PAT)
    if not tag or #line ~= 99 then
      return nil, ("line %d is not whole: %q"):format(#out + 1, line:sub(1, 120))
    end
    out[#out + 1] = { tag, tonumber(num) }
    pos = nl + 1
  end
  return out, nil, #s
end
-- True when the numbers of `tag` only go up by one through `list`.
local function consecutive(list, tag)
  local last
  for _, e in ipairs(list) do
    if e[1] == tag then
      if last and e[2] ~= last + 1 then return false, ("%d follows %d"):format(e[2], last) end
      last = e[2]
    end
  end
  return true
end
-- True when the numbers of `tag` only go up through `list`.
local function rising(list, tag)
  local last
  for _, e in ipairs(list) do
    if e[1] == tag then
      if last and e[2] <= last then return false, ("%d follows %d"):format(e[2], last) end
      last = e[2]
    end
  end
  return true
end
local function joined(a, b)
  local all = {}
  for _, e in ipairs(a or {}) do all[#all + 1] = e end
  for _, e in ipairs(b or {}) do all[#all + 1] = e end
  return all
end

-- A second Neovim that writes lines through log.lua: nvim -l writer.lua
-- <repo> <tag> <lines> <cap, 0 for the default> [<ready file> <go file>].
-- With the two files it says when it is ready and starts at the go.
local WRITER = tmp .. "/writer.lua"
write_file(WRITER, [[
local repo, tag, n, cap, ready, go = arg[1], arg[2], tonumber(arg[3]), tonumber(arg[4]), arg[5], arg[6]
local Log = dofile(repo .. "/lua/jupynvim/log.lua")
if cap > 0 and type(Log._set_cap) == "function" then Log._set_cap(cap) end
if ready then
  io.open(ready, "w"):close()
  while not vim.uv.fs_stat(go) do vim.uv.sleep(1) end
end
for i = 1, n do
  Log.info(("%s line %06d "):format(tag, i) .. ("x"):rep(67))
  if i % 10 == 0 then vim.uv.sleep(1) end
end
]])
-- A second Neovim that times its first line, then writes more than a pipe
-- holds: nvim -l probe.lua <repo>.
local PROBE = tmp .. "/probe.lua"
write_file(PROBE, [[
local Log = dofile(arg[1] .. "/lua/jupynvim/log.lua")
local t0 = vim.uv.hrtime()
local ok, err = pcall(Log.info, "the first line")
local first = (vim.uv.hrtime() - t0) / 1e6
local all = ok
for i = 1, 2000 do
  all = pcall(Log.warn, ("line %06d "):format(i) .. ("x"):rep(80)) and all
end
io.write(("PROBE first=%s ms=%.3f all=%s total=%.1f err=%s\n"):format(tostring(ok), first, tostring(all),
  (vim.uv.hrtime() - t0) / 1e6, tostring(err)))
]])
-- Runs `argv` under an alarm of `secs` seconds; `pre` is a shell prefix
-- (a umask). The result of vim.system's wait, and the time it took.
local function run_capped(secs, argv, env, stdin, pre)
  local full = { "/bin/sh", "-c", (pre or "") .. 'exec perl -e \'alarm shift; exec @ARGV\' "$@"', "sh", tostring(secs) }
  vim.list_extend(full, argv)
  local t0 = uv.hrtime()
  local res = vim.system(full, { env = env, stdin = stdin, text = true }):wait((secs + 20) * 1000)
  return res, ms_since(t0)
end
local function nvim_l(script, ...) return { NVIM, "-u", "NONE", "-i", "NONE", "-n", "-l", script, ... } end
-- True when the process ended by itself with status 0 (one the alarm
-- stopped has a signal).
local function fine(res) return res.code == 0 and res.signal == 0 end
local function show(res)
  return ("rc %s signal %s: %s%s"):format(tostring(res.code), tostring(res.signal),
    vim.trim(res.stdout or ""):sub(-200), vim.trim(res.stderr or ""):sub(-300))
end

-- ── L1 lua.log past its cap ──────────────────────────────────────────────
case("L1 a lua.log past its cap rotates", function()
  local _, logp = fresh()
  local Log = load_log()
  chk("L1 Log._set_cap is there", type(Log._set_cap) == "function")
  set_cap(Log, 4096)
  for i = 1, 300 do Log.info(msg("A", i)) end
  local cur, cerr, csize = parse(logp)
  local old, oerr, osize = parse(logp .. ".1")
  chk("L1 lua.log holds whole lines and is at most the cap of 4096 bytes", cur ~= nil and csize <= 4096, cerr or csize)
  chk("L1 lua.log.1 holds whole lines from a line start and is at most the cap", old ~= nil and osize <= 4096,
      oerr or osize)
  chk("L1 lua.log.1 holds as many of the newest lines as the cap takes", old ~= nil and osize > 4096 - 100,
      oerr or osize)
  chk("L1 the newest line is the last one of lua.log", cur ~= nil and #cur > 0 and cur[#cur][2] == 300,
      cur and #cur > 0 and cur[#cur][2])
  local all = joined(old, cur)
  local ok, why = consecutive(all, "A")
  chk("L1 lua.log.1 then lua.log are the newest lines in order, none missing between them",
      old ~= nil and cur ~= nil and ok and #all > 40 and all[#all][2] == 300, why or #all)
  chk("L1 the oldest line is in neither file", #all > 0 and all[1][2] > 1, all[1] and all[1][2])
end)

-- ── L2 a long line ───────────────────────────────────────────────────────
case("L2 a line over 65536 bytes is cut", function()
  local _, logp = fresh()
  local Log = load_log()
  Log.info(("y"):rep(1024 * 1024))
  Log.info("after the long line")
  Log.info(("z"):rep(65536 - 18))
  Log.info("a" .. ("\195\169"):rep(40000))
  local s = read_file(logp) or ""
  local lines = vim.split(s, "\n", { plain = true })
  local head = "^%[%d%d:%d%d:%d%d%] %[info%] "
  local mark = (" [cut %d bytes]"):format(18 + 1024 * 1024 - 65536)
  local l1 = lines[1] or ""
  chk("L2 a 1 MiB line is written as its first 65536 bytes and the cut mark",
      #l1 == 65536 + #mark and l1:sub(-#mark) == mark and l1:sub(1, 65536):match(head .. "y+$") ~= nil,
      ("%d bytes, ends %q"):format(#l1, l1:sub(-30)))
  chk("L2 the line after it is whole", (lines[2] or ""):match(head .. "after the long line$") ~= nil,
      (lines[2] or ""):sub(1, 80))
  local l3 = lines[3] or ""
  chk("L2 a line of exactly 65536 bytes is not cut", #l3 == 65536 and l3:match(head .. "z+$") ~= nil, #l3)
  -- 18 bytes of head, "a", then 2-byte characters: byte 65536 is the first
  -- half of one, so the line keeps 65535 bytes.
  local l4 = lines[4] or ""
  local mark4 = (" [cut %d bytes]"):format(18 + 1 + 80000 - 65535)
  chk("L2 a cut never splits a character: the line ends at the character before",
      #l4 == 65535 + #mark4 and l4:sub(-#mark4) == mark4
        and l4:sub(1, 65535):match(head .. "a[\195\169]+$") ~= nil and l4:sub(65534, 65535) == "\195\169",
      ("%d bytes, ends %q"):format(#l4, l4:sub(-30)))
  chk("L2 the file ends at a line end, four lines in all", #lines == 5 and lines[5] == "", #lines)
end)

-- ── L3 two Neovims ───────────────────────────────────────────────────────
case("L3 two Neovims writing at once", function()
  local dir, logp = fresh()
  local Log = load_log()
  set_cap(Log, 4096)
  local ready, go = tmp .. "/l3.ready", tmp .. "/l3.go"
  local full = { "perl", "-e", "alarm 60; exec @ARGV" }
  vim.list_extend(full, nvim_l(WRITER, REPO, "B", "300", "4096", ready, go))
  local child = vim.system(full, { env = { XDG_CACHE_HOME = dir }, text = true })
  local up = vim.wait(30000, function() return exists(ready) end, 5)
  write_file(go, "")
  -- The other one has begun once the log has a line.
  vim.wait(10000, function() return (size_of(logp) or 0) > 0 or exists(logp .. ".1") end, 1)
  for i = 1, 300 do
    Log.info(msg("A", i))
    if i % 10 == 0 then uv.sleep(1) end
  end
  local res = child:wait(70000)
  chk("L3 the second Neovim wrote its 300 lines", up and fine(res), show(res))
  local cur, cerr, csize = parse(logp)
  local old, oerr, osize = parse(logp .. ".1")
  chk("L3 every line of lua.log is whole, and it is at most the cap and one line", cur ~= nil and csize <= 4096 + 100,
      cerr or csize)
  chk("L3 every line of lua.log.1 is whole, and it is at most the cap", old ~= nil and osize <= 4096, oerr or osize)
  chk("L3 lua.log.1 holds a full copy, not one cut short by the other writer", old ~= nil and osize >= 2048,
      oerr or osize)
  local all = joined(old, cur)
  local oka, whya = rising(all, "A")
  local okb, whyb = rising(all, "B")
  chk("L3 each writer's lines are in the order it wrote them", cur ~= nil and old ~= nil and oka and okb, whya or whyb)
  chk("L3 the last line written is the last one of lua.log", cur ~= nil and #cur > 0 and cur[#cur][2] == 300,
      cur and #cur > 0 and cur[#cur][2])
  local na, nb = 0, 0
  for _, e in ipairs(all) do
    if e[1] == "A" then na = na + 1 else nb = nb + 1 end
  end
  io.write(("  L3 kept: %d lines of this Neovim, %d of the second\n"):format(na, nb))
end)

-- ── L4 a log already over the cap ────────────────────────────────────────
case("L4 a lua.log of 8 MiB from before", function()
  local _, logp = fresh()
  prefill(logp, 83887)
  local before = size_of(logp)
  local Log = load_log()
  Log.info(msg("A", 1))
  local cur, cerr, csize = parse(logp)
  local old, oerr, osize = parse(logp .. ".1")
  chk("L4 the old log was over 8 MiB", before == 8388700, before)
  chk("L4 the first write leaves lua.log with that one line", cur ~= nil and #cur == 1 and cur[1][1] == "A"
      and csize == 100, cerr or csize)
  chk("L4 lua.log.1 is at most 5 MiB, whole lines from a line start", old ~= nil and osize <= CAP, oerr or osize)
  chk("L4 lua.log.1 holds the newest lines of the old log: the cap less than one line, ending at its last line",
      old ~= nil and osize > CAP - 100 and old[#old][2] == 83887 and consecutive(old, "O"),
      oerr or (old and ("%d bytes, last line %d"):format(osize, old[#old][2])))
end)

-- ── L5 modes ─────────────────────────────────────────────────────────────
case("L5 new log files are private", function()
  local dir, logp = fresh()
  local res = run_capped(60, nvim_l(WRITER, REPO, "M", "60", "4096"), { XDG_CACHE_HOME = dir }, nil, "umask 022; ")
  chk("L5 a Neovim under umask 022 wrote 60 lines", fine(res), show(res))
  chk("L5 a new lua.log is 0600", mode_of(logp) == "600", mode_of(logp))
  chk("L5 a new lua.log.1 is 0600", mode_of(logp .. ".1") == "600", mode_of(logp .. ".1"))
  local left = vim.fn.glob(logp .. ".1.*", true, true)
  chk("L5 the rotation leaves no other file behind", #left == 0, table.concat(left, " "))

  -- A directory where lua.log.1 goes: the copy cannot take its place.
  local _, logp2 = fresh()
  vim.fn.mkdir(logp2 .. ".1", "p")
  local Log = load_log()
  set_cap(Log, 4096)
  for i = 1, 60 do Log.info(msg("A", i)) end
  local cur, cerr, csize = parse(logp2)
  chk("L5 a directory at lua.log.1: lua.log is emptied all the same and stays within the cap",
      cur ~= nil and csize <= 4096 and cur[#cur][2] == 60, cerr or csize)
  left = vim.fn.glob(logp2 .. ".1.*", true, true)
  chk("L5 a directory at lua.log.1: the copy is not left behind", #left == 0 and kind_of(logp2 .. ".1") == "directory"
      and #vim.fn.readdir(logp2 .. ".1") == 0, table.concat(left, " "))

  -- An empty log has nothing to copy, whatever the size of the line: the
  -- lua.log.1 from before stays.
  local _, logp3 = fresh()
  write_file(logp3 .. ".1", "kept\n")
  Log = load_log()
  set_cap(Log, 50)
  Log.info(msg("A", 1))
  cur, cerr, csize = parse(logp3)
  chk("L5 a line larger than the cap into an empty lua.log: it is written, and lua.log.1 stays as it was",
      type(Log._set_cap) == "function" and cur ~= nil and csize == 100 and read_file(logp3 .. ".1") == "kept\n",
      cerr or read_file(logp3 .. ".1"))
end)

-- ── L6 a rotation by another process ─────────────────────────────────────
case("L6 a log another process has just rotated", function()
  local _, logp = fresh()
  local Log = load_log()
  set_cap(Log, 4096)
  for i = 1, 40 do Log.info(msg("A", i)) end
  local theirs = read_file(logp)
  -- The other process, right after this one looked at the size of the log
  -- for its 41st line: it copies the log to lua.log.1, empties it and
  -- writes a line of its own.
  local real, calls = uv.fs_fstat, 0
  uv.fs_fstat = function(...)
    local st, err = real(...)
    calls = calls + 1
    if calls == 1 then
      write_file(logp .. ".1", theirs)
      local fd = assert(uv.fs_open(logp, "r+", 384))
      uv.fs_ftruncate(fd, 0)
      uv.fs_close(fd)
      fd = assert(uv.fs_open(logp, "a", 384))
      uv.fs_write(fd, "[00:00:00] [info] " .. msg("B", 1) .. "\n")
      uv.fs_close(fd)
    end
    return st, err
  end
  local ok, err = pcall(Log.info, msg("A", 41))
  uv.fs_fstat = real
  chk("L6 the 41st line is written with no error", ok, err)
  chk("L6 this Neovim looked at the size of the log before its write", calls >= 1, calls)
  chk("L6 the other process's lua.log.1 stands", theirs ~= nil and #theirs == 4000 and read_file(logp .. ".1") == theirs,
      size_of(logp .. ".1"))
  local cur, cerr = parse(logp)
  chk("L6 lua.log keeps the other process's line, then this one's",
      cur ~= nil and #cur == 2 and cur[1][1] == "B" and cur[2][1] == "A" and cur[2][2] == 41,
      cerr or (cur and #cur))
  local left = vim.fn.glob(logp .. ".1.*", true, true)
  chk("L6 no copy of this Neovim's is left behind", #left == 0, table.concat(left, " "))

  -- The same, a moment later: the other process rotates while this one
  -- writes its copy (as this one opens the file the copy goes to).
  _, logp = fresh()
  Log = load_log()
  set_cap(Log, 4096)
  for i = 1, 40 do Log.info(msg("A", i)) end
  theirs = read_file(logp)
  local real_open, opens = uv.fs_open, 0
  uv.fs_open = function(p, ...)
    if p:find("^" .. vim.pesc(logp) .. "%.1%.%d+$") then
      opens = opens + 1
      write_file(logp .. ".1", theirs)
      local fd = assert(real_open(logp, "r+", 384))
      uv.fs_ftruncate(fd, 0)
      uv.fs_close(fd)
      fd = assert(real_open(logp, "a", 384))
      uv.fs_write(fd, "[00:00:00] [info] " .. msg("B", 1) .. "\n")
      uv.fs_close(fd)
    end
    return real_open(p, ...)
  end
  ok, err = pcall(Log.info, msg("A", 41))
  uv.fs_open = real_open
  chk("L6 later: the 41st line is written with no error, and this Neovim began a copy", ok and opens == 1, err or opens)
  chk("L6 later: the other process's lua.log.1 stands", theirs ~= nil and read_file(logp .. ".1") == theirs,
      size_of(logp .. ".1"))
  cur, cerr = parse(logp)
  chk("L6 later: lua.log keeps the other process's line, then this one's",
      cur ~= nil and #cur == 2 and cur[1][1] == "B" and cur[2][1] == "A" and cur[2][2] == 41,
      cerr or (cur and #cur))
  left = vim.fn.glob(logp .. ".1.*", true, true)
  chk("L6 later: the copy this Neovim gave up is removed", #left == 0, table.concat(left, " "))
end)

-- ── L7 a log path that is not a regular file ─────────────────────────────
case("L7 a lua.log that is not a regular file", function()
  -- A FIFO nobody reads: opening it for append would wait forever.
  local dir, logp = fresh()
  vim.fn.system({ "mkfifo", logp })
  chk("L7 a FIFO is at lua.log", kind_of(logp) == "fifo", kind_of(logp))
  local res = run_capped(20, nvim_l(PROBE, REPO), { XDG_CACHE_HOME = dir })
  local first = tonumber((res.stdout or ""):match("PROBE first=true ms=([%d.]+) all=true"))
  local lim, which = limit(1000)
  io.write(("  B27 a FIFO at lua.log: the first Log.info took %s ms (%s), loadavg %s\n"):format(tostring(first), which,
    loadavg()))
  chk("L7 a FIFO at lua.log: the first Log.info returns within 1 s, and 2000 more lines do not wait either",
      fine(res) and first ~= nil and first < lim, show(res))
  chk("L7 the FIFO is still there, and nothing else was made", kind_of(logp) == "fifo" and not exists(logp .. ".1"),
      kind_of(logp))

  -- A FIFO with a reader: nothing is written into it.
  dir, logp = fresh()
  vim.fn.system({ "mkfifo", logp })
  local rd = assert(uv.fs_open(logp, uv.constants.O_RDONLY + uv.constants.O_NONBLOCK, 0))
  res = run_capped(20, nvim_l(PROBE, REPO), { XDG_CACHE_HOME = dir })
  local got = uv.fs_read(rd, 65536)
  uv.fs_close(rd)
  chk("L7 a FIFO with a reader: the Neovim ends by itself", fine(res) and (res.stdout or ""):find("PROBE first=true", 1, true),
      show(res))
  chk("L7 a FIFO with a reader: no byte arrives in it", got == nil or got == "", got and #got)

  -- A directory, and a device behind a link.
  dir, logp = fresh()
  vim.fn.mkdir(logp, "p")
  res = run_capped(20, nvim_l(PROBE, REPO), { XDG_CACHE_HOME = dir })
  chk("L7 a directory at lua.log: every line returns with no error", fine(res)
      and (res.stdout or ""):find("PROBE first=true ms=[%d.]+ all=true") ~= nil and kind_of(logp) == "directory",
      show(res))
  dir, logp = fresh()
  local sink = tmp .. "/sink"
  vim.fn.system({ "mkfifo", sink })
  uv.fs_symlink(sink, logp)
  res = run_capped(20, nvim_l(PROBE, REPO), { XDG_CACHE_HOME = dir })
  chk("L7 a link to a FIFO at lua.log: every line returns with no error", fine(res)
      and (res.stdout or ""):find("PROBE first=true ms=[%d.]+ all=true") ~= nil and kind_of(logp) == "link",
      show(res))

  -- A link to a regular file is a log like any other.
  dir, logp = fresh()
  local target = tmp .. "/linked.log"
  write_file(target, "")
  uv.fs_symlink(target, logp)
  res = run_capped(20, nvim_l(PROBE, REPO), { XDG_CACHE_HOME = dir })
  local s = read_file(target) or ""
  chk("L7 a link to a regular file at lua.log: the lines are in that file", fine(res)
      and s:find("%[info%] the first line\n") ~= nil and select(2, s:gsub("\n", "")) == 2001, show(res))
end)

-- ── L8 B18 ───────────────────────────────────────────────────────────────
case("L8 B18 the cost of a line and of a rotation", function()
  local _, logp = fresh()
  local Log = load_log()
  local m = msg("A", 1)
  local times = {}
  for r = 1, 5 do
    local t0 = uv.hrtime()
    for _ = 1, 10000 do Log.info(m) end
    times[r] = ms_since(t0) / 10000
  end
  local med = median(times)
  local lim, which = limit(0.02)
  io.write(("  B18 Log.info of a 100-byte line: median of 5 runs of 10,000: %.4f ms a line (%s), loadavg %s\n")
    :format(med, which, loadavg()))
  chk("L8 the 50,000 lines are in lua.log", size_of(logp) == 5000000, size_of(logp))
  chk("L8 B18 a 100-byte line, median of 5 runs of 10,000, is within the budget",
      med <= lim or MF.report("L8 B18 a 100-byte line, median of 5 runs of 10,000", med, lim, { unit = " ms" }),
      ("%.4f ms a line, %s"):format(med, which))

  local _, logp2 = fresh()
  prefill(logp2, 52428)
  local Log2 = load_log()
  local t0 = uv.hrtime()
  Log2.info(m)
  local ms = ms_since(t0)
  local lim2, which2 = limit(50)
  io.write(("  B18 the write that rotates a 5 MiB lua.log: %.2f ms (%s), loadavg %s\n"):format(ms, which2, loadavg()))
  chk("L8 B18 the line that passes the 5 MiB cap rotates the log",
      size_of(logp2 .. ".1") == 5242800 and size_of(logp2) == 100,
      ("lua.log.1 %s bytes, lua.log %s bytes"):format(tostring(size_of(logp2 .. ".1")), tostring(size_of(logp2))))
  chk("L8 B18 one rotation at 5 MiB is within the budget", exists(logp2 .. ".1")
      and (ms <= lim2 or MF.report("L8 B18 one rotation at 5 MiB", ms, lim2, { unit = " ms" })),
      ("%.2f ms, %s"):format(ms, which2))
end)

-- ── core.log ─────────────────────────────────────────────────────────────
-- The backend with its input at its end: it starts, logs and ends.
local function run_core(logdir, args, stdin)
  local argv = { CORE }
  vim.list_extend(argv, args or {})
  return run_capped(20, argv, { JUPYNVIM_LOG_DIR = logdir, JUPYNVIM_LOG = "info" }, stdin or "")
end
-- A process group of its own for the guard to stop; its pid is the group.
local function sleeper()
  local done = {}
  local handle, pid = uv.spawn("sleep", { args = { "30" }, detached = true }, function(code, signal)
    done.code, done.signal = code, signal
  end)
  return handle, pid, done
end
-- The guard told of one kernel group, then its input ends: it stops the
-- group and appends its line to core.log.
local function run_guard(logdir)
  local handle, pid, done = sleeper()
  if not handle then return nil, "no sleeper" end
  local res = run_core(logdir, { "--guard", tmp .. "/no-backend-dir" }, ("+ %d\n"):format(pid))
  vim.wait(5000, function() return done.code ~= nil end, 10)
  if done.code == nil then uv.kill(pid, 9) end
  handle:close()
  return res, done
end

case("L9 core.log: the backend's own lines", function()
  chk("L9 the backend is built", exists(CORE), CORE)
  local dir = tmp .. "/core1"
  vim.fn.mkdir(dir, "p")
  prefill(dir .. "/core.log", 83887)
  local res, ms = run_core(dir)
  local s = read_file(dir .. "/core.log") or ""
  chk("L9 the backend started, logged and ended", fine(res) and s:find("jupynvim-core starting", 1, true) ~= nil
      and s:find("jupynvim-core exiting (Clean, code 0)", 1, true) ~= nil, show(res))
  chk("L9 core.log was emptied before the first new line: it holds only this run's lines",
      #s <= 4096 and s:find(" O line ", 1, true) == nil and s:sub(-1) == "\n", #s)
  local old, oerr, osize = parse(dir .. "/core.log.1")
  chk("L9 core.log.1 is at most 5 MiB, whole lines from a line start", old ~= nil and osize <= CAP, oerr or osize)
  chk("L9 core.log.1 holds the newest lines of the old log, ending at its last line",
      old ~= nil and osize > CAP - 100 and old[#old][2] == 83887 and consecutive(old, "O"),
      oerr or (old and ("%d bytes, last line %d"):format(osize, old[#old][2])))
  chk("L9 a new core.log.1 is 0600", mode_of(dir .. "/core.log.1") == "600", mode_of(dir .. "/core.log.1"))
  io.write(("  L9 the backend's run: %.0f ms, loadavg %s\n"):format(ms, loadavg()))

  -- A new core.log is private too.
  local dir2 = tmp .. "/core2"
  vim.fn.mkdir(dir2, "p")
  res = run_capped(20, { CORE }, { JUPYNVIM_LOG_DIR = dir2, JUPYNVIM_LOG = "info" }, "", "umask 022; ")
  chk("L9 a new core.log is 0600", fine(res) and mode_of(dir2 .. "/core.log") == "600", mode_of(dir2 .. "/core.log"))
end)

case("L10 core.log: the kernel guard's line", function()
  local dir = tmp .. "/core3"
  vim.fn.mkdir(dir, "p")
  prefill(dir .. "/core.log", 83887)
  local res, done = run_guard(dir)
  chk("L10 the guard stopped the group it was told of and ended", res ~= nil and fine(res) and done.signal == 9,
      res and show(res) or done)
  local s = read_file(dir .. "/core.log") or ""
  chk("L10 core.log holds the guard's line and nothing older",
      s:match("^%S+%s+INFO jupynvim_core::kernel::guard: backend gone; stopped 1 kernel group%(s%), [^\n]+\n$") ~= nil,
      ("%d bytes: %q"):format(#s, s:sub(1, 160)))
  local old, oerr, osize = parse(dir .. "/core.log.1")
  chk("L10 core.log.1 is at most 5 MiB and ends at the old log's last line",
      old ~= nil and osize <= CAP and osize > CAP - 100 and old[#old][2] == 83887, oerr or osize)
end)

case("L11 a core.log that is not a regular file", function()
  -- A FIFO nobody reads.
  local dir = tmp .. "/core4"
  vim.fn.mkdir(dir, "p")
  vim.fn.system({ "mkfifo", dir .. "/core.log" })
  local res, ms = run_core(dir)
  chk("L11 a FIFO at core.log: the backend starts and ends by itself", fine(res), show(res))
  io.write(("  L11 the backend's run with a FIFO at core.log: %.0f ms, loadavg %s\n"):format(ms, loadavg()))
  local gres, done = run_guard(dir)
  chk("L11 a FIFO at core.log: the guard stops its group and ends by itself",
      gres ~= nil and fine(gres) and done.signal == 9, gres and show(gres) or done)
  chk("L11 the FIFO is still there, and nothing else was made",
      kind_of(dir .. "/core.log") == "fifo" and not exists(dir .. "/core.log.1"), kind_of(dir .. "/core.log"))

  -- A FIFO with a reader: nothing is written into it.
  local rd = assert(uv.fs_open(dir .. "/core.log", uv.constants.O_RDONLY + uv.constants.O_NONBLOCK, 0))
  res = run_core(dir)
  gres, done = run_guard(dir)
  local got = uv.fs_read(rd, 65536)
  uv.fs_close(rd)
  chk("L11 a FIFO with a reader: the backend and the guard end by themselves",
      fine(res) and gres ~= nil and fine(gres) and done.signal == 9, show(res))
  chk("L11 a FIFO with a reader: no byte arrives in it", got == nil or got == "", got and #got)

  -- A directory.
  local dir2 = tmp .. "/core5"
  vim.fn.mkdir(dir2 .. "/core.log", "p")
  res = run_core(dir2)
  chk("L11 a directory at core.log: the backend starts and ends by itself", fine(res), show(res))
end)

vim.env.XDG_CACHE_HOME = CACHE0
vim.fn.delete(tmp, "rf")

if fails == 0 then
  io.write("\nALL LOG CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nLOG: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
