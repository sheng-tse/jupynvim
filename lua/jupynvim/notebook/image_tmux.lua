-- tmux and the pictures: what tmux shows of the pane the editor runs in, and what it needs of us when that changes.
--
-- tmux passes an image to the terminal only while it shows the pane: a pane in a window that is not current, a
-- sibling zoomed over it, a pane in copy mode, and a session no client shows drop every escape the pane's program
-- writes for the terminal, and a terminal that attaches later was never sent what the others got. This module asks
-- tmux about the pane and gives image.lua what changed:
--
--   hidden      the pane is not shown (see hidden_of): graphics writes are held until it is (image.lua's
--               writes_held), and what finished in the last second counts as not sent (the race between the pane
--               being hidden and this editor learning of it)
--   enter       a client that was not there before (an attach, a second terminal, switch-client back in): the
--               terminal has nothing of ours, so what is on screen is sent again (M._ui_enter)
--   names       the terminals of the clients (the identity: image_term.lua)
--   passthrough allow-passthrough: off means no image reaches any terminal (text mode and one message)
--   answers     whether the terminal's answers come to this pane (see answers_of): tmux hands the answer to a request
--               wrapped for the terminal to the active pane of the window, so a request that wants one is written only
--               while it is this pane (image.lua's R.answers_here: the medium question, the animation fence, the
--               wrapped pace request of an upload)
--
-- One tmux process asks all of it (display-message, list-clients), at most one at a time and at most five a
-- second; a request that comes meanwhile is one run after it. Hooks make tmux tell the editor: an entry in each of
-- a few hook tables that sends this editor SIGWINCH, tagged `: jupynvim-<pid>` so that it is found again and
-- removed at the end (the entries of an editor that is gone are removed by the next one). The entries go in the
-- global table, appended after the user's own: a session's table that had none would take the place of the user's
-- global hooks for that session, and would keep doing so after our entry was removed. A session that has a table of
-- its own for a hook gets ours too, or the global one would not run there.
--
-- Setting a hook has a cost: after every set-hook tmux redraws each client, and while a client's redraw waits for the
-- terminal to read what tmux already holds for it, tmux drops the pane's passthrough to that client (image.lua,
-- "tmux's redraw after the editor sets a hook"). So the hooks go in at the first answer, before anything is written
-- for the terminal: graphics writes are held from the start of the install (image.lua's M._tmux_settle), and the first
-- answer is let known (ready, when_ready: the question to the terminal waits for it) only once a fence written after
-- the last set-hook has been seen at the terminal (image.lua's M._tmux_fence).
--
-- Not in tmux (no $TMUX, or JUPYNVIM_DISABLE_TMUX_PASSTHROUGH set) or with no $TMUX_PANE to name the pane: nothing
-- here runs, and image.lua behaves as it does outside tmux.

local M = {}

-- The tmux program, a list of words (a spec puts a scripted one here).
M._cmd = { "tmux" }
-- The image module this one tells (nil: jupynvim.notebook.image, loaded when needed; a spec puts a stand-in here).
M._img = nil
M._now = function() return vim.uv.hrtime() / 1e6 end

-- at most 5 queries a second (B7): 210 ms between two starts, so that the time a process takes to start cannot
-- put a sixth in one second
M.GAP_MS = 210
-- what finished this long before a pane was found hidden counts as not sent
M.RECENT_MS = 1000
-- while allow-passthrough is off the state is asked again this often, until it is on or no image entry is left
M.POLL_MS = 3000
-- a client tmux has had no terminal name from yet (the answer to its XTVERSION request is still on its way; no
-- hook says when it comes) is looked at again this often, this many times
M.PENDING_MS = 250
M.PENDING_MAX = 12
-- the end: all the waiting there is for tmux at :qa
M.EXIT_MS = 400
M.QUERY_TIMEOUT_MS = 3000

-- The hook tables: the five of the plan, in the order of the age of the hook (a tmux that does not know one stops the
-- list there, so the oldest come first), the pane's mode, and the pane that has the focus. A sibling zoomed and
-- unzoomed is a layout change; a pane in copy mode is a mode change (tmux 3.5a probes: tests/spec and the screen test
-- copy_mode); the focus moving between the panes of a window, with select-pane, split-window or kill-pane, is
-- window-pane-changed (measured on tmux 3.2a, 3.3a and 3.5a), which decides who the terminal's answers go to. It is
-- the last: it is the newest.
M.HOOKS = { "client-attached", "client-detached", "client-session-changed", "session-window-changed",
            "window-layout-changed", "pane-mode-changed", "window-pane-changed" }

-- #{allow-passthrough} is empty in a tmux that has no such option (before 3.3), #{window_active_clients} before 3.2
local FMT_S = table.concat({ "S", "#{session_id}", "#{window_active_clients}", "#{window_zoomed_flag}", "#{pane_active}",
  "#{pane_in_mode}", "#{version}", "#{session_attached}", "#{window_active}", "#{allow-passthrough}" }, "\t")
local FMT_C = table.concat({ "C", "#{client_pid}", "#{client_tty}", "#{client_termtype}", "#{client_created}" }, "\t")
local SEP_W, SEP_S = "JNV-SEP-W", "JNV-SEP-S"

M.state = { known = false, passthrough = "", clients = {}, names = {}, visible = true, hidden = false }

-- (one table for the rest: nothing here is for another module. settling: the install has begun and its fence has not
-- ended; settled: how it ended; gen: a start's number, so that what an earlier start set going does nothing after it)
local Q = { started = false, running = false, rerun = false, last = -1e9, first_done = false, waiters = {},
            hooks_state = nil, hooks_err = nil, pending = 0, runs = 0, procs = {}, settling = false, settled = nil,
            gen = 0 }

local function env_set(name)
  local v = vim.env[name]
  return v ~= nil and v ~= ""
end

-- In tmux, and not switched off (JUPYNVIM_DISABLE_TMUX_PASSTHROUGH, for a TMUX inherited from outside one).
function M.active()
  return env_set("TMUX") and not env_set("JUPYNVIM_DISABLE_TMUX_PASSTHROUGH")
end

local function target()
  local p = vim.env.TMUX_PANE
  if p ~= nil and p ~= "" then return p end
end

-- Can tmux be asked about this pane at all?
local function usable() return M.active() and target() ~= nil end

local function img() return M._img or require("jupynvim.notebook.image") end

local function log_warn(msg)
  local ok, log = pcall(require, "jupynvim.log")
  if ok and type(log) == "table" and log.warn then pcall(log.warn, msg) end
end

-- ── what tmux prints ──

-- The state out of tmux's output: the line "S" (the pane and its window, session and option) and a line "C" for
-- each client of the session. nil when there is no state line.
function M.parse(out)
  local st
  local clients, names, unnamed = {}, {}, 0
  for line in tostring(out or ""):gmatch("[^\r\n]+") do
    local f = vim.split(line, "\t", { plain = true })
    if f[1] == "S" and not st then
      local pass = f[10]
      st = {
        session = f[2],
        wac = tonumber(f[3]),
        zoomed = f[4] == "1",
        pane_active = f[5] ~= "0",
        in_mode = (tonumber(f[6]) or 0) > 0,
        version = (f[7] ~= nil and f[7] ~= "") and f[7] or nil,
        attached = tonumber(f[8]),
        window_active = f[9] == "1",
        -- (an option that is not there, before tmux 3.3, counts as allowed)
        passthrough = (pass == "on" or pass == "off" or pass == "all") and pass or "",
      }
    elseif f[1] == "C" then
      local c = { pid = f[2] or "", tty = f[3] or "", termtype = f[4] or "", created = f[5] or "" }
      c.key = c.pid .. ":" .. c.tty .. ":" .. c.created
      clients[#clients + 1] = c
      if c.termtype ~= "" then names[#names + 1] = c.termtype else unnamed = unnamed + 1 end
    end
  end
  if not st or not st.session or st.session == "" then return nil end
  st.clients, st.names, st.unnamed = clients, names, unnamed
  return st
end

-- Does tmux keep the pane's escapes from the terminal? (true or false, and why). Measured on tmux 3.5a:
--   - a window that is not the one the client shows drops them with allow-passthrough on (all passes them), and
--     so does a sibling zoomed over the pane; a pane in copy mode drops them whatever the option says; a popup
--     over the pane does not
--   - nothing is held when no client is attached: the writes go nowhere, a client that attaches is sent
--     everything (that is also what a detached tmux in a test, or an editor served to a UI outside tmux, needs)
function M.hidden_of(st)
  if #(st.clients or {}) == 0 then return false, "no client is attached" end
  if st.in_mode then return true, "the pane is in copy mode" end
  if st.passthrough == "all" then return false, "allow-passthrough all" end
  local wac = st.wac
  -- (before tmux 3.2: no count of the clients that show the window; the window being the session's current one
  -- is the same thing for a session whose clients all show its current window)
  if wac == nil then wac = st.window_active and 1 or 0 end
  if wac == 0 then return true, "its window is not the one shown" end
  if st.zoomed and not st.pane_active then return true, "a sibling pane is zoomed" end
  return false, "the pane is shown"
end

-- Does the terminal's answer to a request wrapped for it come to this pane? (true or false). Measured on tmux 3.2a, 3.3a
-- and 3.5a: tmux hands the outer terminal's answer to a wrapped a=q or a wrapped DSR to the active pane of the window the
-- client shows, and never to the pane that asked while another pane is active (that pane reads the answer as typed text).
-- So: a client shows the window, this pane is the active one and is not in a mode (a pane in a mode is not given
-- terminal input). Raw requests tmux answers itself, and what is written with q=2 asks for no answer.
function M.answers_of(st)
  if #(st.clients or {}) == 0 then return false end
  if not st.pane_active or st.in_mode then return false end
  -- (before tmux 3.2: no count of the clients that show the window; the window being the session's current one is the
  -- same thing, as in hidden_of)
  local wac = st.wac
  if wac == nil then wac = st.window_active and 1 or 0 end
  return wac > 0
end

-- ── asking tmux ──

local function command(args)
  local cmd = vim.deepcopy(M._cmd)
  vim.list_extend(cmd, args)
  return cmd
end

local function spawn(args, cb)
  local obj
  local ok, res = pcall(vim.system, command(args), { text = true, timeout = M.QUERY_TIMEOUT_MS }, function(r)
    vim.schedule(function()
      for i = #Q.procs, 1, -1 do
        if Q.procs[i] == obj then table.remove(Q.procs, i) end
      end
      cb(r)
    end)
  end)
  if not ok then
    vim.schedule(function() cb({ code = -1, stdout = "", stderr = tostring(res) }) end)
    return nil
  end
  obj = res
  Q.procs[#Q.procs + 1] = obj
  return obj
end

local function state_args()
  local t = target()
  return { "display-message", "-p", "-t", t, FMT_S, ";", "list-clients", "-t", t, "-F", FMT_C }
end

-- tmux's answer: the state is applied, the first answer is let known, a run asked for meanwhile follows
local function first_answer()
  if Q.first_done then return end
  Q.first_done = true
  local waiters = Q.waiters
  Q.waiters = {}
  for _, fn in ipairs(waiters) do pcall(fn) end
end

local function schedule_run(wait)
  if Q.gap_timer then return end
  Q.gap_timer = vim.uv.new_timer()
  Q.gap_timer:start(math.max(1, math.ceil(wait)), 0, vim.schedule_wrap(function()
    if Q.gap_timer then Q.gap_timer:stop(); Q.gap_timer:close(); Q.gap_timer = nil end
    if Q.started and Q.rerun then
      Q.rerun = false
      M.refresh("rerun")
    end
  end))
end

local function done(r)
  Q.running = false
  if not Q.started then return end
  local st = r.code == 0 and M.parse(r.stdout) or nil
  if st then
    Q.failed = nil
    -- (whatever goes wrong in what the answer sets off, the first answer is let known and the next run follows)
    local ok, err = pcall(M._apply, st)
    if not ok then log_warn("tmux state: " .. tostring(err)) end
  else
    if not Q.failed then log_warn("tmux state: no answer (" .. tostring(r.code) .. "): " .. tostring(r.stderr):sub(1, 200)) end
    Q.failed = true
  end
  -- (the install that the first answer began lets it be known once its fence has ended: settle_end)
  if not Q.settling then first_answer() end
  if Q.rerun then
    Q.rerun = false
    M.refresh("rerun")
  end
end

-- Ask tmux for the state again (why: for a log). At most one run at a time and one every GAP_MS: a request that
-- comes meanwhile sets the rerun flag, and one run follows.
function M.refresh(why)
  if not Q.started or not usable() then return end
  if Q.running then Q.rerun = true; return end
  local wait = Q.last + M.GAP_MS - M._now()
  if wait > 0 then
    Q.rerun = true
    schedule_run(wait)
    return
  end
  Q.rerun = false
  Q.running = true
  Q.last = M._now()
  Q.runs = Q.runs + 1
  Q.why = why
  -- (stop() waits for the process, but its answer is handled on the main loop: when a start came in between, the
  -- answer is an earlier start's and does nothing, or it would apply that tmux's state and end the new run's)
  local gen = Q.gen
  if not spawn(state_args(), function(r) if Q.gen == gen then done(r) end end) then return end
end

-- Has tmux answered once (or can it not be asked)? Until then the pane's visibility, the option and the clients'
-- names are not known, and the question to the terminal waits (image.lua's probe_medium). The hooks the first answer
-- installs are part of it: it is let known once they are in and the redraw they make is over (settle_end).
function M.ready() return not Q.started or Q.first_done or not usable() end
function M.when_ready(fn)
  if M.ready() then fn() else Q.waiters[#Q.waiters + 1] = fn end
end

-- ── what a change does ──

local function poll_arm()
  if Q.poll then return end
  Q.poll = vim.uv.new_timer()
  Q.poll:start(M.POLL_MS, M.POLL_MS, vim.schedule_wrap(function()
    local stop = M.state.passthrough ~= "off" or not Q.started
    if not stop then
      local ok, has = pcall(function() return img()._has_entries() end)
      stop = not (ok and has)
    end
    if stop then
      if Q.poll then Q.poll:stop(); Q.poll:close(); Q.poll = nil end
      return
    end
    M.refresh("poll")
  end))
end

-- An image entry was asked for while allow-passthrough is off: the poll runs again (it stops with none left).
function M.poke()
  if Q.started and M.state.passthrough == "off" then poll_arm() end
end

local function pending_arm()
  if Q.pending_timer then return end
  Q.pending_timer = vim.uv.new_timer()
  Q.pending_timer:start(M.PENDING_MS, 0, vim.schedule_wrap(function()
    if Q.pending_timer then Q.pending_timer:stop(); Q.pending_timer:close(); Q.pending_timer = nil end
    M.refresh("names")
  end))
end

function M._apply(st)
  local prev = M.state
  local hidden, why = M.hidden_of(st)
  st.known, st.hidden, st.visible, st.why = true, hidden, not hidden, why
  st.answers = M.answers_of(st)
  local enter = false
  if prev.known then
    local seen = {}
    for _, c in ipairs(prev.clients) do seen[c.key] = true end
    for _, c in ipairs(st.clients) do
      if not seen[c.key] then enter = true end
    end
  end
  st.names_key = table.concat(st.names, "\n")
  M.state = st
  local I = img()
  -- the terminals' names first: what the pictures are depends on them (identity)
  if not prev.known or prev.names_key ~= st.names_key then pcall(I._set_client_names, st.names) end
  -- how many terminals show the pane (two or more: no shared memory or file, which one of them would take)
  if not prev.known or #prev.clients ~= #st.clients then pcall(I._tmux_clients, #st.clients) end
  -- the option
  if not prev.known then
    pcall(I._tmux_pass, st.passthrough, nil)
  elseif st.passthrough ~= prev.passthrough then
    pcall(I._tmux_pass, st.passthrough, prev.passthrough)
  end
  -- the pane shown or hidden, and a terminal that has nothing of ours
  if hidden ~= (prev.hidden or false) or enter then
    pcall(I._tmux_state, { hidden = hidden, enter = enter or nil, recent_ms = M.RECENT_MS })
  end
  -- names that have not come yet
  if enter then Q.pending = 0 end
  if st.unnamed > 0 then
    if Q.pending < M.PENDING_MAX then Q.pending = Q.pending + 1; pending_arm() end
  else
    Q.pending = 0
  end
  -- who the terminal's answers go to (last: what is owed to the terminal is asked once the state above is in place)
  if not prev.known or prev.answers ~= st.answers then pcall(I._tmux_answers, st.answers) end
  if st.passthrough == "off" then poll_arm() end
  if Q.hooks_state == nil and st.session then M._install() end
end

-- ── the hooks ──

function M.hook_command(pid)
  return ('run-shell -b "kill -WINCH %d 2>/dev/null; : jupynvim-%d"'):format(pid, pid)
end

-- The entries tagged with an editor's pid in a listing of show-hooks -g, show-hooks -gw (the hooks of a window and
-- of a pane, which tmux keeps in a table of their own: window-layout-changed, pane-mode-changed) and
-- show-hooks -t SESSION, each part ended by a line SEP: { { scope = "-g" or the session, name, idx, pid } }, and the
-- hooks the session has a table of its own for.
local function parse_hooks(out, session)
  local mine, session_has = {}, {}
  local scope = "-g"
  for line in tostring(out or ""):gmatch("[^\r\n]+") do
    if line == SEP_S then
      scope = session
    elseif line ~= SEP_W then
      local name, idx, cmd = line:match("^([%w%-]+)%[(%d+)%]%s+(.*)$")
      if not name then name = line:match("^([%w%-]+)%s*$") end
      if name and scope ~= "-g" then session_has[name] = true end
      local pid = cmd and cmd:match('jupynvim%-(%d+)"')
      if pid then mine[#mine + 1] = { scope = scope, name = name, idx = tonumber(idx), pid = tonumber(pid) } end
    end
  end
  return mine, session_has
end

-- (a tmux before 3.2 has no show-hooks -w: its listing leaves that part out, and a window's hooks are not there)
local function listing_args(session, windows)
  local a = { "show-hooks", "-g", ";", "display-message", "-p", SEP_W, ";" }
  if windows then vim.list_extend(a, { "show-hooks", "-gw", ";" }) end
  vim.list_extend(a, { "display-message", "-p", SEP_S, ";", "show-hooks", "-t", session })
  return a
end

local function unset_args(items, session)
  local a = {}
  for i, it in ipairs(items) do
    if i > 1 then a[#a + 1] = ";" end
    vim.list_extend(a, { "set-hook", "-u" })
    if it.scope == "-g" then a[#a + 1] = "-g" else vim.list_extend(a, { "-t", session }) end
    a[#a + 1] = ("%s[%d]"):format(it.name, it.idx)
  end
  return a
end

-- An entry whose editor is gone (kill(pid, 0) says no such process: a process of another user, EPERM, is there), or
-- is this very editor (an earlier start of ours).
local function dead_or_ours(pid)
  if pid == vim.fn.getpid() then return true end
  local ok, _, name = vim.uv.kill(pid, 0)
  return ok == nil and name == "ESRCH"
end

-- The install is over (how: why the writes go again, for :checkhealth and the tests): the graphics writes go, and the
-- first answer is let known (the question to the terminal and the first upload wait for it).
local function settle_end(how)
  if not Q.settling then return end
  Q.settling, Q.settled = false, how
  pcall(function() img()._tmux_settle(false) end)
  first_answer()
end

-- After the last set-hook of the install, whatever its outcome (a command that failed may have run the ones before it,
-- and each made tmux redraw): image.lua's fence, which calls back once tmux is seen to pass the pane's writes again (or
-- once it stops waiting for that).
local function settle_fence()
  local gen = Q.gen
  local fence = img()._tmux_fence
  if type(fence) ~= "function" then settle_end("no fence"); return end
  local ok = pcall(fence, function(_, how)
    if Q.gen ~= gen or not Q.started then return end
    settle_end(how or "fence")
  end)
  if not ok then settle_end("the fence failed") end
end

function M._install()
  if Q.hooks_state ~= nil then return end
  local session = M.state.session
  if not session then return end
  Q.hooks_state = "installing"
  -- nothing goes to the terminal from here until the redraw the set-hooks make is over (settle_end); what finished in
  -- the last second counts as not sent (tmux may not have read it yet when the first set-hook runs; before the first
  -- answer nothing has been sent but by the backend in its local mode)
  Q.settling, Q.settled = true, nil
  pcall(function() img()._tmux_settle(true, M.RECENT_MS) end)
  local gen = Q.gen
  local function listed(r)
    if not Q.started or Q.gen ~= gen then return end
    if r.code ~= 0 and not Q.legacy_listing then
      -- (no show-hooks -gw before tmux 3.2: asked again without it)
      Q.legacy_listing = true
      spawn(listing_args(session, false), listed)
      return
    end
    if r.code ~= 0 then
      Q.hooks_state, Q.hooks_err = "failed", "show-hooks: " .. tostring(r.stderr)
      -- (no set-hook ran: tmux redraws nothing)
      settle_end("no hook was set")
      return
    end
    local mine, session_has = parse_hooks(r.stdout, session)
    local stale = {}
    for _, e in ipairs(mine) do
      if dead_or_ours(e.pid) then stale[#stale + 1] = e end
    end
    local function add()
      local pid = vim.fn.getpid()
      local cmd = M.hook_command(pid)
      local a = {}
      for _, hook in ipairs(M.HOOKS) do
        if #a > 0 then a[#a + 1] = ";" end
        vim.list_extend(a, { "set-hook", "-g", "-a", hook, cmd })
        if session_has[hook] then vim.list_extend(a, { ";", "set-hook", "-a", "-t", session, hook, cmd }) end
      end
      spawn(a, function(r2)
        if not Q.started or Q.gen ~= gen then return end
        if r2.code == 0 then Q.hooks_state, Q.hooks_err = "installed", nil
        else Q.hooks_state, Q.hooks_err = "failed", tostring(r2.stderr) end
        settle_fence()
      end)
    end
    if #stale > 0 then
      spawn(unset_args(stale, session), function()
        if not Q.started or Q.gen ~= gen then return end
        add()
      end)
    else
      add()
    end
  end
  spawn(listing_args(session, true), listed)
end

-- At :qa (VimLeavePre): our entries out of every table, waiting for tmux at most EXIT_MS in all. What a tmux
-- that is gone or slow leaves is removed by the next editor that starts (dead_or_ours).
function M.remove_hooks()
  if not Q.started then return end
  local deadline = M._now() + M.EXIT_MS
  local function left() return math.max(1, math.floor(deadline - M._now())) end
  for _, p in ipairs(vim.list_slice(Q.procs, 1)) do pcall(function() p:wait(left()) end) end
  local session = M.state.session
  if not session or Q.hooks_state == nil then return end
  local function sync(args)
    if M._now() >= deadline then return nil end
    local ok, obj = pcall(vim.system, command(args), { text = true, timeout = left() })
    if not ok then return nil end
    local ok2, r = pcall(function() return obj:wait(left()) end)
    return ok2 and r or nil
  end
  local r = sync(listing_args(session, not Q.legacy_listing))
  if r and r.code ~= 0 and not Q.legacy_listing then r = sync(listing_args(session, false)) end
  if not r or r.code ~= 0 then return end
  local mine = parse_hooks(r.stdout, session)
  local own = {}
  for _, e in ipairs(mine) do
    if e.pid == vim.fn.getpid() then own[#own + 1] = e end
  end
  if #own == 0 then Q.hooks_state = "removed"; return end
  r = sync(unset_args(own, session))
  if r and r.code == 0 then Q.hooks_state = "removed" end
end

-- ── start and stop ──

local GROUP = "jupynvim_image_tmux"

-- Start asking and listening (once). The first request for an image calls this (image.lua): an editor that draws no
-- image sets nothing in tmux.
function M.start()
  if Q.started or not usable() then return end
  Q.started = true
  Q.first_done = false
  local aug = vim.api.nvim_create_augroup(GROUP, { clear = true })
  -- what the hooks send, and what the editor learns by itself
  vim.api.nvim_create_autocmd("Signal", { group = aug, pattern = "SIGWINCH", callback = function() M.refresh("signal") end })
  -- (FocusLost too: the pane that has the focus is the one tmux hands the terminal's answers to, see M.answers_of)
  vim.api.nvim_create_autocmd({ "FocusGained", "FocusLost", "VimResized" }, { group = aug, callback = function() M.refresh("event") end })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = aug, callback = function() pcall(M.remove_hooks) end })
  M.refresh("start")
end

-- Stop (a spec; the editor ends instead): no autocmd, no timer, and the state is forgotten. The hooks are removed
-- by remove_hooks.
function M.stop()
  pcall(vim.api.nvim_del_augroup_by_name, GROUP)
  for _, k in ipairs({ "gap_timer", "poll", "pending_timer" }) do
    if Q[k] then pcall(Q[k].stop, Q[k]); pcall(Q[k].close, Q[k]); Q[k] = nil end
  end
  for _, p in ipairs(vim.list_slice(Q.procs, 1)) do pcall(function() p:wait(2000) end) end
  -- (an install that has not ended: its fence goes and the writes are let go)
  Q.gen = Q.gen + 1
  if Q.settling then
    Q.settling = false
    pcall(function() img()._tmux_fence(nil) end)
    pcall(function() img()._tmux_settle(false) end)
  end
  Q.settled = nil
  Q.started, Q.running, Q.rerun, Q.last, Q.first_done = false, false, false, -1e9, false
  Q.waiters, Q.hooks_state, Q.hooks_err, Q.pending, Q.runs, Q.procs, Q.failed, Q.legacy_listing = {}, nil, nil, 0, 0, {}, nil, nil
  M.state = { known = false, passthrough = "", clients = {}, names = {}, visible = true, hidden = false }
end

-- What :checkhealth and :JupynvimRenderStats show.
function M.summary()
  local st = M.state
  return {
    started = Q.started, known = st.known, session = st.session, version = st.version,
    passthrough = st.passthrough, clients = #(st.clients or {}), names = st.names, hidden = st.hidden,
    visible = st.visible, answers = st.answers, why = st.why, hooks_state = Q.hooks_state, hooks = Q.hooks_state == "installed" and #M.HOOKS or 0,
    hooks_err = Q.hooks_err, runs = Q.runs, failed = Q.failed == true, idle = not Q.running,
    settling = Q.settling, settled = Q.settled,
  }
end

return M
