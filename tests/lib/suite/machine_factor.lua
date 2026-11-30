-- The machine factor of the timed checks: how much slower this machine runs than the 16 core M3 Max their limits
-- were set on, one number for a whole suite run (not an entry point when loaded; `nvim --clean -l <this file>
-- --measure` prints one reading).
--
-- A limit of a timed check is a number for the machine it was set on. A slower CPU (the 4 vCPU x86 VM of GitHub's
-- ubuntu runner) makes every sample slower with nothing wrong in the code, and its samples are clean: the thread
-- was not switched out and lost no time it can see. A machine whose process runs clamped below the default QoS (the
-- 3 vCPU Apple VM of GitHub's macOS runner, whose jobs run at about utility) runs on slow cores and coalesces its
-- timers (a 5 ms sleep took 13 to 42 ms there), so anything paced by a wait comes late too. The factor is
--
--   clamp(max(cpu, timer), 1, CAP)
--
--   - cpu: for each of five kinds of work (KINDS below), its best of RUNS runs over its best here (REF_MS, with a
--     tenth of headroom, so this Mac at rest reads 1.00), the slowest kind's;
--   - timer: the mean of SLEEPS sleeps of SLEEP_MS over SLEEP_MS, read as 1 under LEEWAY (a machine's own leeway,
--     as the web engine's TimerGauge reads it: macOS lets a timed wait run about 10 % long, 23 % with the other
--     cores at a load of 12; Linux 1 to 2 %; a process clamped to utility here reads 2.9 to 3.3). A clamped process's
--     timers wake on a coalescing boundary, anywhere from the deadline to five times it, so the mean of 30 is what
--     is steady from one reading to the next.
--
-- The suite measures it once (tests/lib/suite/machine_factor.sh, from tests/run_all.sh before its first step) and
-- exports JNV_MACHINE_FACTOR (and JNV_MACHINE_INFO, the line its header prints); a run by hand measures it at the
-- first helper that asks and keeps it in $JNV_RUN_ROOT/machine_factor. Setting JNV_MACHINE_FACTOR by hand sets it
-- (1: every limit as written, the proof that a check fails a slowdown on a slow machine).
--
-- What reads it: this module (M.factor, M.limit, M.ratio; tests/lib/cells/perfclock.lua's verdicts use it), the
-- Python helpers through tests/lib/suite/machine_factor.py, the shell's jnv_mf_scale (machine_factor.sh) and the
-- Rust budgets through tests/lib/suite/machine_factor.rs. An absolute limit is the limit times the factor; a ratio limit 1 + m (plots
-- against text, say) is 1 + m times the factor, at most RATIO_CAP. On this Mac at rest the factor is 1.00 and every
-- limit is as written.
local M = package.loaded["jnv_machine_factor"]
if M then return M end
M = {}

M.CAP = 8
M.RATIO_CAP = 1.5
M.RUNS = 9
M.SLEEPS = 30
M.SLEEP_MS = 5
M.LEEWAY = 1.5
M.HEADROOM = 1.10
-- each kind's best of RUNS on the M3 Max (nvim 0.12.6, LuaJIT 2.1) in ms, the slowest of ten readings at a load of 5
-- from the other cores (a kind's ten were within 5 % of each other); times HEADROOM in measure()
M.REF_MS = { jit = 2.70, interp = 3.76, strings = 2.64, alloc = 4.74, nvim = 2.69 }

local uv = vim.uv or vim.loop

-- The work, in five kinds, each a fixed amount with a number for its result (so nothing is optimized away): what the
-- JIT compiles (a numeric loop, an array), the interpreter (records sorted by a Lua comparator, a loop, with the JIT
-- off), the string library (format, concat, gmatch, gsub, find), the allocator and the collector (small tables made
-- and dropped, a full collection), and Neovim's own C code (buffer lines set and read, display widths). A machine is
-- as slow as its slowest kind against this Mac: checks measure every kind, and one kind can lose more than another (a
-- check of setcellwidths() ranges read 1.9 times its time here on the ubuntu runner, the median of the cell box's
-- budgets 1.15).
local function k_jit()
  local acc, t = 0, {}
  for i = 1, 400000 do acc = (acc + i * i) % 1000003 end
  for i = 1, 50000 do t[i] = i * 3 end
  for i = 1, 50000 do acc = acc + t[i] % 7 end
  return acc
end
local function k_interp_body()
  local t, acc = {}, 0
  for i = 1, 6000 do t[i] = { k = (i * 7919) % 10007, v = i } end
  table.sort(t, function(a, b) if a.k ~= b.k then return a.k < b.k end return a.v < b.v end)
  for i = 1, 60000 do acc = (acc + i * 3) % 65521 end
  for i = 1, #t do acc = acc + t[i].v end
  return acc
end
local function k_interp() return k_interp_body() end
if jit then
  jit.off(k_interp, true)
  jit.off(k_interp_body, true)
end
local function k_strings()
  local acc = 0
  for _ = 1, 2 do
    local parts, x = {}, 7
    for i = 1, 5000 do
      x = (x * 75 + 74) % 65537
      parts[#parts + 1] = ("%d:%s|%05x"):format(x, i % 3 == 0 and "cell" or "out", i)
    end
    local s = table.concat(parts, ",")
    for w in s:gmatch("[^,]+") do acc = acc + #w end
    acc = acc + #s:gsub("cell", "c") + (s:find("99999", 1, true) or 0)
  end
  return acc
end
local function k_alloc()
  local keep = {}
  for i = 1, 30000 do keep[i % 2000 + 1] = { i, tostring(i), { i } } end
  collectgarbage()
  return #keep
end
local nvim_buf, nvim_lines
local function k_nvim()
  if not nvim_buf then
    nvim_buf = vim.api.nvim_create_buf(false, true)
    nvim_lines = {}
    for i = 1, 400 do nvim_lines[i] = ("line %d \230\188\162\229\173\151 text %s"):format(i, ("x"):rep(i % 40)) end
  end
  local w = 0
  for _ = 1, 12 do
    vim.api.nvim_buf_set_lines(nvim_buf, 0, -1, false, nvim_lines)
    for _, l in ipairs(vim.api.nvim_buf_get_lines(nvim_buf, 0, -1, false)) do
      w = w + vim.fn.strdisplaywidth(l) + vim.api.nvim_strwidth(l)
    end
  end
  return w
end
M.KINDS = {
  { "jit", k_jit }, { "interp", k_interp }, { "strings", k_strings }, { "alloc", k_alloc }, { "nvim", k_nvim },
}

local function ms() return uv.hrtime() / 1e6 end

-- One reading: { factor, cpu, timer, kind (the slowest one), best = { [kind] = ms }, sleep_ms (the mean) }, the
-- factors rounded to two decimals.
function M.measure()
  for _, k in ipairs(M.KINDS) do k[2]() end
  collectgarbage()
  local best = {}
  for _ = 1, M.RUNS do
    for _, k in ipairs(M.KINDS) do
      local t0 = ms()
      k[2]()
      local d = ms() - t0
      if not best[k[1]] or d < best[k[1]] then best[k[1]] = d end
    end
  end
  local slowest, kind = 0, M.KINDS[1][1]
  for _, k in ipairs(M.KINDS) do
    local ref = (M.REF_MS[k[1]] or 0) * M.HEADROOM
    local x = ref > 0 and best[k[1]] / ref or 0
    if x > slowest then slowest, kind = x, k[1] end
  end
  local sum = 0
  for _ = 1, M.SLEEPS do
    local t0 = ms()
    uv.sleep(M.SLEEP_MS)
    sum = sum + (ms() - t0)
  end
  local mean = sum / M.SLEEPS
  local function r2(x) return math.floor(x * 100 + 0.5) / 100 end
  local cpu = r2(math.max(1, slowest))
  local raw = mean / M.SLEEP_MS
  local timer = r2(raw < M.LEEWAY and 1 or raw)
  local factor = r2(math.min(M.CAP, math.max(1, cpu, timer)))
  return { factor = factor, cpu = cpu, timer = timer, kind = kind, best = best, sleep_ms = mean }
end

-- The line a reading is kept as: "<factor> <cpu> <timer> <slowest kind> <sleep mean ms> <kind>=<best ms>...".
function M.line(r)
  local parts = { ("%.2f %.2f %.2f %s %.2f"):format(r.factor, r.cpu, r.timer, r.kind, r.sleep_ms) }
  for _, k in ipairs(M.KINDS) do parts[#parts + 1] = ("%s=%.3f"):format(k[1], r.best[k[1]] or 0) end
  return table.concat(parts, " ")
end

-- What the suite's header prints of a kept line.
function M.describe(line)
  local f, c, t, kind, s, rest = tostring(line):match("^(%S+) (%S+) (%S+) (%S+) (%S+)%s*(.*)$")
  if not f then return nil end
  local best = rest:match(kind .. "=(%S+)") or "?"
  return ("%s (cpu %s: the slowest kind of work, %s, %s ms against %.3f here; timer %s: %d ms sleeps took %s ms, the"
    .. " mean of %d; at most %d)"):format(f, c, kind, best, M.REF_MS[kind] or 0, t, M.SLEEP_MS, s, M.SLEEPS, M.CAP)
end

local here = debug.getinfo(1, "S").source:sub(2)

-- The factor of this run: JNV_MACHINE_FACTOR when set, else the reading kept in $JNV_RUN_ROOT/machine_factor, else
-- one measured now in a Neovim of its own (kept there, its two lines, and in the environment of what this process
-- starts).
local cached
function M.factor()
  local set = tonumber(vim.env.JNV_MACHINE_FACTOR or "")
  if set then return math.max(1, set) end
  if cached then return cached end
  local root = vim.env.JNV_RUN_ROOT
  local file = root and root ~= "" and (root .. "/machine_factor") or nil
  local line
  if file then
    local fh = io.open(file, "r")
    if fh then line = fh:read("*l") fh:close() end
  end
  if not (line and line:match("^%d")) then
    local ok, res = pcall(function()
      return vim.system({ vim.v.progpath, "--clean", "--headless", "-l", here, "--measure" }, { text = true }):wait(60000)
    end)
    local out = ok and res and res.code == 0 and res.stdout or ""
    line = out:match("^([^\n]*)")
    if line and line:match("^%d") and file then
      local fh = io.open(file, "w")
      if fh then fh:write(out) fh:close() end
    end
  end
  cached = math.min(M.CAP, math.max(1, tonumber(line and line:match("^(%S+)") or "") or 1))
  vim.env.JNV_MACHINE_FACTOR = ("%.2f"):format(cached)
  if line then vim.env.JNV_MACHINE_INFO = M.describe(line) end
  return cached
end

-- An absolute limit (an upper bound in any unit) held at this machine's speed.
function M.limit(x) return x * M.factor() end

-- A ratio limit 1 + m held at this machine's speed: 1 + m times the factor, at most RATIO_CAP (never under 1 + m).
function M.ratio(r) return math.max(r, math.min(M.RATIO_CAP, 1 + (r - 1) * M.factor())) end

-- " (x<factor> for this machine)" after a limit, or "" at 1.
function M.note()
  local f = M.factor()
  if f <= 1 then return "" end
  return (" (x%.2f for this machine)"):format(f)
end

-- The runner rule of a measurement (a performance figure against its budget, never a functional check): on a GitHub
-- runner (GITHUB_ACTIONS=true) a figure over its limit (the limit already held at the machine factor) but within
-- RUNNER_SLACK times it prints a REPORT line that names the check, the figure and the limit, and passes; beyond that
-- it fails. Anywhere else (this Mac, the build, a developer's machine) a figure over its limit fails, as always.
-- tests/ci/check_log.py lists the REPORT lines of a run in its summary and does not count them as failures.
M.RUNNER_SLACK = 3

-- On a GitHub runner?
function M.on_runner() return vim.env.GITHUB_ACTIONS == "true" end

-- A figure as a REPORT line gives it: four significant digits, a whole number from 1000 on (the same in every language).
function M.num(x) return math.abs(x) >= 1000 and ("%.0f"):format(x) or ("%.4g"):format(x) end

-- M.report(check, figure, limit, opts): the verdict of a measurement over its limit, called when the check's own
-- comparison missed (`ok = figure <= limit or MF.report(...)`). opts.unit follows each number (" ms"); opts.base is
-- what the figure and the limit count from (0; 1 for a ratio, whose margin over 1 is what RUNNER_SLACK multiplies);
-- opts.runner stands for GITHUB_ACTIONS (the rule's own checks); opts.say prints the line (io.write and a newline).
-- Returns true when the miss is reported (the check passes) and false when it fails, and the REPORT line or nil.
function M.report(check, figure, limit, opts)
  opts = opts or {}
  local runner = opts.runner
  if runner == nil then runner = M.on_runner() end
  local base = opts.base or 0
  if not runner or figure ~= figure or limit - base <= 0 or figure - base > M.RUNNER_SLACK * (limit - base) then
    return false, nil
  end
  local unit = opts.unit or ""
  local line = ("REPORT %s: %s%s over its limit %s%s%s, within %d times it on a GitHub runner: reported, not failed")
    :format(check, M.num(figure), unit, M.num(limit), unit, M.note(), M.RUNNER_SLACK)
  if opts.say then opts.say(line) else io.write(line, "\n") end
  return true, line
end

-- `--measure`: the reading's line, then the line the suite's header prints
if _G.arg and _G.arg[1] == "--measure" and debug.getinfo(2) == nil then
  local line = M.line(M.measure())
  io.write(line, "\n", M.describe(line), "\n")
end

package.loaded["jnv_machine_factor"] = M
return M
