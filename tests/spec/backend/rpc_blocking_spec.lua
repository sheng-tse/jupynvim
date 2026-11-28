-- Client:call_blocking, a request answered without the event loop.
--
-- A backend call the editor cannot go on without (the open of a notebook)
-- used to wait in vim.wait, which runs the event loop: every callback queued
-- before it, VeryLazy among them, ran in the middle of the open. call_blocking
-- writes the request, reads the answer straight from the backend's stdout and
-- sleeps between reads, so nothing queued runs until it returns. The backend
-- here is tests/lib/backend/slow_core.py, a stand-in that speaks the wire
-- format and answers after the delay, or exits, or stops reading, as each case
-- says. What is checked, by rule:
--   R1  a ping is answered "pong"; the call is counted as a request and its
--       answer as a response
--   R2  a vim.schedule callback, a 0 ms timer and a callback of an earlier
--       call, all queued first, run only after the return
--   R3  an earlier call's answer and a notification that arrive in the same
--       read as the answer are dispatched in that read; their callbacks run
--       after the return, in order
--   R4  a call that times out returns "timeout" at its deadline, and on_late
--       runs once with the answer when it comes; a timed out slot never eats
--       the next call's answer
--   R5  a backend that exits gives an error within 60 ms of the exit, and a
--       call made after it is gone fails at once
--   R6  vim.wait is never called by it
--   R7  the write queue above 0, a fast event or Windows send it through
--       call_sync, and a request that times out half written is finished by
--       the event loop with the framing intact
--   R8  call_sync's on_late
--   R9  a request larger than the pipe, with the backend writing a large
--       answer first, does not deadlock
--   R10 a dead client takes call's path (call_sync): call's error, or its
--       successor's answer; a stopped client's call ends with its exit; the
--       bytes of one frame arriving in several reads, and a frame left half
--       read, go through the one entry (Client:_on_bytes)
--   R11 a backend that fills its stderr pipe before it answers is not left
--       waiting, and its lines reach the log
-- Run from the repo root through tests/lib/suite/test_env.sh.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local RPC = require("jupynvim.rpc")
local log = require("jupynvim.log")
local uv = vim.uv
local HELPER = vim.fn.getcwd() .. "/tests/lib/backend/slow_core.py"

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end

-- every vim.wait made while a case runs is counted, so a case can say whether
-- the call under test ran the event loop
local real_wait = vim.wait
local waits = 0
vim.wait = function(...)
  waits = waits + 1
  return real_wait(...)
end

local function ms() return uv.hrtime() / 1e6 end
-- a measured number, shown next to the checks that bound it
local function note(fmt, ...) io.write("  # " .. string.format(fmt, ...) .. "\n") end

-- a client on the stand-in backend, with the exit it saw
local function spawn(...)
  local args = { ... }
  local cmd = { "python3", "-I", HELPER }
  for _, a in ipairs(args) do cmd[#cmd + 1] = a end
  local exits = {}
  local c = RPC.spawn({ cmd = cmd, on_exit = function(code) exits[#exits + 1] = code end })
  c.exits = exits
  return c
end

-- stop a client and wait until its exit has been handled
local function stop(c)
  if not c.dead then c:stop() end
  real_wait(3000, function() return c.dead end, 5)
end

-- call_blocking, with the vim.wait calls it made
local function bcall(c, method, params, timeout, on_late)
  local w0 = waits
  local t0 = ms()
  local err, res = c:call_blocking(method, params, timeout, on_late)
  return err, res, ms() - t0, waits - w0
end

-- a case that stops on a Lua error is a failure of its own, and the others still run
local function case(name, fn)
  local ok, e = pcall(fn)
  if not ok then chk(name .. " ran to its end", false, e) end
end

-- a message with the 4-byte length the backend puts before it
local function mpack_frame(v)
  local p = vim.mpack.encode(v)
  local n = #p
  return string.char(bit.rshift(n, 24) % 256, bit.rshift(n, 16) % 256, bit.rshift(n, 8) % 256, n % 256) .. p
end

local function count(t) local n = 0; for _ in pairs(t) do n = n + 1 end; return n end

local blocking_waits = 0   -- vim.wait calls inside every call_blocking that did not fall back

-- R1 ---------------------------------------------------------------------
case("R1", function()
  local c = spawn()
  RPC.reset_stats()
  local err, res, dt, w = bcall(c, "ping", nil, 3000)
  blocking_waits = blocking_waits + w
  chk("R1 ping returns pong", err == nil and res == "pong", vim.inspect({ err, res }))
  chk("R1 a returned answer leaves no slot behind", count(c.pending) == 0, vim.inspect(c.pending))
  chk("R1 the request and the response are counted",
      RPC.stats.out.ping == 1 and RPC.stats.inc["<response>"] == 1, vim.inspect(RPC.stats))
  -- many in a row, interleaved with the event loop: ids, slots and the buffer stay in step
  local ok = true
  for i = 1, 30 do
    local e, r = c:call_blocking("ping", nil, 2000)
    if e ~= nil or r ~= "pong" then ok = false; break end
    if i % 10 == 0 then real_wait(20) end
  end
  chk("R1 thirty pings in a row are all answered", ok and count(c.pending) == 0, vim.inspect(c.pending))
  -- the same client still answers a plain call afterwards
  local got
  c:call("ping", nil, function(e, r) got = { e, r } end)
  real_wait(2000, function() return got ~= nil end, 5)
  chk("R1 a plain call on the same client still works", got and got[1] == nil and got[2] == "pong", vim.inspect(got))
  stop(c)
end)

-- R2 ---------------------------------------------------------------------
case("R2", function()
  local c = spawn("--delay", "150")
  local ran = {}
  vim.schedule(function() ran[#ran + 1] = "schedule" end)
  vim.defer_fn(function() ran[#ran + 1] = "defer" end, 0)
  local t = uv.new_timer()
  t:start(0, 0, vim.schedule_wrap(function() ran[#ran + 1] = "timer"; t:close() end))
  c:call("other", nil, function() ran[#ran + 1] = "call" end)
  local err, res, dt, w = bcall(c, "ping", nil, 3000)
  blocking_waits = blocking_waits + w
  chk("R2 the ping is answered after its delay", res == "pong" and dt >= 140, vim.inspect({ err, res, dt }))
  chk("R2 nothing queued before the call ran before its return", #ran == 0, table.concat(ran, ","))
  real_wait(2000, function() return #ran == 4 end, 5)
  table.sort(ran)
  chk("R2 all four run once the event loop is back", table.concat(ran, ",") == "call,defer,schedule,timer", table.concat(ran, ","))
  stop(c)
end)

-- R3 ---------------------------------------------------------------------
case("R3", function()
  local c = spawn("--coalesce", "--notify", "--delay", "60")
  local order = {}
  c:on("tick", function(p) order[#order + 1] = "tick:" .. tostring(p and p[1] and p[1].n or (p and p.n)) end)
  c:call("kitty_attach", { remote = true }, function(e, r)
    order[#order + 1] = "kitty_attach:" .. tostring(e) .. ":" .. tostring(r)
  end)
  local err, res, dt, w = bcall(c, "ping", nil, 3000)
  blocking_waits = blocking_waits + w
  order[#order + 1] = "returned"
  chk("R3 the ping is answered", err == nil and res == "pong", vim.inspect({ err, res }))
  chk("R3 the earlier call's answer was taken in the same read (its slot is gone)", count(c.pending) == 0, vim.inspect(c.pending))
  chk("R3 no callback ran before the return", table.concat(order, ",") == "returned", table.concat(order, ","))
  real_wait(2000, function() return #order == 3 end, 5)
  chk("R3 their callbacks run after the return, in the order the answers came",
      table.concat(order, ",") == "returned,kitty_attach:nil:ok,tick:1", table.concat(order, ","))
  stop(c)
end)

-- R4 ---------------------------------------------------------------------
case("R4", function()
  local c = spawn("--delay", "300")
  local late = {}
  -- warm the interpreter first, so the 300 ms delay starts at the request
  local e0, r0 = c:call_blocking("warm", nil, 3000)
  local err, res, dt, w = bcall(c, "ping", nil, 100, function(e, r) late[#late + 1] = { e, r } end)
  blocking_waits = blocking_waits + w
  chk("R4 a call that is not answered in time returns timeout", err == "timeout" and res == nil, vim.inspect({ err, res }))
  note("R4 timeout after %.1f ms (asked for 100)", dt)
  chk("R4 at its deadline, 100 to 130 ms", dt >= 100 and dt <= 130, dt)
  chk("R4 nothing is called late before the answer", #late == 0)
  real_wait(2000, function() return #late > 0 end, 5)
  chk("R4 on_late runs with the answer", #late == 1 and late[1][1] == nil and late[1][2] == "pong", vim.inspect(late))
  real_wait(150, function() return #late > 1 end, 5)
  chk("R4 on_late runs once", #late == 1, #late)
  chk("R4 the slot is gone after the answer", count(c.pending) == 0, vim.inspect(c.pending))
  stop(c)

  -- no time at all: the request goes out, one read, and the answer still comes to on_late
  c = spawn("--delay", "100")
  c:call_blocking("warm", nil, 3000)
  local late0 = {}
  local e0, r0, dt0, w0 = bcall(c, "ping", nil, 0, function(e, r) late0[#late0 + 1] = { e, r } end)
  blocking_waits = blocking_waits + w0
  chk("R4 a timeout of 0 returns timeout at once", e0 == "timeout" and r0 == nil and dt0 < 20, vim.inspect({ e0, r0, dt0 }))
  real_wait(2000, function() return #late0 > 0 end, 5)
  chk("R4 and its answer still goes to on_late", #late0 == 1 and late0[1][2] == "pong", vim.inspect(late0))
  stop(c)

  -- a backend that streams without answering does not hold the call past its deadline
  c = spawn("--flood", "1000000000", "--delay", "60000")
  local e00, r00, dt00, w00 = bcall(c, "ping", nil, 200)
  blocking_waits = blocking_waits + w00
  chk("R4 a call is not held past its deadline by the notifications that keep coming",
      e00 == "timeout" and r00 == nil and dt00 >= 200 and dt00 <= 260, vim.inspect({ e00, r00, dt00 }))
  stop(c)

  -- the same where a read never finds the pipe empty (a bigger pipe than this
  -- machine's, a writer that is always ahead): only a deadline checked after
  -- every read, not just when the pipe is empty, ends the call
  c = spawn("--delay", "60000")
  local note = mpack_frame({ 2, "noise", { {} } })
  local reads = 0
  local real_read = uv.fs_read
  local t_stub = ms()
  uv.fs_read = function()
    reads = reads + 1
    -- data for as long as the call may live, then an empty pipe, so a call that
    -- ignores its deadline here ends the case instead of hanging it
    if ms() - t_stub > 1500 then return nil, "EAGAIN: resource temporarily unavailable", "EAGAIN" end
    return note
  end
  local e01, r01, dt01 = bcall(c, "ping", nil, 100)
  uv.fs_read = real_read
  chk("R4 a call is not held past its deadline when every read finds data",
      e01 == "timeout" and r01 == nil and dt01 >= 100 and dt01 <= 130 and reads > 100, vim.inspect({ e01, r01, dt01, reads }))
  stop(c)

  -- a timed out slot never takes the next call's answer, and its on_late is
  -- scheduled when its answer is read during the next call
  c = spawn("--delay", "250")
  c:call_blocking("warm", nil, 3000)
  local late1, late2 = {}, {}
  local e1 = c:call_blocking("ping", nil, 50, function(e, r) late1[#late1 + 1] = { e, r } end)
  local e2, r2 = c:call_blocking("ping", nil, 3000, function(e, r) late2[#late2 + 1] = { e, r } end)
  chk("R4 the first call timed out and the second is answered with its own answer",
      e1 == "timeout" and e2 == nil and r2 == "pong", vim.inspect({ e1, e2, r2 }))
  chk("R4 the first answer, read during the second call, is not called before the return", #late1 == 0, #late1)
  real_wait(1000, function() return #late1 > 0 end, 5)
  chk("R4 the first call's on_late runs once afterwards, the second's never",
      #late1 == 1 and late1[1][2] == "pong" and #late2 == 0, vim.inspect({ late1, late2 }))
  stop(c)

  -- a timed out call whose backend then exits: on_late gets the exit error
  c = spawn("--delay", "5000", "--exit-after", "400")
  local late3 = {}
  local e3 = c:call_blocking("ping", nil, 80, function(e, r) late3[#late3 + 1] = { e, r } end)
  real_wait(3000, function() return #late3 > 0 end, 5)
  chk("R4 a timed out call is failed by the backend's exit through on_late",
      e3 == "timeout" and #late3 == 1 and type(late3[1][1]) == "string" and late3[1][1]:find("backend exited", 1, true) ~= nil
      and late3[1][2] == nil, vim.inspect({ e3, late3 }))
  stop(c)
end)

-- R5 ---------------------------------------------------------------------
case("R5", function()
  local stamp = vim.fn.tempname()
  local c = spawn("--delay", "5000", "--exit-after", "50", "--stamp", stamp)
  local err, res, dt, w = bcall(c, "ping", nil, 3000)
  blocking_waits = blocking_waits + w
  local s, us = uv.gettimeofday()
  local back = s * 1000 + us / 1000
  local f = io.open(stamp)
  local exited = f and tonumber(f:read("*a")) or nil
  if f then f:close() end
  exited = exited and exited * 1000
  chk("R5 a backend that exits gives an error", type(err) == "string" and err:find("backend exited", 1, true) ~= nil and res == nil,
      vim.inspect({ err, res }))
  note("R5 error %.1f ms after the exit", exited and (back - exited) or -1)
  chk("R5 within 60 ms of the exit", exited ~= nil and back - exited >= 0 and back - exited <= 60,
      exited and (back - exited) or "no stamp")
  chk("R5 no slot is left behind", count(c.pending) == 0, vim.inspect(c.pending))
  -- the exit has not been handled yet (the loop has not run): a second call must still fail at once
  local err2, res2, dt2, w2 = bcall(c, "ping", nil, 3000)
  blocking_waits = blocking_waits + w2
  chk("R5 a call made after the backend is gone fails at once", type(err2) == "string" and res2 == nil and dt2 < 100,
      vim.inspect({ err2, res2, dt2 }))
  real_wait(2000, function() return #c.exits > 0 end, 5)
  chk("R5 the exit is handled afterwards as always", c.dead == true and #c.exits == 1, vim.inspect(c.exits))
  local err3, _, dt3 = bcall(c, "ping", nil, 3000)
  chk("R5 once dead, a call fails at once with the same words as call", err3 == "backend not running - :JupynvimConnect first" and dt3 < 20,
      vim.inspect({ err3, dt3 }))
  os.remove(stamp)
end)

-- R7 ---------------------------------------------------------------------
case("R7", function()
  -- the write queue is above 0: the request goes through call_sync
  local c = spawn("--stall", "400")
  c:call("blob", { pad = string.rep("x", 1000000) }, function() end)
  chk("R7 the premise: a 1 MB call left the write queue above 0", c.stdin:get_write_queue_size() > 0, c.stdin:get_write_queue_size())
  local debugged = {}
  local real_debug = log.debug
  log.debug = function(...) debugged[#debugged + 1] = table.concat({ ... }, " ") end
  local err, res, dt, w = bcall(c, "ping", nil, 5000)
  log.debug = real_debug
  chk("R7 it still answers", err == nil and res == "pong", vim.inspect({ err, res }))
  chk("R7 by the call_sync path (the event loop ran)", w >= 1, w)
  chk("R7 and says so at debug level", debugged[1] ~= nil and debugged[1]:find("call_sync", 1, true) ~= nil, vim.inspect(debugged))
  stop(c)

  -- a fast event
  c = spawn()
  local went
  c.call_sync = function(self, method, params, timeout, on_late)
    went = { method = method, timeout = timeout, on_late = on_late }
    return nil, "via call_sync"
  end
  local got
  local tm = uv.new_timer()
  local on_late = function() end
  tm:start(0, 0, function()
    got = { vim.in_fast_event(), c:call_blocking("ping", nil, 1234, on_late) }
    tm:close()
  end)
  real_wait(3000, function() return got ~= nil end, 5)
  chk("R7 in a fast event it takes the call_sync path with its arguments",
      got and got[1] == true and got[2] == nil and got[3] == "via call_sync" and went and went.method == "ping"
      and went.timeout == 1234 and went.on_late == on_late, vim.inspect({ got, went }))
  c.call_sync = nil
  stop(c)

  -- Windows
  c = spawn()
  went = nil
  c.call_sync = function(self, method, params, timeout, on_late)
    went = { method = method, timeout = timeout, on_late = on_late }
    return nil, "via call_sync"
  end
  local real_has = vim.fn.has
  vim.fn.has = function(f) if f == "win32" then return 1 end return real_has(f) end
  local e2, r2 = c:call_blocking("ping", nil, 4321, on_late)
  vim.fn.has = real_has
  chk("R7 on win32 it takes the call_sync path", e2 == nil and r2 == "via call_sync" and went and went.timeout == 4321 and went.on_late == on_late,
      vim.inspect({ e2, r2, went }))
  c.call_sync = nil
  stop(c)

  -- a request that times out half written: the event loop finishes it and the
  -- framing is intact for the next call
  c = spawn("--stall", "500")
  local late = {}
  local t0 = ms()
  local e3, r3 = c:call_blocking("blob", { pad = string.rep("y", 1000000) }, 100, function(e, r) late[#late + 1] = { e, r } end)
  local dt3 = ms() - t0
  chk("R7 a request that cannot be written in time returns timeout at its deadline", e3 == "timeout" and r3 == nil and dt3 >= 100 and dt3 <= 135,
      vim.inspect({ e3, r3, dt3 }))
  chk("R7 the rest of it is queued for the event loop", c.stdin:get_write_queue_size() > 0, c.stdin:get_write_queue_size())
  local e4, r4 = c:call_sync("ping", nil, 5000)
  chk("R7 the next request is framed right behind it and answered", e4 == nil and r4 == "pong", vim.inspect({ e4, r4 }))
  real_wait(1000, function() return #late > 0 end, 5)
  chk("R7 the unfinished request's own answer goes to on_late once",
      #late == 1 and late[1][1] == nil and late[1][2] == "ok", vim.inspect(late))
  stop(c)
end)

-- R6 ---------------------------------------------------------------------
case("R6", function()
  local c = spawn("--delay", "120")
  c:call_blocking("warm", nil, 3000)
  local w0 = waits
  local err, res = c:call_blocking("ping", nil, 3000)
  chk("R6 a delayed answer is waited for without vim.wait", res == "pong" and waits == w0, vim.inspect({ res, waits - w0 }))
  stop(c)
end)

-- R8 ---------------------------------------------------------------------
case("R8", function()
  local c = spawn("--delay", "300")
  c:call_sync("warm", nil, 3000)
  local late = {}
  local t0 = ms()
  local err, res = c:call_sync("ping", nil, 100, function(e, r) late[#late + 1] = { e, r } end)
  local dt = ms() - t0
  chk("R8 call_sync times out as before", err == "timeout" and res == nil and dt >= 100 and dt <= 160, vim.inspect({ err, res, dt }))
  real_wait(2000, function() return #late > 0 end, 5)
  chk("R8 on_late runs with the answer", #late == 1 and late[1][1] == nil and late[1][2] == "pong", vim.inspect(late))
  real_wait(150, function() return #late > 1 end, 5)
  chk("R8 on_late runs once", #late == 1, #late)
  local err2, res2 = c:call_sync("ping", nil, 3000)
  chk("R8 without on_late a late answer is harmless and call_sync answers as before", err2 == nil and res2 == "pong", vim.inspect({ err2, res2 }))
  local e3, r3 = c:call_sync("ping", nil, 50)
  real_wait(500)
  chk("R8 a timeout with no on_late and its late answer raise nothing", e3 == "timeout" and r3 == nil)
  stop(c)

  -- a backend that exits after the timeout fails on_late with the exit error
  c = spawn("--delay", "5000", "--exit-after", "400")
  local late2 = {}
  local e2 = c:call_sync("ping", nil, 80, function(e, r) late2[#late2 + 1] = { e, r } end)
  real_wait(3000, function() return #late2 > 0 end, 5)
  chk("R8 on_late gets the exit error when the backend exits", e2 == "timeout" and #late2 == 1 and type(late2[1][1]) == "string"
      and late2[1][1]:find("backend exited", 1, true) ~= nil, vim.inspect({ e2, late2 }))
  stop(c)
end)

-- R9 ---------------------------------------------------------------------
case("R9", function()
  -- the backend writes 2 MB of notifications before it reads a byte; the
  -- request is 1 MB. Written without reading, both ends would wait on a full
  -- pipe for ever.
  local c = spawn("--flood", "2000000")
  local err, res, dt, w = bcall(c, "ping", { pad = string.rep("z", 1000000) }, 8000)
  blocking_waits = blocking_waits + w
  chk("R9 a large request and a large answer cross without a deadlock", err == nil and res == "pong", vim.inspect({ err, res, dt }))
  chk("R9 without vim.wait", w == 0, w)
  stop(c)
end)

-- R11 ---------------------------------------------------------------------
case("R11", function()
  -- the backend writes 400 KB to stderr before it reads a byte. Nothing reads
  -- stderr while the call waits unless the call does, and the backend waits
  -- on the full pipe.
  local lines = {}
  local real_warn = log.warn
  log.warn = function(...)
    local m = table.concat({ ... }, " ")
    if m:find("core stderr: ", 1, true) then lines[#lines + 1] = m else real_warn(...) end
  end
  local c = spawn("--stderr", "400000")
  local err, res, dt, w = bcall(c, "ping", nil, 8000)
  blocking_waits = blocking_waits + w
  chk("R11 a backend that fills stderr before it answers is not left waiting", err == nil and res == "pong", vim.inspect({ err, res, dt }))
  real_wait(500, function() return false end, 5)
  log.warn = real_warn
  chk("R11 what it wrote is in the log as the event loop would have put it", #lines > 100 and lines[1]:find("core noise line 1 ", 1, true) ~= nil,
      vim.inspect({ #lines, lines[1] }))
  stop(c)
end)

-- R10 ---------------------------------------------------------------------
case("R10", function()
  -- a dead client
  -- (a dead client decides one turn of the loop later, so that what on_exit
  -- decided holds: a successor takes the call, a recovery queues it; so the
  -- call goes by call_sync, and call's own path decides)
  local c = spawn()
  c.dead = true
  local err, res, dt, w = bcall(c, "ping", nil, 3000)
  chk("R10 a dead client gives call's error by call's path", err == "backend not running - :JupynvimConnect first" and res == nil and dt < 20 and w == 1,
      vim.inspect({ err, res, dt, w }))
  chk("R10 and registers nothing", count(c.pending) == 0, vim.inspect(c.pending))
  -- a dead client whose successor runs (a replaced backend) hands it the call
  local heir = spawn()
  c.successor = heir
  local errs, ress = bcall(c, "ping", nil, 3000)
  chk("R10 a dead client's call is answered by its successor", errs == nil and ress == "pong", vim.inspect({ errs, ress }))
  chk("R10 and leaves no slot on either", count(c.pending) == 0 and count(heir.pending) == 0, vim.inspect({ c.pending, heir.pending }))
  c.successor = nil
  stop(heir)
  c.dead = nil
  stop(c)

  -- a client that was stopped (SIGTERM sent, its stdin still open, its exit
  -- not yet handled): the request is written and the exit ends it
  c = spawn()
  c:call_blocking("warm", nil, 3000)
  c:stop()
  local err1, res1, dt1, w1 = bcall(c, "ping", nil, 3000)
  chk("R10 a stopped client's call ends with its exit at once", type(err1) == "string" and err1:find("backend exited", 1, true) == 1
      and res1 == nil and dt1 < 100 and w1 == 0, vim.inspect({ err1, res1, dt1, w1 }))
  stop(c)

  -- the answer arrives in two reads
  c = spawn("--split", "80")
  c:call_blocking("warm", nil, 3000)
  local err2, res2, dt2, w2 = bcall(c, "ping", nil, 3000)
  blocking_waits = blocking_waits + w2
  chk("R10 an answer that arrives in two reads is put together", err2 == nil and res2 == "pong" and dt2 >= 70, vim.inspect({ err2, res2, dt2 }))
  chk("R10 with nothing left in the reader", c.avail == 0 and c.need == nil, vim.inspect({ c.avail, c.need }))
  stop(c)

  -- a notification left half read when the call returns is finished by the
  -- event loop's own read
  c = spawn("--tail", "80")
  local seen = {}
  c:on("tail", function(p) seen[#seen + 1] = p end)
  c:call_blocking("warm", nil, 3000)
  local err3, res3, dt3, w3 = bcall(c, "ping", nil, 3000)
  blocking_waits = blocking_waits + w3
  chk("R10 the answer returns while the notification after it is half read", err3 == nil and res3 == "pong" and #seen == 0 and c.avail > 0,
      vim.inspect({ err3, res3, #seen, c.avail }))
  real_wait(3000, function() return #seen > 0 end, 5)
  chk("R10 the event loop's read completes it with its params intact",
      #seen == 1 and type(seen[1]) == "table" and (seen[1][1] or seen[1]).pad == string.rep("t", 40) and c.avail == 0, vim.inspect(seen))
  stop(c)
end)

chk("R6 vim.wait was never called inside any call_blocking that did not fall back (R1 to R5, R9, R10)", blocking_waits == 0, blocking_waits)

vim.wait = real_wait
io.write(fails == 0 and "rpc_blocking_spec: all ok\n" or ("rpc_blocking_spec: " .. fails .. " FAIL\n"))
vim.cmd(fails == 0 and "qa!" or "cquit 1")
