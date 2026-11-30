-- The garbage one big frame leaves behind in the RPC reader: a cell event
-- that carries a 5 MB image (6.7 MB of base64 in one frame, read from the
-- pipe in pieces of 64 KiB) and the calls a render makes right after it.
-- Before the reader was linear it copied the growing frame once per read
-- (about 220 MB of garbage for one such frame), and the collector steps the
-- allocations after the event paid for it were 3.57 ms of the UI thread
-- against 0.66 ms with the garbage collected first (image_measure.sh
-- big_png, LB-13). The rule this spec holds: one frame costs the UI thread
-- allocations linear in its size whichever reader runs, so the calls after it
-- pay a bounded collector debt.
--
--   nvim --headless -u NONE -c "luafile tests/spec/backend/rpc_garbage_spec.lua" -c "cquit 3"
--
-- Both readers of lua/jupynvim/rpc.lua (Client:_on_bytes), each fed the frame
-- in reads of 64 KiB with a live heap of at least 16 MiB, like the editor's:
--   the Lua reader (c.reader = "lua"), which runs until something loads the
--   library, and
--   the library's reader (jnv_frames_*), which a client made after the load
--   starts on (c.frames ~= nil after its first read).
--
-- G1  a count, always decides: the bytes the reader allocates for one frame,
--     the collector stopped, at most 3 times the frame's bytes (the ratio is
--     printed); exactly one frame dispatched, whole
-- G2  timed: the collector debt the calls after the frame pay. Ten runs a
--     reader: each builds its reads outside the clock, collects, feeds them,
--     and in runs 6 to 10 collects again; then W is timed (six extmark reads
--     of 400 marks with details, then 3,000 tables, the calls of a render
--     after a cell event). The median of runs 1 to 5 (the debt paid as is)
--     minus the median of runs 6 to 10 (the garbage collected first) is at
--     most 0.5 ms; both medians are printed
--
-- The load rule of G2: a run within its limit passes; one over it fails only
-- when the 1-minute load average before and after it was at most the CPU
-- count, else it is measured again (3 tries) and then reported UNDECIDED and
-- passed, unless JNV_COALESCE_DECIDE=1 (every proof run sets it), which makes
-- it a failure.
--
-- Beside other sections of a parallel suite (JNV_SECTION_QUIET names a
-- file, given by tests/lib/suite/sections.sh) the host is never quiet: a
-- run over its limit is not judged there but deferred, and when no check
-- failed the spec names the deferred checks in that file and ends 0, so
-- the suite runs it again alone, where the rule above decides.
-- JNV_COALESCE_FORCE_OVER=1 makes every timed run read as over its limit
-- (the tests of this rule only: tests/spec/suite/timed_beside_spec.sh).
--
-- On a tree without Client:_on_bytes (before the linear reader) the old
-- callback's body is driven, `c.buf = c.buf .. x; c:_drain()`: G1 and G2 are
-- what fail there, and the library's half, which that tree has no reader
-- for, fails through try().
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
    io.write("\nALL RPC GARBAGE CHECKS PASSED\n")
    vim.cmd("qa!")
  else
    io.write(("\nRPC GARBAGE: %d CHECK(S) FAILED\n"):format(fails))
    vim.cmd("cquit 1")
  end
end
local function section(title) io.write("\n-- " .. title .. "\n") end

local REPO = vim.fn.getcwd()
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
vim.opt.runtimepath:prepend(REPO)

local RPC = require("jupynvim.rpc")
local N = require("jupynvim.native")
local hrtime = vim.uv.hrtime

local HAS_READER = type(RPC._new) == "function"

-- ── helpers (the harness of rpc_reader_spec.lua) ─────────────────────────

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

local function median(t)
  local s = {}
  for i, v in ipairs(t) do s[i] = v end
  table.sort(s)
  return s[math.ceil(#s / 2)]
end

-- ── the frame ────────────────────────────────────────────────────────────

local READ = 65536           -- the pipe's read size
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

-- One cell event with a 6.7 MB image (a seeded 4,096-character piece 1,640
-- times plus the run number, so each run's frame is its own) as its reads of
-- 64 KiB, the frame's size (header included) and the image's length.
local function image_frame(run)
  local piece = {}
  for k = 1, 4096 do
    local j = ((k * 7919 + run * 104729) % 64) + 1
    piece[k] = B64:sub(j, j)
  end
  local p = table.concat(piece)
  local parts = {}
  for k = 1, 1640 do parts[k] = p end
  parts[#parts + 1] = tostring(run)
  local b64 = table.concat(parts)
  local payload = vim.mpack.encode({
    2, "cell_event",
    { { cell_id = "c1", kind = "output",
        output = { output_type = "display_data", data = { ["image/png"] = b64 }, metadata = vim.empty_dict() } } },
  })
  local n = #payload
  local hdr = string.char(math.floor(n / 0x1000000) % 256, math.floor(n / 0x10000) % 256,
                          math.floor(n / 0x100) % 256, n % 256)
  local s = hdr .. payload
  local reads = {}
  for o = 1, #s, READ do reads[#reads + 1] = s:sub(o, o + READ - 1) end
  return reads, #s, #b64
end

-- A live heap like the editor's: at least 16 MiB after a full collection.
local ballast = {}
do
  local i = 0
  repeat
    for _ = 1, 10000 do
      i = i + 1
      ballast[i] = { i, "s" .. i, { x = i } }
    end
    collectgarbage()
  until collectgarbage("count") >= 16 * 1024
end
local LIVE_MB = collectgarbage("count") / 1024

-- What a client dispatches is counted, and nothing of it is kept but the
-- length of the image it carried (so a reader that dropped or cut the frame
-- shows).
local function recorder(c)
  local rec = { n = 0, image = nil }
  c._dispatch = function(_, val)
    rec.n = rec.n + 1
    local ev = type(val) == "table" and type(val[3]) == "table" and val[3][1]
    local data = type(ev) == "table" and type(ev.output) == "table" and ev.output.data
    local png = type(data) == "table" and data["image/png"]
    rec.image = type(png) == "string" and #png or nil
  end
  return rec
end

-- The calls of a render after a cell event: a scratch buffer of 400 lines
-- with one virt_text mark on each, and W, which reads the marks six times
-- with details and then builds 3,000 tables. Returns its time in ms.
local W_BUF = vim.api.nvim_create_buf(false, true)
local W_NS = vim.api.nvim_create_namespace("rpc_garbage_spec")
do
  local lines = {}
  for i = 1, 400 do lines[i] = "line " .. i end
  vim.api.nvim_buf_set_lines(W_BUF, 0, -1, false, lines)
  for i = 0, 399 do
    vim.api.nvim_buf_set_extmark(W_BUF, W_NS, i, 0, { virt_text = { { "x" .. i, "Comment" } } })
  end
end
local function work()
  local t0 = hrtime()
  local acc = 0
  for _ = 1, 6 do
    acc = acc + #vim.api.nvim_buf_get_extmarks(W_BUF, W_NS, 0, -1, { details = true })
  end
  local tmp = {}
  for i = 1, 3000 do tmp[i] = { i, "r" .. i } end
  local ms = (hrtime() - t0) / 1e6
  return ms, acc + #tmp
end

-- ── G. one 5 MB image frame, per reader ──────────────────────────────────

-- The client of a member, past its warm-up frame (the first frame a client
-- reads settles its queue and the allocator: it is read before anything is
-- counted or timed). A library member needs a reader made by the library.
local function member_client(pin)
  local c = new_client(pin)
  local rec = recorder(c)
  local reads = image_frame(0)
  for _, x in ipairs(reads) do feed(c, x) end
  return c, rec
end

local function g1(label, pin, expect_library)
  local c, rec = member_client(pin)
  chk(("G0 %s: the warm-up frame was dispatched once"):format(label), rec.n == 1, rec.n)
  if HAS_READER then
    if expect_library then
      chk(("G0 %s: the library's reader reads (c.frames ~= nil)"):format(label), c.frames ~= nil)
    else
      chk(("G0 %s: the Lua reader reads (c.frames == nil)"):format(label), c.frames == nil)
    end
  end
  local reads, size, image_len = image_frame(1)
  rec.n, rec.image = 0, nil
  collectgarbage()
  collectgarbage("stop")
  local k0 = collectgarbage("count")
  local ok, err = pcall(function() for _, x in ipairs(reads) do feed(c, x) end end)
  local k1 = collectgarbage("count")
  collectgarbage("restart")
  if not ok then error(err, 0) end
  local allocated = (k1 - k0) * 1024
  local ratio = allocated / size
  io.write(("  %s: one frame of %.2f MB (live heap %.1f MB, %d reads) allocated %.1f MB, %.2fx the frame\n")
    :format(label, size / 1e6, LIVE_MB, #reads, allocated / 1e6, ratio))
  chk(("G1 %s: exactly one frame dispatched, its image whole"):format(label),
      rec.n == 1 and rec.image == image_len, ("%d frames, image %s B, wanted %d B"):format(rec.n, tostring(rec.image), image_len))
  chk(("G1 %s: one 5 MB frame allocates at most 3x its bytes (%.2fx)"):format(label, ratio),
      ratio <= 3, ("%.1f MB for a %.2f MB frame, %.2fx"):format(allocated / 1e6, size / 1e6, ratio))
  return c
end

-- Ten runs: the median of runs 1 to 5 (as is) minus the median of runs 6 to
-- 10 (collected first).
local function g2_measure(c)
  local asis, collected = {}, {}
  for run = 1, 10 do
    local reads = image_frame(100 + run)   -- built outside the clock
    collectgarbage()
    for _, x in ipairs(reads) do feed(c, x) end
    reads = nil
    if run > 5 then collectgarbage() end
    local ms = work()
    if run > 5 then collected[#collected + 1] = ms else asis[#asis + 1] = ms end
  end
  local a, b = median(asis), median(collected)
  local function list(t)
    local s = {}
    for i, v in ipairs(t) do s[i] = ("%.2f"):format(v) end
    return table.concat(s, "/")
  end
  -- 0.5 ms held at the machine factor; on a GitHub runner a debt within 3 times that is reported, not failed
  -- (tests/lib/suite/machine_factor.lua)
  local MF = dofile(REPO .. "/tests/lib/suite/machine_factor.lua")
  local limit = MF.limit(0.5)
  local ok = a - b <= limit or MF.report("G2 collector debt after one 5 MB frame", a - b, limit, { unit = " ms" })
  return ok,
    ("debt %.3f ms (limit %.3f ms%s): W as is median %.3f ms (%s), collected median %.3f ms (%s)"):format(
      a - b, limit, MF.note(), a, list(asis), b, list(collected))
end

local function member(label, pin, expect_library)
  section(("G. %s"):format(label))
  local c = g1(label, pin, expect_library)
  budget(("G2 %s: collector debt after one 5 MB frame at most 0.5 ms"):format(label), function()
    return g2_measure(c)
  end)
end

io.write(("rpc_garbage_spec: %s reader tree, live heap %.1f MB, %d CPUs, load %.1f\n")
  :format(HAS_READER and "linear" or "old", LIVE_MB, NCPU, load1()))

try("G Lua reader", function() member("the Lua reader", "lua", false) end)

try("G library reader", function()
  chk("G0 the library loads", N.available() == true, vim.inspect(N.status()))
  assert(type(N.frames) == "function", "no jnv_frames in this tree (native.frames is absent)")
  member("the library's reader", nil, true)
end)

finish()
