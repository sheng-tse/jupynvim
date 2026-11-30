-- The RPC client's recovery surface (lua/jupynvim/rpc.lua), against a real
-- backend: the exit reason and the signal the exit names (R1, R2), the calls
-- still pending at an exit and what their dispositions do (R3), a session's
-- calls held while it is restored, their order and their release (R4 to R7),
-- a successor that takes the calls of a dead client (R8), the stub that blocks
-- a client and its retire (R9), the backend_info frame (R10), the held
-- calls a client leaves behind when it dies (R11), a call made in the loop
-- turn that sees the exit (R12), call_now and the redirect (R13), a session
-- held twice (R14), held calls dropped silently (R15), a dead client's own
-- session mapping (R16), a later restore after a failed one (R17), and the
-- last line of a backend's stderr and when its exit is handled (R18), the
-- line the Lua log gets for each shape of exit (R2b), a backend the editor
-- itself stops, which ends with no message (R19), a widget message in flight
-- at an exit (R20), one made during a restore (R21), a stop made while a hold
-- waits for its kernel (R21b), a start made after such a stop (R21c), a held
-- call after a held kernel stop, start or restart, which waits for its answer
-- (R21d), a stop that names the signal alone (R22), held calls answered in
-- the order they were made (R23), and the line a remote session's wrapper
-- prints about how the last one ended, which is no stderr reason (R24), and
-- the kernel calls of a hold: whether they wait (held_kernel), taking back the
-- held calls of one method (take_back, also on a dead client), and a call whose
-- check is asked as a hold releases it (call_checked, R25).
-- Requires a built backend (JUPYNVIM_TEST_CORE overrides its path). Exits 0
-- when every check passes. Every backend it starts is stopped by its own pid.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path

local H = require("lib.restart.restart_helpers")
local J = require("jupynvim")
local RPC = require("jupynvim.rpc")

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
H.setup_env(dir)

local failures = {}
local function chk(name, ok, detail)
  io.write((ok and "  ok " or "FAIL ") .. name .. (not ok and detail and (" -- " .. detail) or "") .. "\n")
  if not ok then failures[#failures + 1] = name end
end

-- the spec's time and the load it ran at, said at its end (H.part)
local part = H.part()

local function case(name, fn)
  if not part.takes(name) then return end
  local t0 = vim.uv.hrtime()
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then chk(name .. " completed", false, err) end
  part.timed(name, t0)
end

-- True when obj has every method named in names; a missing one is a FAIL.
local function have(label, obj, names)
  local ok = true
  for _, n in ipairs(names) do
    if type(obj[n]) ~= "function" then
      chk(label .. " has " .. n, false, "no such method")
      ok = false
    end
  end
  return ok
end

local function nsent(method) return RPC.stats.out[method] or 0 end

local core
do
  local ok, res = pcall(function()
    J.setup({ core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, log_level = "warn" })
    return J._locate_core()
  end)
  if ok then core = res else chk("backend binary", false, tostring(res)) end
end

-- Every backend this spec starts, stopped at the end by its own pid.
local spawned = {}
local function spawn(on_exit)
  local c = RPC.spawn({ cmd = { core }, on_exit = on_exit })
  spawned[#spawned + 1] = c
  return c
end

local function wait_heard(c)
  return H.wait(5000, function() return c.heard == true end)
end

-- A backend whose exit is recorded: rec.calls counts the on_exit calls and
-- rec.code, rec.signal, rec.pending hold the arguments of the last one.
-- `disposition(pending)` is what on_exit returns, when given.
local function spawn_recorded(disposition)
  local rec = { calls = 0 }
  rec.client = spawn(function(code, signal, pending)
    rec.calls = rec.calls + 1
    rec.code, rec.signal, rec.pending = code, signal, pending
    if disposition then return disposition(pending or {}) end
  end)
  return rec
end

local function wait_exit(rec, ms)
  return H.wait(ms or 5000, function() return rec.calls > 0 end)
end

-- Opens a fixture notebook on the client the way the editor does and returns
-- the session id, which hold and restored are keyed by.
local function open_session(c, name)
  local path = dir .. "/" .. name .. ".ipynb"
  H.fixture(path)
  local err, res = c:call_sync("open", { path = path }, 5000)
  if err or type(res) ~= "table" then return nil, tostring(err) end
  return res.session_id
end

-- The reply a call gets, recorded: rec.done, rec.err, rec.res.
local function recorder()
  local rec = { done = false }
  local function cb(err, res)
    rec.done, rec.err, rec.res = true, err, res
  end
  return rec, cb
end

-- ── R1: the exit reason and the signal ──────────────────────────────────────
case("R1 exit reason and signal", function()
  local k = spawn_recorded()
  local kc = k.client
  wait_heard(kc)
  kc.handle:kill("sigkill")
  wait_exit(k)
  chk("R1 SIGKILL: on_exit gets code 0 and signal 9",
    k.calls == 1 and k.code == 0 and k.signal == 9,
    ("calls %d code %s signal %s"):format(k.calls, tostring(k.code), tostring(k.signal)))
  chk("R1 SIGKILL: client.exit.reason is SIGKILL", kc.exit ~= nil and kc.exit.reason == "SIGKILL",
    tostring(kc.exit and kc.exit.reason))
  chk("R1 SIGKILL: client.dead is set", kc.dead == true)
  chk("R1 SIGKILL: the process handle is closed once the exit is seen",
    kc.handle ~= nil and kc.handle:is_closing() == true,
    "is_closing " .. tostring(kc.handle and kc.handle:is_closing()))

  local t = spawn_recorded()
  local tc = t.client
  wait_heard(tc)
  tc.handle:kill("sigterm")
  wait_exit(t)
  chk("R1 SIGTERM: the backend exits 143 and on_exit gets code 143 and signal 0",
    t.calls == 1 and t.code == 143 and t.signal == 0,
    ("calls %d code %s signal %s"):format(t.calls, tostring(t.code), tostring(t.signal)))
  chk("R1 SIGTERM: reason SIGTERM", tc.exit ~= nil and tc.exit.reason == "SIGTERM",
    tostring(tc.exit and tc.exit.reason))

  local e = spawn_recorded()
  local ec = e.client
  wait_heard(ec)
  ec.stdin:close()
  wait_exit(e)
  chk("R1 stdin closed: code 0 and reason code=0",
    e.calls == 1 and e.code == 0 and ec.exit ~= nil and ec.exit.reason == "code=0",
    ("calls %d code %s"):format(e.calls, tostring(e.code)))

  local s = spawn_recorded()
  local sc = s.client
  wait_heard(sc)
  sc:stop()
  chk("R1 stop(): client.stopping is set before the exit arrives", sc.stopping == true)
  wait_exit(s)
  chk("R1 stop(): the exit still names the signal (SIGTERM)",
    s.calls == 1 and sc.exit ~= nil and sc.exit.reason == "SIGTERM", tostring(sc.exit and sc.exit.reason))
end)

-- ── R2: the reason text ──────────────────────────────────────────────────────
case("R2 exit_reason names", function()
  if not have("R2", RPC, { "exit_reason" }) then return end
  local rows = {
    { 0, 9, "SIGKILL" }, { 143, 0, "SIGTERM" }, { 129, 0, "SIGHUP" }, { 137, 0, "SIGKILL" },
    { 1, 0, "code=1" }, { 0, 31, "signal 31" },
    { 0, 0, "code=0" }, { 255, 0, "code=255" }, { 0, 15, "SIGTERM" }, { 130, 0, "SIGINT" },
    { 159, 0, "code=159" },
  }
  for _, r in ipairs(rows) do
    local ok, got = pcall(RPC.exit_reason, r[1], r[2])
    chk(("R2 exit_reason(%d, %d) is %s"):format(r[1], r[2], r[3]), ok and got == r[3],
      ok and ("got " .. tostring(got)) or tostring(got))
  end
end)

-- ── R2b: the line the Lua log gets for an exit ──────────────────────────────
-- The reason, then the number behind it when the reason does not already say
-- it. B and B2 (restart_spec) read the line a real kill leaves; this is every
-- shape of the table, so a change to the detail shows here and not only in a
-- log line nobody reads.
case("R2b exit_line shapes", function()
  if not have("R2b", RPC, { "exit_reason", "_exit_line" }) then return end
  local rows = {
    { 0, 0, "jupynvim-core exited (code=0)" },
    { 1, 0, "jupynvim-core exited (code=1)" },
    { 0, 9, "jupynvim-core exited (SIGKILL), signal 9" },
    { 0, 31, "jupynvim-core exited (signal 31)" },
    { 137, 0, "jupynvim-core exited (SIGKILL), exit status 137" },
    { 143, 0, "jupynvim-core exited (SIGTERM), exit status 143" },
    { 129, 0, "jupynvim-core exited (SIGHUP), exit status 129" },
    { 255, 0, "jupynvim-core exited (code=255)" },
  }
  for _, r in ipairs(rows) do
    local ok, got = pcall(function() return RPC._exit_line(RPC.exit_reason(r[1], r[2]), r[1], r[2]) end)
    chk(("R2b exit_line(code %d, signal %d) is '%s'"):format(r[1], r[2], r[3]), ok and got == r[3],
      ok and ("got " .. tostring(got)) or tostring(got))
  end
end)

-- ── R3: the pending calls at an exit and their dispositions ────────────────
-- mode "adopt": on_exit returns { [id] = true } for every pending call.
-- mode "text": it returns a string for each, which fails the call with it.
-- mode "none": it returns nothing, so the default message applies.
local function pending_case(mode)
  local got = {}
  local disposition = function(pending)
    local disp = {}
    for id in pairs(pending) do
      if mode == "adopt" then disp[id] = true
      elseif mode == "text" then disp[id] = "adopted text" end
    end
    return disp
  end
  local rec = spawn_recorded(disposition)
  local c = rec.client
  wait_heard(c)
  local last_run = vim.uv.hrtime()
  c:call("run", { argv = { "sleep", "1" }, session_id = "S" }, function(err, res)
    got[#got + 1] = { err = err, res = res }
  end)
  H.wait(150)
  c.handle:kill("sigkill")
  wait_exit(rec)
  H.wait(200)
  return rec, got, last_run
end

local run_started = {}
case("R3 pending calls reach on_exit with method and params", function()
  local rec, got, last_run = pending_case("none")
  run_started[#run_started + 1] = last_run
  local p = rec.pending or {}
  local ids = 0
  local method, argv1, sid
  for _, v in pairs(p) do
    ids = ids + 1
    if type(v) == "table" then
      method = v.method
      argv1 = type(v.params) == "table" and type(v.params.argv) == "table" and v.params.argv[1] or nil
      sid = type(v.params) == "table" and v.params.session_id or nil
    else
      method = "<" .. type(v) .. ">"
    end
  end
  chk("R3 one pending call at the exit", ids == 1, "count " .. ids)
  chk("R3 the record names method run", method == "run", tostring(method))
  chk("R3 the record keeps the params (argv and session_id)", argv1 == "sleep" and sid == "S",
    ("argv1 %s session %s"):format(tostring(argv1), tostring(sid)))
  chk("R3 on_exit gets signal 9", rec.signal == 9, tostring(rec.signal))
  chk("R3 no disposition: the call fails with the default message",
    #got == 1 and got[1].err == "backend exited (SIGKILL) - not connected? :JupynvimConnect",
    ("%d replies, first %s"):format(#got, tostring(got[1] and got[1].err)))
end)

case("R3 disposition true: the callback is never called", function()
  local rec, got, last_run = pending_case("adopt")
  run_started[#run_started + 1] = last_run
  chk("R3 adopted: on_exit ran", rec.calls == 1)
  chk("R3 adopted: the callback is never called", #got == 0, ("%d replies"):format(#got))
end)

case("R3 disposition string: the callback fails with it", function()
  local rec, got, last_run = pending_case("text")
  run_started[#run_started + 1] = last_run
  chk("R3 text: on_exit ran", rec.calls == 1)
  chk("R3 text: the callback gets the string as its error",
    #got == 1 and got[1].err == "adopted text", ("%d replies, first %s"):format(#got, tostring(got[1] and got[1].err)))
end)

-- An on_exit that throws is logged and does not strand the pending calls:
-- each fails with the default message, as when there is no on_exit.
case("R3 an on_exit that throws: the pending call still fails with the default message", function()
  local ran = false
  local c = spawn(function() ran = true; error("on_exit blew up on purpose") end)
  wait_heard(c)
  local got = {}
  c:call("run", { argv = { "sleep", "1" }, session_id = "S" }, function(err) got[#got + 1] = err end)
  local started = vim.uv.hrtime()
  H.wait(150)
  c.handle:kill("sigkill")
  H.wait(5000, function() return ran end)
  H.wait(300)
  run_started[#run_started + 1] = started
  chk("R3 throw: on_exit ran", ran)
  chk("R3 throw: the call fails once with the default message",
    #got == 1 and got[1] == "backend exited (SIGKILL) - not connected? :JupynvimConnect",
    ("%d replies, first %s"):format(#got, tostring(got[1])))
end)

-- ── R4: hold, restored and kernel_ready on a live client with a session ─────
case("R4 hold, restored and kernel_ready", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R4", c, { "hold", "restored", "kernel_ready", "restore_failed" }) then return end
  RPC.reset_stats()
  local sid, why = open_session(c, "r4")
  chk("R4 open returns a session", sid ~= nil, why)
  if not sid then return end

  c:hold("OLD", true)
  local snap, snap_cb = recorder()
  c:call("snapshot", { session_id = "OLD" }, snap_cb)
  local cmp, cmp_cb = recorder()
  c:call("complete", { session_id = "OLD", code = "x", cursor_pos = 1 }, cmp_cb)
  H.wait(300)
  chk("R4 held snapshot gets no reply within 300 ms", not snap.done)
  chk("R4 held complete gets no reply within 300 ms", not cmp.done)
  chk("R4 held snapshot is not sent", nsent("snapshot") == 0, "sent " .. nsent("snapshot"))
  chk("R4 held complete is not sent", nsent("complete") == 0, "sent " .. nsent("complete"))

  c:restored("OLD", sid)
  H.wait(3000, function() return snap.done end)
  chk("R4 restored: the snapshot gets the session's snapshot (id rewritten)",
    snap.done and snap.err == nil and type(snap.res) == "table", tostring(snap.err))
  H.wait(300)
  chk("R4 restored: the kernel-class complete still waits", not cmp.done and nsent("complete") == 0)

  c:kernel_ready(sid)
  H.wait(3000, function() return cmp.done end)
  chk("R4 kernel_ready: complete is sent and the backend answers 'kernel not started'",
    cmp.done and type(cmp.err) == "string" and cmp.err:find("kernel not started", 1, true) ~= nil,
    tostring(cmp.err))
  chk("R4 kernel_ready: complete was sent once", nsent("complete") == 1, "sent " .. nsent("complete"))

  local later, later_cb = recorder()
  c:call("snapshot", { session_id = "OLD" }, later_cb)
  H.wait(3000, function() return later.done end)
  chk("R4 after kernel_ready a call with OLD succeeds", later.done and later.err == nil, tostring(later.err))
end)

-- ── R5: the order of the released calls ────────────────────────────────────
case("R5 order: document calls first, kernel calls after kernel_ready", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R5", c, { "hold", "restored", "kernel_ready" }) then return end
  local sid, why = open_session(c, "r5")
  chk("R5 open returns a session", sid ~= nil, why)
  if not sid then return end

  -- Records every request as it is written: the method, the session id it
  -- carries and the callback it belongs to.
  local sent = {}
  local orig_send = c._send
  c._send = function(self, method, params, cb)
    sent[#sent + 1] = { method = method, sid = type(params) == "table" and params.session_id or nil, cb = cb }
    return orig_send(self, method, params, cb)
  end

  c:hold("ORD", true)
  local cb_a, cb_b, cb_c = function() end, function() end, function() end
  c:call("snapshot", { session_id = "ORD" }, cb_a)
  c:call("complete", { session_id = "ORD", code = "x", cursor_pos = 1 }, cb_b)
  c:call("snapshot", { session_id = "ORD" }, cb_c)
  chk("R5 nothing is written while held", #sent == 0, "written " .. #sent)

  c:restored("ORD", sid)
  H.wait(300)
  chk("R5 after restored: a and c are written, in order, with the new id",
    #sent == 2 and sent[1].cb == cb_a and sent[2].cb == cb_c
      and sent[1].sid == sid and sent[2].sid == sid,
    ("written %d"):format(#sent))
  chk("R5 b (kernel class) is not written before kernel_ready", #sent == 2)

  c:kernel_ready(sid)
  H.wait(300)
  chk("R5 after kernel_ready b is written last, with the new id",
    #sent == 3 and sent[3].cb == cb_b and sent[3].sid == sid, ("written %d"):format(#sent))
  c._send = nil
end)

-- ── R6: call_now passes a hold ──────────────────────────────────────────────
case("R6 call_now passes a hold", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R6", c, { "hold", "call_now" }) then return end
  c:hold("HELD", false)
  local plain, plain_cb = recorder()
  c:call("ping", { session_id = "HELD" }, plain_cb)
  local now, now_cb = recorder()
  local t0 = vim.uv.hrtime()
  c:call_now("ping", { session_id = "HELD" }, now_cb)
  H.wait(3000, function() return now.done end)
  local ms = (vim.uv.hrtime() - t0) / 1e6
  chk("R6 call_now: pong at once", now.done and now.err == nil and now.res == "pong" and ms < 1000,
    ("done %s err %s res %s in %.0f ms"):format(tostring(now.done), tostring(now.err), tostring(now.res), ms))
  H.wait(300)
  chk("R6 a plain call under the same hold still waits", not plain.done)
end)

-- ── R7: restore_failed ─────────────────────────────────────────────────────
case("R7 restore_failed fails the queued calls and later ones fast", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R7", c, { "hold", "restore_failed" }) then return end
  RPC.reset_stats()
  c:hold("X", false)
  local q, q_cb = recorder()
  c:call("snapshot", { session_id = "X" }, q_cb)
  H.wait(200)
  chk("R7 the held call is not answered before restore_failed", not q.done)
  c:restore_failed("X", "msgX")
  H.wait(3000, function() return q.done end)
  chk("R7 the queued call gets msgX", q.done and q.err == "msgX", tostring(q.err))
  local later, later_cb = recorder()
  c:call("snapshot", { session_id = "X" }, later_cb)
  H.wait(3000, function() return later.done end)
  chk("R7 a later call with X fails with msgX", later.done and later.err == "msgX", tostring(later.err))
  chk("R7 the failed calls are not counted as sent", nsent("snapshot") == 0, "sent " .. nsent("snapshot"))
end)

-- ── R8: a successor takes the calls of a dead client ──────────────────────
case("R8 successor: queued and later calls reach the live client", function()
  local d = spawn(nil)
  wait_heard(d)
  d.handle:kill("sigkill")
  H.wait(5000, function() return d.dead == true end)
  chk("R8 the killed client is dead", d.dead == true)
  if not have("R8", d, { "set_successor" }) then return end
  d.recovering = true
  local got, got_cb = recorder()
  d:call("ping", {}, got_cb)
  -- A dead client decides one loop turn after the call (R12), so the call
  -- shows in waiting after a turn, not in the same one.
  H.wait(1000, function() return type(d.waiting) == "table" and #d.waiting >= 1 or got.done end)
  local nwait = type(d.waiting) == "table" and #d.waiting or -1
  chk("R8 a recovering dead client queues the call in waiting", nwait == 1 and not got.done,
    "waiting " .. nwait)

  local live = spawn(nil)
  wait_heard(live)
  d:set_successor(live)
  chk("R8 set_successor clears recovering", d.recovering == nil, tostring(d.recovering))
  H.wait(3000, function() return got.done end)
  chk("R8 set_successor sends the queued call: pong",
    got.done and got.err == nil and got.res == "pong", tostring(got.err))
  chk("R8 waiting is empty after set_successor", type(d.waiting) == "table" and #d.waiting == 0)

  local later, later_cb = recorder()
  d:call("ping", {}, later_cb)
  H.wait(3000, function() return later.done end)
  chk("R8 a later call on the dead client reaches the live one: pong",
    later.done and later.err == nil and later.res == "pong", tostring(later.err))

  local none = spawn(nil)
  wait_heard(none)
  none.handle:kill("sigkill")
  H.wait(5000, function() return none.dead == true end)
  local nr, nr_cb = recorder()
  none:call("ping", {}, nr_cb)
  H.wait(3000, function() return nr.done end)
  chk("R8 a dead client with neither gets the not-running message",
    nr.err == "backend not running - :JupynvimConnect first", tostring(nr.err))
end)

-- ── R9: the stub ───────────────────────────────────────────────────────────
case("R9 stub: fails calls, drops notify and stop, retire hands calls on", function()
  if not have("R9", { stub = RPC.stub }, { "stub" }) then return end
  local stub = RPC.stub("blocked!")
  if not have("R9", stub, { "call", "call_sync", "notify", "stop", "retire", "set_successor" }) then return end
  chk("R9 the stub is job truthy", stub.job ~= nil and stub.job ~= false, tostring(stub.job))
  RPC.reset_stats()
  local a, a_cb = recorder()
  stub:call("ping", {}, a_cb)
  H.wait(1000, function() return a.done end)
  chk("R9 a call on the stub gets the message", a.done and a.err == "blocked!", tostring(a.err))
  local serr = stub:call_sync("ping", {}, 1000)
  chk("R9 call_sync returns the message", serr == "blocked!", tostring(serr))
  stub:notify("ping", {})
  stub:stop()
  chk("R9 notify and stop do nothing", stub.stopping == nil and nsent("ping") == 0,
    "stopping " .. tostring(stub.stopping) .. " sent " .. nsent("ping"))

  local d = spawn(nil)
  wait_heard(d)
  d.handle:kill("sigkill")
  H.wait(5000, function() return d.dead == true end)
  d:set_successor(stub)
  local live = spawn(nil)
  wait_heard(live)
  stub:retire(live)
  chk("R9 retire clears blocked", stub.blocked == nil)
  local s1, s1_cb = recorder()
  stub:call("ping", {}, s1_cb)
  local s2, s2_cb = recorder()
  d:call("ping", {}, s2_cb)
  H.wait(3000, function() return s1.done and s2.done end)
  chk("R9 a call on the retired stub reaches the live client: pong",
    s1.done and s1.err == nil and s1.res == "pong", tostring(s1.err))
  chk("R9 a call on the dead client forwards through the retired stub: pong",
    s2.done and s2.err == nil and s2.res == "pong", tostring(s2.err))
end)

-- ── R10: backend_info ──────────────────────────────────────────────────────
-- Handlers get the notification's argument list, as every other notification
-- does (`args[1] or args` is the record).
case("R10 backend_info is the first frame and names the backend", function()
  local c = spawn(nil)
  local info = nil
  c:on("backend_info", function(args) info = args[1] or args end)
  H.wait(5000, function() return info ~= nil end)
  chk("R10 backend_info reaches its handler", type(info) == "table", tostring(info))
  if type(info) ~= "table" then return end
  chk("R10 the client is heard before any request", c.heard == true)
  chk("R10 info.pid is the client's pid", info.pid == c.pid, ("info %s pid %s"):format(tostring(info.pid), tostring(c.pid)))
  chk("R10 the client keeps the frame as info", type(c.info) == "table" and c.info.pid == c.pid,
    "client.info is " .. type(c.info))
  chk("R10 info.version is a version string", type(info.version) == "string" and info.version ~= "",
    tostring(info.version))
  chk("R10 info.log is a path or null", info.log == nil or info.log == vim.NIL or type(info.log) == "string",
    tostring(info.log))
end)

-- ── R11: calls held for a restore when their client dies ─────────────────
-- A held call was never written, so it is not among the pending calls. When
-- its client dies it is settled like a call made on the client right after
-- the exit: sent to the successor, queued while the client recovers, or
-- failed. Without this its callback would never run.
local function spawn_with(on_exit_fn)
  local rec = { calls = 0 }
  rec.client = spawn(function()
    rec.calls = rec.calls + 1
    if on_exit_fn then on_exit_fn(rec.client) end
  end)
  return rec
end

-- Records every request a client writes: method, session id and callback.
local function record_writes(c)
  local written = {}
  local orig = c._send
  c._send = function(self, method, params, cb)
    written[#written + 1] = { method = method, sid = type(params) == "table" and params.session_id or nil, cb = cb }
    return orig(self, method, params, cb)
  end
  return written
end

local function queued_count(c)
  local n = 0
  for _, r in pairs(c.redirect or {}) do n = n + #(r.queue or {}) end
  return n
end

case("R11 held calls follow a dead client to its successor, in order", function()
  local live = spawn(nil)
  wait_heard(live)
  local written = record_writes(live)
  local rec = spawn_with(function(dead) dead:set_successor(live) end)
  local d = rec.client
  wait_heard(d)
  if not have("R11", d, { "hold", "set_successor" }) then return end
  d:hold("H", true)
  local a, a_cb = recorder()
  local b, b_cb = recorder()
  d:call("ping", { session_id = "H" }, a_cb)
  d:call("ping", { session_id = "H" }, b_cb)
  H.wait(100)
  chk("R11 the held calls are not written before the exit", #written == 0 and not a.done and not b.done)
  d.handle:kill("sigkill")
  wait_exit(rec)
  H.wait(3000, function() return a.done and b.done end)
  chk("R11 both held calls reach the successor: pong",
    a.done and b.done and a.err == nil and b.err == nil and a.res == "pong" and b.res == "pong",
    ("a %s/%s b %s/%s"):format(tostring(a.done), tostring(a.err), tostring(b.done), tostring(b.err)))
  chk("R11 they are written in the order they were made",
    #written == 2 and written[1].cb == a_cb and written[2].cb == b_cb, "written " .. #written)
  chk("R11 the dead client keeps no queued call", queued_count(d) == 0, "queued " .. queued_count(d))
end)

case("R11 a restored session's held kernel call goes on with the new id", function()
  local live = spawn(nil)
  wait_heard(live)
  local written = record_writes(live)
  local rec = spawn_with(function(dead) dead:set_successor(live) end)
  local d = rec.client
  wait_heard(d)
  if not have("R11", d, { "hold", "restored", "set_successor" }) then return end
  d:hold("OLD", true)
  d:restored("OLD", "NEW")
  local k, k_cb = recorder()
  d:call("complete", { session_id = "OLD", code = "x", cursor_pos = 1 }, k_cb)
  H.wait(100)
  chk("R11 the kernel call waits for kernel_ready", #written == 0 and not k.done)
  d.handle:kill("sigkill")
  wait_exit(rec)
  H.wait(3000, function() return k.done end)
  chk("R11 the successor gets the call with the new id",
    #written == 1 and written[1].method == "complete" and written[1].sid == "NEW" and written[1].cb == k_cb,
    ("written %d, sid %s"):format(#written, tostring(written[1] and written[1].sid)))
  chk("R11 the call is answered", k.done)
end)

case("R11 held calls of a dead client with no successor fail", function()
  local rec = spawn_with(nil)
  local d = rec.client
  wait_heard(d)
  if not have("R11", d, { "hold" }) then return end
  d:hold("H", false)
  local a, a_cb = recorder()
  d:call("ping", { session_id = "H" }, a_cb)
  H.wait(100)
  d.handle:kill("sigkill")
  wait_exit(rec)
  H.wait(3000, function() return a.done end)
  chk("R11 the held call fails with the not-running message",
    a.done and a.err == "backend not running - :JupynvimConnect first", tostring(a.err))
  chk("R11 the dead client keeps no queued call", queued_count(d) == 0, "queued " .. queued_count(d))
end)

case("R11 held calls of a recovering dead client wait for the successor", function()
  local live = spawn(nil)
  wait_heard(live)
  local rec = spawn_with(function(dead) dead.recovering = true end)
  local d = rec.client
  wait_heard(d)
  if not have("R11", d, { "hold", "set_successor" }) then return end
  d:hold("H", false)
  local a, a_cb = recorder()
  d:call("ping", { session_id = "H" }, a_cb)
  H.wait(100)
  d.handle:kill("sigkill")
  wait_exit(rec)
  H.wait(300)
  chk("R11 the held call waits in waiting", not a.done and type(d.waiting) == "table" and #d.waiting == 1,
    ("done %s waiting %s"):format(tostring(a.done), tostring(d.waiting and #d.waiting)))
  d:set_successor(live)
  H.wait(3000, function() return a.done end)
  chk("R11 set_successor sends it: pong", a.done and a.err == nil and a.res == "pong", tostring(a.err))
end)

-- ── R12: a call made in the loop turn that sees the exit ────────────────────
-- The exit callback sets `dead` at once; on_exit, which sets `recovering` or
-- the successor, runs from a function it schedules. A callback already queued
-- for that turn, such as the reply read in the same poll, runs between the two,
-- and a call it makes must not fail because of that gap: a dead client decides
-- one turn later, after on_exit. window_trial stalls the loop so a ping's reply
-- and the exit are due together, and records whether the follow-up call really
-- fell between the exit callback and on_exit.
local function spin(ms)
  local t = vim.uv.hrtime()
  while (vim.uv.hrtime() - t) / 1e6 < ms do end
end

-- Waits, with the loop stalled, until the process has died and nobody has
-- reaped it yet (a zombie): the loop reaps it, and sees the exit, when it next
-- runs. ps is read through io.popen, which does not run the loop.
local function wait_zombie(pid, ms)
  local t = vim.uv.hrtime()
  while (vim.uv.hrtime() - t) / 1e6 < ms do
    local p = io.popen("ps -o stat= -p " .. pid .. " 2>/dev/null")
    local stat = p and p:read("*a") or ""
    if p then p:close() end
    if stat:match("^%s*Z") then return true end
  end
  return false
end

-- variant: "recovering" (on_exit sets recovering), "successor" (on_exit calls
-- set_successor(live)) or "none". method: "call" or "call_now".
local function window_trial(variant, method, live)
  local out = {}
  local c
  c = RPC.spawn({ cmd = { core }, on_exit = function()
    out.exited = true
    if variant == "recovering" then
      c.recovering = true
    elseif variant == "successor" then
      c:set_successor(live)
    end
  end })
  spawned[#spawned + 1] = c
  wait_heard(c)
  c:call("ping", {}, function()
    out.dead_at_call = c.dead == true
    out.exited_at_call = out.exited == true
    c[method](c, "ping", {}, function(err, res) out.done, out.err, out.res = true, err, res end)
    out.called = true
  end)
  spin(100)
  c.handle:kill("sigkill")
  wait_zombie(c.pid, 3000)
  spin(30)
  H.wait(3000, function() return out.exited and out.called end)
  return c, out
end

-- A trial in which the follow-up call really fell between the exit callback
-- and on_exit. On a loaded machine the reply or the exit can reach the loop a
-- turn apart; such a trial says nothing about the client, so it is run again
-- (up to `attempts` times) and the check below fails when none hit the window.
local function window_hit(variant, method, live)
  local c, out
  for attempt = 1, 8 do
    c, out = window_trial(variant, method, live)
    if out.called == true and out.dead_at_call == true and out.exited_at_call == false then
      return c, out, attempt
    end
  end
  return c, out, 8
end

local function in_window(tag, out, attempt)
  chk(tag .. ": the follow-up call fell between the exit callback and on_exit",
    out.called == true and out.dead_at_call == true and out.exited_at_call == false,
    ("called %s dead %s exited %s after %d attempts"):format(tostring(out.called),
      tostring(out.dead_at_call), tostring(out.exited_at_call), attempt))
  if attempt > 1 then io.write(("  (%s: window hit on attempt %d)\n"):format(tag, attempt)) end
end

for _, method in ipairs({ "call", "call_now" }) do
  case("R12 " .. method .. " in the turn of the exit waits for a recovering client", function()
    local live = spawn(nil)
    wait_heard(live)
    for i = 1, 2 do
      local tag = ("R12 %s, recovering, trial %d"):format(method, i)
      local c, out, attempt = window_hit("recovering", method, live)
      in_window(tag, out, attempt)
      H.wait(3000, function() return #c.waiting >= 1 or out.done == true end)
      chk(tag .. ": the call waits in waiting and does not fail", #c.waiting == 1 and not out.done,
        ("waiting %d, done %s, err %s"):format(#c.waiting, tostring(out.done), tostring(out.err)))
      c:set_successor(live)
      H.wait(3000, function() return out.done == true end)
      chk(tag .. ": set_successor answers it: pong", out.done == true and out.err == nil and out.res == "pong",
        tostring(out.err))
    end
  end)

  case("R12 " .. method .. " in the turn of the exit reaches the successor on_exit set", function()
    local live = spawn(nil)
    wait_heard(live)
    for i = 1, 2 do
      local tag = ("R12 %s, successor, trial %d"):format(method, i)
      local _, out, attempt = window_hit("successor", method, live)
      in_window(tag, out, attempt)
      H.wait(3000, function() return out.done == true end)
      chk(tag .. ": the call gets pong from the successor",
        out.done == true and out.err == nil and out.res == "pong", tostring(out.err))
    end
  end)

  case("R12 " .. method .. " in the turn of the exit fails once when nothing recovers", function()
    local c, out, attempt = window_hit("none", method, nil)
    in_window("R12 " .. method .. ", none", out, attempt)
    H.wait(3000, function() return out.done == true end)
    chk("R12 " .. method .. ", none: the call fails with the not-running message",
      out.err == "backend not running - :JupynvimConnect first", tostring(out.err))
    chk("R12 " .. method .. ", none: nothing is left in waiting", #c.waiting == 0)
  end)
end

-- ── R13: call_now skips only the queue of the redirect ──────────────────────
-- It still rewrites a restored session's old id and still fails a failed
-- session at once; only the wait for the restore (and for the kernel) is
-- skipped. R6 covers the held session that call_now passes.
case("R13 call_now rewrites the old id and honors a failed restore", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R13", c, { "hold", "restored", "restore_failed", "call_now" }) then return end
  local sid, why = open_session(c, "r13")
  chk("R13 open returns a session", sid ~= nil, why)
  if not sid then return end
  c:hold("OLD", true)
  c:restored("OLD", sid)   -- kernel-class calls still wait for kernel_ready
  RPC.reset_stats()
  local snap, snap_cb = recorder()
  c:call_now("snapshot", { session_id = "OLD" }, snap_cb)
  H.wait(3000, function() return snap.done end)
  chk("R13 call_now with the old id reaches the restored session",
    snap.done and snap.err == nil and type(snap.res) == "table", tostring(snap.err))
  local cmp, cmp_cb = recorder()
  c:call_now("complete", { session_id = "OLD", code = "x", cursor_pos = 1 }, cmp_cb)
  H.wait(3000, function() return cmp.done end)
  chk("R13 call_now sends a kernel-class call at once (the backend answers 'kernel not started')",
    cmp.done and type(cmp.err) == "string" and cmp.err:find("kernel not started", 1, true) ~= nil,
    tostring(cmp.err))

  RPC.reset_stats()
  c:restore_failed("X", "msgX")
  local f, f_cb = recorder()
  c:call_now("ping", { session_id = "X" }, f_cb)
  H.wait(3000, function() return f.done end)
  chk("R13 call_now on a failed session fails with its message", f.done and f.err == "msgX", tostring(f.err))
  chk("R13 the failed call_now is not sent", nsent("ping") == 0, "sent " .. nsent("ping"))
end)

-- ── R14: a session held twice ──────────────────────────────────────────────
-- :JupynvimRecover on a client whose restore is in flight holds the session
-- again. The calls already queued under the first hold follow it, and every
-- earlier id of the session still reaches the newest restore.
case("R14 a second hold keeps the queued calls", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R14", c, { "hold", "restored", "kernel_ready" }) then return end
  local sid, why = open_session(c, "r14")
  chk("R14 open returns a session", sid ~= nil, why)
  if not sid then return end
  c:hold("A", false)
  local q, q_cb = recorder()
  c:call("snapshot", { session_id = "A" }, q_cb)
  c:hold("A", true)
  H.wait(300)
  chk("R14 the queued call is neither answered nor failed by the second hold", not q.done,
    "err " .. tostring(q.err))
  chk("R14 it is still queued once", queued_count(c) == 1, "queued " .. queued_count(c))
  local k, k_cb = recorder()
  c:call("complete", { session_id = "A", code = "x", cursor_pos = 1 }, k_cb)
  c:restored("A", sid)
  H.wait(3000, function() return q.done end)
  chk("R14 restored: the queued snapshot is answered with the session's snapshot",
    q.done and q.err == nil and type(q.res) == "table", tostring(q.err))
  H.wait(300)
  chk("R14 the second hold's kernel flag applies: the kernel call waits", not k.done)
  c:kernel_ready(sid)
  H.wait(3000, function() return k.done end)
  chk("R14 kernel_ready sends it", k.done and type(k.err) == "string"
    and k.err:find("kernel not started", 1, true) ~= nil, tostring(k.err))
end)

case("R14 every earlier id of a session reaches the newest restore", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R14", c, { "hold", "restored" }) then return end
  local sid, why = open_session(c, "r14b")
  if not sid then chk("R14 open returns a session", false, why); return end
  c:hold("C", false)
  c:restored("C", "D")
  c:hold("D", false)
  c:restored("D", sid)
  for _, old in ipairs({ "C", "D", sid }) do
    local r, r_cb = recorder()
    c:call("snapshot", { session_id = old }, r_cb)
    H.wait(3000, function() return r.done end)
    chk(("R14 a call with the id %s reaches the newest session"):format(old == sid and "(current)" or old),
      r.done and r.err == nil and type(r.res) == "table", tostring(r.err))
  end
end)

-- ── R15: held calls dropped silently ───────────────────────────────────────
-- Neovim is quitting: nothing is restored, and a callback that fires while the
-- editor exits would only print a message. drop_held discards the queued
-- calls with no callback, and a client that dies during an exit does that.
case("R15 drop_held discards the held calls without a callback", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R15", c, { "hold", "drop_held" }) then return end
  RPC.reset_stats()
  c:hold("H", false)
  local a, a_cb = recorder()
  c:call("ping", { session_id = "H" }, a_cb)
  chk("R15 the call is held", queued_count(c) == 1, "queued " .. queued_count(c))
  c:drop_held()
  H.wait(300)
  chk("R15 drop_held: the queue is empty and the callback never ran", queued_count(c) == 0 and not a.done)
  chk("R15 the dropped call was not sent", nsent("ping") == 0, "sent " .. nsent("ping"))
end)

case("R15 a client that dies while Neovim exits drops its held calls", function()
  local live = spawn(nil)
  wait_heard(live)
  local rec = spawn_with(function(dead) dead:set_successor(live) end)
  local d = rec.client
  wait_heard(d)
  if not have("R15", d, { "hold", "drop_held" }) then return end
  d:hold("H", false)
  local a, a_cb = recorder()
  d:call("ping", { session_id = "H" }, a_cb)
  -- v:exiting is read-only: stand in for it while the exit is handled.
  local real_v = vim.v
  vim.v = setmetatable({ exiting = 0 }, { __index = function(_, k) return real_v[k] end })
  local ok, err = pcall(function()
    d.handle:kill("sigkill")
    wait_exit(rec)
    H.wait(500)
  end)
  vim.v = real_v
  chk("R15 the exit was handled", ok and rec.calls == 1, tostring(err))
  chk("R15 the held call got no callback during the exit", not a.done,
    "err " .. tostring(a.err) .. " res " .. tostring(a.res))
  chk("R15 the dead client keeps no queued call", queued_count(d) == 0, "queued " .. queued_count(d))
end)

-- ── R16: a dead client applies its own session mapping ─────────────────────
-- Two crashes deep, a stale reference to the first client carries the first
-- session id. Each dead client on the way knows how its restore renamed the
-- session and rewrites the id before it forwards, so the newest backend gets
-- the id it holds the session under.
local function spawn_dead()
  local c = spawn(nil)
  wait_heard(c)
  c.handle:kill("sigkill")
  H.wait(5000, function() return c.dead == true end)
  return c
end

case("R16 a stale call crosses two dead clients and reaches the newest session", function()
  local live = spawn(nil)
  wait_heard(live)
  local sid, why = open_session(live, "r16")
  chk("R16 open returns a session", sid ~= nil, why)
  if not sid then return end
  local d0, d1, d2 = spawn_dead(), spawn_dead(), spawn_dead()
  if not have("R16", d1, { "hold", "restored", "set_successor" }) then return end
  d0:set_successor(d1)
  d1:hold("S0", false)
  d1:restored("S0", "S1")       -- the first restore renamed S0 to S1
  d1:set_successor(d2)
  d2:hold("S1", false)
  d2:restored("S1", sid)        -- the second renamed S1 to the live session's id
  d2:set_successor(live)
  for _, case_sid in ipairs({ "S0", "S1", sid }) do
    local r, r_cb = recorder()
    d0:call("snapshot", { session_id = case_sid }, r_cb)
    H.wait(3000, function() return r.done end)
    chk(("R16 a call on the first dead client with %s reaches the live session"):format(
      case_sid == sid and "the current id" or case_sid),
      r.done and r.err == nil and type(r.res) == "table", tostring(r.err))
  end
  local n, n_cb = recorder()
  d0:call("ping", {}, n_cb)
  H.wait(3000, function() return n.done end)
  chk("R16 a call without a session id still forwards: pong", n.done and n.res == "pong", tostring(n.err))
end)

case("R16 a dead client that held a session twice maps every earlier id", function()
  local live = spawn(nil)
  wait_heard(live)
  local sid, why = open_session(live, "r16b")
  if not sid then chk("R16 open returns a session", false, why); return end
  local d = spawn_dead()
  if not have("R16", d, { "hold", "restored", "set_successor" }) then return end
  d:hold("C", false)
  d:restored("C", "D")
  d:hold("D", false)
  d:restored("D", sid)
  d:set_successor(live)
  for _, old in ipairs({ "C", "D" }) do
    local r, r_cb = recorder()
    d:call("snapshot", { session_id = old }, r_cb)
    H.wait(3000, function() return r.done end)
    chk(("R16 a call with %s on the dead client reaches the live session"):format(old),
      r.done and r.err == nil and type(r.res) == "table", tostring(r.err))
  end
end)

-- A restore that failed on the dead client does not stop a later restore of the
-- same session id on another client: the stale call follows the successor and
-- meets the later restore's mapping.
case("R17 a dead client's failed restore does not stop a later restore of the same session", function()
  local live = spawn(nil)
  wait_heard(live)
  local sid, why = open_session(live, "r17")
  chk("R17 open returns a session", sid ~= nil, why)
  if not sid then return end
  local d = spawn_dead()
  if not have("R17", d, { "hold", "restore_failed", "set_successor" }) then return end
  d:hold("S0", false)
  d:restore_failed("S0", "refused by the spec")
  live:hold("S0", false)
  live:restored("S0", sid)
  d:set_successor(live)
  local r, r_cb = recorder()
  d:call("snapshot", { session_id = "S0" }, r_cb)
  H.wait(3000, function() return r.done end)
  chk("R17 the stale call reaches the session the later restore made",
    r.done and r.err == nil and type(r.res) == "table", tostring(r.err))
end)

-- ── R18: the stderr tail and when an exit is handled ───────────────────────
-- A backend that never answered did not start, and the reason is on its
-- stderr (srun's "Invalid job id specified"). Its exit is handled once that
-- is read: at stderr EOF, at most RPC.STDERR_GRACE_MS after the process exit
-- (a background job that inherited the pipe holds EOF back). Until then its
-- job stays set and a call waits for the handling instead of failing. A
-- backend that answered is handled in the turn after its exit, with no timer.
local function spawn_sh(script, on_exit)
  local c = RPC.spawn({ cmd = { "/bin/sh", "-c", script }, on_exit = on_exit })
  spawned[#spawned + 1] = c
  return c
end

-- Runs fn with RPC.STDERR_GRACE_MS set to ms and puts the value back.
local function with_grace(ms, fn)
  local was = RPC.STDERR_GRACE_MS
  RPC.STDERR_GRACE_MS = ms
  local ok, err = pcall(fn)
  RPC.STDERR_GRACE_MS = was
  if not ok then error(err, 0) end
end

-- A /bin/sh backend whose on_exit is recorded: rec.calls, rec.at (hrtime of
-- the last call) and rec.tail (c.stderr_tail as on_exit saw it).
local function sh_recorded(script, extra)
  local rec = { calls = 0 }
  rec.client = spawn_sh(script, function()
    rec.calls = rec.calls + 1
    rec.at = vim.uv.hrtime()
    rec.tail = rec.client.stderr_tail
    if extra then extra(rec.client, rec) end
  end)
  return rec
end

local function after_exit_ms(rec)
  local t = rec.client.exit and rec.client.exit.t_ns
  if type(t) ~= "number" or not rec.at then return nil end
  return (rec.at - t) / 1e6
end

case("R18 a: the stderr tail is the last non-empty line", function()
  local rec = sh_recorded([[echo first >&2; echo "last line  " >&2; exit 3]])
  wait_exit(rec)
  chk("R18 a: the tail is the last line, trailing white space cut", rec.tail == "last line", vim.inspect(rec.tail))
  chk("R18 a: the tail stays on the client", rec.client.stderr_tail == "last line", vim.inspect(rec.client.stderr_tail))

  -- a line split over two reads is one line, and blank lines after it are not the last
  local split = sh_recorded([[printf 'par' >&2; sleep 0.15; printf 'tial\n  \n\n\t\n' >&2; exit 3]])
  wait_exit(split)
  chk("R18 a: a line read in two parts is one line; blank lines after it do not count",
    split.tail == "partial", vim.inspect(split.tail))

  -- an unfinished last line counts as the last line
  local open = sh_recorded([[echo done >&2; printf 'no newline' >&2; exit 3]])
  wait_exit(open)
  chk("R18 a: a last line with no newline counts", open.tail == "no newline", vim.inspect(open.tail))

  -- the cap is 400 bytes, cut between characters
  local long = sh_recorded("echo " .. ("x"):rep(1000) .. " >&2; exit 3")
  wait_exit(long)
  chk("R18 a: a long line is cut at 400 bytes", long.tail == ("x"):rep(400), tostring(long.tail and #long.tail))
  local wide = sh_recorded("echo " .. ("\xe3\x81\x82"):rep(200) .. " >&2; exit 3")
  wait_exit(wide)
  chk("R18 a: a long line of 3-byte characters is cut between characters",
    wide.tail == ("\xe3\x81\x82"):rep(133), tostring(wide.tail and #wide.tail))
  -- the same line read in two parts, the first already past the cap and ending
  -- inside a character: the tail is still the line's own first 133 characters,
  -- never a cut byte and never the line's start joined to a later part
  local split_wide = sh_recorded("printf '" .. ("\xe3\x81\x82"):rep(134) .. "' >&2; sleep 0.15; printf 'ZZ" ..
    ("\xe3\x81\x82"):rep(200) .. "\\n' >&2; exit 3")
  wait_exit(split_wide)
  chk("R18 a: a long line of 3-byte characters read in two parts is cut between characters",
    split_wide.tail == ("\xe3\x81\x82"):rep(133),
    split_wide.tail and ("%d bytes, last byte 0x%02x, ends %s"):format(#split_wide.tail, split_wide.tail:byte(-1),
      vim.inspect(split_wide.tail:sub(-4))) or "nil")
  -- a line that goes on after the cap does not hide the next line
  local after_long = sh_recorded("printf '" .. ("x"):rep(450) .. "' >&2; sleep 0.15; printf 'yy\\nnext\\n' >&2; exit 3")
  wait_exit(after_long)
  chk("R18 a: the line after a long one split over reads is the last line", after_long.tail == "next",
    vim.inspect(after_long.tail))

  local quiet = sh_recorded("exit 3")
  wait_exit(quiet)
  chk("R18 a: a backend that wrote nothing has no tail", quiet.tail == nil, vim.inspect(quiet.tail))
end)

case("R18 b: a background job that holds stderr open delays the exit by the grace only", function()
  local rec = sh_recorded("sleep 2 & exit 3")
  wait_exit(rec, 5000)
  H.wait(400)    -- anything that would run on_exit again has by now
  local ms = after_exit_ms(rec)
  io.write(("  .. P16 never answered, stderr held open: on_exit %s ms after the process exit (grace %d ms, at most 400 ms)\n"):format(
    ms and ("%.1f"):format(ms) or "?", RPC.STDERR_GRACE_MS or -1))
  chk("R18 b: the default grace is 250 ms", RPC.STDERR_GRACE_MS == 250, tostring(RPC.STDERR_GRACE_MS))
  chk("R18 b: on_exit runs exactly once", rec.calls == 1, tostring(rec.calls))
  chk("R18 b: on_exit runs within 400 ms of the process exit", ms ~= nil and ms <= 400,
    ms and ("%.1f ms"):format(ms) or "no exit.t_ns")
  chk("R18 b: the client lets go of its job at the dispatch", rec.client.job == nil)
end)

case("R18 c: a short background job: stderr EOF dispatches the exit", function()
  local rec = sh_recorded("sleep 0.05 & exit 3")
  wait_exit(rec, 5000)
  H.wait(400)
  local ms = after_exit_ms(rec)
  io.write(("  .. P16 never answered, stderr closed after 50 ms: on_exit %s ms after the process exit (at most 400 ms)\n"):format(
    ms and ("%.1f"):format(ms) or "?"))
  chk("R18 c: on_exit runs exactly once", rec.calls == 1, tostring(rec.calls))
  chk("R18 c: on_exit runs within 400 ms of the process exit", ms ~= nil and ms <= 400,
    ms and ("%.1f ms"):format(ms) or "no exit.t_ns")
  chk("R18 c: stderr was read to the end", rec.client.stderr_eof == true)
end)

case("R18 d: a backend that answered is dispatched in the turn after its exit", function()
  with_grace(5000, function()
    local seen_job
    local rec = sh_recorded("sleep 2 & sleep 0.2; exit 3")
    local c = rec.client
    c.heard = true     -- it spoke msgpack
    H.wait(5000, function()
      if c.dead and seen_job == nil then seen_job = c.job == nil and "nil" or "set" end
      return rec.calls > 0
    end)
    H.wait(300)
    local ms = after_exit_ms(rec)
    io.write(("  .. P16 answered: on_exit %s ms after the process exit, no timer (grace set to 5000 ms, stderr held open)\n"):format(
      ms and ("%.1f"):format(ms) or "?"))
    chk("R18 d: on_exit runs exactly once", rec.calls == 1, tostring(rec.calls))
    chk("R18 d: on_exit runs within 2000 ms of the process exit", ms ~= nil and ms <= 2000,
      ms and ("%.1f ms"):format(ms) or "no exit.t_ns")
    chk("R18 d: job is already nil at the first poll that sees the client dead", seen_job == "nil", tostring(seen_job))
  end)
end)

case("R18 e: a call made during the grace waits for the exit's decision", function()
  with_grace(600, function()
    local got = {}
    local succ = {
      call = function(_, method) got[#got + 1] = method end,
      call_now = function(_, method) got[#got + 1] = method end,
    }
    local job_at_dead, calls_at_dead
    local rec = sh_recorded("sleep 2 & exit 3", function(c) c:set_successor(succ) end)
    local c = rec.client
    H.wait(5000, function()
      if c.dead and job_at_dead == nil then
        job_at_dead = c.job ~= nil and "set" or "nil"
        calls_at_dead = rec.calls
      end
      return job_at_dead ~= nil
    end)
    chk("R18 e: job stays set at the first poll that sees the client dead", job_at_dead == "set", tostring(job_at_dead))
    chk("R18 e: on_exit has not run yet at that poll", calls_at_dead == 0, tostring(calls_at_dead))
    local r, r_cb = recorder()
    c:call("ping", {}, r_cb)
    H.wait(150)
    chk("R18 e: the call waits (no reply, no on_exit yet)", not r.done and rec.calls == 0,
      ("done %s err %s calls %d"):format(tostring(r.done), tostring(r.err), rec.calls))
    wait_exit(rec, 5000)
    H.wait(300)
    chk("R18 e: on_exit ran once", rec.calls == 1, tostring(rec.calls))
    chk("R18 e: the call reached the successor on_exit set", #got == 1 and got[1] == "ping", vim.inspect(got))
    chk("R18 e: the call never got 'backend not running'", not r.done or tostring(r.err):find("not running", 1, true) == nil,
      tostring(r.err))
    chk("R18 e: job is nil after the dispatch", c.job == nil)
    -- after the dispatch a call is decided as for any dead client
    local late, late_cb = recorder()
    c:call("ping", {}, late_cb)
    H.wait(300)
    chk("R18 e: a call after the dispatch reaches the successor too", #got == 2, vim.inspect(got))
    chk("R18 e: the queue of waiting calls is gone", c.exit_queue == nil)
  end)
end)

case("R18 f: a call made during the grace with no successor fails once the exit is decided", function()
  with_grace(300, function()
    local rec = sh_recorded("sleep 2 & exit 3")
    local c = rec.client
    H.wait(5000, function() return c.dead == true end)
    local r, r_cb = recorder()
    c:call("ping", {}, r_cb)
    H.wait(100)
    local early = r.done
    H.wait(3000, function() return r.done end)
    chk("R18 f: the call has not failed 100 ms in, while the exit is held back", not early, tostring(r.err))
    chk("R18 f: it fails with 'backend not running' after on_exit", r.done and tostring(r.err):find("not running", 1, true) ~= nil,
      tostring(r.err))
    chk("R18 f: on_exit ran once", rec.calls == 1, tostring(rec.calls))
  end)
end)

case("R18 g: the exit is handled once however many times the dispatch is asked", function()
  local rec = sh_recorded("sleep 2 & exit 3")
  wait_exit(rec, 5000)
  local c = rec.client
  chk("R18 g: the client offers the dispatch", type(c._exit_go) == "function", type(c._exit_go))
  if type(c._exit_go) ~= "function" then return end
  c._exit_go()
  c._exit_go()
  H.wait(400)
  chk("R18 g: on_exit still ran once", rec.calls == 1, tostring(rec.calls))
end)

-- on_exit can say what every call on the dead client fails with when nothing
-- takes it over (client.not_running_text): a backend that did not start names
-- the way back (recover.lua). A call made while the exit is held back, and one
-- made after it, both fail with that text, not with rpc.lua's own line.
case("R18 h: a dead client's own not-running text", function()
  with_grace(300, function()
    local rec = sh_recorded("sleep 2 & exit 3", function(c) c.not_running_text = "R18 h: the way back" end)
    local c = rec.client
    H.wait(5000, function() return c.dead == true end)
    local held, held_cb = recorder()
    c:call("ping", {}, held_cb)
    wait_exit(rec, 5000)
    H.wait(3000, function() return held.done end)
    chk("R18 h: a call made while the exit was held fails with the client's text", held.err == "R18 h: the way back",
      tostring(held.err))
    local late, late_cb = recorder()
    c:call("ping", {}, late_cb)
    H.wait(3000, function() return late.done end)
    chk("R18 h: a call after the exit fails with it too", late.err == "R18 h: the way back", tostring(late.err))
    local now, now_cb = recorder()
    c:call_now("ping", {}, now_cb)
    H.wait(3000, function() return now.done end)
    chk("R18 h: and a call_now", now.err == "R18 h: the way back", tostring(now.err))
  end)
  -- without it the line stays rpc.lua's own
  local plain = sh_recorded("exit 3")
  wait_exit(plain, 5000)
  local r, r_cb = recorder()
  plain.client:call("ping", {}, r_cb)
  H.wait(3000, function() return r.done end)
  chk("R18 h: a client without one keeps 'backend not running'", tostring(r.err):find("backend not running", 1, true) ~= nil,
    tostring(r.err))
end)


-- ── R20, R21: a widget message goes to the kernel, like an execute ──────────
local function widget_params(sid)
  return { session_id = sid, model_id = "m", state = { value = 1 }, buffer_paths = {}, buffers = {} }
end
local function widget_custom_params(sid)
  return { session_id = sid, model_id = "m", content = { event = "click" }, buffers = {} }
end

case("R20 a widget message in flight at an exit fails and is not sent again", function()
  local new = spawn(nil)
  wait_heard(new)
  local sid, why
  -- what the exit handler does with the pending calls: a true goes to the new
  -- backend, a string fails the call
  local rec = spawn_recorded(function(pending)
    local disp = J._dispositions(pending, { [sid] = true }, "SIGKILL")
    for id, d in pairs(disp) do
      if d == true then new:call(pending[id].method, pending[id].params, pending[id].cb) end
    end
    return disp
  end)
  local c = rec.client
  wait_heard(c)
  sid, why = open_session(c, "r20")
  chk("R20 open returns a session", sid ~= nil, why)
  if not sid then return end
  RPC.reset_stats()
  -- stopped first, so neither call is answered before the kill (stopped whole: on Linux the thread a request wakes
  -- runs on until the kill's thread stops the others)
  chk("R20 the backend is stopped", H.sigstop(c.pid))
  local u, u_cb = recorder()
  local k, k_cb = recorder()
  c:call("widget_update", widget_params(sid), u_cb)
  c:call("widget_custom", widget_custom_params(sid), k_cb)
  c.handle:kill("sigkill")
  wait_exit(rec)
  H.wait(3000, function() return u.done and k.done end)
  local lost = J._notice_text.kernel_lost:format("SIGKILL")
  chk("R20 widget_update fails with the lost-kernel line", u.done and u.err == lost, tostring(u.err))
  chk("R20 widget_custom fails with the lost-kernel line", k.done and k.err == lost, tostring(k.err))
  H.wait(300)
  chk("R20 neither is sent a second time", nsent("widget_update") == 1 and nsent("widget_custom") == 1,
    ("update %d custom %d"):format(nsent("widget_update"), nsent("widget_custom")))
end)

case("R21 a widget message made during a restore waits for kernel_ready", function()
  local c = spawn(nil)
  wait_heard(c)
  local sid, why = open_session(c, "r21")
  chk("R21 open returns a session", sid ~= nil, why)
  if not sid then return end
  RPC.reset_stats()
  c:hold("WOLD", true)
  local u, u_cb = recorder()
  local k, k_cb = recorder()
  c:call("widget_update", widget_params("WOLD"), u_cb)
  c:call("widget_custom", widget_custom_params("WOLD"), k_cb)
  H.wait(300)
  chk("R21 nothing is sent while held", nsent("widget_update") == 0 and nsent("widget_custom") == 0)
  c:restored("WOLD", sid)
  H.wait(300)
  chk("R21 restored: both still wait for the kernel",
    not u.done and not k.done and nsent("widget_update") == 0 and nsent("widget_custom") == 0,
    ("update %d custom %d"):format(nsent("widget_update"), nsent("widget_custom")))
  c:kernel_ready(sid)
  H.wait(3000, function() return u.done and k.done end)
  chk("R21 kernel_ready: each is sent once and answered",
    u.done and k.done and nsent("widget_update") == 1 and nsent("widget_custom") == 1,
    ("update %d custom %d, %s, %s"):format(nsent("widget_update"), nsent("widget_custom"),
      tostring(u.err), tostring(k.err)))
end)

-- A stop that went ahead of the restart's kernel start would find nothing and
-- the kernel would come up after it: a stop made while a hold waits for its
-- kernel is a kernel call, queued behind the start (and in the order it was
-- made) until kernel_ready.
case("R21b a stop made while a hold waits for its kernel stays queued until kernel_ready", function()
  local c = spawn(nil)
  wait_heard(c)
  local sid, why = open_session(c, "r21b")
  chk("R21b open returns a session", sid ~= nil, why)
  if not sid then return end
  RPC.reset_stats()
  c:hold("SOLD", true)
  local s, s_cb = recorder()
  c:call("stop_kernel", { session_id = "SOLD" }, s_cb)
  H.wait(300)
  chk("R21b held: the stop is not sent", nsent("stop_kernel") == 0 and not s.done, tostring(nsent("stop_kernel")))
  c:restored("SOLD", sid)
  H.wait(300)
  chk("R21b restored: the stop still waits for the kernel",
    not s.done and nsent("stop_kernel") == 0, ("sent %d, done %s"):format(nsent("stop_kernel"), tostring(s.done)))
  c:kernel_ready(sid)
  H.wait(3000, function() return s.done end)
  chk("R21b kernel_ready: the stop is sent once and answered", s.done and nsent("stop_kernel") == 1,
    ("sent %d, done %s, %s"):format(nsent("stop_kernel"), tostring(s.done), tostring(s.err)))
  -- a hold with no kernel to wait for does not hold a stop past the restore
  c:hold("SOLD2", false)
  local s2, s2_cb = recorder()
  c:call("stop_kernel", { session_id = "SOLD2" }, s2_cb)
  c:restored("SOLD2", sid)
  H.wait(3000, function() return s2.done end)
  chk("R21b a hold with no kernel releases the stop at the restore", s2.done and nsent("stop_kernel") == 2,
    ("sent %d, done %s"):format(nsent("stop_kernel"), tostring(s2.done)))
end)

-- A user's stop and start made while a hold waits for its kernel keep the
-- order they were made in: the start waits behind the stop, so it never goes
-- out ahead of it (the backend runs the two in tasks of their own, and a stop
-- sent last would stop the kernel the user asked for). The restart's own
-- start goes out through call_now, past the hold it releases. The starts are
-- answered here, not written, so no kernel starts.
case("R21c a start made after a held stop is not sent ahead of it", function()
  local c = spawn(nil)
  wait_heard(c)
  local sid, why = open_session(c, "r21c")
  chk("R21c open returns a session", sid ~= nil, why)
  if not sid then return end
  local written = {}
  local send0 = c._send
  c._send = function(self, method, params, cb)
    written[#written + 1] = method
    if method == "start_kernel" then
      return vim.schedule(function() cb(nil, { kernel_name = "python3" }) end)
    end
    return send0(self, method, params, cb)
  end
  c:hold("COLD", true)
  c:restored("COLD", sid)
  local own, own_cb = recorder()
  c:call_now("start_kernel", { session_id = "COLD" }, own_cb)
  chk("R21c the restart's own start (call_now) goes out at once", table.concat(written, " ") == "start_kernel",
    table.concat(written, " "))
  local s, s_cb = recorder()
  local u, u_cb = recorder()
  c:call("stop_kernel", { session_id = "COLD" }, s_cb)
  c:call("start_kernel", { session_id = "COLD" }, u_cb)
  H.wait(300)
  chk("R21c the user's stop and start wait for the kernel",
    #written == 1 and not s.done and not u.done, table.concat(written, " "))
  c:kernel_ready(sid)
  H.wait(3000, function() return s.done and u.done end)
  chk("R21c kernel_ready: the stop goes out first, then the start",
    table.concat(written, " ") == "start_kernel stop_kernel start_kernel" and own.done and s.done and u.done,
    table.concat(written, " ") .. " / " .. tostring(s.err))
  c._send = nil
end)

-- A held call made after a held kernel stop, start or restart is written only
-- once that call has been answered: the backend runs each of the three in a
-- task of its own, so an execute written right behind a stop could reach the
-- kernel being stopped, and that run never ended. The kernel calls made while
-- the answer is out wait behind the held ones; a call that is no kernel call
-- (a save) does not wait. What the answer's callback sends at once (the
-- editor's setup after a start goes out with call_now) goes ahead of the held
-- calls, and an error in that callback still lets them go and reaches the
-- caller. The three are answered here, not written.
case("R21d a held call after a held kernel stop, start or restart waits for its answer", function()
  local c = spawn(nil)
  wait_heard(c)
  local sid, why = open_session(c, "r21d")
  chk("R21d open returns a session", sid ~= nil, why)
  if not sid then return end
  local _, snap = c:call_sync("snapshot", { session_id = sid }, 5000)
  local cell = snap.cells[1].id
  local life = { stop_kernel = true, start_kernel = true, restart_kernel = true }
  local wire, answer = {}, {}
  local send0 = c._send
  c._send = function(self, method, params, cb)
    if method ~= "lsp_send" then wire[#wire + 1] = method end
    if life[method] then
      answer[method] = function(e, r)
        wire[#wire + 1] = "answer " .. method
        return cb(e, r)
      end
      return
    end
    return send0(self, method, params, cb)
  end
  local function got() return table.concat(wire, " ") end
  for _, m in ipairs({ "stop_kernel", "start_kernel", "restart_kernel" }) do
    local old = "D-" .. m
    wire, answer = {}, {}
    c:hold(old, true)
    c:restored(old, sid)
    local l = { done = false }
    c:call(m, { session_id = old }, function(err)
      l.done, l.err = true, err
      c:call_now("execute_silent", { session_id = sid, code = "1" }, function() end)
    end)
    local e, e_cb = recorder()
    c:call("execute", { session_id = old, cell_id = cell }, e_cb)
    c:kernel_ready(sid)
    H.wait(300)
    chk("R21d " .. m .. ": the held execute is not written before the answer", got() == m, got())
    local e2, e2_cb = recorder()
    local s2, s2_cb = recorder()
    c:call("execute", { session_id = sid, cell_id = cell }, e2_cb)
    c:call("save", { session_id = sid }, s2_cb)
    H.wait(3000, function() return s2.done end)
    chk("R21d " .. m .. ": a run made meanwhile waits, a save does not",
      got() == m .. " save" and s2.done and s2.err == nil and not e.done and not e2.done,
      got() .. " / " .. tostring(s2.err))
    if answer[m] then answer[m](nil, { ok = true }) end
    H.wait(3000, function() return e.done and e2.done end)
    chk("R21d " .. m .. ": after the answer its callback's call, then the runs in the order made",
      got() == m .. " save answer " .. m .. " execute_silent execute execute" and l.done and e.done and e2.done,
      got())
  end
  -- an error in the answer's callback
  wire, answer = {}, {}
  c:hold("D-err", true)
  c:restored("D-err", sid)
  c:call("stop_kernel", { session_id = "D-err" }, function() error("the stop's callback failed") end)
  local e3, e3_cb = recorder()
  c:call("execute", { session_id = "D-err", cell_id = cell }, e3_cb)
  c:kernel_ready(sid)
  H.wait(300)
  local ok, err = true, nil
  if answer.stop_kernel then ok, err = pcall(answer.stop_kernel, nil, { ok = true }) end
  H.wait(3000, function() return e3.done end)
  chk("R21d an error in the answer's callback reaches its caller",
    not ok and tostring(err):find("the stop's callback failed", 1, true) ~= nil, tostring(err))
  chk("R21d and the held run still goes out", got() == "stop_kernel answer stop_kernel execute" and e3.done, got())
  c._send = nil
end)

-- ── R19: a backend this editor stops says nothing ───────────────────────────
-- The editor's own backend (J._ensure_client, with no notebook open), stopped
-- by the editor (client:stop(), which marks it as stopping), ends with no
-- message: the exit handler returns at its `stopping` test, so neither the
-- "exited" warning nor any other message reaches the user. The Lua log still
-- records the exit, which is where a stop is read afterwards.
case("R19 a backend this editor stops says nothing", function()
  local logpath = require("jupynvim.log").path()
  local function log_size()
    local st = vim.uv.fs_stat(logpath)
    return st and st.size or 0
  end
  local mark = log_size()
  local notes, restore = H.capture_notify()
  local ok, err = pcall(function()
    local c = J._ensure_client()
    local heard = H.wait(5000, function() return c.heard == true end)
    chk("R19 the editor's backend answered", heard)
    if not heard then
      pcall(function() c.handle:kill("sigkill") end)
      H.wait(2000, function() return c.dead == true end)
      return
    end
    c:stop()
    local dead = H.wait(5000, function() return c.dead == true end)
    if not dead then pcall(function() c.handle:kill("sigkill") end) end
    chk("R19 the stopped backend exited", dead and c.stopping == true,
      ("dead=%s stopping=%s"):format(tostring(dead), tostring(c.stopping)))
    H.wait(300)
  end)
  restore()
  if not ok then error(err, 0) end
  local said, loud = {}, {}
  for _, n in ipairs(notes) do
    said[#said + 1] = n.msg
    if n.level == vim.log.levels.WARN or n.level == vim.log.levels.ERROR then loud[#loud + 1] = n.msg end
  end
  local joined = table.concat(said, " | ")
  chk("R19 no message names the exit", joined:find("exited", 1, true) == nil, joined)
  chk("R19 no WARN or ERROR", #loud == 0, table.concat(loud, " | "))
  local f = io.open(logpath, "rb")
  local text = ""
  if f then
    f:seek("set", mark)
    text = f:read("*a") or ""
    f:close()
  end
  chk("R19 the Lua log has the exit line", text:find("jupynvim-core (local) exited", 1, true) ~= nil,
    "log gained " .. #text .. " bytes")
end)

-- ── R22: a stop has one cause ───────────────────────────────────────────────
-- Client:stop() sends SIGTERM and nothing else. Closing stdin as well gave the
-- backend two reasons to end at once, and it took whichever its select! looked
-- at first: with the backend paused across the stop, both were ready when it
-- ran again, and the exit read code=0 in about one round in ten instead of
-- SIGTERM. The signal alone ends it; its exit names the signal every time, and
-- comes at once (P20).
case("R22 a stop names SIGTERM with the backend paused across it", function()
  local reasons, worst = {}, 0
  for _ = 1, 60 do
    local s = spawn_recorded()
    local c = s.client
    wait_heard(c)
    local t0 = vim.uv.hrtime()
    vim.uv.kill(c.pid, "sigstop")
    c:stop()
    vim.uv.kill(c.pid, "sigcont")
    wait_exit(s)
    worst = math.max(worst, (vim.uv.hrtime() - t0) / 1e6)
    local r = tostring(c.exit and c.exit.reason)
    reasons[r] = (reasons[r] or 0) + 1
  end
  chk("R22 every stop names SIGTERM", reasons.SIGTERM == 60, vim.inspect(reasons))
  chk("R22 every exit comes within 1000 ms of the stop", worst <= 1000, ("%.1f ms"):format(worst))
  io.write(("  .. P20 the slowest of 60 stops exited %.1f ms after the stop\n"):format(worst))
end)

-- ── R23: held calls are answered in the order they were made ────────────────
-- The calls held for a restore go out back to back when it is done, and the
-- backend answers each request in its own task. Its session's line takes them
-- in the order they arrive, so the callbacks run 1 to 8 and the last source
-- is the one that stays.
case("R23 held calls are answered in the order they were made", function()
  local c = spawn(function() end)
  wait_heard(c)
  local bad, seen = 0, {}
  for round = 1, 20 do
    local sid = open_session(c, "r23-" .. round)
    local _, snap = c:call_sync("snapshot", { session_id = sid }, 5000)
    local cell = snap.cells[1].id
    c:hold(sid, false)
    local got = {}
    for i = 1, 8 do
      c:call("update_cell_source", { session_id = sid, cell_id = cell, source = "held " .. i },
        function() got[#got + 1] = i end)
    end
    c:restored(sid, sid)
    vim.wait(5000, function() return #got == 8 end, 1)
    local order = table.concat(got, " ")
    if order ~= "1 2 3 4 5 6 7 8" then bad = bad + 1; seen[#seen + 1] = order end
    local _, after = c:call_sync("snapshot", { session_id = sid }, 5000)
    if after.cells[1].source ~= "held 8" then bad = bad + 1; seen[#seen + 1] = "source " .. tostring(after.cells[1].source) end
  end
  chk("R23 in order in every round, the last source stays", bad == 0, ("%d bad: %s"):format(bad, table.concat(seen, " | ")))
end)

-- ── R24: the line a remote session's wrapper prints about how the last one ended
-- The wrapper of a remote backend (connect.lua) prints `jupynvim-prev-exit:
-- <state> <arg>` on stderr when it finds the record of a session that did not
-- end by itself. That line is the editor's, not the backend's: it is never the
-- reason an exit shows (client.stderr_tail), and client.on_prev_exit gets it
-- once, also when a login banner came before it, when it arrives in pieces
-- and when it is the last line.
local function prev_recorded(script)
  local rec = { calls = 0, prev = {} }
  rec.client = spawn_sh(script, function()
    rec.calls = rec.calls + 1
    rec.tail = rec.client.stderr_tail
  end)
  rec.client.on_prev_exit = function(state, arg) rec.prev[#rec.prev + 1] = { state, arg } end
  wait_exit(rec)
  H.wait(300)    -- the scheduled call of on_prev_exit
  return rec
end

local function prev_is(rec, state, arg)
  return #rec.prev == 1 and rec.prev[1][1] == state and rec.prev[1][2] == arg
end

case("R24 a prev-exit line is not a stderr reason", function()
  local first = prev_recorded([[echo "jupynvim-prev-exit: killed 77" >&2; echo "real reason" >&2; exit 1]])
  chk("R24 the reason is the line after it", first.tail == "real reason", vim.inspect(first.tail))
  chk("R24 on_prev_exit gets killed and 77 once", prev_is(first, "killed", "77"), vim.inspect(first.prev))
  chk("R24 the tail on the client is the reason too", first.client.stderr_tail == "real reason",
    vim.inspect(first.client.stderr_tail))

  -- the line split over two reads, at every kind of place: inside the marker,
  -- right after it, inside the state, before the newline
  for i, cut in ipairs({ "jupynvim-pre", "jupynvim-prev-exit: ", "jupynvim-prev-exit: kil", "jupynvim-prev-exit: killed 77" }) do
    local rest = ("jupynvim-prev-exit: killed 77"):sub(#cut + 1)
    local split = prev_recorded(("echo 'real reason' >&2; printf '%s' >&2; sleep 0.15; printf '%s\\n' >&2; echo 'later' >&2; exit 1")
      :format(cut, rest))
    chk("R24 split " .. i .. ": a line read in two parts is one prev-exit line", prev_is(split, "killed", "77"),
      vim.inspect(split.prev))
    chk("R24 split " .. i .. ": the tail is the line after it, never a part of it", split.tail == "later",
      vim.inspect(split.tail))
    local alone = prev_recorded(("echo 'real reason' >&2; printf '%s' >&2; sleep 0.15; printf '%s\\n' >&2; exit 1")
      :format(cut, rest))
    chk("R24 split " .. i .. ": as the last line the tail stays the reason before it", alone.tail == "real reason",
      vim.inspect(alone.tail))
  end

  -- as the last line, and with the states the wrapper prints
  local last = prev_recorded([[echo "real reason" >&2; echo "jupynvim-prev-exit: oom 5" >&2; exit 1]])
  chk("R24 as the last line it leaves the reason before it", last.tail == "real reason" and prev_is(last, "oom", "5"),
    vim.inspect({ last.tail, last.prev }))
  local alive = prev_recorded([[echo "jupynvim-prev-exit: alive 9" >&2; exit 1]])
  chk("R24 alone it leaves no tail", alive.tail == nil and prev_is(alive, "alive", "9"), vim.inspect({ alive.tail, alive.prev }))

  -- a login banner comes first on a cluster: the line is read from any place,
  -- and the banner stays what the tail shows
  local banner = prev_recorded([[echo "banner one" >&2; echo "banner two" >&2; echo "jupynvim-prev-exit: killed 9" >&2; exit 1]])
  chk("R24 after a banner it is read and the banner stays the tail", prev_is(banner, "killed", "9") and banner.tail == "banner two",
    vim.inspect({ banner.tail, banner.prev }))
  local mid = prev_recorded([[echo "banner" >&2; echo "jupynvim-prev-exit: killed 4" >&2; echo "banner after" >&2; exit 1]])
  chk("R24 between two lines it is read and the later line is the tail", prev_is(mid, "killed", "4") and mid.tail == "banner after",
    vim.inspect({ mid.tail, mid.prev }))

  -- an unfinished line is not a line yet: nothing is called and the tail is not the marker
  local open = prev_recorded([[echo "real reason" >&2; printf 'jupynvim-prev-exit: kil' >&2; exit 1]])
  chk("R24 an unfinished marker line is neither a call nor the tail", #open.prev == 0 and open.tail == "real reason",
    vim.inspect({ open.tail, open.prev }))

  -- only a line that starts with the marker is one
  local text = prev_recorded([[echo "ssh said jupynvim-prev-exit: killed 1" >&2; echo " jupynvim-prev-exit: killed 2" >&2; exit 1]])
  chk("R24 a line that holds the marker elsewhere is a reason", #text.prev == 0 and text.tail == " jupynvim-prev-exit: killed 2",
    vim.inspect({ text.tail, text.prev }))

  -- a line of carriage returns and an argument-less line
  local cr = prev_recorded([[printf 'jupynvim-prev-exit: killed 12\r\n' >&2; echo 'x' >&2; exit 1]])
  chk("R24 a carriage return ends the argument, not the line", prev_is(cr, "killed", "12") and cr.tail == "x",
    vim.inspect({ cr.tail, cr.prev }))
  local bare = prev_recorded([[echo "jupynvim-prev-exit: killed" >&2; echo y >&2; exit 1]])
  chk("R24 a line with no argument gives an empty one", prev_is(bare, "killed", "") and bare.tail == "y",
    vim.inspect({ bare.tail, bare.prev }))

  -- a hook that raises does not stop the client
  local logpath = require("jupynvim.log").path()
  local function log_size()
    local st = vim.uv.fs_stat(logpath)
    return st and st.size or 0
  end
  local mark = log_size()
  local raiser = spawn_sh([[echo "jupynvim-prev-exit: killed 3" >&2; echo z >&2; exit 1]], function() end)
  raiser.on_prev_exit = function() error("R24 the hook raises") end
  H.wait(5000, function() return raiser.dead == true and raiser.stderr_eof == true end)
  H.wait(300)
  chk("R24 a hook that raises leaves the tail", raiser.stderr_tail == "z", vim.inspect(raiser.stderr_tail))
  local logged = ""
  do
    local f = io.open(logpath, "rb")
    if f then
      f:seek("set", mark)
      logged = f:read("*a") or ""
      f:close()
    end
  end
  chk("R24 and the Lua log says that it raised", logged:find("on_prev_exit: ", 1, true) ~= nil and
    logged:find("R24 the hook raises", 1, true) ~= nil, logged)

  -- no hook set: the line is still not a reason
  local nohook = spawn_sh([[echo "jupynvim-prev-exit: killed 3" >&2; echo w >&2; exit 1]], function() end)
  H.wait(5000, function() return nohook.dead == true and nohook.stderr_eof == true end)
  chk("R24 with no hook the tail is the reason", nohook.stderr_tail == "w", vim.inspect(nohook.stderr_tail))

  -- a last line with no newline that starts like the marker is held back from
  -- the tail while it could still be a prev-exit line, and is an ordinary line
  -- at end of file (or once it grows into something else)
  local stub = prev_recorded([[printf 'jupynvim' >&2; exit 1]])
  chk("R24 an unfinished last line that starts like the marker is the tail at end of file",
    stub.tail == "jupynvim" and #stub.prev == 0, vim.inspect({ stub.tail, stub.prev }))
  -- the same when a process that inherited stderr holds it open past the exit:
  -- the exit is then handled when the grace time is over, and what was read
  -- is all there is
  local held = prev_recorded([[printf 'jupynvim' >&2; sleep 2 & exit 1]])
  chk("R24 an unfinished last line that starts like the marker is the tail when a child holds stderr open",
    held.tail == "jupynvim" and #held.prev == 0, vim.inspect({ held.tail, held.prev }))
  local grown = prev_recorded([[echo "real reason" >&2; printf 'jupynvim-pre' >&2; sleep 0.15; printf 'ss\n' >&2; exit 1]])
  chk("R24 a line that grows away from the marker is the tail", grown.tail == "jupynvim-press" and #grown.prev == 0,
    vim.inspect({ grown.tail, grown.prev }))
end)

-- ── R25: the kernel calls of a hold taken back, and a call with a check ─────
-- Client:held_kernel says whether a session's kernel calls wait; Client:take_back
-- removes the held calls of one method, answers each with the given error in
-- the order they were made and sends none (on a dead client also the ones in
-- its exit_queue and waiting, then its successor's); Client:call_checked asks
-- its check as a hold releases the call and answers { skipped = true }, sending
-- nothing, when the check says so (D50, D51).
case("R25 held_kernel: when a session's kernel calls wait", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R25", c, { "held_kernel", "hold", "restored", "kernel_ready", "restore_failed" }) then return end
  chk("R25 a session nothing holds is not held", c:held_kernel("NONE") == false and c:held_kernel(nil) == false)
  c:hold("A", true)
  chk("R25 a hold whose restore did not answer is held", c:held_kernel("A") == true)
  c:restored("A", "A2")
  chk("R25 a restored session waits for its kernel, under either id",
    c:held_kernel("A") == true and c:held_kernel("A2") == true)
  c:kernel_ready("A2")
  chk("R25 once its kernel is ready it is not held", c:held_kernel("A") == false and c:held_kernel("A2") == false)
  c:hold("B", false)
  c:restored("B", "B2")
  chk("R25 a restored session that asked for no kernel is not held", c:held_kernel("B2") == false)
  c:hold("C", true)
  c:restore_failed("C", "no")
  chk("R25 a failed hold is not held", c:held_kernel("C") == false)
  -- a stop that was released and is not answered takes a turn: the kernel calls behind it wait
  local sid = open_session(c, "r25")
  c:hold("T", false)
  c:call("stop_kernel", { session_id = "T" }, function() end)
  c:restored("T", sid)
  chk("R25 a stop that went out and is not answered holds the kernel calls behind it", c:held_kernel("T") == true)
  H.wait(3000, function() return c:held_kernel("T") == false end)
  chk("R25 once it is answered they are not held", c:held_kernel("T") == false)
  chk("R25 a blocked stub holds nothing", RPC.stub("blocked"):held_kernel("A") == false)
  -- a dead client answers for its successor, and for itself while it recovers
  local live = spawn(nil)
  wait_heard(live)
  live:hold("D", true)
  local rec = spawn_with(function(dead) dead:set_successor(live) end)
  local d = rec.client
  wait_heard(d)
  d.handle:kill("sigkill")
  wait_exit(rec)
  chk("R25 a dead client's session is held when its successor holds it", d:held_kernel("D") == true)
  live:restored("D", "D2")
  live:kernel_ready("D2")
  chk("R25 and not held when its successor does not", d:held_kernel("D") == false)
  local rec2 = spawn_with(function(dead) dead.recovering = true end)
  wait_heard(rec2.client)
  rec2.client.handle:kill("sigkill")
  wait_exit(rec2)
  chk("R25 a dead client that recovers holds its calls", rec2.client:held_kernel("X") == true)
  local rec3 = spawn_with(nil)
  wait_heard(rec3.client)
  rec3.client.handle:kill("sigkill")
  wait_exit(rec3)
  chk("R25 a dead client with no successor holds nothing", rec3.client:held_kernel("X") == false)
end)

case("R25 take_back: the held calls of a method fail with the given error, in order, unsent", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R25", c, { "take_back", "hold", "restored", "kernel_ready" }) then return end
  RPC.reset_stats()
  local sid = open_session(c, "r25b")
  c:hold("S", true)
  local order = {}
  local function made(tag, method)
    local rec = { done = false }
    c:call(method, { session_id = "S", cell_id = tag }, function(err, res)
      rec.done, rec.err, rec.res = true, err, res
      order[#order + 1] = tag
    end)
    return rec
  end
  local e1, p1, e2 = made("e1", "execute"), made("p1", "ping"), made("e2", "execute")
  chk("R25 the taken back error is a string of its own", type(RPC.TAKEN_BACK) == "string" and RPC.TAKEN_BACK ~= "")
  local n = c:take_back("S", "execute", RPC.TAKEN_BACK)
  H.wait(300)
  chk("R25 two held executes are taken back", n == 2, tostring(n))
  chk("R25 each fails with the value, in the order they were made",
    e1.done and e2.done and e1.err == RPC.TAKEN_BACK and e2.err == RPC.TAKEN_BACK and order[1] == "e1" and order[2] == "e2",
    table.concat(order, ","))
  chk("R25 the call of another method stays held", not p1.done and #c.redirect.S.queue == 1)
  chk("R25 none is written", nsent("execute") == 0, tostring(nsent("execute")))
  chk("R25 nothing is left to take back", c:take_back("S", "execute", RPC.TAKEN_BACK) == 0)
  chk("R25 a session no hold knows has nothing to take back", c:take_back("NONE", "execute", RPC.TAKEN_BACK) == 0)
  -- the other call goes out with the restore, the session is not harmed
  c:restored("S", sid)
  c:kernel_ready(sid)
  H.wait(3000, function() return p1.done end)
  chk("R25 the call that was left goes out and is answered", p1.done and p1.err == nil and p1.res == "pong", tostring(p1.err))
  local later = made("e3", "execute")
  H.wait(3000, function() return later.done end)
  chk("R25 an execute made after the take back is sent as any is (the backend has no kernel to give)",
    later.done and later.err ~= RPC.TAKEN_BACK and nsent("execute") == 1, tostring(later.err) .. " / " .. nsent("execute"))
end)

case("R25 take_back on a dead client: the queues of its exit and its recovery, then its successor", function()
  -- a dead client that recovers: the call waits in `waiting`
  local rec = spawn_with(function(dead) dead.recovering = true end)
  local d = rec.client
  wait_heard(d)
  d.handle:kill("sigkill")
  wait_exit(rec)
  local got, other = {}, {}
  d:call("execute", { session_id = "W" }, function(err) got[#got + 1] = err end)
  d:call("execute", { session_id = "OTHER" }, function(err) other[#other + 1] = err end)
  d:call("ping", { session_id = "W" }, function() end)
  H.wait(100)
  chk("R25 the calls wait for the successor", #d.waiting == 3, tostring(#d.waiting))
  local n = d:take_back("W", "execute", RPC.TAKEN_BACK)
  H.wait(300)
  chk("R25 the execute of that session is taken from waiting, the others stay",
    n == 1 and got[1] == RPC.TAKEN_BACK and #other == 0 and #d.waiting == 2, ("n %d, waiting %d"):format(n, #d.waiting))
  -- a dead client whose exit is held back: the call waits in exit_queue
  local x = RPC.stub(nil)
  x.blocked, x.dead, x.exit_queue = nil, true, {}
  local held = {}
  x:call("execute", { session_id = "Q" }, function(err) held[#held + 1] = err end)
  chk("R25 the call waits in exit_queue", #x.exit_queue == 1)
  chk("R25 it is taken from exit_queue", x:take_back("Q", "execute", RPC.TAKEN_BACK) == 1 and #x.exit_queue == 0)
  H.wait(300)
  chk("R25 and answered with the value", held[1] == RPC.TAKEN_BACK, tostring(held[1]))
  -- a dead client with a successor: the call sits in the successor's hold
  local live = spawn(nil)
  wait_heard(live)
  live:hold("Y", true)
  local rec2 = spawn_with(function(dead) dead:set_successor(live) end)
  local d2 = rec2.client
  wait_heard(d2)
  d2.handle:kill("sigkill")
  wait_exit(rec2)
  local via = {}
  d2:call("execute", { session_id = "Y" }, function(err) via[#via + 1] = err end)
  H.wait(300)
  chk("R25 the call is held by the successor", #live.redirect.Y.queue == 1, tostring(#live.redirect.Y.queue))
  chk("R25 the dead client takes it back through its successor", d2:take_back("Y", "execute", RPC.TAKEN_BACK) == 1
    and #live.redirect.Y.queue == 0)
  H.wait(300)
  chk("R25 and it is answered with the value", via[1] == RPC.TAKEN_BACK, tostring(via[1]))
end)

case("R25 call_checked: a held call is asked as the hold releases it", function()
  local c = spawn(nil)
  wait_heard(c)
  if not have("R25", c, { "call_checked", "hold", "restored", "kernel_ready" }) then return end
  RPC.reset_stats()
  local sid = open_session(c, "r25c")
  c:hold("K", true)
  local skip, keep, boom = { done = false }, { done = false }, { done = false }
  c:call_checked("start_kernel", { session_id = "K", kernel_name = "none-such" }, function(err, res)
    skip.done, skip.err, skip.res = true, err, res
  end, function() return true end)
  c:call_checked("ping", { session_id = "K" }, function(err, res)
    keep.done, keep.err, keep.res = true, err, res
  end, function() return false end)
  c:call_checked("ping", { session_id = "K" }, function(err, res)
    boom.done, boom.err, boom.res = true, err, res
  end, function() error("a check that raises") end)
  H.wait(200)
  chk("R25 a held call is not asked and not sent before the release", not skip.done and not keep.done and nsent("start_kernel") == 0)
  c:restored("K", sid)
  H.wait(1000)
  c:kernel_ready(sid)
  H.wait(3000, function() return skip.done and keep.done and boom.done end)
  chk("R25 a check that says yes skips the call: answered (nil, skipped), nothing sent",
    skip.done and skip.err == nil and type(skip.res) == "table" and skip.res.skipped == true and nsent("start_kernel") == 0,
    vim.inspect(skip))
  chk("R25 a check that says no sends it", keep.done and keep.err == nil and keep.res == "pong", vim.inspect(keep))
  chk("R25 a check that raises is no yes: the call is sent", boom.done and boom.err == nil and boom.res == "pong", vim.inspect(boom))
  chk("R25 a skipped start takes no turn: a kernel call made after is not held", c:held_kernel("K") == false)
  -- a call sent at once is not checked
  local asked = 0
  local direct = { done = false }
  c:call_checked("ping", { session_id = sid }, function(err, res) direct.done, direct.res = true, res end,
    function() asked = asked + 1; return true end)
  H.wait(3000, function() return direct.done end)
  chk("R25 a call that goes out at once is sent and its check not asked", direct.res == "pong" and asked == 0, tostring(asked))
end)

case("R25 call_checked: the check goes with the call through every queue", function()
  local live = spawn(nil)
  wait_heard(live)
  local seen = {}
  local call_checked0 = live.call_checked
  live.call_checked = function(self, method, params, cb, check)
    seen[#seen + 1] = { method = method, check = check }
    return call_checked0(self, method, params, cb, check)
  end
  local function check_a() return false end
  local function check_b() return false end
  -- exit_queue
  local x = RPC.stub(nil)
  x.blocked, x.dead, x.exit_queue = nil, true, {}
  x:call_checked("ping", { session_id = "Z" }, function() end, check_a)
  chk("R25 exit_queue keeps the check", x.exit_queue[1] and x.exit_queue[1].check == check_a)
  -- waiting (a dead client that recovers), handed to the successor
  local rec = spawn_with(function(dead) dead.recovering = true end)
  local d = rec.client
  wait_heard(d)
  d.handle:kill("sigkill")
  wait_exit(rec)
  d:call_checked("ping", { session_id = "Z" }, function() end, check_b)
  H.wait(100)
  chk("R25 waiting keeps the check", d.waiting[1] and d.waiting[1].check == check_b)
  d:set_successor(live)
  chk("R25 set_successor hands the call on as a checked one", seen[1] and seen[1].method == "ping" and seen[1].check == check_b,
    vim.inspect(seen))
  -- a dead client with a successor forwards a checked call as one
  d:call_checked("ping", { session_id = "Z" }, function() end, check_a)
  H.wait(100)
  chk("R25 a call made on a dead client with a successor reaches it as a checked one",
    seen[2] and seen[2].check == check_a, vim.inspect(seen))
  -- _release_held
  local held = RPC.stub(nil)
  held.blocked = nil
  held:hold("H", true)
  held:call_checked("ping", { session_id = "H" }, function() end, check_b)
  chk("R25 a hold keeps the check", held.redirect.H.queue[1] and held.redirect.H.queue[1].check == check_b)
  held.dead, held.successor = true, live
  held:_release_held()
  chk("R25 _release_held hands the call on as a checked one", seen[3] and seen[3].check == check_b, vim.inspect(seen))
end)

-- Stops every backend this spec started: SIGTERM by pid, then SIGKILL after 3 s.
local function stop_all()
  for _, c in ipairs(spawned) do
    if c.handle and not c.dead then
      pcall(function() c:stop() end)
      if not H.wait(3000, function() return c.dead == true end) then
        pcall(function() c.handle:kill("sigkill") end)
        H.wait(1000, function() return c.dead == true end)
      end
    end
  end
end

-- The sleep that R3's runs started ends one second after it began.
for _, t0 in ipairs(run_started) do
  local left = 1300 - (vim.uv.hrtime() - t0) / 1e6
  if left > 0 then H.wait(left) end
end
stop_all()
vim.fn.delete(dir, "rf")
part.report(chk)

if #failures > 0 then
  io.write(#failures .. " RPC-RECOVER CHECKS FAILED\n")
  vim.cmd("cquit 1")
else
  io.write("ALL RPC-RECOVER CHECKS PASSED\n")
  vim.cmd("qa!")
end
