-- One frame clock per notebook buffer.
--
-- Everything that would change what a notebook buffer shows asks for it here, with
-- Frame.request, instead of doing it at once: a kernel event (its model is already
-- applied), Render.refresh, the busy ticker, a widget redraw, output records that
-- arrived. Requests merge. A frame runs them in one pass, in this order:
--
--   modified   the buffer's 'modified' flag, set only when it is not set (every set is
--              a status line redraw)
--   prefetch   Notebook.prefetch, once per cell
--   sync       the output rows of the cells that asked: _apply_output_sync, or
--              _sync_keep_clean when every request asked for the buffer to stay clean
--   render     one do_render for every Render.refresh of the frame; exec_tick and
--              no_image stay on only while every request of the frame set them
--   repaint    nvim__redraw{ win, valid = false } for the windows of the buffer: the
--              decoration provider reads the output records' spans when it draws a row,
--              and a record that arrived changes no text
--
-- At most one frame runs per 33 ms, and at most 30 start in any second. The one exception
-- to the 33 ms is the frame of a picture that has just gone up (`now`, below: one frame
-- for each picture, within the 30). A request after a quiet spell is served on the next
-- main loop tick; one that comes sooner waits for the rest of the 33 ms (a timer), and
-- the last request is always served: whatever arrived while it waited is in the frame
-- that ends the wait. The 33 ms are counted from the end of a frame, so a frame that
-- takes long leaves the loop its 33 ms too. A Render.refresh asked while a frame runs
-- (the sync asks for one) joins that frame instead of making the next one.
--
-- Render.refresh_sync is not a member: a layout change draws at once, by design.
--
-- A hold (Frame.hold, Frame.release, Frame.held) keeps the clock from running while
-- something else owns the buffer's rows: the write of a notebook that fires save events
-- (init.lua, M._bufwrite) holds it from before BufWritePre until BufWritePost has ended,
-- the backend's save between them included, and each event (fire_save_event) holds it
-- again until its hooks, the guard of lsp/savehooks.lua and conform's format on save have
-- ended, so that nothing but their own work changes the rows, 'modifiable' and 'modified'
-- in that time (a hook that waits on the event loop gives every timer and every kernel
-- event a turn, and so does the save's round trip to the backend). Requests
-- made while held merge into the state as usual and nothing is scheduled; a frame that was
-- armed before the hold ends at once, keeping its work in the state. The last release
-- arms the clock when work is waiting, and its first frame draws all of it. A hold is a
-- count, so holds nest (a hook that writes another notebook holds that one's clock too).
--
-- Frame._stats[buf] = { frames, renders, modsets }: the frames run, the renders they made and
-- the times one set the 'modified' flag (it is set only when it is not).
local M = {}

local INTERVAL_NS = 33 * 1000 * 1000
-- At most this many frames start in any second, `now` frames included (arm): the
-- proposal's "about 30 frames per second per buffer". (The clock's own 33 ms make no more
-- than 30 in a second of frames that take no time, so a flood of text never meets it.)
local PER_SECOND = 30
local hrtime = vim.uv.hrtime

local S = {}          -- buf -> state
local H = {}          -- buf -> holds (a count): the clock of the buffer does not run while it is set
M._stats = {}         -- buf -> { frames, renders }

local function Log() return require("jupynvim.log") end

local function new_state(nb)
  return {
    nb = nb,
    timer = nil,
    -- a frame may run at once the first time
    last_ns = hrtime() - 2 * INTERVAL_NS,
    starts = {},        -- the starts of the last PER_SECOND frames, a ring (`at`: the newest)
    at = 0,
    gen = 0,            -- the frame armed last: an earlier one that was taken over does not run
    waiting = false,    -- the armed frame waits on the timer
    now = false,        -- a `now` request came while a frame ran
    armed = false,      -- a frame is on its way (scheduled, or waiting on the timer)
    running = false,    -- a frame is running
    modified = false,
    prefetch = {},      -- cell id -> true
    sync = {},          -- cell id -> true
    keep_clean = true,  -- while every request in `sync` asked for it
    render = false,
    win = nil,
    exec_tick = false,  -- while render: set by every request that asked for a render
    no_image = false,
    repaint = false,
    redraw = false,         -- with repaint: a :redraw first, which flushes what the render drew
    statuscolumn = false,   -- with repaint: the statuscolumn is evaluated again, too
  }
end

local function drop(buf)
  local st = S[buf]
  if st and st.timer then
    pcall(function() st.timer:stop(); st.timer:close() end)
    st.timer = nil
  end
  S[buf] = nil
  H[buf] = nil
  M._stats[buf] = nil
end

-- Run one stage; one that fails is logged and the frame goes on with the next.
local function guard(name, fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then Log().warn("frame " .. name .. " failed: " .. tostring(err)) end
  return ok
end

local function any_work(st)
  return st.modified or st.render or st.repaint or next(st.sync) ~= nil or next(st.prefetch) ~= nil
end

local arm

local function run(buf, st)
  if S[buf] ~= st then return end  -- the buffer's state was dropped or replaced meanwhile
  st.armed = false
  if H[buf] then return end        -- held: the work stays in `st`, the release arms the clock again
  local nb = st.nb
  if not vim.api.nvim_buf_is_valid(buf) then drop(buf); return end
  st.running = true
  local stats = M._stats[buf]
  if not stats then stats = { frames = 0, renders = 0, modsets = 0 }; M._stats[buf] = stats end
  stats.frames = stats.frames + 1
  st.at = st.at % PER_SECOND + 1
  st.starts[st.at] = hrtime()

  -- the work of this frame; what is asked from here on is the next frame's, except a
  -- Render.refresh before the render step, which joins this one
  local modified = st.modified
  local prefetch, sync, keep = st.prefetch, st.sync, st.keep_clean
  st.modified, st.prefetch, st.sync, st.keep_clean = false, {}, {}, true
  -- Whether the buffer holds this notebook's rows. Not while it is unloaded (the notebook
  -- was closed and its kernel goes on: marked modified, it stopped :qa for a notebook the
  -- user closed), nor once the notebook is being read again (it was marked after its
  -- request): what ends the read draws it. Then the flag and the rows are left alone.
  local holds = vim.api.nvim_buf_is_loaded(buf) and not nb.reloading

  if modified and holds and not vim.bo[buf].modified then
    guard("modified", function() vim.bo[buf].modified = true end)
    stats.modsets = stats.modsets + 1
  end

  if next(prefetch) ~= nil then
    guard("prefetch", function()
      local Notebook = require("jupynvim.notebook")
      for id in pairs(prefetch) do
        local cell = nb:get_cell(id)
        if cell then Notebook.prefetch(cell) end
      end
    end)
  end

  if next(sync) ~= nil and holds then
    guard("output sync", function()
      local J = require("jupynvim")
      if keep then J._sync_keep_clean(nb, sync) else J._apply_output_sync(nb, sync) end
    end)
  end

  if st.render and vim.api.nvim_buf_is_valid(buf) then
    local win, tick, no_image = st.win, st.exec_tick, st.no_image
    st.render, st.win, st.exec_tick, st.no_image = false, nil, false, false
    -- a request that named no window (a kernel event) measures the buffer's own
    if not (win and vim.api.nvim_win_is_valid(win)) then win = vim.fn.bufwinid(buf) end
    stats.renders = stats.renders + 1
    guard("render", require("jupynvim.notebook.render").frame_render, nb, win,
      (tick or no_image) and { exec_tick = tick or nil, no_image = no_image or nil } or nil)
  end

  if st.repaint then
    local redraw, sc = st.redraw, st.statuscolumn
    st.repaint, st.redraw, st.statuscolumn = false, false, false
    guard("repaint", function()
      if not vim.api.nvim_buf_is_valid(buf) then return end
      local wins = vim.fn.win_findbuf(buf)
      if redraw and #wins > 0 then pcall(vim.cmd, "redraw") end
      for _, w in ipairs(wins) do
        pcall(vim.api.nvim__redraw, { win = w, valid = false, statuscolumn = sc or nil })
      end
    end)
  end

  st.running = false
  st.last_ns = hrtime()
  if not vim.api.nvim_buf_is_valid(buf) then drop(buf); return end
  -- asked during the frame, after the step that would have taken it
  local now = st.now
  st.now = false
  if any_work(st) then arm(st, now) end
end

-- `now`: the frame of a picture that has just gone up to the terminal (Frame.request's
-- `now`) does not wait for the rest of the 33 ms: it runs on the next main loop tick, and
-- a frame that waits on the timer runs then instead (the same frame, with all its work).
-- What still holds for it: no frame starts while PER_SECOND frames started in the last
-- second, so a flood of pictures (an animation drawn by a loop that displays a picture
-- after a picture) is held to the clock's rate as a flood of text is, and the next frame
-- after it waits its 33 ms as after any other.
-- While the clock is held nothing is scheduled; a `now` asked then is kept for the
-- release, whose frame runs at once as it would have.
arm = function(st, now)
  if H[st.nb.buf] or st.running then
    if now then st.now = true end
    return
  end
  if st.armed and not (now and st.waiting) then return end
  local buf = st.nb.buf
  local t0 = hrtime()
  local wait = now and 0 or INTERVAL_NS - (t0 - st.last_ns)
  local oldest = st.starts[st.at % PER_SECOND + 1]
  if oldest then wait = math.max(wait, oldest + 1e9 - t0) end
  if st.armed and wait > 0 then return end   -- a `now` that cannot run sooner than the timer
  st.armed = true
  st.gen = st.gen + 1
  local gen = st.gen
  local function go()
    if S[buf] ~= st or st.gen ~= gen then return end   -- a frame armed later took this one's place
    st.waiting = false
    run(buf, st)
  end
  local t = st.timer
  if t and st.waiting then pcall(function() t:stop() end) end
  if wait <= 0 then
    st.waiting = false
    vim.schedule(go)
  else
    if not t then t = vim.uv.new_timer(); st.timer = t end
    st.waiting = true
    -- a timer counts from the loop's cached time, which is as old as the callback that is
    -- running; the 33 ms are from now
    vim.uv.update_time()
    t:start(math.ceil(wait / 1e6), 0, vim.schedule_wrap(go))
  end
end

-- Hold the clock of buf: no frame runs until the matching release. Counted.
function M.hold(buf)
  H[buf] = (H[buf] or 0) + 1
end

-- One hold less. The last one arms the clock when requests are waiting (the frame that
-- follows draws all of them), as a request would.
function M.release(buf)
  local n = H[buf]
  if not n then return end
  if n > 1 then
    H[buf] = n - 1
    return
  end
  H[buf] = nil
  local st = S[buf]
  if not st then return end
  local now = st.now and not st.running
  if now then st.now = false end
  if vim.api.nvim_buf_is_valid(buf) and any_work(st) then arm(st, now) end
end

-- Is the clock of buf held?
function M.held(buf)
  return H[buf] ~= nil
end

local function each_id(v, set)
  if type(v) == "table" then
    for _, id in ipairs(v) do set[id] = true end
  elseif v ~= nil then
    set[v] = true
  end
end

-- Ask for a frame. `what`, every field optional:
--   modified   true: the buffer's 'modified' flag goes on (when not on)
--   prefetch   a cell id or a list of them: Notebook.prefetch before the sync
--   sync       a cell id or a list of them: their output rows are rewritten
--   keep_clean with `sync`: the rewrite changes a view of the notebook and not its text; the
--              buffer stays clean only while every request of the frame says so
--   render     true: one do_render at the end of the frame
--   win        the window the render measures
--   opts       with `render`: Render.refresh's opts (exec_tick, no_image); a flag stays on
--              only while every request of the frame that asked for a render set it
--   repaint    true: the windows of the buffer draw again, no text changed; a table
--              { redraw, statuscolumn } adds a :redraw before it and the statuscolumn
--              evaluated again (a layout change leaves it stale on rows no mark changed)
--   now        true: the frame draws a picture that has just gone up to the terminal; it
--              runs on the next main loop tick, not after the rest of the 33 ms (arm)
function M.request(nb, what)
  local buf = nb.buf
  if not vim.api.nvim_buf_is_valid(buf) then return end
  -- A notebook being read again, or one another notebook replaced in its buffer (the read
  -- marks it reloading), draws nothing: its buffer holds placeholder lines or the other
  -- notebook, and whatever ends the read draws it. Dropped here, it never becomes the
  -- notebook a frame of the buffer draws, in place of the one the buffer holds.
  if nb.reloading then return end
  local st = S[buf]
  if not st then
    st = new_state(nb)
    S[buf] = st
  end
  st.nb = nb
  if what.modified then st.modified = true end
  if what.prefetch ~= nil then each_id(what.prefetch, st.prefetch) end
  if what.sync ~= nil then
    each_id(what.sync, st.sync)
    if not what.keep_clean then st.keep_clean = false end
  end
  if what.render then
    local opts = what.opts
    local tick, no_image = opts and opts.exec_tick or false, opts and opts.no_image or false
    if st.render then
      st.exec_tick = st.exec_tick and tick
      st.no_image = st.no_image and no_image
    else
      st.render, st.exec_tick, st.no_image = true, tick, no_image
    end
    local win = what.win
    if win and win ~= -1 then st.win = win end
  end
  if what.repaint then
    st.repaint = true
    if type(what.repaint) == "table" then
      st.redraw = st.redraw or what.repaint.redraw == true
      st.statuscolumn = st.statuscolumn or what.repaint.statuscolumn == true
    end
  end
  arm(st, what.now == true)
end

-- A render made at once (Render.render_now) serves the render a frame waits to
-- make: that frame keeps the rest of its work and makes no render of its own.
-- One asked for after it is the next frame's, as usual. A frame that is
-- running keeps its render.
function M.take_render(buf)
  local st = S[buf]
  if not st or st.running then return end
  st.render, st.win, st.exec_tick, st.no_image = false, nil, false, false
end

-- Is an output sync of buf asked for and not run yet? (The cells a running frame took are
-- not pending.)
function M.sync_pending(buf)
  local st = S[buf]
  return st ~= nil and next(st.sync) ~= nil
end

-- Is a frame of buf on its way or running?
function M.pending(buf)
  local st = S[buf]
  return st ~= nil and (st.armed or st.running)
end

-- The buffer is gone from the notebooks: its clock goes.
function M.forget(buf)
  drop(buf)
end

return M
