-- msgpack-rpc client over a child's stdio.
-- Uses vim.uv (libuv) directly so we get raw byte streams (jobstart's line
-- splitting destroys binary msgpack data).
--
-- Recovery surface (lua/jupynvim/backend/recover.lua drives it):
--   * an exit names its reason and signal (M.exit_reason), and on_exit gets the
--     calls still pending, each of which says what becomes of it;
--   * the calls of a session can be held while the editor restores it on a
--     new backend (hold, restored, kernel_ready, restore_failed), so each runs
--     once, in order, against the restored session; while they wait,
--     held_kernel says so, take_back removes the held runs an interrupt
--     cancels, and call_checked asks a call's check as the hold releases it;
--   * a dead client forwards its calls to a successor (set_successor), and a
--     stub blocks a client with one message (M.stub);
--   * a backend that never answered is handled once its stderr is read (the
--     last line is client.stderr_tail), so a start failure can say why, and
--     on_exit can give the dead client the line the calls made on it from
--     then on fail with (client.not_running_text).

local mpack = vim.mpack
local log = require("jupynvim.log")
local uv = vim.uv
local byte, sub, concat = string.byte, string.sub, table.concat

local M = {}

local Client = {}
Client.__index = Client

-- Lightweight per-method RPC counters for diagnosing what crosses the link.
-- Always on (a table increment per call is free); :JupynvimRpcStats prints and
-- resets. lsp_send / lsp_message are broken out by the inner JSON-RPC method so
-- a flood shows up as e.g. "lsp_send:textDocument/documentHighlight".
-- A request is counted when it is written, so a call that is failed or held
-- before it reaches the backend is not counted.
M.stats = { out = {}, inc = {} }
local function bump(t, k) t[k] = (t[k] or 0) + 1 end
local function stat_out(method, params)
  if method == "lsp_send" and type(params) == "table" and type(params.message) == "table" then
    bump(M.stats.out, "lsp_send:" .. tostring(params.message.method or "<response>"))
  else
    bump(M.stats.out, method)
  end
end
function M.reset_stats() M.stats = { out = {}, inc = {} } end

-- Methods that run on a session's kernel. While a restored session's kernel
-- starts they wait, and kernel_ready releases them.
M.KERNEL_METHODS = {
  execute = true, execute_silent = true, complete = true, inspect = true,
  interrupt_kernel = true, restart_kernel = true,
  -- a stop that went ahead of the start would find nothing, and the kernel
  -- would come up after it; a start the user makes then waits as well, so a
  -- stop and a start keep the order they were made in (the backend runs each
  -- in a task of its own). The restart's own start goes out with call_now.
  stop_kernel = true, start_kernel = true,
  -- a widget message goes to the kernel, which must be there to answer it
  widget_update = true, widget_custom = true,
}
-- The kernel calls that stop or start a session's kernel. The backend runs
-- each in a task of its own, outside the session's line, so a kernel call
-- written right behind one can reach the kernel before it is stopped or
-- started: an execute that went to the kernel being stopped was taken and
-- never ended. A release of held calls (Client:_flush) writes the kernel calls
-- after one only once it is answered.
M.KERNEL_TURNS = { stop_kernel = true, start_kernel = true, restart_kernel = true }
-- Calls recovery must never send to a new backend a second time: an execute may
-- already have reached the old kernel, so replaying it could run a cell twice.
M.NO_REPLAY = { start_kernel = true, stop_kernel = true }
for method in pairs(M.KERNEL_METHODS) do M.NO_REPLAY[method] = true end
-- What a call that Client:take_back removed from a hold is answered with. The
-- run it belonged to was cancelled by an interrupt, not refused: its caller
-- compares with this and says nothing.
M.TAKEN_BACK = "taken back by an interrupt"

-- Signal names by number. A signal that ended a process is numbered by this
-- platform (luv's constants: SIGBUS is 7 on Linux and 10 on macOS), a status
-- 128 + n by the shell that made it, which for a remote backend is a Linux
-- one.
local FIXED_SIGNAMES = {
  SIGHUP = 1, SIGINT = 2, SIGQUIT = 3, SIGILL = 4, SIGTRAP = 5, SIGABRT = 6, SIGBUS = 7, SIGFPE = 8,
  SIGKILL = 9, SIGSEGV = 11, SIGPIPE = 13, SIGALRM = 14, SIGTERM = 15,
}
local SHELL_SIGNAMES = {}
local SIGNAMES = {}
for name, n in pairs(FIXED_SIGNAMES) do
  SHELL_SIGNAMES[n] = name
  local here = uv.constants and tonumber(uv.constants[name]) or n
  SIGNAMES[here] = name
end

-- The reason an exit is reported with: the name of the signal the backend died
-- by; else the name of a signal it handled (it exits 128 + n after SIGTERM or
-- SIGHUP); else the code.
function M.exit_reason(code, signal)
  code = tonumber(code) or 0
  signal = tonumber(signal) or 0
  if signal > 0 then return SIGNAMES[signal] or ("signal " .. signal) end
  if code > 128 and code < 160 and SHELL_SIGNAMES[code - 128] then return SHELL_SIGNAMES[code - 128] end
  return "code=" .. code
end

-- The line logged for an exit: the reason, then the number behind it when the
-- reason does not already say it. A process a signal ended has no exit code
-- (luv passes 0 for it), so its line gives the signal number and no code; a
-- code that stands for a signal (the backend exits 128 + n after a handled
-- signal) is given as the exit status.
local function exit_line(reason, code, signal)
  local sig, n = tonumber(signal) or 0, tonumber(code) or 0
  local detail = sig > 0 and ("signal " .. sig) or ("exit status " .. n)
  if reason == detail or reason == "code=" .. n then
    return ("jupynvim-core exited (%s)"):format(reason)
  end
  return ("jupynvim-core exited (%s), %s"):format(reason, detail)
end
-- Reachable for tests/spec/restart/rpc_recover_spec.lua (R2b), which checks every shape.
M._exit_line = exit_line

local NOT_RUNNING = "backend not running - :JupynvimConnect first"

local function noop() end

-- Calls cb(err) on the next turn of the loop, as a reply would arrive.
local function fail_later(cb, err)
  vim.schedule(function() cb(err, nil) end)
end

-- A copy of params with its session id replaced (the caller's table is kept).
local function with_session(params, sid)
  local copy = {}
  for k, v in pairs(params) do copy[k] = v end
  copy.session_id = sid
  return copy
end

-- How long (milliseconds) the exit of a backend that never answered is held
-- back to read what it wrote on stderr, which says why it did not start.
-- Read at each exit. A process that inherited stderr (a job the backend left
-- running) keeps the pipe open, so end of file may never come. A backend that
-- answered is not held back.
M.STDERR_GRACE_MS = 250

-- How long (milliseconds) with nothing read after the exit of a backend its
-- stdout is still read for the end of file. What it wrote before it exited can
-- still be in the pipe when the exit is seen (a slow editor, a busy machine:
-- the exit and the last reads arrive in the same turn of the loop, the exit
-- first): it is read and handled, and its events are still those of the
-- notebooks whose sessions lived on it (init.lua, owned_nb). A process that
-- inherited stdout keeps the pipe open, so end of file may never come: then
-- the stream ends this long after the last read all the same (from the last
-- read, so a big last frame still coming is read whole). Read at each exit.
M.STDOUT_GRACE_MS = 250

-- The end of a backend's stdout, once: the reader drops what it holds and
-- lets go of the library's reader (Client:_on_eof), and the pipe is closed.
local function end_stdout(c)
  if c.stdout_eof then return end
  c.stdout_eof = true
  c:_on_eof()
  local p = c.stdout
  pcall(function() if p and not p:is_closing() then p:close() end end)
end

local TAIL_MAX = 400   -- bytes of client.stderr_tail

-- s cut to at most n bytes, on a character boundary: a character the cut would
-- split is dropped whole.
function M.cut_utf8(s, n)
  if #s <= n then return s end
  local keep, b = n, s:byte(n + 1)
  local steps = 0
  while keep > 0 and steps < 3 and b >= 0x80 and b < 0xC0 do
    keep = keep - 1
    steps = steps + 1
    b = s:byte(keep + 1)
  end
  return s:sub(1, keep)
end

-- The line the wrapper of a remote backend (connect.lua) prints on stderr
-- when it finds the record of a session that did not end by itself:
-- `jupynvim-prev-exit: <state> <arg>`. It is the editor's own line, never the
-- reason the backend's exit shows: it is not kept as the tail, and
-- client.on_prev_exit(state, arg) is called once for it, in the main loop.
-- It is read from any place in stderr (a login banner may come before it),
-- and only as a line of its own that starts with the marker.
local PREV_MARK = "jupynvim-prev-exit: "

local function is_prev_line(part)
  return part:sub(1, #PREV_MARK) == PREV_MARK
end

-- Whether an unfinished line is still short enough to become a prev-exit line.
local function may_become_prev(part)
  return #part < #PREV_MARK and PREV_MARK:sub(1, #part) == part
end

local function prev_exit(c, line)
  local f = c.on_prev_exit
  if type(f) ~= "function" then return end
  local state, arg = line:sub(#PREV_MARK + 1):match("^(%S*)%s*(.-)%s*$")
  vim.schedule(function()
    local ok, err = pcall(f, state, arg)
    if not ok then log.error("on_prev_exit: " .. tostring(err)) end
  end)
end

-- Reads a chunk of the backend's stderr into client.stderr_tail: the last line
-- with text in it, trailing white space cut, at most TAIL_MAX bytes. A line can
-- arrive in several chunks, and the last one may have no newline; the
-- unfinished line is kept in c._stderr_part. Only the first TAIL_MAX bytes of
-- a line are kept, cut between characters, and once a line has that many the
-- rest of it is skipped up to its newline (c._stderr_full): a later chunk is
-- never joined to the cut start, so the tail never ends inside a character and
-- is never two pieces of a line. A prev-exit line (above) is not a tail: the
-- tail stays the line before it, also while the line is still unfinished (a
-- part that holds the marker or could still grow into it).
local function note_stderr(c, chunk)
  local last
  local part, full = c._stderr_part, c._stderr_full
  local pos = 1
  while true do
    local nl = chunk:find("\n", pos, true)
    if not full then
      part = part .. chunk:sub(pos, nl and nl - 1 or #chunk)
      if #part > TAIL_MAX then
        part = M.cut_utf8(part, TAIL_MAX)
        full = true
      end
    end
    if not nl then break end
    if is_prev_line(part) then
      prev_exit(c, part)
    elseif part:find("%S") then
      last = part
    end
    part, full = "", false
    pos = nl + 1
  end
  c._stderr_part, c._stderr_full = part, full
  if part:find("%S") and not is_prev_line(part) and not may_become_prev(part) then last = part end
  if last then
    last = last:gsub("%s+$", "")
    if last ~= "" then c.stderr_tail = last end
  end
end

-- End of stderr: a last line with no newline that was held back because it
-- could still have grown into a prev-exit line is an ordinary line now.
local function end_stderr(c)
  local part = c._stderr_part
  if part ~= "" and part:find("%S") and may_become_prev(part) then
    c.stderr_tail = part:gsub("%s+$", "")
  end
  c._stderr_part, c._stderr_full = "", false
end

-- A client with no process behind it (spawn gives it the pipes): the state
-- of the call table and of the readers (see Client:_on_bytes). Tests feed it
-- reads directly.
function M._new(opts)
  opts = opts or {}
  return setmetatable({
    handle = nil, pid = nil,
    next_id = 1,
    pending = {},   -- msgid -> { cb, method, params }
    handlers = {},
    -- the Lua reader's state (see Client:_read_lua): the chunks that came and
    -- were not used up (q, from the index qh to qt), how much of the first one
    -- is used (off), the bytes waiting (avail) and the size of the frame being
    -- waited for, header included (need, nil until its header is in)
    q = {}, qh = 1, qt = 0, off = 0, avail = 0, need = nil,
    -- the library's reader once it takes over (see Client:_on_bytes), and
    -- "lua" to stay on the Lua reader (a test seam, and the answer to a
    -- library that could not make a reader)
    frames = nil, reader = nil,
    redirect = {},  -- session id -> the hold record (Client:hold)
    waiting = {},   -- calls queued while the client recovers (Client:_unsent)
    on_exit = opts.on_exit,
    on_gone = opts.on_gone,
    exit_text = opts.exit_text,
    job = nil, -- compat
    _stderr_part = "", _stderr_full = false,
  }, Client)
end

function M.spawn(opts)
  local stdin = uv.new_pipe(false)
  local stdout = uv.new_pipe(false)
  local stderr = uv.new_pipe(false)

  local c = M._new(opts)
  c.stdin, c.stdout, c.stderr = stdin, stdout, stderr

  local cmd = opts.cmd[1]
  local args = {}
  for i = 2, #opts.cmd do args[i - 1] = opts.cmd[i] end
  local env_list = nil
  if opts.env then
    env_list = {}
    for k, v in pairs(opts.env) do
      table.insert(env_list, k .. "=" .. tostring(v))
    end
  end

  local handle, pid = uv.spawn(cmd, {
    args = args,
    stdio = { stdin, stdout, stderr },
    cwd = opts.cwd,
    env = env_list,
  }, function(code, signal)
    local reason
    if opts.exit_reason then
      local okr, named = pcall(opts.exit_reason, c, code, signal)
      if okr and type(named) == "string" and named ~= "" then reason = named end
    end
    reason = reason or M.exit_reason(code, signal)
    log.warn(exit_line(reason, code, signal))
    c.dead = true
    c.exit = { code = code, signal = signal, reason = reason, t_ns = uv.hrtime() }

    -- The exit is handled here, once, by go(): the client lets go of its job
    -- and the body below runs in the main loop. Every in-flight call is
    -- settled NOW. Without this, a backend that dies on spawn (e.g. ssh
    -- BatchMode refused because no auth master is up yet) leaves callers
    -- hanging until their own timeouts (the explorer waited 35s on a process
    -- that exited in 200ms). on_exit decides what becomes of each call: true
    -- adopts it (a successor sends it, no callback runs), a string fails it
    -- with that text, anything else fails it with the default. A call made
    -- after (or while the exit is held back) goes through _unsent, which uses
    -- the client's not_running_text when on_exit set one.
    local went = false
    local function go()
      if went then return end
      went = true
      c.job = nil
      -- The owner hears of the exit here, the moment it is known (on_gone),
      -- so that it can drop what it keeps of this client, its place in
      -- routing first of all, before anything else runs: the calls in flight
      -- are failed below in a scheduled function, their callbacks may ask for
      -- a backend at once, and functions scheduled earlier (an answer's
      -- callback, an event's handler) run before that one. None of them then
      -- finds a client that no longer runs where a running one is kept.
      -- on_gone runs in a libuv callback: plain Lua only, no vim.fn, no API.
      if c.on_gone then pcall(c.on_gone, code) end
      vim.schedule(function()
        local pending = c.pending
        c.pending = {}
        local disposition = nil
        if c.on_exit then
          local ok, res = pcall(c.on_exit, code, signal, pending)
          if ok then disposition = res else log.error("on_exit: " .. tostring(res)) end
        end
        local default = "backend exited (" .. reason .. ") - not connected? :JupynvimConnect"
        -- Whoever spawned it may know more than the exit does: the text it
        -- gives is what a call that on_exit left undecided fails with.
        if c.exit_text then
          local ok, text = pcall(c.exit_text, code)
          if ok and type(text) == "string" then default = text end
        end
        for id, rec in pairs(pending) do
          local d = type(disposition) == "table" and disposition[id] or nil
          if d == true then
            -- adopted by a successor: its callback is not run here
          elseif type(d) == "string" then
            pcall(rec.cb, d, nil)
          else
            pcall(rec.cb, default, nil)
          end
        end
        -- Calls held for a session restore were never written, so they are not
        -- among the pending ones; they follow the client's fate now. While
        -- Neovim quits nothing is restored, and a callback now would only print
        -- a message on the way out, so they are dropped.
        if vim.v.exiting ~= vim.NIL then c:drop_held() else c:_release_held() end
        -- Calls made while the exit was held back (see below) follow what
        -- on_exit decided, like the held ones, and are dropped the same way.
        local queue = c.exit_queue
        c.exit_queue = nil
        if queue and vim.v.exiting == vim.NIL then
          for _, it in ipairs(queue) do
            local ok, err = pcall(c._unsent, c, it.method, it.params, it.cb, it.now, true, it.check)
            if not ok then log.error("call after exit: " .. tostring(err)) end
          end
        end
      end)
    end
    c._exit_go = go -- a spec asks twice

    pcall(function() if not stdin:is_closing() then stdin:close() end end)
    -- c.handle, not `handle`: a local is not in scope inside the call that
    -- declares it, so closing through that name never ran.
    pcall(function() if not c.handle:is_closing() then c.handle:close() end end)

    -- stdout is read on: what the backend wrote before it exited can still be
    -- in the pipe, and closing it here lost that and the end of file with it
    -- (the library's reader was never freed). It ends at end of file or a read
    -- error (the read callback), or M.STDOUT_GRACE_MS after the last read when
    -- a process that inherited the pipe holds the end back. The client goes
    -- all the same (below): the events read after it are still its notebooks'
    -- own (init.lua, owned_nb).
    if not c.stdout_eof then
      local st = uv.new_timer()
      if st then
        local ms = math.max(0, math.floor(tonumber(M.STDOUT_GRACE_MS) or 250))
        local function due()
          c._stdout_grace = nil
          if not st:is_closing() then st:stop(); st:close() end
          end_stdout(c)
        end
        -- (started again at every read: the grace counts from the last one)
        c._stdout_grace = function() if not st:is_closing() then st:start(ms, 0, due) end end
        c._stdout_grace()
      else
        end_stdout(c)
      end
    end

    -- A backend that answered, or whose stderr is read to the end, is handled
    -- in this turn. One that never answered did not start, and its stderr
    -- says why: it is handled at end of file or, when a process that
    -- inherited the pipe holds that back, M.STDERR_GRACE_MS after the exit.
    -- Until then its job stays set and a call made on it waits (exit_queue),
    -- since with no job the next call would start a second backend.
    if c.heard or c.stderr_eof then
      pcall(function() if not stderr:is_closing() then stderr:close() end end)
      go()
      return
    end
    c.exit_queue = {}
    local timer = uv.new_timer()
    if not timer then
      pcall(function() if not stderr:is_closing() then stderr:close() end end)
      go()
      return
    end
    c._on_stderr_eof = function()
      if not timer:is_closing() then timer:stop(); timer:close() end
      go()
    end
    timer:start(math.max(0, math.floor(tonumber(M.STDERR_GRACE_MS) or 250)), 0, function()
      if not timer:is_closing() then timer:stop(); timer:close() end
      c._on_stderr_eof = nil
      -- what was read is all there is: a held last line is an ordinary one now
      end_stderr(c)
      c.stderr_eof = true
      pcall(function() if not stderr:is_closing() then stderr:close() end end)
      go()
    end)
  end)
  if not handle then
    error("jupynvim: spawn failed: " .. (pid or "?"))
  end
  c.handle, c.pid = handle, pid
  c.job = pid -- compat alias used elsewhere as a truthiness check

  stdout:read_start(function(err, chunk)
    -- end of file or a read error: nothing more will come
    if err or not chunk then
      if err then log.error("stdout read: " .. err) end
      end_stdout(c)
      return
    end
    c:_on_bytes(chunk)
    -- after the exit, the stream's end is waited for from the last read
    local g = c._stdout_grace
    if g then g() end
  end)
  stderr:read_start(function(err, chunk)
    if err or not chunk then
      -- end of file or a read error: nothing more will come. The exit of a
      -- backend that never answered may be waiting for this.
      if err then log.error("stderr read: " .. err) end
      end_stderr(c)
      c.stderr_eof = true
      pcall(function() if not stderr:is_closing() then stderr:close() end end)
      local f = c._on_stderr_eof
      if f then
        c._on_stderr_eof = nil
        f()
      end
      return
    end
    c:_on_stderr(chunk)
  end)

  log.info("jupynvim-core started, pid=" .. pid)
  return c
end

-- A client that answers every call with msg and sends nothing: a backend that
-- cannot be used right now. It has no process; retire(s) turns it into a dead
-- client that forwards to s.
function M.stub(msg)
  return setmetatable({
    blocked = msg, job = true,
    pending = {}, handlers = {}, buf = "", next_id = 1,
    redirect = {}, waiting = {},
  }, Client)
end

-- Stops the backend on purpose: its exit is then no failure to report,
-- and on_gone and on_exit can tell it from a death by `stopping`.
-- Marks the client as stopping, then sends SIGTERM. The exit that follows is
-- the intended one: on_exit reads it through client.stopping, not the code.
-- The signal alone ends the backend: it shuts its kernels down and exits, and
-- the thread that reads its stdin is a plain one that nothing waits for.
-- Stdin stays open so the exit has one cause and names it (SIGTERM). A stop
-- that also closed stdin gave the backend two reasons to end at once, and it
-- took whichever it looked at first, so the exit read as a clean close now
-- and then.
function Client:stop()
  if self.blocked then return end
  self.stopping = true
  if self.handle and not self.handle:is_closing() then
    self.handle:kill("sigterm")
  end
end

-- What the backend writes to stderr: its last line is kept (note_stderr) and
-- every line goes to the log. The read callback and call_blocking both come
-- here.
function Client:_on_stderr(chunk)
  note_stderr(self, chunk)
  for line in chunk:gmatch("[^\n]+") do log.warn("core stderr: " .. line) end
end

-- ── reading the backend's stream ─────────────────────────────────────────
-- The stream is frames of <u32 big endian length><msgpack payload>, read
-- from the pipe in pieces of any size (64 KiB at most). Every byte is copied
-- a bounded number of times however the reads cut the frames: a frame of
-- 8 MB is 128 reads, and joining each read to one growing string (and
-- cutting the rest off after each frame) cost time in the square of the size.
-- Two readers do it, with the same result for every cut of the stream:
--
--   the Lua reader (_read_lua) runs from the start. It keeps the reads in a
--   queue, uses a frame's header once, and joins the pieces of a frame that
--   spans reads with one table.concat;
--
--   the library's reader (libjupynvim's jnv_frames_*, ABI 1.3) takes over at
--   the first read after the library is loaded by something else (this file
--   never loads it: a first load can take tens of milliseconds, which a read
--   callback must not spend). The bytes the Lua reader still holds go to it
--   first, in order, so a frame cut between two reads stays whole across the
--   switch.
--
-- Each payload then goes through vim.mpack.decode (Neovim's C decoder) and
-- _dispatch; a payload that does not decode is logged and skipped.

-- The payload length held by the four bytes at offset `off` of the queue's
-- first chunk (they may continue in the next chunks). At least four bytes wait.
local function header_len(q, qh, off)
  local first = q[qh]
  if #first - off >= 4 then
    local b1, b2, b3, b4 = byte(first, off + 1, off + 4)
    return b1 * 0x1000000 + b2 * 0x10000 + b3 * 0x100 + b4
  end
  local n, got, i, o = 0, 0, qh, off
  while got < 4 do
    local ch = q[i]
    local take = #ch - o
    if take > 4 - got then take = 4 - got end
    for k = o + 1, o + take do n = n * 256 + byte(ch, k) end
    got = got + take
    i = i + 1
    o = 0
  end
  return n
end

-- The payload of the frame at the queue's head, whose `need` bytes (header
-- included) all wait; the frame is used up. A frame inside the first chunk is
-- one string.sub. One that spans chunks is its first piece, the chunks in
-- between whole and its last piece, joined by one table.concat.
local function take_frame(self, need)
  local q, qh, off = self.q, self.qh, self.off
  local first = q[qh]
  local flen = #first
  local last = off + need
  if last <= flen then
    local payload = sub(first, off + 5, last)
    if last == flen then
      q[qh] = nil
      self.qh = qh + 1
      self.off = 0
    else
      self.off = last
    end
    return payload
  end
  local parts, np = {}, 0
  local skip, remaining = 4, need
  local i, o = qh, off
  while remaining > 0 do
    local ch = q[i]
    local here = #ch - o
    local take = remaining < here and remaining or here
    local from = o + 1
    if skip > 0 then
      local s = skip < take and skip or take
      from = from + s
      skip = skip - s
    end
    local to = o + take
    if from <= to then
      np = np + 1
      parts[np] = (from == 1 and to == #ch) and ch or sub(ch, from, to)
    end
    remaining = remaining - take
    if take == here then
      q[i] = nil
      i = i + 1
      o = 0
    else
      o = o + take
    end
  end
  self.qh, self.off = i, o
  return concat(parts, "", 1, np)
end

-- A payload to its notification or response.
function Client:_decode(payload)
  local ok, val = pcall(mpack.decode, payload)
  if ok and val then
    self:_dispatch(val)
  else
    log.warn("decode failed: " .. tostring(val))
  end
end

-- The Lua reader: add one read and dispatch every frame it completes.
function Client:_read_lua(chunk)
  local n = #chunk
  if n == 0 then return end
  local qt = self.qt + 1
  self.q[qt] = chunk
  self.qt = qt
  local avail, need = self.avail + n, self.need
  while true do
    if not need then
      if avail < 4 then break end
      need = 4 + header_len(self.q, self.qh, self.off)
    end
    if avail < need then break end
    local payload = take_frame(self, need)
    avail = avail - need
    -- the state is whole before the payload is handled: a handler that
    -- raises leaves the reader ready for the next frame
    need = nil
    self.avail, self.need = avail, nil
    self:_decode(payload)
  end
  self.avail, self.need = avail, need
  if self.qh > self.qt then self.qh, self.qt = 1, 0 end
end

-- The library's reader when the library is loaded (by something else: this
-- never loads it) and can make one; false when it is loaded and cannot; nil
-- while it is not loaded.
local function library_frames()
  local nat = package.loaded["jupynvim.native"]
  if type(nat) ~= "table" or type(nat.ready) ~= "function" or type(nat.frames) ~= "function" then return nil end
  if not nat.ready() then return nil end
  local ok, fr = pcall(nat.frames)
  return (ok and fr) or false
end

-- Move to the library's reader: what the Lua reader holds goes in first.
function Client:_adopt(fr)
  local q, off = self.q, self.off
  for i = self.qh, self.qt do
    local ch = q[i]
    if i == self.qh and off > 0 then ch = sub(ch, off + 1) end
    fr.push(ch)
  end
  self.q, self.qh, self.qt, self.off, self.avail, self.need = {}, 1, 0, 0, 0, nil
  self.frames = fr
end

-- The library's reader: add one read and dispatch every frame it completes.
function Client:_read_library(chunk)
  local fr = self.frames
  fr.push(chunk)
  local nxt = fr.next
  while true do
    local payload = nxt()
    if not payload then return end
    self:_decode(payload)
  end
end

-- The read callback's body: one read of the backend's stdout.
function Client:_on_bytes(chunk)
  if self.frames == nil and self.reader ~= "lua" then
    local fr = library_frames()
    if fr then
      self:_adopt(fr)
    elseif fr == false then
      -- loaded and no reader to be had: stay on the Lua one, ask no more
      self.reader = "lua"
    end
  end
  if self.frames then return self:_read_library(chunk) end
  return self:_read_lua(chunk)
end

-- The end of the stream: what is held is dropped (a half frame has no end).
function Client:_on_eof()
  if self.frames then
    self.frames.free()
    self.frames = nil
    self.reader = "lua"
  end
  self.q, self.qh, self.qt, self.off, self.avail, self.need = {}, 1, 0, 0, 0, nil
end

local function denil(v)
  if v == vim.NIL then return nil end
  if type(v) == "table" then
    -- shallow normalize for arrays/maps
    for k, x in pairs(v) do
      if x == vim.NIL then v[k] = nil end
    end
  end
  return v
end

function Client:_dispatch(val)
  if type(val) ~= "table" or #val < 3 then
    log.warn("invalid rpc msg: " .. vim.inspect(val):sub(1, 200))
    return
  end
  local kind = val[1]
  self.heard = true   -- the backend is up and speaking msgpack
  if kind == 1 then
    bump(M.stats.inc, "<response>")
    local msgid, err, result = val[2], val[3], val[4]
    err = denil(err)
    result = denil(result)
    local rec = self.pending[msgid]
    self.pending[msgid] = nil
    if rec then
      if rec.blocking and not rec.timed_out then
        -- call_blocking waits in a loop that runs no scheduled callback, so
        -- its answer is set now, not scheduled
        rec.cb(err, result)
      else
        vim.schedule(function() rec.cb(err, result) end)
      end
    end
  elseif kind == 2 then
    local method, params = val[2], val[3]
    if method == "lsp_message" then
      local e = (type(params) == "table" and (params[1] or params)) or {}
      local m = type(e) == "table" and type(e.message) == "table" and e.message.method
      bump(M.stats.inc, "lsp_message:" .. tostring(m or "<response>"))
    else
      bump(M.stats.inc, method)
    end
    if method == "backend_info" then
      -- The first frame of a backend: its pid, version and log path.
      self.info = type(params) == "table" and (params[1] or params) or nil
    end
    local h = self.handlers[method]
    if h then
      vim.schedule(function() h(params) end)
    else
      log.debug("unhandled notification: " .. tostring(method))
    end
  elseif kind == 0 then
    log.warn("unexpected request from core")
  end
end

-- A payload with its 4-byte BE length prefix.
local function frame(payload)
  local n = #payload
  return string.char(
    bit.band(bit.rshift(n, 24), 0xff),
    bit.band(bit.rshift(n, 16), 0xff),
    bit.band(bit.rshift(n,  8), 0xff),
    bit.band(n, 0xff)
  ) .. payload
end

function Client:_write(payload)
  if not self.stdin or self.stdin:is_closing() then return end
  self.stdin:write(frame(payload))
end

-- The one place a request is written.
function Client:_send(method, params, cb)
  stat_out(method, params)
  local id = self.next_id
  self.next_id = id + 1
  self.pending[id] = { cb = cb, method = method, params = params }
  local payload = mpack.encode({ 0, id, method, { params or vim.empty_dict() } })
  self:_write(payload)
end

-- A call this client cannot send: forwarded to its successor, queued while it
-- recovers (set_successor sends it), or failed. The call first takes this
-- client's own session mapping, so a stale id that a restore on this client
-- renamed reaches the next backend under its current name, however many dead
-- clients it crosses. `now` keeps call_now's skip of the queues of the
-- redirect when the call is forwarded or released later. `late` says the call
-- is already off the caller's stack (Client:_call schedules the dead branch),
-- so a failure is reported at once instead of one more turn later. A call
-- that fails gets the client's not_running_text when its on_exit set one (a
-- backend that did not start names the way back), else rpc.lua's own line.
function Client:_unsent(method, params, cb, now, late, check)
  params = self:_mapped(params)
  if self.successor then
    if check then return self.successor:call_checked(method, params, cb, check) end
    if now then return self.successor:call_now(method, params, cb) end
    return self.successor:call(method, params, cb)
  end
  if self.recovering then
    local w = self.waiting
    w[#w + 1] = { method = method, params = params, cb = cb, now = now, check = check }
    return
  end
  local msg = self.not_running_text or NOT_RUNNING
  if late then return cb(msg, nil) end
  return fail_later(cb, msg)
end

-- The params of a call with its session id mapped through the restores of this
-- client: an id that a restore replaced becomes the id the session has now.
-- Without such a restore (or without a session id) they are returned as they are.
function Client:_mapped(params)
  local sid = type(params) == "table" and params.session_id or nil
  local r = sid ~= nil and self.redirect[sid] or nil
  if r and r.new ~= nil and sid ~= r.new then return with_session(params, r.new) end
  return params
end

-- Sends a call. Order: a blocked client fails it; a dead client decides one
-- turn of the loop later (see below); then a session held by hold() is
-- checked: a failed hold fails it, a hold that still waits queues it (unless
-- `now`; a kernel call also waits while a released stop or start is out, see
-- _flush), and a restored session takes the call with its new id.
--
-- A dead client does not decide at once. Its exit callback sets `dead` before
-- on_exit has run (on_exit runs from a scheduled function and is what sets
-- `recovering` or the successor), and a callback already queued for the same
-- turn, such as the reply a call was waiting for, runs in between. A call made
-- there must see what on_exit decided, so the decision is scheduled behind it.
-- When the exit is held back to read stderr (exit_queue is set, see M.spawn)
-- the call waits for on_exit however long that takes, then follows its
-- decision.
function Client:_call(method, params, cb, now, check)
  cb = cb or noop
  if self.blocked then return fail_later(cb, self.blocked) end
  if self.dead then
    local q = self.exit_queue
    if q then
      q[#q + 1] = { method = method, params = params, cb = cb, now = now, check = check }
      return
    end
    return vim.schedule(function() self:_unsent(method, params, cb, now, true, check) end)
  end
  local sid = type(params) == "table" and params.session_id or nil
  local r = sid ~= nil and self.redirect[sid] or nil
  if r then
    if r.fail then return fail_later(cb, r.fail) end
    if not now and (r.new == nil or ((r.wait == "kernel" or r.turn) and M.KERNEL_METHODS[method])) then
      local q = r.queue
      q[#q + 1] = { method = method, params = params, cb = cb, check = check }
      return
    end
    if r.new ~= nil and sid ~= r.new then params = with_session(params, r.new) end
  end
  return self:_send(method, params, cb)
end

function Client:call(method, params, cb)
  return self:_call(method, params, cb, false)
end

-- Like call, but a held session does not queue the call: it is sent now. The
-- id of a restored session is still replaced and a failed session still fails
-- the call; only the waiting is skipped.
function Client:call_now(method, params, cb)
  return self:_call(method, params, cb, true)
end

-- Like call, with a check that runs when a hold releases the call (Client:_flush)
-- and not before: when it answers true the call is not sent and its callback is
-- run with (nil, { skipped = true }). A call that is sent at once is not
-- checked: its caller decided when it made it. This is how a start the user
-- made while a restart's kernel was starting finds, when it goes out, that the
-- kernel runs by now (the backend's start_kernel replaces a running kernel).
function Client:call_checked(method, params, cb, check)
  return self:_call(method, params, cb, false, check)
end

-- The id a session has on this client: the one a restore of it gave, else its own.
local function current_sid(self, sid)
  local r = sid ~= nil and self.redirect[sid] or nil
  if r and r.new ~= nil then return r.new end
  return sid
end

-- Whether the kernel calls of session sid wait for something on this client or
-- on the one that takes over from it: a restore that has not answered, the
-- restored session's kernel start (kernel_ready), a kernel stop, start or
-- restart that went out and is not answered. A dead client answers for its
-- successor, and for itself while it recovers (its calls wait for the new
-- backend). A blocked client, a failed hold and a session nothing holds are not
-- held.
function Client:held_kernel(sid)
  if self.blocked then return false end
  if self.dead then
    if self.successor then return self.successor:held_kernel(current_sid(self, sid)) end
    return self.recovering == true
  end
  local r = sid ~= nil and self.redirect[sid] or nil
  if not r or r.fail then return false end
  return r.new == nil or r.wait == "kernel" or r.turn == true
end

-- Takes back the calls of `method` that wait for session sid (in its hold, and
-- on a dead client in the queues of its exit and its recovery, then on its
-- successor): none is sent, each is answered with `value` as an error, in the
-- order they were made. Returns how many were taken.
function Client:take_back(sid, method, value)
  local taken, more = {}, 0
  local function drop(list, mine)
    local keep = {}
    for _, it in ipairs(list) do
      if it.method == method and mine(it) then taken[#taken + 1] = it.cb else keep[#keep + 1] = it end
    end
    return keep
  end
  local want = current_sid(self, sid)
  local function of_session(it)
    local p = it.params
    return type(p) == "table" and current_sid(self, p.session_id) == want
  end
  local r = sid ~= nil and self.redirect[sid] or nil
  if r then r.queue = drop(r.queue, function() return true end) end
  if self.dead then
    if self.exit_queue then self.exit_queue = drop(self.exit_queue, of_session) end
    self.waiting = drop(self.waiting, of_session)
    if self.successor then more = self.successor:take_back(want, method, value) end
  end
  for _, cb in ipairs(taken) do fail_later(cb, value) end
  return #taken + more
end

-- Wait for the answer in vim.wait, which runs the event loop: every callback
-- queued before it runs in the wait. A call that timed out reports its answer,
-- when it comes, to on_late(err, result) (scheduled, like any callback).
function Client:call_sync(method, params, timeout_ms, on_late)
  timeout_ms = timeout_ms or 5000
  local done, timed_out, err_out, result_out = false, false, nil, nil
  self:call(method, params, function(err, result)
    if timed_out then
      if on_late then on_late(err, result) end
      return
    end
    err_out, result_out = err, result
    done = true
  end)
  vim.wait(timeout_ms, function() return done end, 5)
  if not done then
    timed_out = true
    return "timeout", nil
  end
  return err_out, result_out
end

local EXITED = "backend exited"

-- libuv's name for a failed call: luv returns nil, "EAGAIN: text", "EAGAIN".
local function errname(err, name)
  if type(name) == "string" then return name end
  return type(err) == "string" and err:match("^(%u[%u%d_]*):") or nil
end
local function again(name) return name == "EAGAIN" or name == "EWOULDBLOCK" end

-- A request answered without the event loop: nothing queued (a vim.schedule,
-- a timer, a callback of an earlier call) runs before it returns. It writes
-- the request with try_write and reads the answer from the backend's stdout
-- itself, sleeping 1 ms between reads, until the answer is there, timeout_ms
-- has passed or the backend is gone. Everything it reads goes through
-- _on_bytes, so the answers and notifications that come with its own are
-- dispatched as always (their callbacks run once the event loop is back).
-- Returns err, result like call_sync; "timeout" when not answered in time,
-- and then on_late(err, result) gets the answer if it comes. A third value
-- says who decided: true when the backend answered (its error is its own
-- word, a file it cannot read, say), false when no answer came (an exit, a
-- pipe error, the timeout), nil when the call went by call_sync.
-- It needs a client that sends at once (one Client:_call would send straight
-- to _send: not blocked, not dead, its session not held), the event loop's own
-- write path idle (a request still queued must go first) and a unix fd to
-- read: otherwise, in a fast event or on Windows it is call_sync, which takes
-- the client's usual path (a successor, a hold, a recovery queue).
function Client:call_blocking(method, params, timeout_ms, on_late)
  timeout_ms = timeout_ms or 5000
  local sid = type(params) == "table" and params.session_id or nil
  local why
  if self.blocked or self.dead then
    why = "the client does not send at once"
  elseif sid ~= nil and self.redirect[sid] then
    why = "its session is held or restored"
  elseif not (self.stdin and self.stdout and self.stderr) then
    why = "no pipes"
  elseif self.stdin:is_closing() or self.stdout:is_closing() then
    why = "its pipes are closing"
  elseif vim.in_fast_event() then
    why = "in a fast event"
  elseif vim.fn.has("win32") == 1 then
    why = "on windows"
  elseif self.stdin:get_write_queue_size() > 0 then
    why = "a request is still queued"
  end
  local fd = not why and self.stdout:fileno() or nil
  if not why and not fd then why = "no stdout fd" end
  if why then
    log.debug("call_blocking " .. method .. ": using call_sync, " .. why)
    return self:call_sync(method, params, timeout_ms, on_late)
  end
  -- stderr is read too while waiting: a backend blocked on a full stderr pipe
  -- answers nothing, and nothing else would empty it
  local efd = not self.stderr:is_closing() and self.stderr:fileno() or nil

  stat_out(method, params)
  local id = self.next_id
  self.next_id = id + 1
  local data = frame(mpack.encode({ 0, id, method, { params or vim.empty_dict() } }))
  -- the call's record, as _send makes one (recovery reads method and params):
  -- its answer is set on it (see _dispatch); once it timed out, the answer
  -- (or the failure an exit gives it) goes to on_late
  local slot = { method = method, params = params, blocking = true }
  slot.cb = function(err, result)
    if slot.timed_out then
      if on_late then on_late(err, result) end
    else
      slot.done, slot.err, slot.result = true, err, result
    end
  end
  self.pending[id] = slot

  local total, off = #data, 0
  local deadline = uv.hrtime() + timeout_ms * 1e6
  while true do
    local busy = false
    -- what is left of the request
    if off < total then
      -- a slice at a time: a pipe takes a few KB, copying all that is left
      -- on every try would cost more than the wait
      local n, werr, wname = self.stdin:try_write(data:sub(off + 1, off + 65536))
      if n then
        off = off + n
        busy = n > 0
      else
        local name = errname(werr, wname)
        if not again(name) then
          self.pending[id] = nil
          if name == "EPIPE" or name == "ECONNRESET" then return EXITED, nil, false end
          return tostring(werr), nil, false
        end
      end
    end
    -- what the backend has said. This also runs while the request is only
    -- partly written: a backend that waits to write its own output before it
    -- reads more of ours would otherwise wait on us for ever.
    local chunk, rerr, rname = uv.fs_read(fd, 65536, -1)
    if chunk == nil then
      local name = errname(rerr, rname)
      if not again(name) then
        self.pending[id] = nil
        return tostring(rerr), nil, false
      end
    elseif chunk == "" then
      self.pending[id] = nil
      return EXITED, nil, false
    else
      self:_on_bytes(chunk)
      if slot.done then return slot.err, slot.result, true end
      busy = true
    end
    if uv.hrtime() >= deadline then
      slot.timed_out = true
      -- the rest of a request cut by the deadline still goes out, in order,
      -- by the event loop's own writer
      if off < total then self.stdin:write(data:sub(off + 1)) end
      return "timeout", nil, false
    end
    if not busy then
      if efd then
        local echunk, eerr, ename = uv.fs_read(efd, 65536, -1)
        if echunk == nil then
          if not again(errname(eerr, ename)) then efd = nil end
        elseif echunk == "" then
          efd = nil
        else
          self:_on_stderr(echunk)
          busy = true
        end
      end
      if not busy then uv.sleep(1) end
    end
  end
end

function Client:notify(method, params)
  if self.blocked then return end
  if self.dead then
    if self.successor then return self.successor:notify(method, params) end
    return
  end
  stat_out(method, params)
  local payload = mpack.encode({ 2, method, { params or vim.empty_dict() } })
  self:_write(payload)
end

function Client:on(method, handler)
  self.handlers[method] = handler
end

-- Holds the calls of session `sid` (the id a restore replaces) until
-- restored(sid, new): they wait, in order. With kernel set, the kernel-class
-- calls also wait until kernel_ready. The redirect stays, so a later call that
-- still carries the old id reaches the restored session.
--
-- Holding a session that is already held (a recovery started again while the
-- first is in flight) keeps the calls queued under the first hold: they join
-- the new record, and every id the first one knew maps to the newest restore.
function Client:hold(sid, kernel)
  local r = { old = sid, wait = "doc", kernel = kernel and true or false, queue = {} }
  local prev = self.redirect[sid]
  if prev then
    r.queue, prev.queue = prev.queue, {}
    for k, v in pairs(self.redirect) do
      if v == prev then self.redirect[k] = r end
    end
  end
  self.redirect[sid] = r
end

-- A queued call sent again through call, or call_checked when it carries a check.
local function send_again(self, it, cb)
  if it.check then return self:call_checked(it.method, it.params, cb, it.check) end
  return self:call(it.method, it.params, cb)
end

-- Releases the queued calls of r in order. Each goes through call again, so a
-- call the hold still keeps is queued again, in its place in the order.
--
-- A kernel stop, start or restart that goes out takes a turn (r.turn): the
-- kernel calls after it, and those made until it is answered, are queued
-- again behind it, so a run made after the user's stop finds no kernel and
-- one made after a start runs on that kernel. Calls that are no kernel calls
-- (an edit, a save) go on. Its answer runs its own callback first, so what
-- that sends at once (the editor's setup after a start goes with call_now)
-- goes ahead of the calls it held; then the release goes on, also when that
-- callback raised, and the error goes on to the caller. A second stop or
-- start the turn queues again takes its own turn when it goes out.
function Client:_flush(r)
  local q = r.queue
  if #q == 0 then return end
  r.queue = {}
  for _, it in ipairs(q) do
    -- a call that carries a check is asked now, as it goes out
    local skip = false
    if it.check then
      local ok, res = pcall(it.check)
      skip = ok and res == true
    end
    if skip then
      pcall(it.cb, nil, { skipped = true })
    elseif M.KERNEL_TURNS[it.method] and not r.wait then
      send_again(self, it, function(...)
        r.turn = nil
        local ok, err = pcall(it.cb, ...)
        self:_flush(r)
        if not ok then error(err, 0) end
      end)
      r.turn = true
    else
      send_again(self, it, it.cb)
    end
  end
end

-- The session was restored as `new`: the held calls go out with the new id.
function Client:restored(old, new)
  local r = self.redirect[old]
  if not r then
    r = { old = old, kernel = false, queue = {} }
    self.redirect[old] = r
  end
  r.new = new
  self.redirect[new] = r
  r.wait = r.kernel and "kernel" or nil
  self:_flush(r)
end

-- The kernel of a restored session is running: the kernel-class calls go out.
function Client:kernel_ready(sid)
  local r = self.redirect[sid]
  if not r then return end
  r.wait = nil
  self:_flush(r)
end

-- The restore failed: the held calls fail with msg, and so does every later
-- call on that session id (none of them is sent).
function Client:restore_failed(sid, msg)
  local r = self.redirect[sid]
  if not r then
    r = { old = sid, kernel = false, queue = {} }
    self.redirect[sid] = r
  end
  r.fail = msg
  local q = r.queue
  r.queue = {}
  for _, it in ipairs(q) do fail_later(it.cb, msg) end
end

-- A dead client's held calls (Client:hold) follow the client: each goes through
-- _unsent, so it reaches the successor, waits while the client recovers, or
-- fails. A session that was restored has its new id by now, which _unsent puts
-- on the call: it is the id the next backend holds the session under.
function Client:_release_held()
  local seen = {}
  for _, r in pairs(self.redirect) do
    if not seen[r] then
      seen[r] = true
      local q = r.queue
      r.queue = {}
      for _, it in ipairs(q) do self:_unsent(it.method, it.params, it.cb, nil, nil, it.check) end
    end
  end
end

-- Neovim is quitting: the held calls are discarded and no callback runs for
-- them (the in-flight calls of an exit during a quit are dropped the same way).
function Client:drop_held()
  for _, r in pairs(self.redirect) do r.queue = {} end
end

-- The client takes over every call of this dead client: the ones queued while
-- it recovers are sent to s now, and later ones are forwarded to it.
function Client:set_successor(s)
  self.successor = s
  self.recovering = nil
  local w = self.waiting
  self.waiting = {}
  for _, it in ipairs(w) do
    if it.check then
      s:call_checked(it.method, it.params, it.cb, it.check)
    elseif it.now then
      s:call_now(it.method, it.params, it.cb)
    else
      s:call(it.method, it.params, it.cb)
    end
  end
end

-- Stubs only: the stub becomes a dead client whose successor is s, so every
-- stale reference to it (or to a dead client that forwards to it) reaches s.
function Client:retire(s)
  self.blocked = nil
  self.dead = true
  self.job = nil
  self:set_successor(s)
end

return M
