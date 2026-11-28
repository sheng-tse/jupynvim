-- Starves LuaJIT of machine code: after S.starve() every trace this process
-- tries to compile aborts with "failed to allocate mcode memory", and each of
-- those aborts makes LuaJIT flush every trace it has. Hot Lua is then
-- recorded again and again and never runs compiled: the state some Neovim
-- 0.11.5 processes on macOS arm64 start in on their own (tests/spec/jit).
--
-- Why it works. On a 64-bit LuaJIT of 2025 and before every area of machine
-- code must lie within a jump of LuaJIT's own code (arm64: 62 MB around
-- lj_vm_exit_handler, x64: 1 GB). mcode_alloc asks the kernel for an area at
-- about 30 addresses inside that range, takes the area only if the kernel
-- put it there, and gives up with that abort otherwise. So the range around
-- an address inside LuaJIT's code (jit.util.ircalladdr(0)) is filled with
-- anonymous mappings nothing ever touches: they cost address space only, and
-- no later request can be placed there. A pass takes only addresses that are
-- free and never replaces a mapping that is there (see `take`).
--
-- Not every LuaJIT can be starved. The LuaJIT of Neovim 0.12 (2.1.1774638290
-- and newer) is not held to that range: it puts its machine code wherever
-- the kernel gives it room, so no fill around its code takes room from it.
-- Even an address space filled to its last hole of an area's size (seen on
-- arm64, macOS and Linux) makes it abort once and then turn its JIT off by
-- itself, where an older LuaJIT records again and again: it has no storm. The
-- fill is then of no effect and S.starve() raises an error whose `immune` is
-- true, carrying the proof (traces compiled outside the filled range).
--
--   local S = loadfile("tests/lib/jit/mcode_starve.lua")("module")  -- not run at load
--   local ok, r = pcall(S.starve)
--     -- ok: { fills, bytes, aborts_after, loops, compiled }
--     -- not ok: r.immune (a table with a message), or a string: it did not take
--
-- Run as a file (nvim -u NONE -c "luafile tests/lib/jit/mcode_starve.lua"
-- -c "luafile <probe>") it starves at load, and errors when it cannot.
-- S.starve() errors when no such abort follows: a test whose starvation did
-- not take is a FAIL, never a pass. It watches the aborts through jit.attach,
-- which holds one callback per event, so it must run before the guard
-- (lua/jupynvim/startup/jitguard.lua) is installed, and it errors when the
-- guard is already watching.
local ffi = require("ffi")

local S = {}

local MESSAGE = "failed to allocate mcode memory"
local PROT_NONE = 0
local MAP_PRIVATE = 2
local MAP_ANON = ffi.os == "OSX" and 0x1000 or 0x20
local MB = 1024 * 1024
local KB = 1024

-- Half of the span that is filled on each side of the address: LuaJIT's range
-- (see above) is 62 MB on arm64 and 1 GB on x64; this is twice that.
local REACH = { arm64 = 128 * MB, x64 = 2048 * MB }

pcall(ffi.cdef, [[
void *mmap(void *addr, size_t length, int prot, int flags, int fd, int64_t offset);
int munmap(void *addr, size_t length);
int getpagesize(void);
]])
if ffi.os == "OSX" then
  pcall(ffi.cdef, [[
typedef unsigned int mach_port_t;
extern mach_port_t mach_task_self_;
int vm_allocate(mach_port_t task, uintptr_t *address, uintptr_t size, int flags);
]])
end
-- Linux 4.17 and later; an older kernel ignores the flag and takes the
-- address as a hint, and `take` then keeps the mapping only on its hint.
local MAP_FIXED_NOREPLACE = 0x100000

local function addr_of(p) return tonumber(ffi.cast("uintptr_t", p)) end

-- Takes [hint, hint + size) when all of it is free and says whether it did;
-- never replaces or disturbs a mapping that is there. macOS: mmap treats an
-- address only as the place to start looking, and puts a mapping where it
-- likes in the next hole, so a hole a pass has not hit stays free and
-- LuaJIT's area can land in it; vm_allocate with a fixed address takes
-- exactly that range or fails. Linux: mmap at the address, as a request that
-- must not replace anything.
local take
if ffi.os == "OSX" then
  local at = ffi.new("uintptr_t[1]")
  take = function(hint, size)
    at[0] = hint
    return ffi.C.vm_allocate(ffi.C.mach_task_self_, at, size, 0) == 0
  end
else
  local failed = ffi.cast("intptr_t", -1)
  take = function(hint, size)
    local p = ffi.C.mmap(ffi.cast("void *", hint), size, PROT_NONE,
      MAP_PRIVATE + MAP_ANON + MAP_FIXED_NOREPLACE, -1, 0)
    if ffi.cast("intptr_t", p) == failed then return false end
    if addr_of(p) == hint then return true end
    ffi.C.munmap(p, size)
    return false
  end
end

-- One pass: a PROT_NONE mapping of `size` bytes at every hint address of
-- [lo, hi) that no kept mapping covers and that is free. `kept` is the
-- sorted list of {first, last_exclusive} of the earlier passes and is
-- returned with this pass's mappings merged in. Runs with the JIT off (see
-- S.starve).
local function pass(lo, hi, size, kept)
  local out, n, ki, fills = {}, #kept, 1, 0
  local hint = lo
  while hint < hi do
    -- skip what an earlier pass keeps
    while ki <= n and kept[ki][2] <= hint do
      out[#out + 1] = kept[ki]
      ki = ki + 1
    end
    if ki <= n and kept[ki][1] < hint + size then
      -- the next hint on the grid after that mapping
      hint = lo + math.ceil((kept[ki][2] - lo) / size) * size
    else
      if take(hint, size) then
        local last = out[#out]
        if last and last[2] == hint then last[2] = hint + size else out[#out + 1] = { hint, hint + size } end
        fills = fills + 1
      end
      hint = hint + size
    end
  end
  while ki <= n do
    out[#out + 1] = kept[ki]
    ki = ki + 1
  end
  return out, fills
end

local function mapped_bytes(kept)
  local b = 0
  for _, r in ipairs(kept) do b = b + (r[2] - r[1]) end
  return b
end

-- Aborts of the machine code kind seen over distinct hot loops, each its own
-- trace, until `want` of them or `max_loops` loops. Also returns how many
-- traces stood afterwards and how many of those have machine code outside
-- [lo, hi): a LuaJIT that compiles there is not held to the range.
local function watch(want, max_loops, lo, hi)
  local jutil = require("jit.util")
  local vmdef = require("jit.vmdef")
  local code
  for i, text in pairs(vmdef.traceerr) do
    if text == MESSAGE then code = i end
  end
  if not code then error("jit.vmdef.traceerr has no '" .. MESSAGE .. "'") end
  local aborts = 0
  local function count(what, _, _, _, otr)
    if what == "abort" and otr == code then aborts = aborts + 1 end
  end
  jit.attach(count, "trace")
  local loops = 0
  while aborts < want and loops < max_loops do
    loops = loops + 1
    local src = ("local s = 0 for i = 1, 300 do s = s + i * %d + (i %% %d) end return s"):format(loops, loops % 97 + 2)
    loadstring(src)()
  end
  jit.attach(count)  -- no event: detaches that function
  local compiled, far, nearest = 0, 0, nil
  for tr = 1, loops + 64 do
    if jutil.traceinfo(tr) then
      compiled = compiled + 1
      local at = addr_of(jutil.tracemc(tr))
      if at < lo or at >= hi then
        far = far + 1
        local d = at < lo and (lo - at) or (at - hi)
        if not nearest or d < nearest then nearest = d end
      end
    end
  end
  return aborts, loops, compiled, far, nearest
end

function S.starve()
  assert(jit and ffi.abi("64bit"), "this is not a 64-bit LuaJIT")
  local jutil = require("jit.util")
  local reach = REACH[ffi.arch]
  if not reach then error("no starvation range for " .. tostring(ffi.arch)) end
  local G = package.loaded["jupynvim.startup.jitguard"]
  if G and G.state and G.state().installed then
    error("the guard is installed and holds the trace callback: starve before jit guard install")
  end
  local page = ffi.C.getpagesize()
  local a = addr_of(jutil.ircalladdr(0))
  local unit = 64 * KB
  local lo = math.max(MB, math.floor((a - reach) / unit) * unit)
  local hi = math.floor((a + reach) / unit) * unit

  -- Every area of machine code freed first; the JIT off while the mappings
  -- are made, so that nothing compiled by the loops below takes an area in
  -- the range again.
  jit.flush()
  jit.off()
  local ok, kept, fills = pcall(function()
    local kept, fills = {}, 0
    for _, size in ipairs({ 64 * MB, 1 * MB, 64 * KB, page }) do
      local n
      kept, n = pass(lo, hi, size, kept)
      fills = fills + n
    end
    return kept, fills
  end)
  jit.on()
  if not ok then error(kept, 0) end

  local aborts, loops, compiled, far, nearest = watch(3, 400, lo, hi)
  if aborts == 0 then
    local what = ("no '%s' abort in %d hot loops after %d mappings"):format(MESSAGE, loops, fills)
    if compiled > 0 and far > 0 then
      -- the proof that nothing is wrong with the helper: this LuaJIT put
      -- machine code of its traces outside the range that was filled, so it
      -- is not held to a range near its own code and cannot meet the abort
      -- this way (Neovim 0.12 and later: LuaJIT 2.1.1774638290 and newer)
      error(setmetatable({
        immune = true, compiled = compiled, far = far, far_mb = math.floor((nearest or 0) / MB),
        message = ("starvation could not take: %s, but %d of %d traces were compiled outside the filled range (the nearest %.1f MB beyond it): "
          .. "this LuaJIT allocates machine code at any distance"):format(what, far, compiled, (nearest or 0) / MB),
      }, { __tostring = function(e) return e.message end }), 0)
    end
    error("starvation did not take: " .. what, 0)
  end
  return { fills = fills, bytes = mapped_bytes(kept), aborts_after = aborts, loops = loops, compiled = compiled }
end

if select("#", ...) == 0 then
  local ok, r = pcall(S.starve)
  if not ok then error(tostring(r), 0) end
  io.write(("mcode_starve: %d mappings (%d MB), %d aborts in %d hot loops\n"):format(
    r.fills, math.floor(r.bytes / MB), r.aborts_after, r.loops))
end

return S
