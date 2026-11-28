-- Processes that do not freeze the editor.
--
-- What verifies a remote backend runs processes: ssh, a cross build,
-- shasum, curl, ssh-keygen. Run through M.system, the same code serves two
-- callers: one that waits for each process (the synchronous client_for,
-- through vim.system():wait()), and a coroutine of M.run, where M.system
-- starts the process and yields until its exit resumes the coroutine, so the
-- editor never waits (connect.lua's client_for_async). Every resume after the
-- first runs from vim.schedule, never in a luv callback.

local M = {}

local unpack = unpack or table.unpack
local function pack(...) return { n = select("#", ...), ... } end

-- the coroutines M.run runs (a weak set: a finished one is dropped)
local cos = setmetatable({}, { __mode = "k" })

-- Is the running code inside a coroutine of M.run?
function M.in_async()
  local co = coroutine.running()
  return co ~= nil and cos[co] == true
end

-- A process, as vim.system(cmd, opts):wait(timeout) runs it: the result with
-- code, signal, stdout and stderr (one the timeout ended was killed with
-- SIGKILL: signal 9, code 124), and a start that fails (no such program)
-- raised. Inside a coroutine of M.run it asks the loop of M.run to run the
-- process and yields; the loop resumes it with the result once the process
-- has exited. There `hooks.started(proc, resume)` is called with the process
-- as soon as it runs: a caller that watches it (an output cap, a size cap)
-- can kill it and resume the coroutine at once with resume(result), without
-- waiting for its pipes to close, which a process it left behind can hold
-- open. Outside M.run `hooks` is not used: such a caller watches by itself.
function M.system(cmd, opts, timeout, hooks)
  if not M.in_async() then return vim.system(cmd, opts or {}):wait(timeout) end
  local res, err = coroutine.yield({ cmd = cmd, opts = opts or {}, timeout = timeout, hooks = hooks })
  if res == nil then error(err, 0) end
  return res
end

-- pcall(fn, ...) that an M.system inside fn can yield through. A pcall
-- cannot be yielded across in every Lua this editor can run on (PUC Lua
-- 5.1), so inside a coroutine of M.run fn runs in a coroutine of its own,
-- whose requests are passed up to the loop one by one.
function M.guarded(fn, ...)
  if not M.in_async() then return pcall(fn, ...) end
  local co = coroutine.create(fn)
  cos[co] = true
  local out = pack(coroutine.resume(co, ...))
  while out[1] and coroutine.status(co) == "suspended" do
    out = pack(coroutine.resume(co, coroutine.yield(out[2])))
  end
  return unpack(out, 1, out.n)
end

-- Run fn(...) in a coroutine whose M.system calls do not wait; done(ok, ...)
-- gets what fn returned, or the error it raised, once it has finished. done
-- is called at once when fn never had to wait for a process.
function M.run(fn, done, ...)
  local co = coroutine.create(fn)
  cos[co] = true
  local step
  local function finish(out)
    if done then done(unpack(out, 1, out.n)) end
  end
  step = function(...)
    local out = pack(coroutine.resume(co, ...))
    if not out[1] then return finish({ false, out[2], n = 2 }) end
    if coroutine.status(co) == "dead" then return finish(out) end
    local req = out[2]
    local resumed, timer, timed_out = false, nil, false
    -- once: the exit, the timeout's kill or a watcher's early answer
    local function resume(r, e)
      if resumed then return end
      resumed = true
      if timer and not timer:is_closing() then
        timer:stop()
        timer:close()
      end
      if type(r) == "table" and timed_out and r.code ~= nil then r.code = 124 end
      vim.schedule(function() step(r, e) end)
    end
    local ok, proc = pcall(vim.system, req.cmd, req.opts, function(r) resume(r) end)
    if not ok then
      resumed = true
      return step(nil, proc)
    end
    if req.timeout then
      timer = vim.uv.new_timer()
      if timer then
        timer:start(req.timeout, 0, function()
          timed_out = true
          pcall(proc.kill, proc, 9)
        end)
      end
    end
    if req.hooks and req.hooks.started then
      local hok, herr = pcall(req.hooks.started, proc, resume)
      if not hok then
        pcall(proc.kill, proc, 9)
        resume(nil, herr)
      end
    end
  end
  step(...)
end

return M
