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
-- At most one frame runs per 33 ms. A request after a quiet spell is served on the next
-- main loop tick; one that comes sooner waits for the rest of the 33 ms (a timer), and
-- the last request is always served: whatever arrived while it waited is in the frame
-- that ends the wait. The 33 ms are counted from the end of a frame, so a frame that
-- takes long leaves the loop its 33 ms too. A Render.refresh asked while a frame runs
-- (the sync asks for one) joins that frame instead of making the next one.
--
-- Render.refresh_sync is not a member: a layout change draws at once, by design.
--
-- Frame._stats[buf] = { frames, renders, modsets }: the frames run, the renders they made and
-- the times one set the 'modified' flag (it is set only when it is not).
local M = {}

local INTERVAL_NS = 33 * 1000 * 1000
local hrtime = vim.uv.hrtime

local S = {}          -- buf -> state
M._stats = {}         -- buf -> { frames, renders }

local function Log() return require("jupynvim.log") end

local function new_state(nb)
  return {
    nb = nb,
    timer = nil,
    -- a frame may run at once the first time
    last_ns = hrtime() - 2 * INTERVAL_NS,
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
  local nb = st.nb
  if not vim.api.nvim_buf_is_valid(buf) then drop(buf); return end
  st.running = true
  local stats = M._stats[buf]
  if not stats then stats = { frames = 0, renders = 0, modsets = 0 }; M._stats[buf] = stats end
  stats.frames = stats.frames + 1

  -- the work of this frame; what is asked from here on is the next frame's, except a
  -- Render.refresh before the render step, which joins this one
  local modified = st.modified
  local prefetch, sync, keep = st.prefetch, st.sync, st.keep_clean
  st.modified, st.prefetch, st.sync, st.keep_clean = false, {}, {}, true

  if modified and not vim.bo[buf].modified then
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

  if next(sync) ~= nil then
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
  if any_work(st) then arm(st) end
end

arm = function(st)
  if st.armed or st.running then return end
  st.armed = true
  local buf = st.nb.buf
  local wait = INTERVAL_NS - (hrtime() - st.last_ns)
  if wait <= 0 then
    vim.schedule(function() run(buf, st) end)
  else
    local t = st.timer
    if not t then t = vim.uv.new_timer(); st.timer = t end
    -- a timer counts from the loop's cached time, which is as old as the callback that is
    -- running; the 33 ms are from now
    vim.uv.update_time()
    t:start(math.ceil(wait / 1e6), 0, vim.schedule_wrap(function() run(buf, st) end))
  end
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
function M.request(nb, what)
  local buf = nb.buf
  if not vim.api.nvim_buf_is_valid(buf) then return end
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
  arm(st)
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
