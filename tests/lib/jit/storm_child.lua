-- The child of tests/spec/jit/jitguard_spec.lua J3: one Neovim process that is
-- starved of machine code, with the guard installed by the plugin's own
-- setup, put through a storm of hot loops. It prints one line,
--
--   JNV_J3 {json}
--
-- of what happened, which the spec judges (so the same child serves the tree
-- with the guard and the tree without it):
--   mode          "starved" (the storm is made), "immune" (this LuaJIT puts its machine code
--                 anywhere, the fill changes nothing, and the proof is in `immune`)
--                 or "failed" (the starvation did not take for no known reason)
--   guard         the guard's state() right after the storm, before any tick (nil without the guard)
--   status_ms     how long the JIT took to be off after the storm, a tick or more (nil: never within 300 ms)
--   jit_on        jit.status() after that wait
--   probe_ms      2000 distinct hot loops, after the wait (the best of three)
--   off_ms        the same count of loops after jit.off() and jit.flush() (the best of three)
--   log           whether the log holds the guard's line
-- Run from the repo root: nvim --headless -u NONE -c "luafile tests/lib/jit/storm_child.lua" -c "qa!"
vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local res = {}
local function out()
  io.write("JNV_J3 " .. vim.json.encode(res) .. "\n")
end

local S = loadfile("tests/lib/jit/mcode_starve.lua")("module")
local ok, r = pcall(S.starve)
if ok then
  res.mode = "starved"
  res.starve = { fills = r.fills, aborts_after = r.aborts_after }
elseif type(r) == "table" and r.immune then
  res.mode = "immune"
  res.immune = { compiled = r.compiled, far = r.far, far_mb = r.far_mb, message = tostring(r) }
else
  res.mode = "failed"
  res.err = tostring(r)
  out()
  return
end

-- the plugin's own setup is what installs the guard
require("jupynvim").setup({ log_level = "warn" })

local function loops(n, from)
  local t0 = vim.uv.hrtime()
  for k = from, from + n - 1 do
    local src = ("local s = 0 for i = 1, 300 do s = s + i * %d + (i %% %d) end return s"):format(k, k % 97 + 2)
    loadstring(src)()
  end
  return (vim.uv.hrtime() - t0) / 1e6
end

-- the storm: every one of these loops is its own trace
res.storm_ms = loops(300, 1)
local okg, G = pcall(require, "jupynvim.startup.jitguard")
if okg then res.guard = G.state() end

-- the next tick, and the ones after it, until the JIT is off
local t0 = vim.uv.hrtime()
vim.wait(300, function() return not jit.status() end, 2)
res.jit_on = jit.status() and true or false
if not res.jit_on then res.status_ms = (vim.uv.hrtime() - t0) / 1e6 end

-- the best of three, each of fresh loops, so that one stall of the machine is not a measurement
local function best(n, from)
  local b
  for r = 0, 2 do
    local t = loops(n, from + r * n)
    if not b or t < b then b = t end
  end
  return b
end
res.probe_ms = best(2000, 10001)
jit.off()
jit.flush()
res.off_ms = best(2000, 30001)

local f = io.open(require("jupynvim.log").path(), "r")
local text = f and f:read("*a") or ""
if f then f:close() end
res.log = text:find("LuaJIT could not allocate machine code", 1, true) ~= nil
out()
