-- One run at a time per kernel: the backend writes a kernel's next execute_request
-- only once the run before it is over (core/src/kernel/gate.rs).
--
--   bash -c 'source tests/lib/suite/test_env.sh; nvim --headless -u NONE \
--     -c "luafile tests/spec/api/api_queue_spec.lua" -c "cquit 3"'
--   API_ONLY=G1,G4 bash -c '...'    only those sections (also: -c "lua API_ONLY='G1'")
--   JNV_QUEUE_JULIA=<kernelspec dir> JNV_QUEUE_R=<kernelspec dir> API_ONLY=J  the real kernels
--
-- It needs the run env (tests/lib/suite/test_env.sh) and the built backend
-- (cd core && cargo build --release). Its own kernel is tests/fixtures/kernels/
-- queuekernel.py, which records from the kernel's side how the requests reach it
-- (overlaps: an execute_request found waiting while the run before it was not
-- over; gaps: from a run's idle to the next request read); its kernelspecs
-- (jnvq, jnvq-julia, jnvq-r) are written under $JNV_RUN_ROOT/api_queue and put
-- in front of JUPYTER_PATH, nothing is written to the run's own kernelspecs.
--
-- G1 five runs issued in one tick: no overlap, in order, counts rising by one
-- G2 the triggers of the hang: the next run issued from the previous run's
--    first output; a second send 0.1 s into a run
-- G3 raw output of the kernel's process (a "!cmd") goes to the running run
-- G4 a run that never goes idle: the next one is written one second after its
--    reply
-- G5 budget B6: from a run's idle to the next request read, 50 runs at once
-- G6 a completion issued while a run waits is read before it (D13)
-- G7 a silent run among others is gated too
-- G8 a run whose reply comes after its idle status: the next is written once
--    the reply is in
-- F  the queue kernel's own count, driven with no backend: a run written right
--    behind a kernel_info_request (no run) is no overlap, one written while a
--    run is busy is one
-- N1 a notebook's queued cells (run all): no overlap
-- N2 a cell and an API run on the notebook's kernel in one tick: no overlap
-- N3 the setup run a notebook sends after its kernel starts and the first
--    cell run: no overlap
-- N4 N5 N6 the notebook's own interrupt, restart and stop keys with cells
--    waiting (a real python3 kernel): only the running cell is interrupted,
--    and after a restart or a stop nothing of the waiting cells runs
-- R1 the same over a remote backend; the backend exits under a waiting run
-- P1 the real python3 kernel: bursts of 200 runs, runs issued from the
--    previous run's output (two kernels at once) and runs issued 0 to 50 ms
--    after the one before; none stalls
-- K1 an error does not stop the next run
-- K2 an interrupt ends only the running run
-- K3 a restart ends the waiting run too and nothing reaches the new kernel
-- K4 the kernel's death ends the waiting run too
-- K5 a shutdown ends the waiting run too
-- J  20 runs in one tick on a Julia and an R kernel (the fake ones, or the real
--    ones named by JNV_QUEUE_JULIA and JNV_QUEUE_R): none waits for the fallback
-- Z  every kernel and notebook is closed, the spec's kernelspecs removed

local fails = 0
local function chk(name, cond, detail)
  if cond then
    io.write("  ok " .. name .. "\n")
  else
    io.write("FAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n")
    fails = fails + 1
  end
end
-- A section that errors fails, and the sections after it still run.
-- API_ONLY (a global or an environment variable, "G1,G4"): run only the
-- sections with those ids.
local ONLY = rawget(_G, "API_ONLY") or ((vim.env.API_ONLY or "") ~= "" and vim.env.API_ONLY or nil)
local function section(title, fn)
  if ONLY then
    local id = title:match("^(%S+)")
    local picked = false
    for want in ONLY:gmatch("[^,%s]+") do if want == id then picked = true end end
    if not picked then return end
  end
  io.write("\n-- " .. title .. "\n")
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then chk(title .. ": ran to the end", false, err) end
end

local REPO = vim.fn.getcwd()
vim.opt.runtimepath:prepend(REPO)
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path

-- This editor's own graphics writes go to its stderr: not wanted here.
local chan_send = vim.api.nvim_chan_send
---@diagnostic disable-next-line: duplicate-set-field
vim.api.nvim_chan_send = function(chan, data)
  if chan == vim.v.stderr then return end
  return chan_send(chan, data)
end

local env_ok = (vim.env.JNV_RUN_ROOT or "") ~= "" and (vim.env.JUPYTER_PATH or "") ~= ""
  and (vim.env.JNV_KERNEL_PYTHON or "") ~= "" and vim.startswith(vim.env.JUPYTER_PATH, vim.env.JNV_RUN_ROOT)
chk("the spec runs in the test environment (tests/lib/suite/test_env.sh: its own JUPYTER_PATH and kernel python)", env_ok,
  "JNV_RUN_ROOT=" .. tostring(vim.env.JNV_RUN_ROOT) .. " JUPYTER_PATH=" .. tostring(vim.env.JUPYTER_PATH))
if not env_ok then vim.cmd("cquit 1") end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local hrtime = vim.uv.hrtime
local function wait(pred, ms) return vim.wait(ms or 30000, pred, 2) end

local tmp = vim.fn.tempname()
local RHOME = tmp .. "/rhome"
for _, d in ipairs({ RHOME, RHOME .. "/proj", tmp .. "/nb" }) do vim.fn.mkdir(d, "p") end
vim.env.TERM = "xterm-kitty"
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()
local KPY = vim.env.JNV_KERNEL_PYTHON
local USERBASE = vim.trim(vim.fn.system({ KPY, "-c", "import site; print(site.getuserbase())" }))
local CORE = vim.env.JUPYNVIM_TEST_CORE or (REPO .. "/core/target/release/jupynvim-core")

-- ── the spec's kernelspecs, in front of JUPYTER_PATH ────────────────────
local QROOT = vim.env.JNV_RUN_ROOT .. "/api_queue"
local QJUP = QROOT .. "/jupyter"
local function spec_dir(name, json)
  vim.fn.mkdir(QJUP .. "/kernels/" .. name, "p")
  write(QJUP .. "/kernels/" .. name .. "/kernel.json", json)
end
local FAKE = REPO .. "/tests/fixtures/kernels/fakelang.py"
local function fake_json(lang, display)
  return vim.json.encode({
    argv = { KPY, FAKE, "-f", "{connection_file}", "--lang", lang },
    display_name = display, language = lang, metadata = { jupynvim = { ports = "reserved" } },
  })
end
spec_dir("jnvq", vim.json.encode({
  argv = { KPY, REPO .. "/tests/fixtures/kernels/queuekernel.py", "-f", "{connection_file}" },
  display_name = "Queue", language = "python", metadata = { jupynvim = { ports = "reserved" } },
}))
-- JNV_QUEUE_JULIA, JNV_QUEUE_R: a kernelspec dir of a real kernel (read only; its kernel.json is copied)
local REAL = {}
for _, p in ipairs({ { "JNV_QUEUE_JULIA", "jnvq-julia", "julia", "Queue Julia" }, { "JNV_QUEUE_R", "jnvq-r", "R", "Queue R" } }) do
  local given = vim.env[p[1]]
  if given and given ~= "" then
    local kj = read(given .. "/kernel.json")
    if kj then
      spec_dir(p[2], kj)
      REAL[p[2]] = given
    else
      io.write("  note " .. p[1] .. " holds no kernel.json: " .. given .. "\n")
    end
  end
  if not REAL[p[2]] then spec_dir(p[2], fake_json(p[3], p[4])) end
end
vim.env.JUPYTER_PATH = QJUP .. ":" .. vim.env.JUPYTER_PATH

-- ── recorder: every request, per backend ───────────────────────────────
-- A backend is named by the JNV_SIDE of its command: none is "local".
local RPC = require("jupynvim.rpc")
local calls = {}
local CLIENTS = {}
local orig_spawn = RPC.spawn
---@diagnostic disable-next-line: duplicate-set-field
RPC.spawn = function(o)
  local c = orig_spawn(o)
  local side = table.concat(o.cmd, " "):match("JNV_SIDE=(%w+)") or "local"
  c.side = side
  CLIENTS[side] = c
  -- every way a request goes out: call, and the held-call paths call_now
  -- and call_checked (rpc.lua), which do not go through call
  local function recorded(call)
    return function(self, method, params, cb, ...)
      local rec = { side = side, method = method, params = params or {} }
      calls[#calls + 1] = rec
      return call(self, method, params, function(err, res)
        rec.err, rec.res, rec.answered = err, res, true
        if cb then cb(err, res) end
      end, ...)
    end
  end
  c.call, c.call_now, c.call_checked = recorded(c.call), recorded(c.call_now), recorded(c.call_checked)
  return c
end
local function mark() return #calls end
local function reqs(side, method, from)
  local out = {}
  for i = (from or 0) + 1, #calls do
    local c = calls[i]
    if (side == nil or c.side == side) and c.method == method then out[#out + 1] = c end
  end
  return out
end

local SHOWN = {}
local real_notify = vim.notify
vim.notify = function(msg, level) SHOWN[#SHOWN + 1] = { msg = tostring(msg), level = level } end

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
J.setup({
  core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, auto_venv = false, log_level = "warn",
  image_renderer = "placeholder",
  remote = {
    stub = { host = "stub.invalid",
             transport_cmd = { "env", "JNV_SIDE=remote", "HOME=" .. RHOME, "PYTHONUSERBASE=" .. USERBASE, CORE } },
  },
})
vim.cmd("filetype on")
J._ensure_client()
local ok_api, api = pcall(require, "jupynvim.api")
if not ok_api then
  chk("require('jupynvim.api') loads", false, api)
  api = nil
end

-- ── drivers ─────────────────────────────────────────────────────────────
local function start(opts, ms)
  local r = { n = 0 }
  if not api then return r end
  api.kernel.start(opts, function(err, k)
    r.n = r.n + 1
    r.err, r.k = err, k
  end)
  wait(function() return r.n > 0 end, ms or 90000)
  vim.wait(30)
  return r
end

local seq = 0   -- the order in which on_done calls come, across every run
local function text(r)
  local parts = {}
  for _, out in ipairs(r.outputs) do parts[#parts + 1] = api.output_text(out) end
  return table.concat(parts)
end
-- Issues a run and returns its record without waiting: its outputs, the time
-- of the first one, how often it ended, how, and its place among every end.
-- o.on_output(r, out) runs for each output; o.silent asks for a silent run.
local function issue(k, code, o)
  o = o or {}
  local r = { code = code, outputs = {}, done = 0, t0 = hrtime() }
  r.id = k:execute(code, {
    silent = o.silent,
    on_output = function(out)
      r.outputs[#r.outputs + 1] = out
      if not r.t_out then r.t_out = hrtime() end
      if o.on_output then o.on_output(r, out) end
    end,
    on_done = function(err, res)
      r.done = r.done + 1
      seq = seq + 1
      r.err, r.res, r.t_done, r.seq = err, res, hrtime(), seq
    end,
  })
  return r
end
local function all_done(runs, ms)
  return wait(function()
    for _, r in ipairs(runs) do if r.done == 0 then return false end end
    return true
  end, ms or 30000)
end
local function exec(k, code, ms)
  local r = issue(k, code)
  if not wait(function() return r.done > 0 end, ms or 30000) then r.timeout = true end
  return r
end
local function shutdown(k)
  local r = { n = 0 }
  k:shutdown(function(err) r.n = r.n + 1; r.err = err end)
  wait(function() return r.n > 0 end, 15000)
  return r
end
-- the queue kernel's own record: "overlaps" gives a number, "order" and "gaps" a JSON list
local function record(k, what)
  local r = exec(k, what)
  return vim.trim(text(r)), r
end
local function ok_run(r) return r.done == 1 and r.err == nil and r.res ~= nil and r.res.status == "ok" end
local function ids(runs)
  local out = {}
  for i, r in ipairs(runs) do out[i] = tostring(r.seq) end
  return table.concat(out, ",")
end
-- the runs ended in the order issued, each once
local function in_order(runs)
  for i, r in ipairs(runs) do
    if r.done ~= 1 or (i > 1 and r.seq <= runs[i - 1].seq) then return false end
  end
  return true
end
local function counts_rise(runs)
  for i, r in ipairs(runs) do
    local c = r.res and r.res.execution_count
    if type(c) ~= "number" or (i > 1 and c ~= runs[i - 1].res.execution_count + 1) then return false end
  end
  return true
end

-- the one queue kernel of the G sections, started once; a section that shuts
-- it down gets a new one at the next call
local QK
local function queue_kernel()
  if QK and QK:status() ~= "dead" then return QK end
  local r = start({ kernelspec = "jnvq", new = true })
  chk("a jnvq kernel starts", r.err == nil and r.k ~= nil and r.k:status() == "idle", vim.inspect({ r.err, r.k and r.k:status() }))
  QK = r.k
  return QK
end

-- ── the load rule of the plan's budgets ─────────────────────────────────
local CPUS = vim.uv.available_parallelism()
local function load_now() return (vim.uv.loadavg()) end
-- measure() -> ok, line, detail, hard. A figure over its limit fails only when
-- the load before and after was at most the CPU count (up to four tries); a
-- `hard` failure (a stall) fails at any load.
local function budget(name, measure)
  for attempt = 1, 4 do
    local before = load_now()
    local ok, line, detail, hard = measure()
    local after = load_now()
    local calm = before <= CPUS and after <= CPUS
    io.write(("  figures %s (try %d): %s (load %.2f before, %.2f after, %d CPUs)\n"):format(name, attempt, line, before, after, CPUS))
    if ok then chk(name .. " " .. line, true); return end
    if hard or calm then chk(name .. " " .. line, false, detail); return end
    io.write(("  %s: over its limit under load %.2f/%.2f on %d CPUs, trying again\n"):format(name, before, after, CPUS))
  end
  io.write(("  UNDECIDED %s (load %.2f on %d CPUs)\n"):format(name, load_now(), CPUS))
  chk(name .. " UNDECIDED under load (counted as a pass)", true)
end
local function percentile(sorted, p)
  return sorted[math.max(1, math.ceil(#sorted * p))]
end

-- ── F ───────────────────────────────────────────────────────────────────
-- What the overlaps of every check below are: the fixture driven over ZMQ by tests/lib/api/queue_drive.py. The
-- backend writes a kernel_info_request at once (the probe that tells it a kernel is up, the one it sends a kernel
-- that seems to have stopped reading), so a run can reach the kernel right behind one with no run going: N3's setup
-- run does, after the probe, and a fixture that drained the socket after such a request counted it as an overlap.
section("F the queue kernel counts as an overlap only a run that reached it while a run was going", function()
  local dir = tmp .. "/drive"
  vim.fn.mkdir(dir, "p")
  local r = vim.system({ KPY, REPO .. "/tests/lib/api/queue_drive.py", REPO .. "/tests/fixtures/kernels/queuekernel.py", dir },
    { text = true }):wait(90000)
  local out = (r.stdout or "") .. (r.stderr or "")
  chk("F a run written right behind a kernel_info_request is no overlap (kinfo 0)", out:find("kinfo 0\n", 1, true) ~= nil, out)
  chk("F a run written while another one is busy is one (busy 1)", out:find("busy 1\n", 1, true) ~= nil, out)
end)

-- ── G1 ──────────────────────────────────────────────────────────────────
section("G1 five runs issued in one tick reach the kernel one at a time", function()
  local k = queue_kernel()
  if not k then return end
  chk("G1 reset", ok_run(exec(k, "reset")))
  local runs = {}
  for i = 1, 5 do runs[i] = issue(k, "sleep:0.3") end
  local ov = issue(k, "overlaps")
  runs[#runs + 1] = ov
  chk("G1 every run ends", all_done(runs, 30000))
  local good = true
  for i = 1, 5 do good = good and text(runs[i]) == "slept 0.3\n" and ok_run(runs[i]) end
  chk("G1 five runs, each printed 'slept 0.3' and ended ok", good, vim.inspect(vim.tbl_map(text, runs)))
  chk("G1 on_done came in the order issued", in_order(runs), ids(runs))
  chk("G1 the execution counts rise by one", counts_rise(runs), vim.inspect(vim.tbl_map(function(r) return r.res and r.res.execution_count end, runs)))
  chk("G1 the kernel found no request waiting when a run was over (overlaps 0)", vim.trim(text(ov)) == "0", vim.inspect(text(ov)))
end)

-- ── G2 ──────────────────────────────────────────────────────────────────
section("G2 the triggers of the hang: the next run from the previous run's first output, a second send mid-run", function()
  local k = queue_kernel()
  if not k then return end
  chk("G2 reset", ok_run(exec(k, "reset")))
  local runs = {}
  local function nxt(i)
    if i > 10 then return end
    runs[i] = issue(k, "sleep:0.2", {
      on_output = function(r)
        if not r.chained then r.chained = true; nxt(i + 1) end
      end,
    })
  end
  nxt(1)
  chk("G2 ten runs, each issued from the previous run's first output, all end", wait(function() return #runs == 10 and runs[10].done > 0 end, 60000))
  local all_ok = #runs == 10
  for _, r in ipairs(runs) do all_ok = all_ok and ok_run(r) end
  chk("G2 every one of them ended ok", all_ok, #runs)
  local pairs_ok = true
  for n = 1, 3 do
    local a = issue(k, "sleep:0.5")
    local b
    vim.defer_fn(function() b = issue(k, "sleep:0.5") end, 100)
    wait(function() return a.done > 0 and b ~= nil and b.done > 0 end, 30000)
    pairs_ok = pairs_ok and ok_run(a) and b ~= nil and ok_run(b)
  end
  chk("G2 three times a run and a second one sent 0.1 s into it: all six end ok", pairs_ok)
  local o = record(k, "overlaps")
  chk("G2 no request reached the kernel before the run before it was over (overlaps 0)", o == "0", o)
end)

-- ── G3 ──────────────────────────────────────────────────────────────────
section("G3 raw output of the kernel's process goes to the running run", function()
  local k = queue_kernel()
  if not k then return end
  local a = issue(k, "raw:fdline")
  local b = issue(k, "x")
  chk("G3 both runs end", all_done({ a, b }, 30000))
  chk("G3 'fdline' is in the first run's outputs", text(a):find("fdline", 1, true) ~= nil, vim.inspect(text(a)))
  chk("G3 and not in the second's, which printed 'x'", text(b) == "x\n", vim.inspect(text(b)))
end)

-- ── G4 ──────────────────────────────────────────────────────────────────
section("G4 a run that never goes idle: the next is written one second after its reply", function()
  local k = queue_kernel()
  if not k then return end
  local a = issue(k, "noidle")
  local b = issue(k, "after")
  chk("G4 the second run prints within 6 s", wait(function() return b.t_out ~= nil end, 6000), vim.inspect(text(b)))
  local dt = b.t_out and (b.t_out - b.t0) / 1e9 or -1
  chk(("G4 its output came %.2f s after it was issued (0.9 s to 3 s)"):format(dt), dt >= 0.9 and dt <= 3, dt)
  chk("G4 the run that never went idle has no end", a.done == 0, vim.inspect({ a.done, a.err }))
  chk("G4 the second run ends ok", wait(function() return b.done > 0 end, 5000) and ok_run(b) and text(b) == "after\n", vim.inspect({ b.done, b.err, text(b) }))
  local o = record(k, "overlaps")
  chk("G4 and no request reached the kernel early (overlaps 0)", o == "0", o)
  shutdown(k)
  QK = nil
end)

-- ── G5 ──────────────────────────────────────────────────────────────────
section("G5 budget B6: from a run's idle status to the next request read by the kernel", function()
  local k = queue_kernel()
  if not k then return end
  budget("G5 B6", function()
    chk("G5 reset", ok_run(exec(k, "reset")))
    local runs = {}
    for i = 1, 50 do runs[i] = issue(k, "x") end
    if not all_done(runs, 60000) then return false, "the 50 runs did not end", "timeout", true end
    local json = record(k, "gaps")
    local ok, list = pcall(vim.json.decode, json)
    if not ok or type(list) ~= "table" or #list ~= 49 then
      return false, "the kernel gave " .. json, "want 49 numbers", true
    end
    table.sort(list)
    local med, p95 = (list[24] + list[25]) / 2, percentile(list, 0.95)
    local line = ("49 gaps, median %.2f ms, p95 %.2f ms, max %.2f ms (limits 2 and 5)"):format(med, p95, list[#list])
    return med <= 2 and p95 <= 5, line, line
  end)
end)

-- ── G6 ──────────────────────────────────────────────────────────────────
section("G6 a completion issued while a run waits is read before it (D13)", function()
  local k = queue_kernel()
  if not k then return end
  chk("G6 reset", ok_run(exec(k, "reset")))
  local m = mark()
  local a = issue(k, "sleep:0.6")
  local b = issue(k, "sleep:0.6")
  wait(function()
    local rs = reqs("local", "execute_code", m)
    return #rs == 2 and rs[1].answered and rs[2].answered
  end, 10000)
  local cb = { n = 0 }
  k:complete("q", 1, function(err, reply)
    cb.n = cb.n + 1
    cb.err, cb.reply, cb.t = err, reply, hrtime()
  end)
  chk("G6 the first run is still busy when the completion is asked", a.done == 0 and b.t_out == nil)
  chk("G6 the completion is answered", wait(function() return cb.n > 0 end, 10000) and cb.err == nil, vim.inspect(cb.err))
  chk("G6 its matches hold 'queue'", cb.reply ~= nil and vim.tbl_contains(cb.reply.matches or {}, "queue"), vim.inspect(cb.reply))
  chk("G6 it came before the second run's first output", b.t_out == nil or cb.t < b.t_out, vim.inspect({ cb.t, b.t_out }))
  chk("G6 both runs end ok", all_done({ a, b }, 30000) and ok_run(a) and ok_run(b))
  local order = record(k, "order")
  chk("G6 the kernel read execute_request, complete_request, execute_request", order == '["execute_request", "complete_request", "execute_request"]'
    or order == '["execute_request","complete_request","execute_request"]', order)
end)

-- ── G7 ──────────────────────────────────────────────────────────────────
section("G7 a silent run among others is gated too", function()
  local k = queue_kernel()
  if not k then return end
  chk("G7 reset", ok_run(exec(k, "reset")))
  local a = issue(k, "sleep:0.3")
  local s = issue(k, "sleep:0.3", { silent = true })
  local b = issue(k, "x")
  chk("G7 the three runs end", all_done({ a, s, b }, 30000))
  chk("G7 the silent run ends ok and prints nothing", ok_run(s) and #s.outputs == 0, vim.inspect({ s.err, s.res, s.outputs }))
  chk("G7 the runs around it print their output", text(a) == "slept 0.3\n" and text(b) == "x\n", vim.inspect({ text(a), text(b) }))
  chk("G7 in order", in_order({ a, s, b }), ids({ a, s, b }))
  local o = record(k, "overlaps")
  chk("G7 no request reached the kernel before the run before it was over (overlaps 0)", o == "0", o)
end)

-- ── G8 ──────────────────────────────────────────────────────────────────
section("G8 a run whose reply comes after its idle status: the next is written once the reply is in", function()
  local k = queue_kernel()
  if not k then return end
  chk("G8 reset", ok_run(exec(k, "reset")))
  local a = issue(k, "idlefirst:0.3")
  local b = issue(k, "x")
  local c = issue(k, "x")
  chk("G8 the three runs end", all_done({ a, b, c }, 30000))
  chk("G8 the first prints, the others print 'x', all end ok", ok_run(a) and ok_run(b) and ok_run(c) and text(a) == "idlefirst 0.3\n" and text(b) == "x\n" and text(c) == "x\n",
    vim.inspect({ text(a), text(b), text(c) }))
  chk("G8 in order", in_order({ a, b, c }), ids({ a, b, c }))
  local o = record(k, "overlaps")
  chk("G8 no request reached the kernel while it was still answering the run before (overlaps 0)", o == "0", o)
end)

-- ── notebooks ───────────────────────────────────────────────────────────
local function code_cell(id, src)
  return { cell_type = "code", id = id, metadata = vim.empty_dict(), source = src, execution_count = vim.NIL, outputs = {} }
end
local function write_nb(path, sources, kernelspec)
  local cells = {}
  for i, s in ipairs(sources) do cells[i] = code_cell("q" .. i, s) end
  write(path, vim.json.encode({
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = kernelspec or "jnvq", display_name = "Queue", language = "python" } },
    cells = cells,
  }))
end
local BUFS = {}
local function open_nb(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  BUFS[#BUFS + 1] = buf
  wait(function()
    local nb = NB.get(buf)
    return nb ~= nil and nb.kernel_started == true
  end, 60000)
  return buf, NB.get(buf)
end
local function out_text(nb, idx)
  local t = {}
  for _, o in ipairs((nb.cells[idx] or {}).outputs or {}) do
    if o.output_type == "stream" then t[#t + 1] = type(o.text) == "table" and table.concat(o.text) or tostring(o.text) end
  end
  return table.concat(t)
end
local function cells_over(nb)
  for _, c in ipairs(nb.cells) do
    if c.cell_type == "code" then
      local st = nb.cell_state[c.id]
      if type(c.execution_count) ~= "number" or (st ~= nil and (st.exec_state == "busy" or st.exec_state == "queued")) then return false end
    end
  end
  return true
end
local function nb_runs(sources, tag)
  local path = tmp .. "/nb/" .. tag .. ".ipynb"
  write_nb(path, sources)
  local buf, nb = open_nb(path)
  chk(tag .. " the notebook opens with its kernel up", nb ~= nil and nb.kernel_started == true and #nb.cells == #sources, nb and #nb.cells)
  if not nb then return end
  local h = start({ notebook = buf })
  chk(tag .. " its handle is up", h.err == nil and h.k ~= nil and h.k.notebook == buf, vim.inspect(h.err))
  if not h.k then return end
  return buf, nb, h.k
end

-- ── N1 ──────────────────────────────────────────────────────────────────
section("N1 a notebook's queued cells (run all) reach the kernel one at a time", function()
  if not api then return end
  local buf, nb, k = nb_runs({ "sleep:0.3", "sleep:0.3", "sleep:0.3", "cells-done" }, "N1")
  if not buf then return end
  chk("N1 reset", ok_run(exec(k, "reset")))
  for _, c in ipairs(nb.cells) do c.execution_count = nil end
  vim.api.nvim_set_current_buf(buf)
  J.run_all(buf)
  chk("N1 every code cell ends with a count and nothing pending", wait(function() return cells_over(nb) end, 60000))
  local outs = {}
  for i = 1, 4 do outs[i] = out_text(nb, i) end
  chk("N1 the cells' outputs, in order", outs[1] == "slept 0.3\n" and outs[2] == "slept 0.3\n" and outs[3] == "slept 0.3\n" and outs[4] == "cells-done\n", vim.inspect(outs))
  local counts_ok = true
  for i = 2, 4 do
    counts_ok = counts_ok and type(nb.cells[i].execution_count) == "number" and nb.cells[i].execution_count == nb.cells[i - 1].execution_count + 1
  end
  chk("N1 the counts rise by one", counts_ok, vim.inspect(vim.tbl_map(function(c) return c.execution_count end, nb.cells)))
  local o = record(k, "overlaps")
  chk("N1 no request reached the kernel before the run before it was over (overlaps 0)", o == "0", o)
end)

-- ── N2 ──────────────────────────────────────────────────────────────────
section("N2 a cell and an API run on the notebook's kernel in one tick", function()
  if not api then return end
  local buf, nb, k = nb_runs({ "sleep:0.3", "sleep:0.3" }, "N2")
  if not buf then return end
  chk("N2 reset", ok_run(exec(k, "reset")))
  nb.cells[1].execution_count = nil
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { CM.ranges(buf)[1].start + 1, 0 })
  J.run_cell(buf, { advance = false })
  local r = issue(k, "sleep:0.2")
  chk("N2 the API run ends ok", wait(function() return r.done > 0 end, 30000) and ok_run(r) and text(r) == "slept 0.2\n", vim.inspect({ r.done, r.err, text(r) }))
  chk("N2 the cell ends with its output", wait(function()
    local st = nb.cell_state[nb.cells[1].id]
    return type(nb.cells[1].execution_count) == "number" and (st == nil or (st.exec_state ~= "busy" and st.exec_state ~= "queued"))
  end, 30000) and out_text(nb, 1) == "slept 0.3\n", vim.inspect(out_text(nb, 1)))
  local o = record(k, "overlaps")
  chk("N2 no request reached the kernel before the run before it was over (overlaps 0)", o == "0", o)
end)

-- ── N3 ──────────────────────────────────────────────────────────────────
section("N3 the setup run a notebook sends after its kernel starts and the first cell run", function()
  if not api then return end
  local path = tmp .. "/nb/N3.ipynb"
  write_nb(path, { "first-cell" })
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  BUFS[#BUFS + 1] = buf
  local m = mark()
  wait(function()
    local nb0 = NB.get(buf)
    return nb0 ~= nil and nb0.kernel_started == true
  end, 60000)
  local nb = NB.get(buf)
  chk("N3 the notebook opens with its kernel up", nb ~= nil and nb.kernel_started == true)
  if not nb then return end
  -- the kernel is up and the setup run was sent in the same moment: the cell goes at once
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { CM.ranges(buf)[1].start + 1, 0 })
  J.run_cell(buf, { advance = false })
  chk("N3 the cell ends with its output", wait(function() return cells_over(nb) end, 30000) and out_text(nb, 1) == "first-cell\n", vim.inspect(out_text(nb, 1)))
  chk("N3 the backend was asked for the silent setup run", #reqs("local", "execute_silent", m) == 1, #reqs("local", "execute_silent", m))
  local h = start({ notebook = buf })
  if not h.k then chk("N3 the notebook's handle is up", false, vim.inspect(h.err)); return end
  local order, o = record(h.k, "order"), record(h.k, "overlaps")
  local n = 0
  for _ in order:gmatch("execute_request") do n = n + 1 end
  chk("N3 the kernel read the setup run and the cell (two execute_requests)", n == 2, order)
  chk("N3 the cell's request did not reach the kernel while the setup run was busy (overlaps 0)", o == "0", o)
end)

-- ── N4 to N6: the notebook's own keys with cells waiting, on a real python3 kernel ──
local function nothing_pending(nb)
  for _, c in ipairs(nb.cells) do
    local st = nb.cell_state[c.id]
    if st ~= nil and (st.exec_state == "busy" or st.exec_state == "queued") then return false end
  end
  return true
end
local function nb_real(tag, sources)
  local path = tmp .. "/nb/" .. tag .. ".ipynb"
  write_nb(path, sources, "python3")
  local buf, nb = open_nb(path)
  chk(tag .. " the notebook opens with its kernel up", nb ~= nil and nb.kernel_started == true)
  if not nb then return end
  vim.api.nvim_set_current_buf(buf)
  J.run_all(buf)
  chk(tag .. " the first cell is busy", wait(function()
    local st = nb.cell_state[nb.cells[1].id]
    return st ~= nil and st.exec_state == "busy"
  end, 120000))
  return buf, nb
end

section("N4 the notebook's interrupt with cells waiting ends only the running cell", function()
  local buf, nb = nb_real("N4", { "import time; time.sleep(30)", 'print("second")', 'print("third")' })
  if not buf then return end
  J.interrupt_kernel(buf)
  chk("N4 every cell ends", wait(function() return cells_over(nb) end, 30000))
  local first = nb.cells[1].outputs or {}
  chk("N4 the first cell ends with KeyboardInterrupt", first[#first] ~= nil and first[#first].output_type == "error" and first[#first].ename == "KeyboardInterrupt", vim.inspect(first))
  -- IPython may add a line of its own about its history database after an interrupt
  chk("N4 the second cell prints 'second'", vim.startswith(out_text(nb, 2), "second\n"), vim.inspect(out_text(nb, 2)))
  chk("N4 the third cell prints 'third'", vim.startswith(out_text(nb, 3), "third\n"), vim.inspect(out_text(nb, 3)))
end)

section("N5 the notebook's restart with cells waiting: nothing reaches the new kernel", function()
  local marker = tmp .. "/n5_marker"
  local buf, nb = nb_real("N5", { "import time; time.sleep(30)", 'open("' .. marker .. '", "w").write("x")', 'print("third")' })
  if not buf then return end
  local done = { n = 0 }
  J.restart_kernel(buf, { on_done = function(err) done.n = done.n + 1; done.err = err end })
  chk("N5 the restart is over", wait(function() return done.n > 0 end, 90000) and done.err == nil, vim.inspect(done))
  chk("N5 no cell is busy or queued", wait(function() return nothing_pending(nb) end, 10000))
  vim.wait(1500)
  chk("N5 the file the waiting cell would write does not exist, and no cell ran on the new kernel",
    vim.uv.fs_stat(marker) == nil and out_text(nb, 3) == "", vim.inspect(out_text(nb, 3)))
end)

section("N6 the notebook's stop with cells waiting: nothing runs after it", function()
  local marker = tmp .. "/n6_marker"
  local buf, nb = nb_real("N6", { "import time; time.sleep(30)", 'open("' .. marker .. '", "w").write("x")', 'print("third")' })
  if not buf then return end
  J.stop_kernel(buf)
  chk("N6 no cell is busy or queued", wait(function() return nothing_pending(nb) end, 15000))
  vim.wait(1500)
  chk("N6 the waiting cells never ran", vim.uv.fs_stat(marker) == nil and out_text(nb, 3) == "", vim.inspect(out_text(nb, 3)))
end)

-- ── R1 ──────────────────────────────────────────────────────────────────
section("R1 a remote backend: the same, and the backend exits under a waiting run", function()
  if not api then return end
  local rb = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_buf_set_name(rb, "jupynvim://stub" .. RHOME .. "/proj/r.py")
  vim.bo[rb].filetype = "python"
  local r = start({ kernelspec = "jnvq", new = true, buf = rb })
  chk("R1 the kernel starts on the stub", r.err == nil and r.k ~= nil and r.k.backend == "stub", vim.inspect({ r.err, r.k and r.k.backend }))
  if not r.k then return end
  local k = r.k
  chk("R1 reset", ok_run(exec(k, "reset")))
  local runs = {}
  for i = 1, 5 do runs[i] = issue(k, "sleep:0.2") end
  local ov = issue(k, "overlaps")
  runs[#runs + 1] = ov
  chk("R1 six runs end", all_done(runs, 30000))
  chk("R1 in order", in_order(runs), ids(runs))
  chk("R1 no request reached the remote kernel early (overlaps 0)", vim.trim(text(ov)) == "0", vim.inspect(text(ov)))
  local long = issue(k, "sleep:30")
  local waiting = issue(k, "x")
  wait(function() return long.t_out ~= nil or k:status() == "busy" end, 10000)
  CLIENTS.remote:stop()
  chk("R1 both runs end", all_done({ long, waiting }, 15000))
  chk("R1 the running one ends 'the backend exited'", long.done == 1 and long.err == "the backend exited", vim.inspect({ long.done, long.err }))
  chk("R1 and the waiting one", waiting.done == 1 and waiting.err == "the backend exited", vim.inspect({ waiting.done, waiting.err }))
  vim.cmd("bwipeout! " .. rb)
end)

-- ── P1 ──────────────────────────────────────────────────────────────────
-- Waits until `total` runs have ended, as `count()` says. "stalled": no run
-- ended for 10 s (a hang: it fails at any load); "timeout": `ms` ran out.
local function drive(count, total, ms)
  local deadline = hrtime() + ms * 1e6
  local seen, last = 0, hrtime()
  while true do
    local n = count()
    if n >= total then return "ok" end
    if n > seen then seen, last = n, hrtime() end
    if (hrtime() - last) / 1e9 > 10 then return "stalled" end
    if hrtime() > deadline then return "timeout" end
    vim.wait(20)
  end
end
local function ended(runs)
  return function()
    local n = 0
    for _, r in ipairs(runs) do if r.done > 0 then n = n + 1 end end
    return n
  end
end
local function worst_gap(runs)
  local worst, prev = 0, runs[1] and runs[1].t0
  for _, r in ipairs(runs) do
    if r.t_done then
      if prev then worst = math.max(worst, (r.t_done - prev) / 1e9) end
      prev = r.t_done
    end
  end
  return worst
end

section("P1 the real python3 kernel: bursts and runs issued from the previous run's output never stall", function()
  if not api then return end
  -- (a) 200 runs in one tick
  budget("P1a 200 print(i) in one tick", function()
    local r = start({ kernelspec = "python3", new = true })
    if not r.k then return false, "no kernel: " .. tostring(r.err), tostring(r.err), true end
    local k = r.k
    local runs = {}
    for i = 0, 199 do runs[#runs + 1] = issue(k, "print(" .. i .. ")") end
    local how = drive(ended(runs), 200, 120000)
    local want = {}
    for i = 0, 199 do want[#want + 1] = tostring(i) end
    local got = {}
    for i, run in ipairs(runs) do got[i] = text(run) end
    local joined, expect = table.concat(got), table.concat(want, "\n") .. "\n"
    local all_ok = true
    for _, run in ipairs(runs) do all_ok = all_ok and ok_run(run) end
    local state = ("%s: %d of 200 ended, kernel %s, load %.1f"):format(how, ended(runs)(), k:status(), load_now())
    shutdown(k)
    if how ~= "ok" then return false, "the runs did not all end (" .. how .. ")", state, true end
    if joined ~= expect or not all_ok or not in_order(runs) then
      return false, "output or order wrong", ("joined %d bytes, want %d; ok %s; in order %s"):format(#joined, #expect, tostring(all_ok), tostring(in_order(runs))), true
    end
    local w = worst_gap(runs)
    local line = ("200 runs, %.2f s the longest wait between two ends (limit 1.5)"):format(w)
    return w <= 1.5, line, line
  end)
  -- (b) two fresh kernels, 150 runs each, each issued from the previous run's first output
  budget("P1b 2 kernels x 150 runs, each issued from the previous run's output", function()
    local ka, kb = start({ kernelspec = "python3", new = true }).k, start({ kernelspec = "python3", new = true }).k
    if not (ka and kb) then return false, "no kernel", "no kernel", true end
    local function chain(k)
      local runs = {}
      local function nxt(i)
        if i > 150 then return end
        runs[i] = issue(k, "print(" .. i .. ")", {
          on_output = function(r)
            if not r.chained then r.chained = true; nxt(i + 1) end
          end,
        })
      end
      nxt(1)
      return runs
    end
    local ra, rb = chain(ka), chain(kb)
    local both = function() return ended(ra)() + ended(rb)() end
    local how = drive(both, 300, 180000)
    local all_ok = how == "ok"
    for _, list in ipairs({ ra, rb }) do
      for _, run in ipairs(list) do all_ok = all_ok and ok_run(run) end
    end
    local w = math.max(worst_gap(ra), worst_gap(rb))
    local state = ("%s: ended %d and %d of 150, kernels %s and %s, load %.1f"):format(how, ended(ra)(), ended(rb)(), ka:status(), kb:status(), load_now())
    shutdown(ka); shutdown(kb)
    if not all_ok then return false, "a chain did not end (" .. how .. ")", state, true end
    local line = ("2 x 150 runs, %.2f s the longest wait between two ends (limit 1.5)"):format(w)
    return w <= 1.5, line, line
  end)
  -- (c) 150 runs, each issued 0 to 50 ms after the one before
  budget("P1c 150 runs issued 0 to 50 ms apart", function()
    math.randomseed(40)
    local r = start({ kernelspec = "python3", new = true })
    if not r.k then return false, "no kernel", tostring(r.err), true end
    local k = r.k
    local runs = {}
    local function nxt(i)
      if i > 150 then return end
      runs[i] = issue(k, "import time; time.sleep(0.05); print(" .. i .. ")")
      vim.defer_fn(function() nxt(i + 1) end, math.random(0, 50))
    end
    nxt(1)
    local how = drive(ended(runs), 150, 180000)
    local all_ok = how == "ok" and #runs == 150
    for _, run in ipairs(runs) do all_ok = all_ok and ok_run(run) end
    local w = worst_gap(runs)
    local state = ("%s: issued %d, %d of 150 ended, kernel %s, load %.1f"):format(how, #runs, ended(runs)(), k:status(), load_now())
    shutdown(k)
    if not all_ok then return false, "the runs did not all end (" .. how .. ")", state, true end
    local line = ("150 runs, %.2f s the longest wait between two ends (limit 1.5)"):format(w)
    return w <= 1.5, line, line
  end)
end)

-- ── K ───────────────────────────────────────────────────────────────────
local function real_kernel()
  local r = start({ kernelspec = "python3", new = true })
  chk("K a python3 kernel starts", r.err == nil and r.k ~= nil, vim.inspect(r.err))
  return r.k
end
local function busy(k) return wait(function() return k:status() == "busy" end, 15000) end

section("K1 an error does not stop the next run", function()
  local k = real_kernel()
  if not k then return end
  local a, b = issue(k, "1/0"), issue(k, 'print("after")')
  chk("K1 both end", all_done({ a, b }, 30000))
  chk("K1 the first ends with status error and no err, an error output ZeroDivisionError",
    a.err == nil and a.res and a.res.status == "error" and a.outputs[1] ~= nil and a.outputs[1].ename == "ZeroDivisionError", vim.inspect({ a.err, a.res, a.outputs }))
  chk("K1 the second prints 'after' and ends ok", ok_run(b) and text(b) == "after\n", vim.inspect({ b.err, b.res, text(b) }))
  shutdown(k)
end)

section("K2 an interrupt ends only the running run", function()
  local k = real_kernel()
  if not k then return end
  local a, b = issue(k, "import time; time.sleep(30)"), issue(k, 'print("next")')
  chk("K2 the first is busy", busy(k))
  local t0 = hrtime()
  k:interrupt(function() end)
  chk("K2 both end within 5 s", all_done({ a, b }, 5000), vim.inspect({ a.done, b.done }))
  chk("K2 the first ends error, KeyboardInterrupt", a.err == nil and a.res and a.res.status == "error"
    and a.outputs[1] ~= nil and a.outputs[1].ename == "KeyboardInterrupt" and (a.t_done - t0) / 1e9 < 5, vim.inspect({ a.err, a.res, a.outputs }))
  -- IPython may add a line of its own about its history database after an interrupt: it is not the run's
  chk("K2 the second prints 'next' and ends ok", ok_run(b) and vim.startswith(text(b), "next\n"), vim.inspect({ b.err, b.res, text(b) }))
  shutdown(k)
end)

section("K3 a restart ends the waiting run too, nothing reaches the new kernel", function()
  local k = real_kernel()
  if not k then return end
  local marker = tmp .. "/k3_marker"
  local restarts = {}
  k:on("restart", function() restarts[#restarts + 1] = true end)
  local a = issue(k, "import time; time.sleep(30)")
  local b = issue(k, 'open("' .. marker .. '", "w").write("x")')
  chk("K3 the first is busy", busy(k))
  local rc = { n = 0 }
  k:restart(function(err) rc.n = rc.n + 1; rc.err = err end)
  chk("K3 both end", all_done({ a, b }, 30000))
  chk("K3 both end 'the kernel restarted'", a.err == "the kernel restarted" and b.err == "the kernel restarted", vim.inspect({ a.err, b.err }))
  chk("K3 the restart is over", wait(function() return rc.n > 0 end, 60000) and rc.err == nil and #restarts >= 1, vim.inspect({ rc, #restarts }))
  local one = exec(k, "1+1")
  chk("K3 the new kernel's first run has count 1", one.res ~= nil and one.res.execution_count == 1 and text(one) == "2", vim.inspect({ one.err, one.res, text(one) }))
  vim.wait(1000)
  chk("K3 a second later the marker the waiting run would write does not exist", vim.uv.fs_stat(marker) == nil)
  shutdown(k)
end)

section("K4 the kernel's death ends the waiting run too", function()
  local k = real_kernel()
  if not k then return end
  local a, b = issue(k, "import os; os._exit(1)"), issue(k, "print(1)")
  chk("K4 both end", all_done({ a, b }, 30000))
  chk("K4 both end 'the kernel exited'", a.err == "the kernel exited" and b.err == "the kernel exited", vim.inspect({ a.err, b.err }))
  shutdown(k)
end)

section("K5 a shutdown ends the waiting run too", function()
  local k = real_kernel()
  if not k then return end
  local a, b = issue(k, "import time; time.sleep(30)"), issue(k, "print(1)")
  chk("K5 the first is busy", busy(k))
  shutdown(k)
  chk("K5 both end", all_done({ a, b }, 15000))
  chk("K5 both end 'the kernel was shut down'", a.err == "the kernel was shut down" and b.err == "the kernel was shut down", vim.inspect({ a.err, b.err }))
end)

-- ── J ───────────────────────────────────────────────────────────────────
local function language_case(tag, spec, code_of, want_of)
  local real = REAL[spec] ~= nil
  local r = start({ kernelspec = spec, new = true }, 180000)
  chk(tag .. " the " .. (real and "real" or "fake") .. " kernel starts", r.err == nil and r.k ~= nil, vim.inspect(r.err))
  if not r.k then return end
  local k = r.k
  if real then
    local given = vim.json.decode(read(REAL[spec] .. "/kernel.json") or "{}")
    chk(tag .. " it is the kernel of the given kernelspec (display name " .. tostring(given.display_name) .. ")",
      given.display_name ~= nil and k.display_name == given.display_name, k.display_name)
  end
  local warm = exec(k, code_of(0), 150000)
  chk(tag .. " the warm-up run ends ok", ok_run(warm), vim.inspect({ warm.err, warm.res }))
  local runs = {}
  local t0 = hrtime()
  for i = 1, 20 do runs[i] = issue(k, code_of(i)) end
  chk(tag .. " 20 runs end", all_done(runs, 60000))
  local good = true
  for i, run in ipairs(runs) do good = good and ok_run(run) and vim.trim(text(run)) == want_of(i) end
  chk(tag .. " every run printed its number, in order", good and in_order(runs), vim.inspect(vim.tbl_map(function(x) return vim.trim(text(x)) end, runs)))
  local worst, prev = 0, t0
  for _, run in ipairs(runs) do
    if run.t_done then worst = math.max(worst, (run.t_done - prev) / 1e9); prev = run.t_done end
  end
  budget(tag .. " no run waited for the fallback", function()
    local line = ("20 runs, %.2f s the longest wait between two ends (limit 0.8)"):format(worst)
    return worst <= 0.8, line, line
  end)
  shutdown(k)
end
section("J 20 runs in one tick on a Julia kernel and on an R kernel", function()
  if not api then return end
  language_case("J julia", "jnvq-julia",
    function(i) return REAL["jnvq-julia"] and ("println(" .. i .. ")") or tostring(i) end,
    function(i) return tostring(i) end)
  language_case("J R", "jnvq-r",
    function(i) return REAL["jnvq-r"] and ("print(" .. i .. ")") or tostring(i) end,
    function(i) return REAL["jnvq-r"] and ("[1] " .. i) or tostring(i) end)
end)

-- ── Z ───────────────────────────────────────────────────────────────────
section("Z every kernel and notebook is closed", function()
  for _, b in ipairs(BUFS) do
    if vim.api.nvim_buf_is_valid(b) then pcall(vim.cmd, "bwipeout! " .. b) end
  end
  if api then
    for _, h in ipairs(api.kernel.list()) do
      if not h.notebook then shutdown(h) end
    end
    vim.wait(100)
    chk("Z nothing is listed after every shutdown and wipe", #api.kernel.list() == 0, #api.kernel.list())
  end
  vim.fn.delete(QROOT, "rf")
  chk("Z the spec's kernelspecs are removed", vim.uv.fs_stat(QROOT) == nil)
end)

vim.notify = real_notify
for _, c in pairs(CLIENTS) do pcall(function() c:stop() end) end
if fails == 0 then
  io.write("\nALL API QUEUE CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\n%d API QUEUE CHECKS FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
