-- The LuaJIT machine-code guard.
--
-- Some Neovim 0.11.5 processes on macOS arm64 (LuaJIT 2.1.1741730670) cannot
-- allocate machine code near LuaJIT's own code, where every area of it has to
-- lie. Each trace they try to compile then aborts with "failed to allocate
-- mcode memory", and LuaJIT answers that abort by flushing every trace it has.
-- Hot Lua is recorded again and again and never runs compiled: a loop runs
-- thirty times slower than without the JIT, and everything in the process
-- that is hot Lua is slow, not only this plugin's.
--
-- A healthy process sees that abort now and then too, when it has used the
-- machine code it may have; it compiles again at once. The sign of the bug is
-- a run of the abort with no trace stopping (no trace compiled) between its
-- members. When K of them come in a row, the JIT is turned off for the
-- session and flushed, once: an interpreter that runs each loop once is
-- faster than endless recording, and nothing can be compiled anyway.
--
-- The watching is a callback on the trace events (jit.attach). It allocates
-- nothing and keeps two counters; it is detached when it trips. The JIT
-- is never turned off by anything else. jit.attach holds one callback per
-- event, so a tool that attaches its own to the trace events (jit.dump, jit.v)
-- replaces this one, or is replaced by it, and the guard then watches nothing.
--
-- K is the larger of 32 and four times the longest run of that abort with no
-- trace stopped between, seen in healthy processes. Measured over 10
-- processes each of Neovim 0.12.6 and 0.11.5 (macOS arm64), once running the
-- probe loop (tests/lib/jit/mcode_probe.lua: 6000 distinct hot loops, each
-- its own trace) and once running tests/spec/cells/cellops_spec.lua. The
-- numbers are in MEASURED and tests/spec/jit/jitguard_spec.lua (J2) checks
-- that K is above all of them.
local M = {}

local MESSAGE = "failed to allocate mcode memory"

-- Longest run of the abort with no trace stopped between, one number per
-- healthy process (the first ten in each list; a process that stopped no
-- trace at all is the bug itself and is not a healthy one: of 15 runs of
-- each kind, 0.11.5 had 2 of the probe and 1 of cellops_spec, 0.12.6 none).
M.MEASURED = {
  ["0.12.6"] = { probe = { 1, 1, 1, 0, 1, 1, 1, 1, 1, 1 }, cellops = { 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 } },
  ["0.11.5"] = { probe = { 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 }, cellops = { 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 } },
}

-- max(32, 4 x 1)
M.K = 32

local installed = false
local code        -- the abort code of MESSAGE in this LuaJIT's jit.vmdef.traceerr
local attached    -- the function attached, which jit.attach detaches by identity
local run, total = 0, 0
M.tripped = nil   -- os.time() when the guard tripped

-- jit.attach "trace" callback: what is "start", "stop", "abort" or "flush"; for
-- an abort the fifth argument is the reason's code. Nothing is allocated unless it trips.
function M._on_trace(what, _, _, _, otr)
  if what == "stop" then
    run = 0
  elseif what == "abort" and otr == code then
    run = run + 1
    total = total + 1
    if run >= M.K and not M.tripped then
      M.tripped = os.time()
      local n = run
      -- the JIT cannot be turned off from inside its own compiler
      pcall(jit.attach, attached)
      pcall(vim.schedule, function()
        jit.off()
        jit.flush()
        require("jupynvim.log").warn(("LuaJIT could not allocate machine code (%d aborts in a row); the JIT is off for this session"):format(n))
      end)
    end
  end
end

-- Starts the watching. Without LuaJIT, jit.attach or the table of trace
-- error texts (jit.vmdef) there is nothing to watch and the guard stays
-- off, which is always correct. Returns whether it is watching.
function M.install()
  if installed then return true end
  if type(jit) ~= "table" or type(jit.attach) ~= "function" then return false end
  local ok, vmdef = pcall(require, "jit.vmdef")
  if not ok or type(vmdef) ~= "table" or type(vmdef.traceerr) ~= "table" then return false end
  local found
  -- matched by its text, not by its number: the numbers differ between LuaJIT versions
  for i, text in pairs(vmdef.traceerr) do
    if text == MESSAGE then found = i end
  end
  if not found then return false end
  code, attached = found, M._on_trace
  if not pcall(jit.attach, attached, "trace") then return false end
  installed = true
  return true
end

function M.state()
  return { installed = installed, tripped = M.tripped, total = total, run = run, K = M.K }
end

return M
