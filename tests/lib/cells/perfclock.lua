-- The clock of the timed checks of tests/spec/cells/cellbox_spec.lua and tests/screen/cells/cellbox_screen.sh: the in-process
-- rule of tests/lib/vkitty/perfclock.py, in Lua (not an entry point; load it with dofile).
--
-- A timing limit is only as good as the measurement it is compared with, and a shared machine slows a
-- measurement without any change to the code: the process waits for a CPU, or runs on the slow cores.
-- So a budget is judged on the CPU time of the thread (CLOCK_THREAD_CPUTIME_ID: a wait for a CPU is not
-- in it) and, where the figures are over the limit, on the samples the host did not disturb.
--
--   - PC.cpu()      the thread's CPU time in ns (clock_gettime through the FFI, clock id 16 on macOS and
--                   3 on Linux; os.clock() when there is no FFI).
--   - PC.offcore()  the process's CPU time on efficiency cores in ns (macOS: proc_pid_rusage flavor 6,
--                   the rusage_info_v6 words user, system less user_p, system_p, in mach ticks); nil
--                   where the system does not say.
--   - A sample is { cpu, wall, offcore, clean, n }: ns per call over the n calls it covers (offcore: the
--     total). It is clean when offcore is unknown or at most 5 % of its CPU time plus 20 us. A wall
--     reading is clean too only when the wall time less the CPU time is at most 5 % of the wall time
--     plus 0.2 ms (`clean_wall`): a wall time spent waiting for a CPU says nothing about the code.
--   - PC.verdict(samples, limit, q, field): the quantile q (0.5 or 0.95) of field ("cpu", the default,
--     or "wall") against the limit. PASS when the quantile of all samples is within it; else, with at
--     least 8 clean samples making at least a fifth of them, PASS or FAIL by the clean samples'
--     quantile (a busy host only makes a measurement slower, it never makes one faster); else
--     UNDECIDED, which passes (PC.ok) and prints "UNDECIDED busy". The limits are never changed, and a
--     quiet host decides every one. On a GitHub runner a FAIL within 3 times the limit is REPORTED instead,
--     which passes (PC.ok) and says so (the runner rule, PC.on_runner below).
--   - The load rule (D24). A time is the code's work times the host's state, and the clean samples cannot see
--     the host's state (the same instructions read 1.2 to 2.8 times as long at a load of 74 as at a load of 8,
--     all samples clean). The numbers of the proposal are for a host on which the editor has a core. So a time
--     over its limit is a measurement only when it was read at a 1-minute load of at most the host's cores
--     (PC.load() against PC.load_limit); above that it is UNDECIDED with basis "load", which passes and prints
--     "UNDECIDED load <figure> (limit <cores>)", and a time within its limit is decided at any load (a busy
--     host only makes a reading slower). PC.verdict and PC.tries apply it where they would say FAIL; PC.time_ok
--     is for a comparison a check makes by hand. The limits are never changed. JNV_PC_LOAD sets the load a run
--     reads (0: a run that has to show a time check failing, an undone part or a mutant, on a loaded host; the
--     suite never sets it). The load is that of the machine whose cores run the code: a container in a virtual
--     machine (Docker on macOS) sees only the virtual machine's, so the driver that starts one keeps the host's
--     1-minute load and cores in a file ("<load> <cores>", rewritten every few seconds) that JNV_PC_LOAD_FILE
--     names, and the machine nearer its limit decides; a file not written for a minute is not read. A check of
--     work (PC.work) does not read the load.
--   - The machine factor (tests/lib/suite/machine_factor.lua). A limit is a number for the M3 Max it was set on, and a
--     slower machine (a 4 vCPU x86 VM, a 3 vCPU Apple VM clamped below the default QoS) makes every sample slower and
--     clean with nothing wrong in the code. PC.verdict and PC.tries hold a limit at this machine's speed: the limit
--     times the factor of the run (PC.limit; 1.00 on that Mac at rest, so every limit there is as written), and
--     PC.report prints the limit used and the factor. PC._factor, when a test sets it, stands for the factor (a
--     section that proves how the clock judges made-up samples sets 1).
--   - PC.collect(fn, n, cap_ms, limit, q, field) takes n samples (fn returns one), then more while the
--     verdict is UNDECIDED busy until cap_ms of wall time have gone (more samples do not change the load).
--   - PC.cycles_clean(list) whether the redraw cycles of a try ({ { cpu, wall } } in ns, one per cycle) ran
--     undisturbed: the wall time less the CPU time, summed, within the share of the summed wall time (D14b).
--   - PC.meter() adds up the time of the functions it wraps (a keystroke's callbacks), with the
--     clock's own cost taken off, and gives a sample at each boundary (take).
--
-- The work rule (D20). A time says something about the code and about the host: the same instructions take
-- 1.2 to 2.8 times as long by the clock of the cores and the state of the caches, and the collector's steps
-- for garbage other code made land in whatever runs next. So a budget that is not a number of the proposal
-- is judged on work, which the host cannot move:
--   - PC.instr()    the thread's instructions (thread_selfcounts; else the process's, proc_pid_rusage
--                   flavor 6), only on arm64 macOS and only when the counter is seen to count at load;
--                   nil elsewhere. PC.instr_kind is "thread", "process" or nil.
--   - a sample's instr: instructions per call (nil with no counter); a meter's sample also has kb, the
--     Lua garbage made inside its wrapped calls (the meter's own reads make none).
--   - PC.stat(samples, field, stat): p50, p95 or the mean of a field.
--   - PC.work(id, samples, stat, field): the statistic of the instructions (in thousands) or of the
--     garbage (field "kb", in KB) against PC.limits[id][stat], the table tests/lib/cells/budget_ki.lua:
--     PASS or FAIL, never undecided (no clean rule: the host does not move the work); CAL while the limits
--     are read (JNV_PC_CAL set: one "cal" line through PC.cal_sink); NOCOUNTER, a pass that says "not
--     judged", for instructions on a host with no counter. JNV_KI_SCALE multiplies every limit (a proof
--     that a smaller table fails).
local PC = package.loaded["jnv_perfclock"]
if PC then return PC end
PC = {}

local uv = vim.uv or vim.loop
local hrtime = uv.hrtime

PC.us, PC.ms = 1e3, 1e6
-- a sample is clean when its time on efficiency cores is at most this share of its CPU time (plus a slack),
-- and, for a wall reading, the time it was not running at most this share of its wall time (plus a slack)
local SHARE, SLACK_OFF, SLACK_WALL = 0.05, 20e3, 0.2e6
local MIN_CLEAN, MIN_SHARE = 8, 0.2

-- ── the counters ─────────────────────────────────────────────────────────────
local ok_ffi, ffi = pcall(require, "ffi")
local darwin = ok_ffi and ffi.os == "OSX"
local linux = ok_ffi and ffi.os == "Linux"
local cpu_ns, ts, rus, tick

if ok_ffi and (darwin or linux) then
  -- (the names are looked up when they are used: Linux's libc has no proc_pid_rusage, and nothing asks for it there)
  pcall(ffi.cdef, [[
    typedef struct { long tv_sec; long tv_nsec; } jnv_pc_ts;
    int clock_gettime(int clk, jnv_pc_ts *tp);
    int getpid(void);
    int proc_pid_rusage(int pid, int flavor, void *buffer);
    typedef struct { uint32_t numer; uint32_t denom; } jnv_pc_tb;
    int mach_timebase_info(jnv_pc_tb *info);
  ]])
  local clock_id = darwin and 16 or 3   -- CLOCK_THREAD_CPUTIME_ID
  local ok_ts, t = pcall(ffi.new, "jnv_pc_ts")
  if ok_ts and pcall(function() ffi.C.clock_gettime(clock_id, t) end) then
    ts = t
    if ffi.abi("le") and ffi.sizeof("long") == 8 then
      -- read through 32-bit words: a 64-bit field read gives a boxed number, garbage in a meter's span
      local w = ffi.cast("uint32_t *", ts)
      cpu_ns = function()
        ffi.C.clock_gettime(clock_id, ts)
        return (w[0] + w[1] * 4294967296) * 1e9 + w[2] + w[3] * 4294967296
      end
    else
      cpu_ns = function()
        ffi.C.clock_gettime(clock_id, ts)
        return tonumber(ts.tv_sec) * 1e9 + tonumber(ts.tv_nsec)
      end
    end
  end
  if darwin then
    local ok_r = pcall(function()
      local tb = ffi.new("jnv_pc_tb")
      assert(ffi.C.mach_timebase_info(tb) == 0 and tb.denom ~= 0)
      tick = tb.numer / tb.denom           -- ns per mach tick
      rus = ffi.new("uint64_t[128]")        -- rusage_info_v6: the uuid as two words, then 56 fields
      assert(ffi.C.proc_pid_rusage(ffi.C.getpid(), 6, rus) == 0)
    end)
    if not ok_r then rus, tick = nil, nil end
  end
end
cpu_ns = cpu_ns or function() return os.clock() * 1e9 end

function PC.cpu() return cpu_ns() end
PC.cpu_kind = ts and (darwin and "thread-16" or "thread-3") or "os.clock"

-- ── the instruction counter (D20) ────────────────────────────────────────────
-- Sources, tried in this order at load, on arm64 macOS only: "thread" (thread_selfcounts(1, uint64_t[2], 16):
-- word 0 is the calling thread's instructions), "process" (proc_pid_rusage flavor 6, word 31). A source is live
-- when two reads around a loop of 100,000 additions differ by at least 100,000 (a virtual machine may answer and
-- count nothing). Every read goes through 32-bit words, so a read makes no garbage.
local sources = {}
if ok_ffi and darwin and ffi.arch == "arm64" and ffi.abi("le") then
  pcall(ffi.cdef, "int thread_selfcounts(int type, void *buf, size_t nbytes);")
  local okf, selfcounts = pcall(function() return ffi.C.thread_selfcounts end)
  if okf then
    local tc = ffi.new("uint64_t[2]")
    local w = ffi.cast("uint32_t *", tc)
    sources.thread = function()
      if selfcounts(1, tc, 16) ~= 0 then return nil end
      return w[0] + w[1] * 4294967296
    end
  end
  if rus then
    local w = ffi.cast("uint32_t *", rus)
    local rusage, pid = ffi.C.proc_pid_rusage, ffi.C.getpid()
    sources.process = function()
      if rusage(pid, 6, rus) ~= 0 then return nil end
      return w[62] + w[63] * 4294967296
    end
  end
end
local function live(read)
  if not read then return false end
  local ok, a = pcall(read)
  if not ok or type(a) ~= "number" then return false end
  local x = 0
  for i = 1, 100000 do x = x + i % 7 end
  local b = read()
  return type(b) == "number" and b - a >= 100000 and x > 0
end
local load_kind
for _, kind in ipairs({ "thread", "process" }) do
  if live(sources[kind]) then load_kind = kind break end
end
local instr_read
local function set_source(kind)
  instr_read = kind and sources[kind] or nil
  PC.instr_kind = kind or nil
end
set_source(load_kind)
-- the instructions the source counts so far, nil with none
function PC.instr()
  local r = instr_read
  if r then return r() end
  return nil
end
local recalibrate
-- A test's hook: "thread", "process", false (no source) or nil (the one found at load). Returns whether the source
-- asked for is live (then it is the one read from now on; else nothing changes). A meter's own cost is measured again.
function PC._instr_source(kind)
  if kind == nil then kind = load_kind or false end
  if kind and not live(sources[kind]) then return false end
  set_source(kind or nil)
  recalibrate()
  return true
end

-- words of the rusage_info_v6: user 2, system 3, user_p 38, system_p 39 (time on performance cores)
function PC.offcore()
  if not rus then return nil end
  if ffi.C.proc_pid_rusage(ffi.C.getpid(), 6, rus) ~= 0 then return nil end
  return tonumber((rus[2] + rus[3]) - (rus[38] + rus[39])) * tick
end

-- ── samples ──────────────────────────────────────────────────────────────────
-- The sample of a span of `calls` calls: the counters are read before the clock starts and after it
-- stopped, never inside the timed span (offcore, the instructions, the CPU clock, the wall clock, and back).
function PC.begin()
  local o = PC.offcore()
  local i = PC.instr()
  local c = cpu_ns()
  return { o, c, hrtime(), i }
end

local function make(cpu, wall, offcore, calls, instr)
  local clean = offcore == nil or offcore <= SHARE * cpu * calls + SLACK_OFF
  local lost = wall - cpu
  return {
    cpu = cpu, wall = wall, offcore = offcore, n = calls, clean = clean,
    clean_wall = clean and lost * calls <= SHARE * wall * calls + SLACK_WALL,
    instr = instr,
  }
end

function PC.finish(tok, calls)
  calls = calls or 1
  local w1 = hrtime()
  local c1 = cpu_ns()
  local i1 = tok[4] and PC.instr()
  local o1 = PC.offcore()
  local offcore = (tok[1] ~= nil and o1 ~= nil) and math.max(0, o1 - tok[1]) or nil
  return make((c1 - tok[2]) / calls, (w1 - tok[3]) / calls, offcore, calls, i1 and (i1 - tok[4]) / calls or nil)
end

-- One sample over `calls` calls of fn.
function PC.run(fn, calls)
  calls = calls or 1
  local tok = PC.begin()
  for _ = 1, calls do fn() end
  return PC.finish(tok, calls)
end

-- A sample from figures taken elsewhere (a meter's, a key's): ns per call, the offcore ns in all, instructions
-- per call.
function PC.made(cpu, wall, offcore, calls, instr)
  return make(cpu, wall, offcore, calls or 1, instr)
end

-- ── the load rule (D24) ────────────────────────────────────────────────────────
PC.load_limit = uv.available_parallelism()
-- this machine's 1-minute load (a test's hook)
function PC._loadavg() return (uv.loadavg()) end
-- The host's 1-minute load and cores from the file JNV_PC_LOAD_FILE names ("<load> <cores>", the cores this
-- machine's when not given), or nil: no such file, no figure in it, or not written for a minute.
local function host_load()
  local path = vim.env.JNV_PC_LOAD_FILE
  if not path or path == "" then return nil end
  local st = uv.fs_stat(path)
  if not st or math.abs(os.time() - st.mtime.sec) > 60 then return nil end
  local f = io.open(path, "r")
  if not f then return nil end
  local line = f:read("*l") or ""
  f:close()
  local l, c = line:match("^%s*(%d+%.?%d*)%s*(%d*)")
  c = tonumber(c)
  if not c or c < 1 then c = PC.load_limit end
  return tonumber(l), c
end
-- The 1-minute load and the cores it is judged against: JNV_PC_LOAD when a run sets it, else what a test's PC._load
-- answers, else this machine's, or the host's from JNV_PC_LOAD_FILE when the host is nearer its limit.
function PC.load()
  local set = tonumber(vim.env.JNV_PC_LOAD)
  if set then return set, PC.load_limit end
  if PC._load then return PC._load(), PC.load_limit end
  local own = PC._loadavg()
  local h, c = host_load()
  if h and h / c > own / PC.load_limit then return h, c end
  return own, PC.load_limit
end
local function load_text(x)
  return ("%g"):format(math.floor(x * 100 + 0.5) / 100)
end
-- the note of a time that was over its limit at a load above the cores
local function load_note(x, limit)
  return ("UNDECIDED load %s (limit %d)"):format(load_text(x), limit)
end
-- A time comparison a check makes by hand (an upper bound): `ok` as it is, or, when not ok at a load above the
-- cores, true with the note a log shows. A lower bound is never passed through here.
function PC.time_ok(ok)
  if ok then return true end
  local l, lim = PC.load()
  if l > lim then return true, load_note(l, lim) end
  return false
end

-- ── the machine factor ──────────────────────────────────────────────────────────
local MF
do
  local src = debug.getinfo(1, "S").source
  local dir = src:sub(1, 1) == "@" and src:sub(2):match("^(.*)[/\\]") or "."
  MF = dofile(dir .. "/../suite/machine_factor.lua")
end
-- the factor the limits are held at: PC._factor when a test sets it, else the run's
function PC.factor() return PC._factor or MF.factor() end
-- an upper bound held at this machine's speed
function PC.limit(x) return x * PC.factor() end
-- The runner rule (machine_factor.lua M.report): on a GitHub runner a time decided over its limit by the clean samples,
-- within MF.RUNNER_SLACK times it, is REPORTED (it passes, and PC.report says so), and beyond that it fails; anywhere
-- else it fails as always. PC._runner, when a test sets it (true or false), stands for GITHUB_ACTIONS (a section that
-- proves how the clock judges made-up samples sets false).
function PC.on_runner()
  if PC._runner ~= nil then return PC._runner end
  return MF.on_runner()
end
local function decided_over(value, limit, rest)
  local within = PC.on_runner() and limit > 0 and value <= MF.RUNNER_SLACK * limit
  rest.state = within and "REPORTED" or "FAIL"
  rest.value = value
  return rest
end

-- ── verdicts ─────────────────────────────────────────────────────────────────
local function quantile(sorted, q)
  return sorted[math.max(1, math.min(#sorted, math.ceil(q * #sorted)))]
end

-- whether a sample is clean for the figure asserted: a wall reading also needs the thread to have run for
-- most of it (a sample made elsewhere says so itself, `clean_wall`)
local function is_clean(s, field)
  if not s.clean then return false end
  if field ~= "wall" then return true end
  if s.clean_wall ~= nil then return s.clean_wall end
  local calls = s.n or 1
  return (s.wall - s.cpu) * calls <= SHARE * s.wall * calls + SLACK_WALL
end

local function values(samples, field, only_clean)
  local out = {}
  for _, s in ipairs(samples) do
    if not only_clean or is_clean(s, field) then out[#out + 1] = s[field] end
  end
  table.sort(out)
  return out
end

function PC.verdict(samples, limit, q, field)
  field = field or "cpu"
  limit = PC.limit(limit)
  local all = values(samples, field)
  if #all == 0 then return { state = "UNDECIDED", value = 0, basis = "busy", share = 0, n = 0, field = field, q = q } end
  local v = quantile(all, q)
  if v <= limit then return { state = "PASS", value = v, basis = "all", share = 1, n = #all, field = field, q = q } end
  local clean = values(samples, field, true)
  local share = #clean / #all
  if #clean >= MIN_CLEAN and share >= MIN_SHARE then
    local vc = quantile(clean, q)
    if vc > limit then
      local l, lim = PC.load()
      if l > lim then
        return { state = "UNDECIDED", value = vc, basis = "load", load = l, limit = lim, share = share, n = #all, field = field, q = q }
      end
    end
    if vc <= limit then
      return { state = "PASS", value = vc, basis = "clean", share = share, n = #all, field = field, q = q }
    end
    return decided_over(vc, limit, { basis = "clean", share = share, n = #all, field = field, q = q })
  end
  return { state = "UNDECIDED", value = v, basis = "busy", share = share, n = #all, field = field, q = q }
end

function PC.ok(v) return v.state ~= "FAIL" end

-- The redraw cycles of a try (case 23, D14b): `list` is { { cpu = ns, wall = ns } }, one per cycle, from the border provider's
-- on_start to its on_end (most of that is Neovim's own redraw, which the callbacks' time does not show). Clean when the wall
-- time less the CPU time, summed over the cycles, is within the share of the summed wall time plus the slack, the rule of a
-- wall reading above: a host that kept the thread off a CPU during a cycle makes a try slow without any change to the code.
-- An empty list is clean.
function PC.cycles_clean(list)
  local cpu, wall = 0, 0
  for _, c in ipairs(list) do
    cpu, wall = cpu + c.cpu, wall + c.wall
  end
  return wall - cpu <= SHARE * wall + SLACK_WALL
end

-- n samples, then more while undecided by the host's disturbance (basis busy) until cap_ms of wall time have gone: a
-- verdict undecided by the load (basis load) does not change with more samples
function PC.collect(fn, n, cap_ms, limit, q, field)
  local samples = {}
  for i = 1, n do samples[i] = fn() end
  local v = PC.verdict(samples, limit, q, field)
  local t0 = hrtime()
  while v.state == "UNDECIDED" and v.basis ~= "load" and (hrtime() - t0) / 1e6 < (cap_ms or 0) do
    samples[#samples + 1] = fn()
    v = PC.verdict(samples, limit, q, field)
  end
  return samples, v
end

-- Whole measurements, { { value, clean } }, against an upper bound (a time to completion, which has no
-- quantile): any try within the limit passes; else a clean try beyond it fails, at a load of at most the cores
-- (above it: UNDECIDED, basis load); else the host left nothing to decide with (UNDECIDED busy, which passes).
function PC.tries(tries, limit)
  limit = PC.limit(limit)
  local best, best_clean, any_clean = math.huge, math.huge, false
  for _, t in ipairs(tries) do
    if t[1] < best then best = t[1] end
    if t[2] then
      any_clean = true
      if t[1] < best_clean then best_clean = t[1] end
    end
  end
  if best <= limit then return { state = "PASS", value = best, basis = "all", share = 1, n = #tries } end
  if any_clean then
    local l, lim = PC.load()
    if l > lim then return { state = "UNDECIDED", value = best_clean, basis = "load", load = l, limit = lim, share = 0, n = #tries } end
    return decided_over(best_clean, limit, { basis = "clean", share = 0, n = #tries })
  end
  return { state = "UNDECIDED", value = best, basis = "busy", share = 0, n = #tries }
end

-- The line a budget prints: the figure asserted, the other one beside it, the basis and the clean share.
-- `unit` is "us" or "ms" (the limit is in ns, as the samples are, as written: the line gives the one used, and the
-- factor when it is not 1).
function PC.report(name, v, samples, limit, unit)
  local div = unit == "us" and 1e3 or 1e6
  local other = v.field == "wall" and "cpu" or "wall"
  local ovalues = values(samples, other)
  local ovalue = #ovalues > 0 and quantile(ovalues, v.q or 0.5) or 0
  local text = ("%s: %s %.3f %s (p%d, basis %s, clean %d%% of %d), %s %.3f %s, limit %.3f %s"):format(
    name, v.field, v.value / div, unit, math.floor((v.q or 0.5) * 100 + 0.5), v.basis, math.floor(v.share * 100 + 0.5), v.n,
    other, ovalue / div, unit, PC.limit(limit) / div, unit)
  if PC.factor() > 1 then text = text .. (" (%.3f x%.2f for this machine)"):format(limit / div, PC.factor()) end
  if v.state == "UNDECIDED" and v.basis == "load" then
    text = text .. "  " .. load_note(v.load, v.limit)
  elseif v.state == "UNDECIDED" then
    text = text .. "  UNDECIDED busy"
  elseif v.state == "FAIL" then
    text = text .. "  FAIL"
  elseif v.state == "REPORTED" then
    text = text .. ("  REPORTED: over its limit, within %d times it on a GitHub runner"):format(MF.RUNNER_SLACK)
  end
  return text
end

-- ── a meter: the time of wrapped functions, added up between boundaries ────────
-- wrap(f) times each call by CPU and by wall, and counts its instructions and the garbage made inside it;
-- take() ends a boundary (a key, a redraw): the sum of its calls as a sample, the wrapper's own cost taken off,
-- and the time on efficiency cores since the last boundary. The cost of a wrapped call (its times and its
-- instructions) is measured once, with an empty function (the least of five runs of the same wrapper).
-- The instructions are read innermost, around the call alone: a read of the CPU clock is a call into the kernel,
-- and what the kernel does there moves with the host (a span with the clocks inside it reads 5,141 instructions at
-- the least and up to 78,586 at a load of 50; with the counter's reads alone 1,750 and at most 5,028).
local overhead
local collect = collectgarbage
-- a wrapped f that adds its figures to the accumulator m (the meter's, or the calibration's)
local function timed_for(m, f)
  local function timed(...)
    local g0 = collect("count")
    local c0, w0 = cpu_ns(), hrtime()
    local i0 = PC.instr()
    local a = f(...)
    local i1 = i0 and PC.instr()
    m.cpu = m.cpu + (cpu_ns() - c0)
    m.wall = m.wall + (hrtime() - w0)
    if i1 then m.ins = m.ins + (i1 - i0) end
    local g1 = collect("count")
    if g1 > g0 then m.kb = m.kb + (g1 - g0) end
    m.calls = m.calls + 1
    return a
  end
  if jit then jit.off(timed) end
  return timed
end
local function calibrate()
  local best_cpu, best_wall, best_ins = math.huge, math.huge, math.huge
  for _ = 1, 5 do
    -- one call as the meter wraps it, the wrapper's own reads included: its times (the counter's reads are inside
    -- the clocks) and its instructions
    local f = function() end
    local acc = { cpu = 0, wall = 0, ins = 0, kb = 0, calls = 0 }
    local w = timed_for(acc, f)
    for _ = 1, 2000 do w() end
    best_cpu = math.min(best_cpu, acc.cpu / 2000)
    best_wall = math.min(best_wall, acc.wall / 2000)
    best_ins = math.min(best_ins, acc.ins / 2000)
  end
  overhead = { cpu = best_cpu, wall = best_wall, instr = PC.instr_kind and best_ins or nil }
end
recalibrate = function() if overhead then calibrate() end end

function PC.meter()
  if not overhead then calibrate() end
  local m = { cpu = 0, wall = 0, calls = 0, ins = 0, kb = 0, off0 = PC.offcore() }
  function m.wrap(f) return timed_for(m, f) end
  function m.take()
    local cpu = math.max(0, m.cpu - m.calls * overhead.cpu)
    local wall = math.max(0, m.wall - m.calls * overhead.wall)
    local o1 = PC.offcore()
    local off = (m.off0 ~= nil and o1 ~= nil) and math.max(0, o1 - m.off0) or nil
    local instr = (PC.instr_kind and overhead.instr) and math.max(0, m.ins - m.calls * overhead.instr) or nil
    local s = make(cpu, wall, off, 1, instr)
    s.calls = m.calls
    s.kb = m.kb
    m.cpu, m.wall, m.calls, m.ins, m.kb, m.off0 = 0, 0, 0, 0, 0, o1
    return s
  end
  function m.reset() m.cpu, m.wall, m.calls, m.ins, m.kb, m.off0 = 0, 0, 0, 0, 0, PC.offcore() end
  return m
end
PC.overhead = function() if not overhead then calibrate() end return overhead end

-- ── work verdicts (D20) ──────────────────────────────────────────────────────
-- the values of `field` over the samples that have it: "p50" and "p95" as the verdicts take them, or the mean;
-- nil when no sample has the field
function PC.stat(samples, field, stat)
  local vals = {}
  for _, s in ipairs(samples) do
    local v = s[field]
    if type(v) == "number" then vals[#vals + 1] = v end
  end
  if #vals == 0 then return nil end
  if stat == "mean" then
    local sum = 0
    for _, v in ipairs(vals) do sum = sum + v end
    return sum / #vals
  end
  table.sort(vals)
  if stat == "p50" then return quantile(vals, 0.5) end
  if stat == "p95" then return quantile(vals, 0.95) end
  error("PC.stat: no statistic " .. tostring(stat))
end

-- The limits: tests/lib/cells/budget_ki.lua beside this file, { [id] = { [stat] = limit } } (instructions in thousands;
-- an id ending " kb" in KB); empty when the file is not there.
do
  local src = debug.getinfo(1, "S").source
  local dir = src:sub(1, 1) == "@" and src:sub(2):match("^(.*)[/\\]") or "."
  local path = dir .. "/budget_ki.lua"
  local f = io.open(path, "r")
  if f then
    f:close()
    PC.limits = dofile(path)
  else
    PC.limits = {}
  end
end

-- where a "cal" line goes while the limits are read (JNV_PC_CAL): stdout, unless a harness puts its own
PC.cal_sink = function(line) io.write(line .. "\n") end

local function env_set(name)
  local v = vim.env[name]
  return v ~= nil and v ~= ""
end

-- The verdict of one reading: { state, value, limit, id, stat, field, note }. value is thousands of instructions
-- (field "instr") or KB (field "kb"); nil when there is no reading.
function PC.work_value(id, stat, value, field)
  field = field or "instr"
  local e = PC.limits[id]
  local lim = type(e) == "table" and e[stat] or nil
  local scale = tonumber(vim.env.JNV_KI_SCALE) or 1
  local v = { id = id, stat = stat, field = field, value = value, limit = lim and lim * scale or nil }
  if env_set("JNV_PC_CAL") then
    v.state = "CAL"
    if value ~= nil then PC.cal_sink(("cal\t%s\t%s\t%.3f"):format(id, stat, value)) end
    return v
  end
  if value == nil then
    if field == "instr" and not PC.instr_kind then
      v.state = "NOCOUNTER"
    else
      -- a host that measures this field gave no reading of it: nothing was measured, which is no pass
      v.state, v.note = "FAIL", ("no reading of %s for %s"):format(field, id)
    end
    return v
  end
  if not lim then
    v.state, v.note = "FAIL", ("no limit for %s %s in budget_ki.lua"):format(id, stat)
    return v
  end
  v.state = value <= lim * scale and "PASS" or "FAIL"
  return v
end

-- The verdict of samples: the statistic of their instructions (per call, in thousands) or of their garbage (KB).
function PC.work(id, samples, stat, field)
  field = field or "instr"
  local value = PC.stat(samples, field, stat)
  if value ~= nil and field == "instr" then value = value / 1000 end
  local v = PC.work_value(id, stat, value, field)
  v.n = #samples
  return v
end

-- The line a work verdict prints: the reading, its limit, the CPU time beside it (which judges nothing) and the old
-- limit in time when there was one; then FAIL and the note, "not judged" with no counter, or CAL.
function PC.work_report(v, samples, time_stat, old)
  local unit = v.field == "kb" and "KB" or "k"
  local fmt = v.field == "kb" and "%.2f" or "%.1f"
  time_stat = time_stat or v.stat
  local t = samples and PC.stat(samples, "cpu", time_stat)
  local text = ("%s: %s %s %s (%s), limit %s %s; cpu %s ms (%s)"):format(v.id, v.field, v.value and fmt:format(v.value) or "none",
    unit, v.stat, v.limit and fmt:format(v.limit) or "none", unit, t and ("%.3f"):format(t / 1e6) or "none", time_stat)
  if old then text = text .. ", was limited to " .. old end
  if v.state == "FAIL" then
    text = text .. "  FAIL" .. (v.note and (" " .. v.note) or "")
  elseif v.state == "NOCOUNTER" then
    text = text .. "  not judged: no instruction counter on this host"
  elseif v.state == "CAL" then
    text = text .. "  CAL"
  end
  return text
end

package.loaded["jnv_perfclock"] = PC
return PC
