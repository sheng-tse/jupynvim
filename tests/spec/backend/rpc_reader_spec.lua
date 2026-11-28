-- The RPC reader: the frames (<u32 big endian length><msgpack payload>) the
-- backend writes to its stdout, cut out and dispatched by Client:_on_bytes
-- (lua/jupynvim/rpc.lua), which two readers serve: the Lua reader, from the
-- start, and libjupynvim's (jnv_frames_*, ABI 1.3), which takes over at the
-- first read after something else loaded the library, with the bytes the Lua
-- reader still holds pushed first.
--
--   nvim --headless -u NONE -c "luafile tests/spec/backend/rpc_reader_spec.lua" -c "cquit 3"
--
-- A  which reader runs: the Lua one while the library is not loaded (a read
--    never loads it, and never asks for the module), the library's from the
--    first read after the load, the Lua one kept by the seam c.reader = "lua"
-- B  budgets B3 (CO-03: one frame of 1, 2, 4 and 8 MB, at most 2.2x per
--    doubling; 6.7 MB in at most 4 ms) and B3b (100,000 frames of 120 B in
--    reads of 4 KiB, 64 KiB and 1 MiB: 1 MiB at most 1.3x the 4 KiB time),
--    each for both readers, the best of 30 runs of a frame (3 passes) and of
--    5 runs of the 100,000; they run before the family builds its
--    big payloads, so the allocator is the one of a plain Neovim
-- C  the family: frames of 0 B to 8 MB read the same by both readers whatever
--    the chunking (1 B, 4 KiB, 64 KiB, 1 MiB) and in order; many frames in one
--    chunk; a frame cut inside its header, at the header's end and inside its
--    payload (one cut and two)
-- D  the switch from the Lua reader to the library's between two reads with
--    bytes pending (each cut of the family, several chunks pending)
-- E  a payload that does not decode is a logged warning and the frames after
--    it are read; a handler that raises leaves the reader ready
-- F  the real pipe: a child writes frames to its stdout through Client's own
--    read callback, a frame of 3 MiB among them, and its end of stream
--
-- The load rule of every timed check: a run within its limit passes; one
-- over it fails only when the 1-minute load average before and after it was
-- at most the CPU count, else it is measured again (3 tries) and then
-- reported UNDECIDED and passed, unless JNV_COALESCE_DECIDE=1 (every proof
-- run sets it), which makes it a failure.
--
-- Beside other sections of a parallel suite (JNV_SECTION_QUIET names a
-- file, given by tests/lib/suite/sections.sh) the host is never quiet: a
-- run over its limit is not judged there but deferred, and when no check
-- failed the spec names the deferred checks in that file and ends 0, so
-- the suite runs it again alone, where the rule above decides.
-- JNV_COALESCE_FORCE_OVER=1 makes every timed run read as over its limit
-- (the tests of this rule only: tests/spec/suite/timed_beside_spec.sh).
--
-- On a tree without Client:_on_bytes (before this reader) every case drives
-- the old callback's body, `c.buf = c.buf .. x; c:_drain()`: the budgets
-- are the ones that fail there.
--
-- It needs the library, which section 1 of tests/run_all.sh builds: cd core
-- && cargo build --release. A missing one is a failure, never a skip.

local fails = 0
local QUIET = vim.env.JNV_SECTION_QUIET or ""
local FORCE_OVER = vim.env.JNV_COALESCE_FORCE_OVER == "1"
local deferred = {}
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
local function finish()
  if fails == 0 and #deferred > 0 then
    local f = assert(io.open(QUIET, "w"))
    f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred,
      table.concat(deferred, "; ")))
    f:close()
    io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
    vim.cmd("qa!")
  elseif fails == 0 then
    io.write("\nALL RPC READER CHECKS PASSED\n")
    vim.cmd("qa!")
  else
    io.write(("\nRPC READER: %d CHECK(S) FAILED\n"):format(fails))
    vim.cmd("cquit 1")
  end
end
local function section(title) io.write("\n-- " .. title .. "\n") end

local REPO = vim.fn.getcwd()
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
vim.opt.runtimepath:prepend(REPO)

local RPC = require("jupynvim.rpc")
local N = require("jupynvim.native")
local LOG = require("jupynvim.log")
local mpack = vim.mpack
local hrtime = vim.uv.hrtime
local rep = string.rep
local MIB = 1048576

local HAS_READER = type(RPC._new) == "function"
local REAL_DECODE = mpack.decode
local REAL_READY = N.ready

-- ── helpers ──────────────────────────────────────────────────────────────

-- Run each section so that a Lua error in it is one failure and the rest
-- still run (on a tree without the reader the new API is simply absent).
local function try(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then chk(name .. " ran to its end", false, err) end
end

local ProtoClass
if not HAS_READER then
  -- the class of a client, from one real one
  local proto = RPC.spawn({ cmd = { "cat" } })
  ProtoClass = getmetatable(proto)
  proto:stop()
end

-- pin: "lua" keeps the Lua reader (the seam; the old reader ignores it).
local function new_client(pin)
  local c
  if HAS_READER then
    c = RPC._new()
    c.reader = pin
  else
    c = setmetatable({ buf = "", handlers = {}, pending = {} }, ProtoClass)
  end
  return c
end

local function feed(c, x)
  if c._on_bytes then c:_on_bytes(x) else c.buf = c.buf .. x; c:_drain() end
end

-- What a client dispatches goes to `rec`; with `raw`, vim.mpack.decode gives
-- the payload itself (so a payload of 0 B or one that is no msgpack is
-- recorded too) and the record holds the payload strings.
local function recorder(c, raw)
  local rec = {}
  c._dispatch = function(_, val)
    rec[#rec + 1] = raw and val[3][1] or val
  end
  return rec
end
local function raw_decode(s) return { 2, "raw", { s } } end
local function with_raw(fn)
  mpack.decode = raw_decode
  local ok, err = xpcall(fn, debug.traceback)
  mpack.decode = REAL_DECODE
  if not ok then error(err, 0) end
end

local band, rshift = bit.band, bit.rshift
local function header(n)
  return string.char(band(rshift(n, 24), 255), band(rshift(n, 16), 255), band(rshift(n, 8), 255), band(n, 255))
end
local function frame(payload) return header(#payload) .. payload end

-- n bytes that change from place to place, so a cut or a shift shows.
local function bytes_of(seed, n)
  if n == 0 then return "" end
  local block = {}
  local x = seed * 2654435761 % 4294967296
  for i = 1, 4093 do
    x = (x * 1664525 + 1013904223) % 4294967296
    block[i] = string.char(rshift(x, 24))
  end
  local one = table.concat(block)
  return rep(one, math.ceil(n / #one)):sub(1, n)
end

local function frames_of(payloads)
  local out = {}
  for i, p in ipairs(payloads) do out[i] = frame(p) end
  return table.concat(out)
end

local function cut_every(stream, n)
  local out = {}
  for i = 1, #stream, n do out[#out + 1] = stream:sub(i, i + n - 1) end
  return out
end

-- cuts: ascending offsets, 0 < cut < #stream
local function cut_at(stream, cuts)
  local out, at = {}, 0
  for _, cut in ipairs(cuts) do
    out[#out + 1] = stream:sub(at + 1, cut)
    at = cut
  end
  out[#out + 1] = stream:sub(at + 1)
  return out
end

-- the first difference of two lists of strings, or nil
local function differ(got, want)
  if #got ~= #want then return ("%d frames, wanted %d"):format(#got, #want) end
  for i = 1, #want do
    if got[i] ~= want[i] then
      return ("frame %d differs (%d B, wanted %d B)"):format(i, #tostring(got[i]), #want[i])
    end
  end
  return nil
end

-- The payloads a client gives for `chunks`, read raw. hook(i, c) runs before
-- chunk i is fed.
local function read_raw(pin, chunks, hook)
  local out, c
  with_raw(function()
    c = new_client(pin)
    out = recorder(c, true)
    for i, x in ipairs(chunks) do
      if hook then hook(i, c) end
      feed(c, x)
    end
  end)
  return out, c
end

-- The load rule (see the top).
local NCPU = vim.uv.available_parallelism()
local DECIDE = vim.env.JNV_COALESCE_DECIDE == "1"
local function load1() return (vim.uv.loadavg()) end
-- measure() gives pass (bool) and a detail; the check passes on a run within
-- its limit, fails on an over-limit run at a load within the CPU count, and
-- after 3 undecided tries passes with a note (fails with JNV_COALESCE_DECIDE=1).
local function budget(name, measure)
  local last = ""
  for try_n = 1, 3 do
    local l0 = load1()
    local pass, detail = measure()
    if FORCE_OVER then pass = false; detail = detail .. " (JNV_COALESCE_FORCE_OVER=1)" end
    local l1 = load1()
    last = ("%s (load %.1f then %.1f on %d CPUs)"):format(detail, l0, l1, NCPU)
    if pass then chk(name .. ": " .. detail, true); return end
    if QUIET ~= "" then
      io.write(("  DEFERRED beside other sections (run again alone): %s %s\n"):format(name, last))
      deferred[#deferred + 1] = name
      return
    end
    if l0 <= NCPU and l1 <= NCPU then chk(name, false, last); return end
    io.write(("  try %d over its limit at a load above the CPU count: %s\n"):format(try_n, last))
  end
  if DECIDE then
    chk(name, false, "UNDECIDED (JNV_COALESCE_DECIDE=1): " .. last)
  else
    io.write(("  UNDECIDED (load %.1f on %d CPUs), passed: %s %s\n"):format(load1(), NCPU, name, last))
    chk(name .. " (undecided at this load)", true)
  end
end

-- ── A. which reader runs ─────────────────────────────────────────────────
section("A. which reader runs")
try("A", function()
  chk("A0 the module has not loaded the library yet", N.status().state == "unloaded", N.status().state)
  chk("A0 the client has the reader's entry (Client:_on_bytes)", HAS_READER)
  local two = frames_of({ bytes_of(1, 50), bytes_of(2, 60) })
  -- the module is not in package.loaded: a read never asks for it
  local saved = package.loaded["jupynvim.native"]
  package.loaded["jupynvim.native"] = nil
  local out, c = read_raw(nil, cut_every(two, 30))
  local still_absent = package.loaded["jupynvim.native"] == nil
  package.loaded["jupynvim.native"] = saved
  chk("A1 with no jupynvim.native in package.loaded the Lua reader reads both frames",
      differ(out, { bytes_of(1, 50), bytes_of(2, 60) }) == nil, differ(out, { bytes_of(1, 50), bytes_of(2, 60) }))
  chk("A1 and a read never requires it", still_absent)
  chk("A1 no library reader was made", c.frames == nil)

  -- the module is loaded but the library is not: the Lua reader, and no load
  out, c = read_raw(nil, cut_every(two, 30))
  chk("A2 the library not loaded: the Lua reader reads both frames", differ(out, { bytes_of(1, 50), bytes_of(2, 60) }) == nil)
  chk("A2 no library reader, the state still unloaded after the reads", c.frames == nil and N.status().state == "unloaded",
      N.status().state)

  -- the library loaded between two reads, a frame cut across them
  local half = 30
  local c2
  local out2
  with_raw(function()
    c2 = new_client(nil)
    out2 = recorder(c2, true)
    feed(c2, two:sub(1, half))
    chk("A3 before the load the Lua reader holds the bytes", c2.frames == nil and c2.avail == half, tostring(c2.avail))
    chk("A3 the library loads (by something else)", N.available() == true, vim.inspect(N.status()))
    chk("A3 ready() is true once it is loaded", N.ready() == true)
    feed(c2, two:sub(half + 1))
  end)
  chk("A3 the first read after the load moves to the library's reader", c2.frames ~= nil)
  chk("A3 the Lua reader's queue is empty after the hand-over",
      c2.avail == 0 and c2.need == nil and c2.qt == 0 and c2.off == 0)
  chk("A3 the frame cut across the switch is whole, and in order",
      differ(out2, { bytes_of(1, 50), bytes_of(2, 60) }) == nil, differ(out2, { bytes_of(1, 50), bytes_of(2, 60) }))

  -- a client made now starts on the library's reader, and the seam keeps the Lua one
  local out3, c3 = read_raw(nil, cut_every(two, 17))
  chk("A4 with the library loaded the first read takes the library's reader",
      c3.frames ~= nil and differ(out3, { bytes_of(1, 50), bytes_of(2, 60) }) == nil)
  local out4, c4 = read_raw("lua", cut_every(two, 17))
  chk("A4 c.reader = \"lua\" keeps the Lua reader",
      c4.frames == nil and differ(out4, { bytes_of(1, 50), bytes_of(2, 60) }) == nil)

  -- the library loaded but no reader to be had: the Lua reader, asked no more
  local real_frames, asked = N.frames, 0
  N.frames = function() asked = asked + 1; return nil end
  local out5, c5 = read_raw(nil, cut_every(two, 17))
  N.frames = real_frames
  chk("A5 a library that gives no reader leaves the Lua reader, asked once",
      c5.frames == nil and asked == 1 and differ(out5, { bytes_of(1, 50), bytes_of(2, 60) }) == nil, tostring(asked))

  -- ready() is false until a load, never loads: its source is the state
  local src = debug.getinfo(N.ready, "S")
  chk("A6 native.ready is defined in native.lua", src.short_src:find("native.lua", 1, true) ~= nil, src.short_src)
end)

-- ── B. budgets ───────────────────────────────────────────────────────────
section("B. budgets B3 and B3b")

-- ms to read `chunks` with a fresh client (the client and the chunks are
-- made before the clock starts); also the count of frames dispatched. With
-- `collect` the garbage of the runs before is collected first, so a run
-- starts from the same heap whatever ran before it. B3 does not collect:
-- after a full collection the allocator hands every block over 1 MiB back
-- to the system, so each run of 2 MB or more pays page faults for all of its
-- strings and one of 1 MB does not, a step of 3x to 4x between 1 and 2 MB
-- that has nothing to do with how the frames are cut. Without it the runs
-- meet the heap a long-running Neovim has, where a freed block is reused,
-- and the cost per byte is the same at every size.
local function timed(pin, chunks, collect)
  local c = new_client(pin)
  local n = 0
  c._dispatch = function() n = n + 1 end
  if collect then collectgarbage() end
  local t0 = hrtime()
  for i = 1, #chunks do feed(c, chunks[i]) end
  local ms = (hrtime() - t0) / 1e6
  return ms, n
end

-- The runs of one B3 size: the plan's best of 5 is the least that is asked.
-- A run is a millisecond or less, so the minimum of more of them is only
-- less moved by what else the machine does, and the runs come in 3 passes
-- over the four sizes (B3_RUNS in a row of one size, then the next size, then
-- the whole round again): a burst of another process that spoils one size in
-- one pass leaves its minimum from the other two.
local B3_RUNS, B3_PASSES = 10, 3

-- The best of `runs` runs in a row of one set (one warm-up run first, so
-- the allocator has met the size). Returns the time, or nil and a reason.
local function best_run(runs, pin, chunks, count, collect)
  timed(pin, chunks, collect)
  local best = math.huge
  for _ = 1, runs do
    local ms, n = timed(pin, chunks, collect)
    if n ~= count then return nil, ("%d frames, wanted %d"):format(n, count) end
    if ms < best then best = ms end
  end
  return best
end

-- The best time of each run set over up to `rounds` rounds, the sets taken
-- in turn within a round (so none of them gets the quiet part of the
-- machine). sets[k] = { pin, chunks, count }; a run over `give_up[k]` ms
-- ends the rounds (a reader that is plainly over its limit is not timed 5
-- times). Returns the list of best times, or nil and a reason.
local function best_of_sets(rounds, sets, give_up)
  local best = {}
  for k = 1, #sets do best[k] = math.huge end
  for _ = 1, rounds do
    local over = false
    for k, set in ipairs(sets) do
      local ms, n = timed(set[1], set[2], true)
      if n ~= set[3] then return nil, ("%d frames, wanted %d"):format(n, set[3]) end
      if ms < best[k] then best[k] = ms end
      if give_up and give_up[k] and ms > give_up[k] then over = true end
    end
    if over then break end
  end
  return best
end

local function big_stream(bytes)
  return frame(mpack.encode({ 2, "bench", { { text = rep("x", bytes) } } }))
end

-- the frames of B3b: 100,000 of 120 B, each its own number
local function b3b_stream()
  local one = mpack.encode({ 2, "bench", { { i = ("%08d"):format(1), text = "" } } })
  local pad = 120 - #one
  if #mpack.encode({ 2, "bench", { { i = ("%08d"):format(1), text = rep("y", pad) } } }) ~= 120 then pad = pad - 1 end
  local list = {}
  for i = 1, 100000 do
    list[i] = frame(mpack.encode({ 2, "bench", { { i = ("%08d"):format(i), text = rep("y", pad) } } }))
  end
  local ok = #list[1] == 124 and #list[100000] == 124
  return table.concat(list), ok
end

try("B", function()
  chk("B0 the library is loaded (for the library's reader)", N.available() == true, vim.inspect(N.status()))
  local readers = { { "the Lua reader", "lua" }, { "the library's reader", nil } }
  -- B3: both readers, before the big payloads of the family exist
  local mbs = { 1, 2, 4, 8 }
  local chunks_of = {}
  for _, mb in ipairs(mbs) do chunks_of[mb] = cut_every(big_stream(mb * MIB), 65536) end
  local chunks67 = cut_every(big_stream(math.floor(6.7 * 1048576)), 65536)
  for _, r in ipairs(readers) do
    local label, p = r[1], r[2]
    budget(("B3 %s: one frame of 1, 2, 4 and 8 MB, at most 2.2x per doubling"):format(label), function()
      local t = {}
      for _, mb in ipairs(mbs) do t[mb] = math.huge end
      for _ = 1, B3_PASSES do
        for _, mb in ipairs(mbs) do
          local best, why = best_run(B3_RUNS, p, chunks_of[mb], 1, false)
          if not best then return false, why end
          if best < t[mb] then t[mb] = best end
        end
      end
      local r2, r4, r8 = t[2] / t[1], t[4] / t[2], t[8] / t[4]
      return r2 <= 2.2 and r4 <= 2.2 and r8 <= 2.2,
        ("1/2/4/8 MB in %.2f/%.2f/%.2f/%.2f ms, ratios %.2f %.2f %.2f"):format(t[1], t[2], t[4], t[8], r2, r4, r8)
    end)
    budget(("B3 %s: a frame of 6.7 MB in at most 4 ms"):format(label), function()
      local t = math.huge
      for _ = 1, B3_PASSES do
        local best, why = best_run(B3_RUNS, p, chunks67, 1, false)
        if not best then return false, why end
        if best < t then t = best end
      end
      return t <= 4, ("%.2f ms"):format(t)
    end)
  end
  chunks_of, chunks67 = nil, nil
  -- B3b: 100,000 frames of 120 B in reads of 4 KiB, 64 KiB and 1 MiB
  for _, r in ipairs(readers) do
    local label, p = r[1], r[2]
    local stream, sized = b3b_stream()
    chk("B3b the frames are 120 B of payload each", sized)
    local c4, c64, c1m = cut_every(stream, 4096), cut_every(stream, 65536), cut_every(stream, MIB)
    stream = nil
    timed(p, c4, true)
    budget(("B3b %s: 100,000 frames of 120 B, reads of 1 MiB at most 1.3x the time of 4 KiB reads"):format(label), function()
      local first, why = best_of_sets(1, { { p, c4, 100000 } })
      if not first then return false, why end
      -- a run 40 times the 4 KiB time is plainly over: the rounds end there
      local cap = first[1] * 40
      local t, why2 = best_of_sets(5, { { p, c4, 100000 }, { p, c64, 100000 }, { p, c1m, 100000 } },
        { false, cap, cap })
      if not t then return false, why2 end
      return t[3] <= 1.3 * t[1],
        ("4 KiB %.1f ms, 64 KiB %.1f ms, 1 MiB %.1f ms, ratio %.2f"):format(t[1], t[2], t[3], t[3] / t[1])
    end)
    c4, c64, c1m = nil, nil, nil
  end
end)

-- ── the payloads of the family ───────────────────────────────────────────

local SIZES = { 0, 1, 120, 70 * 1024, 3 * MIB, 8 * MIB }
local PAYLOADS = {}
for i, n in ipairs(SIZES) do PAYLOADS[i] = bytes_of(i, n) end
local SMALL = { PAYLOADS[1], PAYLOADS[2], bytes_of(7, 5), PAYLOADS[3], bytes_of(8, 4096), PAYLOADS[4] }
local SMALL_STREAM = frames_of(SMALL)
local FULL_STREAM = frames_of(PAYLOADS)
local function boundaries(payloads)
  local starts, at = { 0 }, 0
  for _, p in ipairs(payloads) do
    at = at + 4 + #p
    starts[#starts + 1] = at
  end
  return starts
end

-- ── C. the family ────────────────────────────────────────────────────────
section("C. the family: the same frames whatever the chunking, both readers")
try("C", function()
  for _, pin in ipairs({ "lua", "lib" }) do
    local label = pin == "lua" and "the Lua reader" or "the library's reader"
    local p = pin == "lua" and "lua" or nil
    -- chunks of 4 KiB, 64 KiB and 1 MiB over the whole family, 0 B to 8 MB
    for _, n in ipairs({ 4096, 65536, MIB }) do
      local out, c = read_raw(p, cut_every(FULL_STREAM, n))
      local d = differ(out, PAYLOADS)
      chk(("C1 %s, chunks of %d B: 0 B to 8 MB in order"):format(label, n), d == nil, d)
      chk(("C1 %s, chunks of %d B: the reader is the one meant"):format(label, n),
          (pin == "lua") == (c.frames == nil))
    end
    -- 1 byte at a time over the frames up to 70 KiB, then over one of 3 MiB
    local few = { PAYLOADS[1], PAYLOADS[2], PAYLOADS[3], PAYLOADS[4], PAYLOADS[1], PAYLOADS[5], PAYLOADS[2] }
    -- (the old reader joins a read to the whole of what it holds: 3 million
    -- reads of one byte would take it hours, so on a tree without the reader
    -- the 3 MiB frame is left out)
    if not HAS_READER then table.remove(few, 6) end
    local out = read_raw(p, cut_every(frames_of(few), 1))
    local d = differ(out, few)
    chk(("C2 %s, chunks of 1 B: 0 B to 3 MiB in order"):format(label), d == nil, d)
    -- the big frames first: the queue or buffer they grew is reused
    local rev = {}
    for i = #PAYLOADS, 1, -1 do rev[#rev + 1] = PAYLOADS[i] end
    for _, n in ipairs({ 4096, MIB }) do
      local out2 = read_raw(p, cut_every(frames_of(rev), n))
      local d2 = differ(out2, rev)
      chk(("C3 %s, the big frames first, chunks of %d B"):format(label, n), d2 == nil, d2)
    end
    -- many frames in one chunk, and one frame per chunk
    local many = {}
    for i = 1, 3000 do many[i] = bytes_of(100 + i % 40, i % 23) end
    local ms = frames_of(many)
    local out3 = read_raw(p, { ms })
    chk(("C4 %s, 3000 frames in one chunk"):format(label), differ(out3, many) == nil, differ(out3, many))
    local per = {}
    for i = 1, #many do per[i] = frame(many[i]) end
    local out4 = read_raw(p, per)
    chk(("C4 %s, one frame per chunk"):format(label), differ(out4, many) == nil, differ(out4, many))
    -- a frame cut at every place around each header, and inside each payload
    local starts = boundaries(SMALL)
    local tried, bad = 0, nil
    local function one(cuts)
      local o = read_raw(p, cut_at(SMALL_STREAM, cuts))
      tried = tried + 1
      local dd = differ(o, SMALL)
      if dd and not bad then bad = ("cuts %s: %s"):format(table.concat(cuts, ","), dd) end
    end
    for _, b in ipairs(starts) do
      for cut = math.max(b - 1, 1), b + 6 do
        if cut < #SMALL_STREAM then one({ cut }) end
      end
    end
    for k = 1, #starts - 1 do
      for _, f in ipairs({ 1 / 3, 2 / 3 }) do
        local cut = starts[k] + 4 + math.floor((starts[k + 1] - starts[k] - 4) * f)
        if cut > 0 and cut < #SMALL_STREAM then one({ cut }) end
      end
    end
    -- two cuts around one header: it arrives in three pieces
    for k = 2, #starts - 1 do
      local b = starts[k]
      for _, xy in ipairs({ { b - 1, b + 1 }, { b + 1, b + 3 }, { b + 2, b + 3 }, { b - 2, b + 2 } }) do
        if xy[1] > 0 and xy[2] < #SMALL_STREAM then one(xy) end
      end
    end
    chk(("C5 %s, %d cuts inside headers, at their end and inside payloads"):format(label, tried), bad == nil and tried > 60, bad or tried)
  end
end)

-- ── D. the switch with bytes pending ─────────────────────────────────────
section("D. the switch from the Lua reader to the library's with bytes pending")
try("D", function()
  chk("D0 the library is loaded for these", N.available() == true, vim.inspect(N.status()))
  local flag = false
  N.ready = function() return flag end
  local ok, err = xpcall(function()
    local starts = boundaries(SMALL)
    local cuts = {}
    for _, b in ipairs(starts) do
      for cut = math.max(b - 1, 1), b + 6 do
        if cut < #SMALL_STREAM then cuts[#cuts + 1] = cut end
      end
    end
    for k = 1, #starts - 1 do
      cuts[#cuts + 1] = starts[k] + 4 + math.floor((starts[k + 1] - starts[k] - 4) / 2)
    end
    local tried, bad, pending_seen, whole_seen = 0, nil, 0, 0
    for _, cut in ipairs(cuts) do
      -- the first part in pieces of 1, 7 and 100 B (several chunks pending
      -- at the switch), the rest whole and in 4 KiB pieces
      for _, first_piece in ipairs({ 1, 7, 100 }) do
        for _, rest_piece in ipairs({ MIB, 4096 }) do
          if first_piece == 1 and cut > 6000 then goto continue end
          local chunks = cut_every(SMALL_STREAM:sub(1, cut), first_piece)
          local n_first = #chunks
          for _, x in ipairs(cut_every(SMALL_STREAM:sub(cut + 1), rest_piece)) do chunks[#chunks + 1] = x end
          flag = false
          local at_switch
          local out, c = read_raw(nil, chunks, function(i, cl)
            if i == n_first + 1 then
              at_switch = { frames = cl.frames, avail = cl.avail }
              flag = true
            end
          end)
          tried = tried + 1
          if at_switch and at_switch.avail > 0 then pending_seen = pending_seen + 1 else whole_seen = whole_seen + 1 end
          local dd = differ(out, SMALL)
          if not dd and (at_switch and at_switch.frames ~= nil or c.frames == nil) then
            dd = "the reader did not switch (" .. tostring(c.frames) .. ")"
          end
          if dd and not bad then bad = ("cut %d, pieces %d and %d: %s"):format(cut, first_piece, rest_piece, dd) end
          ::continue::
        end
      end
    end
    chk(("D1 %d switches, every cut of the family: frames equal and in order, the library's reader after"):format(tried),
        bad == nil, bad)
    chk("D1 most of them had bytes pending at the switch, and some had none", pending_seen > tried / 2 and whole_seen > 0,
        ("%d with bytes pending, %d without"):format(pending_seen, whole_seen))

    -- a big frame cut across the switch: 5 MiB of one of 8 MB wait in the Lua reader's queue
    local want = { PAYLOADS[3], PAYLOADS[6], PAYLOADS[4] }
    local big = frames_of(want)
    local cut = 4 + #PAYLOADS[3] + 4 + 5 * MIB + 5
    local chunks = cut_every(big:sub(1, cut), 65536)
    local n_first = #chunks
    for _, x in ipairs(cut_every(big:sub(cut + 1), 65536)) do chunks[#chunks + 1] = x end
    flag = false
    local at_switch
    local out, c = read_raw(nil, chunks, function(i, cl)
      if i == n_first + 1 then at_switch = cl.avail; flag = true end
    end)
    local d = differ(out, want)
    chk("D2 a frame of 8 MB with 5 MiB of it in the Lua reader's queue at the switch",
        d == nil and c.frames ~= nil and (at_switch or 0) > 5 * MIB, d or tostring(at_switch))
  end, debug.traceback)
  N.ready = REAL_READY
  if not ok then error(err, 0) end
end)

-- ── E. decode failures and handler errors ────────────────────────────────
section("E. a payload that does not decode, a handler that raises")
try("E", function()
  local good1 = mpack.encode({ 2, "m", { { i = 1 } } })
  local good2 = mpack.encode({ 2, "m", { { i = 2 } } })
  local good3 = mpack.encode({ 2, "m", { { i = 3 } } })
  -- 0xc1 is never used in msgpack; "\x92\x01" is an array cut short; "" is nothing
  local stream = frames_of({ good1, "\xc1", good2, "\x92\x01", good3, "" })
  local real_warn = LOG.warn
  for _, pin in ipairs({ "lua", "lib" }) do
    for _, n in ipairs({ 5, MIB }) do
      local warns = {}
      LOG.warn = function(msg) warns[#warns + 1] = tostring(msg) end
      local c = new_client(pin == "lua" and "lua" or nil)
      local rec = recorder(c, false)
      for _, x in ipairs(cut_every(stream, n)) do feed(c, x) end
      LOG.warn = real_warn
      local ids = {}
      for _, v in ipairs(rec) do ids[#ids + 1] = v[3][1].i end
      chk(("E1 %s, chunks of %d B: the three payloads that decode are dispatched in order"):format(pin, n),
          #ids == 3 and ids[1] == 1 and ids[2] == 2 and ids[3] == 3, table.concat(ids, ","))
      local nfail = 0
      for _, w in ipairs(warns) do if w:find("decode failed", 1, true) then nfail = nfail + 1 end end
      chk(("E1 %s, chunks of %d B: each of the three that do not is one logged warning"):format(pin, n), nfail == 3,
          vim.inspect(warns))
    end
    -- a handler that raises on the second frame: the next read gives the rest, in order
    local c = new_client(pin == "lua" and "lua" or nil)
    local seen = {}
    c._dispatch = function(_, v)
      seen[#seen + 1] = v[3][1].i
      if v[3][1].i == 2 then error("handler failed on purpose") end
    end
    local first = frames_of({ good1, good2, good3 })
    local okf = pcall(feed, c, first)
    local okg = pcall(feed, c, frames_of({ mpack.encode({ 2, "m", { { i = 4 } } }) }))
    local want = "1,2,3,4"
    chk(("E2 %s: a handler that raises stops that read and the next read goes on with the frames after it"):format(pin),
        (not okf) and okg and table.concat(seen, ",") == want, table.concat(seen, ","))
  end
  LOG.warn = real_warn
end)

-- ── F. the real pipe ─────────────────────────────────────────────────────
section("F. frames through the read callback of a real pipe")
try("F", function()
  local msgs, expect = {}, {}
  for i = 1, 200 do
    expect[i] = ("small %d %s"):format(i, rep("s", i % 50))
    msgs[#msgs + 1] = frame(mpack.encode({ 2, "pipe", { { i = i, text = expect[i] } } }))
  end
  local bigtext = bytes_of(5, 3 * MIB):gsub("%z", "\1")
  expect[#expect + 1] = bigtext
  msgs[#msgs + 1] = frame(mpack.encode({ 2, "pipe", { { i = 201, text = bigtext } } }))
  for i = 202, 301 do
    expect[i] = ("after %d"):format(i)
    msgs[#msgs + 1] = frame(mpack.encode({ 2, "pipe", { { i = i, text = expect[i] } } }))
  end
  local path = vim.fn.tempname()
  local fh = assert(io.open(path, "wb"))
  fh:write(table.concat(msgs))
  fh:close()
  for _, pin in ipairs({ "lua", "lib" }) do
    local got, exited = {}, false
    local real_frames, made = N.frames, 0
    N.frames = function() made = made + 1; return real_frames() end
    local c = RPC.spawn({ cmd = { "cat", path }, on_exit = function() exited = true end })
    c.reader = pin == "lua" and "lua" or nil
    c:on("pipe", function(params)
      local e = params[1] or params
      got[e.i] = e.text
    end)
    local done = vim.wait(20000, function()
      local n = 0
      for _ in pairs(got) do n = n + 1 end
      -- the library's reader is freed by the end of the stream, which can
      -- come after the exit
      return n == #expect and exited and (pin == "lua" or not HAS_READER or c.frames == nil)
    end, 5)
    N.frames = real_frames
    local bad
    for i = 1, #expect do
      if got[i] ~= expect[i] then bad = bad or i end
    end
    chk(("F1 %s: 301 frames, one of 3 MiB, through the pipe's own read callback"):format(pin),
        done and bad == nil, ("done %s, first wrong %s"):format(tostring(done), tostring(bad)))
    if HAS_READER then
      chk(("F1 %s: the reader is the one meant (%d library readers made)"):format(pin, made),
          made == (pin == "lua" and 0 or 1), made)
      chk(("F2 %s: at the end of the stream what is held is dropped"):format(pin),
          c.frames == nil and c.avail == 0 and c.qt == 0)
    end
    pcall(c.stop, c)
  end
  os.remove(path)
end)

finish()
