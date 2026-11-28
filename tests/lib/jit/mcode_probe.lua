-- A probe of LuaJIT's machine code in this process: 6000 distinct hot loops,
-- each its own trace, and what the trace events said about them. A copy of
-- the probe that found the bug (it counted the aborts), with the longest run
-- of the abort added: the number the guard's K is set from
-- (lua/jupynvim/startup/jitguard.lua). Prints one line:
--
--   <nvim> <luajit>: <stops> trace stops, <starts> starts, <fails> mcode failures (first after <n> stops), longest run <r>, <ms> ms
--
-- A healthy process stops about 6000 traces; one that cannot allocate machine
-- code stops none and fails every start. It leaves Neovim running: add
-- -c "qa!". It watches through jit.attach, so the guard must not be
-- installed in the process.
local vmdef = require("jit.vmdef")
local fails, starts, stops, run, longest = 0, 0, 0, 0, 0
local first_fail_at
jit.attach(function(what, _, _, _, otr)
  if what == "start" then
    starts = starts + 1
  elseif what == "stop" then
    stops = stops + 1
    run = 0
  elseif what == "abort" and vmdef.traceerr[otr] == "failed to allocate mcode memory" then
    fails = fails + 1
    first_fail_at = first_fail_at or stops
    run = run + 1
    if run > longest then longest = run end
  end
end, "trace")
local t0 = vim.uv.hrtime()
for k = 1, 6000 do
  local src = ("local s = 0 for i = 1, 300 do s = s + i * %d + (i %% %d) end return s"):format(k, k % 97 + 2)
  local f = loadstring(src)
  f()
end
local dt = (vim.uv.hrtime() - t0) / 1e6
local v = vim.version()
io.write(("%d.%d.%d %s: %d trace stops, %d starts, %d mcode failures (first after %s stops), longest run %d, %.0f ms\n"):format(
  v.major, v.minor, v.patch, tostring(jit.version), stops, starts, fails, tostring(first_fail_at), longest, dt))
