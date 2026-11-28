-- The frame clock of a notebook buffer (lua/jupynvim/notebook/frame.lua): every visible
-- update of a notebook buffer goes through it, at most one frame per 33 ms, the first after
-- a quiet spell on the next main loop tick, and the last request of a wait always served.
--
--   nvim --headless -u NONE -c "luafile tests/spec/cells/frame_clock_spec.lua" -c "cquit 3"
--
-- A  the clock itself: the first request after a quiet spell is served on the next main
--    loop tick, one that comes within 33 ms of a frame waits for the rest of it, the
--    requests of a wait make one frame that runs after the last of them, a sustained
--    flood makes at most 32 frames in any 1 s window and the last request is served, two
--    buffers have two clocks, a buffer no window shows has one too
-- B  the members of the rule, each run on its own:
--      B1  the cell_event handler: the model takes the event at once; the frame holds one
--          modified set (only when not set), one prefetch per cell, one output sync, one
--          render; the rows are the model's
--      B2  Render.refresh, from every kind of caller
--      B3  the busy ticker
--      B4  widget redraws (_queue_output_sync with keep_clean) and the pending question
--      B5  _on_outtext_doc: a repaint of every window of the buffer, no render
--      B6  _on_outtext_ready
--      B8  a notebook being read again or replaced in its buffer, and one whose buffer is
--          unloaded: nothing of them is drawn or set, and the notebook the buffer holds
--          keeps its frames
-- C  the frame: the order of its steps, a Render.refresh asked in it joins it, one asked
--    after its render makes the next frame, exec_tick and no_image and keep_clean merge as
--    the plan says, a step that fails does not stop the others or the clock, a buffer that
--    goes away with a frame pending
-- D  the callers of Render.refresh_sync (not a member) are the layout changes, and nothing
--    but the clock calls the render a frame makes
local here = debug.getinfo(1, "S").source:sub(2)
local ROOT = vim.fn.fnamemodify(here, ":p:h:h:h:h")
vim.opt.runtimepath:prepend(ROOT)
local TMPD = vim.fn.tempname(); vim.fn.mkdir(TMPD, "p")

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
local function section(title) io.write("\n-- " .. title .. "\n") end

local J = require("jupynvim")
J.setup({})
local Notebook = require("jupynvim.notebook")
local Render = require("jupynvim.notebook.render")
local CellMode = require("jupynvim.notebook.cellmode")
local Frame = require("jupynvim.notebook.frame")
local hr = vim.uv.hrtime
local MS = 1e6

-- ── notebooks ─────────────────────────────────────────────────────────────────
local n_nb = 0
local function new_nb()
  n_nb = n_nb + 1
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local snapshot = { cells = {
    { id = "c1", cell_type = "markdown", source = "# Title" },
    { id = "c2", cell_type = "code", source = "print(1)", outputs = {} },
    { id = "c3", cell_type = "code", source = "2", outputs = {} },
  } }
  local nb = Notebook.create(buf, TMPD .. "/t" .. n_nb .. ".ipynb", "sess" .. n_nb, snapshot)
  J._populate_buffer(nb)
  CellMode.attach(buf, J)
  -- the autocommands an open attaches (TextChanged, the window events, BufWipeout)
  J._attach_autocmds(buf)
  return buf, nb, vim.api.nvim_get_current_win()
end

-- ── what the frames did: wrappers that count and time ─────────────────────────
local rec
local orig = {}
local function reset_rec()
  rec = { render = {}, prefetch = {}, sync = {}, keep = {}, redraw = {}, seq = {} }
end
reset_rec()
local in_keep = false
local function hook()
  orig.render = Render.frame_render
  Render.frame_render = function(nb, win, opts)
    rec.render[#rec.render + 1] = { t = hr(), buf = nb.buf, win = win, opts = opts and vim.deepcopy(opts) or nil }
    rec.seq[#rec.seq + 1] = "render"
    return orig.render(nb, win, opts)
  end
  orig.prefetch = Notebook.prefetch
  Notebook.prefetch = function(cell)
    local owner = Notebook.owner_of(cell)
    rec.prefetch[#rec.prefetch + 1] = { t = hr(), id = cell.id, modified = owner and vim.bo[owner.buf].modified or nil }
    rec.seq[#rec.seq + 1] = "prefetch"
    return orig.prefetch(cell)
  end
  orig.apply = J._apply_output_sync
  J._apply_output_sync = function(nb, ids, opts)
    if not in_keep then
      local set = {}
      for id in pairs(ids) do set[#set + 1] = id end
      table.sort(set)
      rec.sync[#rec.sync + 1] = { t = hr(), ids = set, pending = J._output_sync_pending(nb.buf) }
      rec.seq[#rec.seq + 1] = "sync"
    end
    return orig.apply(nb, ids, opts)
  end
  orig.keep = J._sync_keep_clean
  J._sync_keep_clean = function(nb, ids)
    local set = {}
    for id in pairs(ids) do set[#set + 1] = id end
    table.sort(set)
    rec.keep[#rec.keep + 1] = { t = hr(), ids = set }
    rec.seq[#rec.seq + 1] = "keep"
    in_keep = true
    local ok, err = pcall(orig.keep, nb, ids)
    in_keep = false
    if not ok then error(err, 0) end
  end
  -- the :redraw a layout change's repaint makes first
  orig.cmd = vim.cmd
  vim.cmd = setmetatable({}, {
    __call = function(_, c, ...)
      if c == "redraw" then rec.seq[#rec.seq + 1] = "redraw_cmd" end
      return orig.cmd(c, ...)
    end,
    __index = orig.cmd,
  })
  orig.redraw = vim.api.nvim__redraw
  vim.api.nvim__redraw = function(o)
    rec.redraw[#rec.redraw + 1] = { t = hr(), win = o and o.win, valid = o and o.valid, statuscolumn = o and o.statuscolumn, n = vim.tbl_count(o or {}) }
    rec.seq[#rec.seq + 1] = "repaint"
    return orig.redraw(o)
  end
end
hook()

local function frames(buf) local s = Frame._stats[buf]; return s and s.frames or 0 end
local function renders(buf) local s = Frame._stats[buf]; return s and s.renders or 0 end
local function modsets(buf) local s = Frame._stats[buf]; return s and s.modsets or 0 end
-- every frame of buf has run and a quiet spell (more than 33 ms) has passed
local function quiet(buf)
  vim.wait(2000, function() return not Frame.pending(buf) end, 1)
  vim.wait(80)
  reset_rec()
end
local function wait_frames(buf, n0, n, ms)
  return vim.wait(ms or 1000, function() return frames(buf) >= n0 + n and not Frame.pending(buf) end, 1)
end
local function ev(nb, cell_id, kind, extra)
  local e = vim.tbl_extend("force", { kind = kind }, extra or {})
  J._handle_cell_event({ session_id = nb.session_id, cell_id = cell_id, event = e })
end
local function stream(nb, cell_id, text) ev(nb, cell_id, "stream", { name = "stdout", text = text }) end
local function region(buf, i)
  local r = CellMode.ranges(buf)[i]
  if not r or not r.out_sep then return {} end
  return vim.api.nvim_buf_get_lines(buf, r.out_sep, r.out_stop, false)
end
local function want_region(nb, i)
  local rows = Notebook.output_lines(nb.cells[i])
  local out = {}
  if #rows > 0 then out = { Notebook.OUT_SEP }; vim.list_extend(out, rows) end
  return out
end
local function same(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do if a[i] ~= b[i] then return false end end
  return true
end
local function ms(ns) return string.format("%.1f ms", ns / MS) end

-- ═══ A. the clock ═══════════════════════════════════════════════════════════
section("A. the clock")
local buf, nb, win = new_nb()
quiet(buf)

-- A1: after a quiet spell the first request is served on the next main loop tick
do
  local before = frames(buf)
  local seen
  Render.refresh(nb, win)
  vim.schedule(function() seen = { frames(buf) - before, #rec.render } end)
  vim.wait(500, function() return seen ~= nil end, 1)
  chk("A1 a request after a quiet spell is served on the next main loop tick",
      seen ~= nil and seen[1] == 1 and seen[2] == 1, vim.inspect(seen))
end

-- A2: a request right after a frame waits for the rest of the 33 ms
do
  quiet(buf)
  Render.refresh(nb, win)
  vim.wait(300, function() return #rec.render >= 1 and not Frame.pending(buf) end, 1)
  local t_first = rec.render[1] and rec.render[1].t
  Render.refresh(nb, win)
  local seen
  vim.schedule(function() seen = #rec.render end)
  vim.wait(300, function() return #rec.render >= 2 and not Frame.pending(buf) end, 1)
  local gap = rec.render[2] and t_first and (rec.render[2].t - t_first) or 0
  chk("A2 a request within 33 ms of a frame is not served on the next tick",
      seen == 1, "renders at the next tick " .. tostring(seen))
  chk("A2 it is served by the next frame, at least 32 ms (the timer's 1 ms) after the first began",
      #rec.render == 2 and gap >= 32 * MS, "gap " .. ms(gap) .. ", renders " .. #rec.render)
end

-- A3: the requests of a wait make one frame, and it runs after the last of them
do
  quiet(buf)
  Render.refresh(nb, win)
  vim.wait(300, function() return #rec.render >= 1 and not Frame.pending(buf) end, 1)
  local f0 = frames(buf)
  local last_req
  for _ = 1, 50 do Render.refresh(nb, win); last_req = hr() end
  -- more requests spread over the wait, from timers
  local timer = vim.uv.new_timer()
  local fired = 0
  timer:start(3, 3, vim.schedule_wrap(function()
    if fired < 5 then Render.refresh(nb, win); last_req = hr(); fired = fired + 1 end
  end))
  vim.wait(500, function() return fired >= 5 and not Frame.pending(buf) end, 1)
  timer:stop(); timer:close()
  vim.wait(100)
  local made = frames(buf) - f0
  local later = rec.render[#rec.render] and rec.render[#rec.render].t >= last_req
  chk("A3 55 requests spread over the wait make one frame (two at most when a loaded machine delays the timer)",
      made >= 1 and made <= 2, "frames " .. made)
  chk("A3 the last frame runs after the last request", later == true)
end

-- A4: a flood: 1.2 s of requests every ms: at most 32 frames in any 1 s window, the last one served
do
  quiet(buf)
  local t0 = hr()
  local stop = false
  local last_req
  local timer = vim.uv.new_timer()
  timer:start(0, 1, vim.schedule_wrap(function()
    if hr() - t0 > 1200 * MS then stop = true; return end
    Render.refresh(nb, win); last_req = hr()
  end))
  vim.wait(3000, function() return stop end, 5)
  timer:stop(); timer:close()
  vim.wait(150)
  local ts = {}
  for _, r in ipairs(rec.render) do ts[#ts + 1] = r.t end
  local worst, j = 0, 1
  for i = 1, #ts do
    while ts[j] <= ts[i] - 1000 * MS do j = j + 1 end
    worst = math.max(worst, i - j + 1)
  end
  chk("A4 a flood of requests every ms for 1.2 s makes at most 32 frames in any 1 s window",
      #ts >= 20 and worst <= 32, "frames " .. #ts .. ", worst window " .. worst)
  chk("A4 the last request is served: a frame after it, nothing left pending",
      ts[#ts] and ts[#ts] >= last_req and not Frame.pending(buf), "last frame minus last request " .. ms((ts[#ts] or 0) - (last_req or 0)))
end

-- A4b: the 33 ms are counted from the end of a frame: a frame that takes 20 ms leaves the loop
-- its 33 ms, so the next one begins at least 33 ms after the first ended
do
  quiet(buf)
  local slow = Render.frame_render
  local ends = {}
  Render.frame_render = function(nb_, win_, opts)
    local t = hr()
    rec.render[#rec.render + 1] = { t = t, buf = nb_.buf }
    while hr() - t < 20 * MS do end
    ends[#ends + 1] = hr()
  end
  Render.refresh(nb, win)
  vim.wait(300, function() return #ends >= 1 end, 1)
  Render.refresh(nb, win)
  vim.wait(500, function() return #ends >= 2 end, 1)
  Render.frame_render = slow
  local gap = (#ends >= 2 and #rec.render >= 2) and (rec.render[2].t - ends[1]) or 0
  chk("A4b a frame that takes 20 ms: the next one begins at least 32 ms after it ended",
      #ends == 2 and gap >= 32 * MS, "gap from the end " .. ms(gap))
  quiet(buf)
end

-- A5: two buffers, two clocks: a flood on one does not delay the other's first frame
do
  local buf2, nb2, win2 = new_nb()
  quiet(buf2); quiet(buf)
  local stop = false
  local t0 = hr()
  local timer = vim.uv.new_timer()
  timer:start(0, 1, vim.schedule_wrap(function()
    if hr() - t0 > 400 * MS then stop = true; return end
    Render.refresh(nb, win)
  end))
  vim.wait(60)
  local seen
  local g0 = frames(buf2)
  Render.refresh(nb2, win2)
  vim.schedule(function() seen = frames(buf2) - g0 end)
  vim.wait(500, function() return stop end, 5)
  timer:stop(); timer:close()
  chk("A5 a request of a quiet buffer is served on the next tick while another buffer floods",
      seen == 1, "frames of the quiet buffer at the next tick: " .. tostring(seen))
  vim.api.nvim_set_current_buf(buf)
  vim.wait(100)
end

-- A6: a buffer that no window shows has a clock too
do
  local buf3, nb3 = new_nb()
  vim.api.nvim_set_current_buf(buf)
  quiet(buf3)
  chk("A6 setup: no window shows the buffer", #vim.fn.win_findbuf(buf3) == 0)
  local f0 = frames(buf3)
  stream(nb3, "c2", "hidden\n")
  Render.refresh(nb3, -1)
  local ok = wait_frames(buf3, f0, 1)
  vim.wait(60)
  chk("A6 a notebook no window shows gets its frame: the rows are written, no error",
      ok and same(region(buf3, 2), want_region(nb3, 2)) and vim.v.errmsg == "", vim.v.errmsg)
end

-- ═══ B1. the cell_event handler ═════════════════════════════════════════════
section("B1. the cell_event handler")
do
  local b, n = new_nb()
  quiet(b)
  vim.bo[b].modified = false
  local f0, m0 = frames(b), modsets(b)
  ev(n, "c2", "execute_input", { execution_count = 1 })
  for i = 1, 200 do stream(n, "c2", "line " .. i .. "\n") end
  -- the model has taken the events before any frame
  local out = n.cells[2].outputs
  local text = out[1] and out[1].text
  local t = type(text) == "table" and table.concat(text) or text
  chk("B1 the model holds the events at once (no frame yet)",
      t and t:find("line 200\n", 1, true) ~= nil and frames(b) == f0 and Frame.pending(b),
      "frames " .. (frames(b) - f0))
  chk("B1 and the buffer does not show them yet", not same(region(b, 2), want_region(n, 2)))
  wait_frames(b, f0, 1)
  vim.wait(120)
  -- a later frame may be the records' arrival (a repaint, no render, no sync)
  chk("B1 201 events in one tick make one render, one prefetch of the cell and one output sync of it",
      #rec.render == 1 and #rec.prefetch == 1 and rec.prefetch[1].id == "c2"
      and #rec.sync == 1 and vim.deep_equal(rec.sync[1].ids, { "c2" }) and frames(b) - f0 <= 2,
      vim.inspect({ #rec.render, rec.prefetch, rec.sync, frames(b) - f0 }))
  chk("B1 the 'modified' flag was set once, by the frame", vim.bo[b].modified == true and modsets(b) - m0 == 1,
      "modified " .. tostring(vim.bo[b].modified) .. " sets " .. (modsets(b) - m0))
  chk("B1 the rows are the model's", same(region(b, 2), want_region(n, 2)))

  -- already modified: more events set nothing
  local m1 = modsets(b)
  reset_rec()
  stream(n, "c2", "more\n")
  wait_frames(b, frames(b), 1)
  chk("B1 'modified' is set only when it is not set", modsets(b) == m1 and vim.bo[b].modified == true,
      "sets " .. (modsets(b) - m1))

  -- two cells in one frame: one prefetch each, one sync of both
  quiet(b)
  local f1 = frames(b)
  for i = 1, 30 do stream(n, "c2", "a" .. i .. "\n"); stream(n, "c3", "b" .. i .. "\n") end
  wait_frames(b, f1, 1)
  vim.wait(120)
  local ids = {}
  for _, p in ipairs(rec.prefetch) do ids[#ids + 1] = p.id end
  table.sort(ids)
  chk("B1 two cells: one prefetch each and one sync of both, one render",
      vim.deep_equal(ids, { "c2", "c3" }) and #rec.sync == 1
      and vim.deep_equal(rec.sync[1].ids, { "c2", "c3" }) and #rec.render == 1,
      vim.inspect({ frames(b) - f1, ids, rec.sync }))
  chk("B1 and both regions are the model's", same(region(b, 2), want_region(n, 2)) and same(region(b, 3), want_region(n, 3)))

  -- an event that is no output event (a status) asks for a render and nothing else
  quiet(b)
  local f2 = frames(b)
  ev(n, "c2", "status", { state = "busy" })
  wait_frames(b, f2, 1)
  chk("B1 a status event: one frame with a render, no sync, no prefetch, no modified set",
      frames(b) - f2 == 1 and #rec.render == 1 and #rec.sync == 0 and #rec.prefetch == 0, vim.inspect({ #rec.render, #rec.sync, #rec.prefetch }))
  chk("B1 and an event, which names no window, renders the buffer's own", #rec.render == 1 and rec.render[1].win == vim.fn.bufwinid(b) and rec.render[1].win ~= -1,
      vim.inspect({ rec.render[1] and rec.render[1].win, vim.fn.bufwinid(b) }))
  ev(n, "c2", "status", { state = "idle" })
  quiet(b)

  -- an update_display_data that changes nothing asks only for the render
  local f3 = frames(b)
  ev(n, "c2", "update_display_data", { display_id = "nope", data = { ["text/plain"] = "x" }, metadata = {} })
  wait_frames(b, f3, 1)
  chk("B1 an update_display_data that touches no output makes a render and no sync", #rec.sync == 0 and #rec.render == 1,
      vim.inspect({ #rec.render, #rec.sync }))

  -- streaming for 400 ms: nothing lost, and no more frames than the clock allows
  quiet(b)
  local f4 = frames(b)
  local t0 = hr()
  local k = 0
  local timer = vim.uv.new_timer()
  timer:start(0, 1, vim.schedule_wrap(function()
    k = k + 1
    stream(n, "c2", "tick " .. k .. "\n")
  end))
  vim.wait(400, function() return false end, 5)
  timer:stop(); timer:close()
  wait_frames(b, f4, 1)
  vim.wait(120)
  local min_gap = math.huge
  for i = 2, #rec.render do min_gap = math.min(min_gap, rec.render[i].t - rec.render[i - 1].t) end
  chk("B1 400 ms of one event per ms: a render every 33 ms at most (the least gap is at least 32 ms)",
      #rec.render >= 5 and min_gap >= 32 * MS, "renders " .. #rec.render .. ", least gap " .. ms(min_gap))
  chk("B1 and the last frame leaves the region the model's, the last event shown",
      same(region(b, 2), want_region(n, 2)) and table.concat(region(b, 2), "\n"):find("tick " .. k, 1, true) ~= nil,
      "events " .. k)
end

-- ═══ B2. Render.refresh from its callers ════════════════════════════════════
section("B2. Render.refresh")
do
  local b, n, w = new_nb()
  quiet(b)
  local callers = {
    { "J.refresh", function() J.refresh(b) end },
    { "Render.refresh with a window", function() Render.refresh(n, w) end },
    { "Render.refresh with no window", function() Render.refresh(n, -1) end },
    { "the edit and command mode switches", function()
        pcall(CellMode.enter_edit, b); pcall(CellMode.enter_command, b)
      end },
    { "the TextChanged autocommand", function() vim.api.nvim_exec_autocmds("TextChanged", { buffer = b }) end },
    { "WinResized (the resize handler)", function() vim.api.nvim_exec_autocmds("WinResized", {}) end },
    { "the window events (BufEnter, WinResized of the buffer)", function()
        vim.api.nvim_exec_autocmds("WinResized", { buffer = b }); vim.api.nvim_exec_autocmds("BufEnter", { buffer = b })
      end },
  }
  for _, c in ipairs(callers) do
    quiet(b)
    local f0 = frames(b)
    local seen
    for _ = 1, 40 do c[2]() end
    vim.schedule(function() seen = frames(b) - f0 end)
    vim.wait(500, function() return seen ~= nil end, 1)
    wait_frames(b, f0, 1)
    vim.wait(80)
    local made = frames(b) - f0
    chk("B2 " .. c[1] .. " x40: one frame, one render (not a render per call)",
        made >= 1 and made <= 2 and #rec.render == made, "frames " .. made .. ", renders " .. #rec.render)
  end
  -- every caller of the list is the clock's: a render a caller asks for reaches do_render only through a frame
  local before = Render._render_n or 0
  quiet(b)
  local f0 = frames(b)
  for _ = 1, 40 do J.refresh(b) end
  wait_frames(b, f0, 1)
  vim.wait(60)
  chk("B2 Render._render_n counts the frames' renders (40 calls, 1 render)", (Render._render_n or 0) - before == 1,
      "renders " .. ((Render._render_n or 0) - before))
end

-- ═══ B3. the busy ticker ═══════════════════════════════════════════════════
section("B3. the busy ticker")
do
  local b, n, w = new_nb()
  quiet(b)
  -- a tick and a cell event in one frame: a full render, the tick's tag gone
  local f0 = frames(b)
  Frame.request(n, { render = true, opts = { exec_tick = true } })
  stream(n, "c2", "x\n")
  wait_frames(b, f0, 1)
  vim.wait(60)
  chk("B3 a tick and an event in one frame make one render, and it is not an exec_tick render",
      #rec.render == 1 and rec.render[1].opts == nil, vim.inspect(rec.render))
  quiet(b)
  n.cell_state["c2"] = { exec_state = "busy", started_ns = hr() }
  Render.refresh(n, w)      -- the render starts the ticker (manage_busy_ticker)
  vim.wait(1400, function() return false end, 10)
  local ticks, plain = 0, 0
  for _, r in ipairs(rec.render) do
    if r.opts and r.opts.exec_tick then ticks = ticks + 1 else plain = plain + 1 end
  end
  chk("B3 the busy ticker asks the clock for a render every 500 ms, tagged exec_tick: 2 ticks in 1.4 s",
      ticks == 2 and plain == 1, "ticks " .. ticks .. " plain " .. plain)
  n.cell_state["c2"] = { exec_state = "idle" }
  Render.refresh(n, w)
  vim.wait(200)
  vim.wait(700, function() return n._tick_timer == nil end, 10)
  chk("B3 the ticker stops when no cell is busy", n._tick_timer == nil)
end

-- ═══ B4. widget redraws and the pending question ════════════════════════════
section("B4. widget redraws, _output_sync_pending")
do
  local b, n = new_nb()
  quiet(b)
  stream(n, "c2", "seed\n"); stream(n, "c3", "seed\n")
  quiet(b)
  -- a buffer that matches its file: clean
  vim.bo[b].modified = false
  n.saved_hash = vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"))
  local f0 = frames(b)
  chk("B4 nothing pending at rest", not J._output_sync_pending(b))
  for _ = 1, 20 do
    J._queue_output_sync(b, n, "c2", { keep_clean = true })
    J._queue_output_sync(b, n, "c3", { keep_clean = true })
  end
  chk("B4 a queued sync is pending", J._output_sync_pending(b) == true)
  wait_frames(b, f0, 1)
  vim.wait(60)
  chk("B4 40 widget redraws of 2 cells in one tick: one frame, one keep-clean sync of both, one render",
      frames(b) - f0 == 1 and #rec.keep == 1 and vim.deep_equal(rec.keep[1].ids, { "c2", "c3" })
      and #rec.sync == 0 and #rec.render == 1, vim.inspect({ frames(b) - f0, rec.keep, #rec.sync, #rec.render }))
  chk("B4 the clean buffer stays clean", vim.bo[b].modified == false)
  chk("B4 nothing pending after the frame", not J._output_sync_pending(b))

  -- keep_clean holds only while every request asked for it, in both orders
  for _, order in ipairs({ "keep then plain", "plain then keep" }) do
    quiet(b)
    vim.bo[b].modified = false
    n.saved_hash = vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"))
    local f1 = frames(b)
    if order == "keep then plain" then
      J._queue_output_sync(b, n, "c2", { keep_clean = true }); J._queue_output_sync(b, n, "c3")
    else
      J._queue_output_sync(b, n, "c3"); J._queue_output_sync(b, n, "c2", { keep_clean = true })
    end
    wait_frames(b, f1, 1)
    vim.wait(60)
    chk("B4 " .. order .. " in one frame: the plain sync of both, not keep-clean, the buffer modified",
        #rec.keep == 0 and #rec.sync == 1 and vim.deep_equal(rec.sync[1].ids, { "c2", "c3" }) and vim.bo[b].modified == true,
        vim.inspect({ rec.keep, rec.sync, vim.bo[b].modified }))
  end
  -- and the next frame keeps a clean buffer clean again
  quiet(b)
  vim.bo[b].modified = false
  n.saved_hash = vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"))
  local f2 = frames(b)
  J._queue_output_sync(b, n, "c2", { keep_clean = true })
  wait_frames(b, f2, 1)
  vim.wait(60)
  chk("B4 after a plain frame the next keep-clean request is keep-clean again", #rec.keep == 1 and vim.bo[b].modified == false,
      vim.inspect(rec.keep))

  -- a request made while the frame's sync runs is the next frame's, and pending says so
  quiet(b)
  local f3 = frames(b)
  local pending_after
  local hooked = J._apply_output_sync
  J._apply_output_sync = function(nb_, ids, opts)
    local first = #rec.sync == 0
    rec.sync[#rec.sync + 1] = { ids = vim.tbl_keys(ids), pending = J._output_sync_pending(b) }
    if first then
      J._queue_output_sync(b, n, "c3")
      pending_after = J._output_sync_pending(b)
    end
    return orig.apply(nb_, ids, opts)
  end
  J._queue_output_sync(b, n, "c2")
  vim.wait(500, function() return #rec.sync >= 2 and not Frame.pending(b) end, 1)
  J._apply_output_sync = hooked
  chk("B4 inside a frame the cells it took are not pending", rec.sync[1] and rec.sync[1].pending == false)
  chk("B4 a request made in the frame is pending, and has a frame of its own",
      pending_after == true and #rec.sync == 2 and frames(b) - f3 == 2, vim.inspect({ pending_after, #rec.sync, frames(b) - f3 }))
end

-- ═══ B5. output records arrived: the repaint ═══════════════════════════════
section("B5. _on_outtext_doc")
do
  local b, n, w = new_nb()
  vim.cmd("vsplit")
  local w2 = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(w2, b)
  quiet(b)
  local f0 = frames(b)
  for _ = 1, 100 do J._on_outtext_doc() end
  wait_frames(b, f0, 1)
  vim.wait(60)
  local wins = {}
  for _, r in ipairs(rec.redraw) do wins[r.win] = (wins[r.win] or 0) + 1 end
  chk("B5 100 doc arrivals in one tick: one frame, one repaint of each of the two windows, valid = false",
      frames(b) - f0 == 1 and wins[w] == 1 and wins[w2] == 1 and #rec.redraw == 2
      and rec.redraw[1].valid == false, vim.inspect({ frames(b) - f0, rec.redraw }))
  chk("B5 a repaint makes no render and no sync", #rec.render == 0 and #rec.sync == 0 and #rec.keep == 0,
      vim.inspect({ #rec.render, #rec.sync }))
  -- arrivals spread over 200 ms: a repaint per frame at most
  quiet(b)
  local f1 = frames(b)
  local t0 = hr()
  local timer = vim.uv.new_timer()
  timer:start(0, 2, vim.schedule_wrap(function() if hr() - t0 < 200 * MS then J._on_outtext_doc() end end))
  vim.wait(260, function() return false end, 5)
  timer:stop(); timer:close()
  wait_frames(b, f1, 1)
  vim.wait(60)
  local made = frames(b) - f1
  chk("B5 arrivals every 2 ms for 200 ms: at most one repaint frame per 33 ms", made >= 3 and made <= 8 and #rec.redraw == 2 * made,
      "frames " .. made .. " repaints " .. #rec.redraw)
  vim.cmd("only")
  vim.api.nvim_set_current_buf(b)
end

-- ═══ B6. the library became usable ═════════════════════════════════════════
section("B6. _on_outtext_ready")
do
  local b1, n1 = new_nb()
  local b2, n2 = new_nb()
  quiet(b1); quiet(b2)
  local f1, f2 = frames(b1), frames(b2)
  for _ = 1, 100 do J._on_outtext_ready() end
  wait_frames(b1, f1, 1); wait_frames(b2, f2, 1)
  vim.wait(60)
  local per = {}
  for _, r in ipairs(rec.render) do per[r.buf] = (per[r.buf] or 0) + 1 end
  chk("B6 100 calls: each notebook draws once", per[b1] == 1 and per[b2] == 1, vim.inspect(per))
  vim.api.nvim_set_current_buf(b1)
end

-- ═══ B7. no set of 'modified' that changes nothing ═════════════════════════
-- A set of an option that already holds redraws the status line (a second flush for every
-- frame of a stream output, whose text change reaches the TextChanged handler). The sets
-- are counted at nvim_set_option_value, which vim.bo goes through (OptionSet does not fire
-- while a -c command runs, the startup).
section("B7. 'modified' is set only when it is not set")
do
  local b, n, w = new_nb()
  quiet(b)
  local sets = 0
  local real_set = vim.api.nvim_set_option_value
  vim.api.nvim_set_option_value = function(name, value, o)
    if name == "modified" and o and o.buf == b then sets = sets + 1 end
    return real_set(name, value, o)
  end
  local function set_modified(v) vim.api.nvim_set_option_value("modified", v, { buf = b }); sets = 0 end
  -- the TextChanged handler of a buffer that is modified, whose text differs from the saved one
  set_modified(true)
  n.saved_hash = "not the hash of this text"
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = b })
  chk("B7 the TextChanged handler sets nothing on a buffer that is modified", sets == 0 and vim.bo[b].modified == true, "sets " .. sets)
  -- and sets it on one that is not, whose text differs from the saved one
  set_modified(false)
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = b })
  chk("B7 and sets it on a buffer that is not, when the text is not the saved one", sets == 1 and vim.bo[b].modified == true, "sets " .. sets)
  -- a keep-clean sync of a buffer that is modified sets nothing
  quiet(b)
  set_modified(true)
  J._sync_keep_clean(n, { c2 = true })
  chk("B7 a keep-clean sync of a buffer that is modified sets nothing", sets == 0 and vim.bo[b].modified == true, "sets " .. sets)
  -- and the frame's own step
  quiet(b)
  set_modified(true)
  Frame.request(n, { modified = true })
  wait_frames(b, frames(b), 1)
  chk("B7 the frame's modified step sets nothing on a buffer that is modified", sets == 0, "sets " .. sets)
  set_modified(false)
  Frame.request(n, { modified = true })
  wait_frames(b, frames(b), 1)
  chk("B7 and sets it once on a buffer that is not", sets == 1 and vim.bo[b].modified == true, "sets " .. sets)
  vim.api.nvim_set_option_value = real_set
end

-- ═══ B8. a notebook the buffer no longer holds ════════════════════════════
-- A read of the file again (:e!) marks the notebook it replaces `reloading` and puts a new
-- one in its buffer; the old one's busy ticker can still ask for renders. A notebook closed
-- with :bdelete keeps its model (its kernel goes on) and its buffer is unloaded.
section("B8. a notebook the buffer no longer holds")
do
  local b, old, w = new_nb()
  quiet(b)
  local snapshot = { cells = {
    { id = "n1", cell_type = "code", source = "print(2)", outputs = {} },
  } }
  local new = Notebook.create(b, old.path, "sess-new-" .. n_nb, snapshot)
  old.reloading = true
  J._populate_buffer(new)
  quiet(b)
  local before = Render._render_n or 0
  local f0 = frames(b)
  Frame.request(new, { render = true, win = w })
  Frame.request(old, { render = true, opts = { exec_tick = true } })
  wait_frames(b, f0, 1)
  vim.wait(60)
  chk("B8 a render the replaced notebook asks for after the new one's leaves the new one's render",
      (Render._render_n or 0) - before == 1, "renders " .. ((Render._render_n or 0) - before))
  quiet(b)
  f0 = frames(b)
  stream(new, "n1", "two\n")
  Frame.request(old, { render = true, opts = { exec_tick = true } })
  wait_frames(b, f0, 1)
  vim.wait(60)
  chk("B8 and the new one's output rows are written", same(region(b, 1), want_region(new, 1)),
      vim.inspect(region(b, 1)))
  -- a frame asked before the read began runs after it: no rows, no flag, no render of it
  local b2, n2 = new_nb()
  quiet(b2)
  vim.bo[b2].modified = false
  n2.cells[2].outputs = { { output_type = "stream", name = "stdout", text = "late\n" } }
  before = Render._render_n or 0
  Frame.request(n2, { modified = true, sync = "c2", render = true })
  n2.reloading = true
  vim.wait(200, function() return not Frame.pending(b2) end, 1)
  chk("B8 a notebook marked reloading after its request takes no rows, no flag and no render",
      #rec.sync == 0 and not vim.bo[b2].modified and (Render._render_n or 0) == before,
      vim.inspect({ sync = #rec.sync, modified = vim.bo[b2].modified, renders = (Render._render_n or 0) - before }))
  -- closed: the buffer unloaded, the model kept
  local b3, n3 = new_nb()
  quiet(b3)
  vim.api.nvim_set_current_buf(b)
  vim.bo[b3].modified = false
  vim.cmd("bdelete! " .. b3)
  n3.cells[2].outputs = { { output_type = "stream", name = "stdout", text = "after\n" } }
  Frame.request(n3, { modified = true, sync = "c2", render = true })
  vim.wait(200, function() return not Frame.pending(b3) end, 1)
  chk("B8 a notebook whose buffer is unloaded takes no rows and no 'modified' flag",
      not vim.api.nvim_buf_is_loaded(b3) and #rec.sync == 0 and not vim.bo[b3].modified,
      vim.inspect({ loaded = vim.api.nvim_buf_is_loaded(b3), sync = #rec.sync, modified = vim.bo[b3].modified }))
end

-- ═══ C. the frame ═══════════════════════════════════════════════════════════
section("C. the frame")
do
  local b, n, w = new_nb()
  quiet(b)
  vim.bo[b].modified = false
  -- the order of the steps
  local f0 = frames(b)
  Frame.request(n, { repaint = true })
  Frame.request(n, { render = true, win = w })
  Frame.request(n, { sync = "c2" })
  Frame.request(n, { prefetch = { "c2", "c3" } })
  Frame.request(n, { modified = true })
  wait_frames(b, f0, 1)
  vim.wait(60)
  local seq = table.concat(rec.seq, ",")
  chk("C1 a frame runs the prefetch, the sync, one render and the repaint, in that order, whatever the order of the requests",
      seq == "prefetch,prefetch,sync,render,repaint,repaint" or seq == "prefetch,prefetch,sync,render,repaint",
      seq)
  chk("C1 and sets 'modified' before the prefetch", rec.prefetch[1] and rec.prefetch[1].modified == true and vim.bo[b].modified == true)
  chk("C1 the sync's own render request joined the frame: 1 frame, 1 render", frames(b) - f0 == 1 and renders(b) >= 1 and #rec.render == 1,
      vim.inspect({ frames(b) - f0, #rec.render }))

  -- a layout change right after a frame: the render waits for the clock, and the redraw and the
  -- statuscolumn evaluated again come after the render, not before it (the buffer's own WinResized
  -- handler asks for one more render a tick later, which is the next frame's)
  quiet(b)
  Render.refresh(n, w)
  vim.wait(300, function() return #rec.render >= 1 and not Frame.pending(b) end, 1)
  reset_rec()
  for _ = 1, 20 do vim.api.nvim_exec_autocmds("WinResized", {}) end
  vim.wait(400, function() return not Frame.pending(b) and #rec.render >= 1 end, 5)
  vim.wait(80)
  chk("C6 a burst of WinResized right after a frame: a render, then a :redraw and one repaint with the statuscolumn evaluated again, before any second render",
      #rec.render >= 1 and #rec.render <= 2 and rec.seq[1] == "render" and rec.seq[2] == "redraw_cmd" and rec.seq[3] == "repaint" and #rec.redraw == 1
      and rec.redraw[1].statuscolumn == true and rec.redraw[1].valid == false, vim.inspect({ rec.seq, rec.redraw }))

  -- exec_tick and no_image: on only while every request of the frame set them
  local function merged(reqs)
    quiet(b)
    local f = frames(b)
    for _, o in ipairs(reqs) do Frame.request(n, { render = true, win = w, opts = o or nil }) end
    wait_frames(b, f, 1)
    vim.wait(60)
    return rec.render[1] and rec.render[1].opts
  end
  local T, I = { exec_tick = true }, { no_image = true }
  chk("C2 two exec_tick requests: exec_tick", vim.deep_equal(merged({ T, T }), { exec_tick = true }))
  chk("C2 an exec_tick request and a plain one: neither", merged({ T, false }) == nil)
  chk("C2 a plain one and an exec_tick request: neither", merged({ false, T }) == nil)
  chk("C2 two no_image requests: no_image", vim.deep_equal(merged({ I, I }), { no_image = true }))
  chk("C2 a no_image request and an exec_tick one: neither", merged({ I, T }) == nil)
  chk("C2 a request with both and one with no_image: no_image only", vim.deep_equal(merged({ { exec_tick = true, no_image = true }, I }), { no_image = true }))
  chk("C2 a plain request in a frame of exec_tick ones: neither", merged({ T, T, false }) == nil)

  -- a Render.refresh after the render step is the next frame's
  quiet(b)
  local f1 = frames(b)
  local real = Render.frame_render
  local asked = false
  Render.frame_render = function(nb_, win_, opts)
    real(nb_, win_, opts)
    if not asked then asked = true; Render.refresh(nb_, win_) end
  end
  Render.refresh(n, w)
  vim.wait(500, function() return asked and frames(b) - f1 >= 2 and not Frame.pending(b) end, 1)
  Render.frame_render = real
  chk("C3 a Render.refresh asked after the render step makes the next frame", frames(b) - f1 == 2, "frames " .. (frames(b) - f1))

  -- a failing step does not stop the others, nor the clock
  quiet(b)
  local f2 = frames(b)
  local p0 = Notebook.prefetch
  Notebook.prefetch = function() error("boom") end
  local seen_warn = false
  local lw = require("jupynvim.log").warn
  require("jupynvim.log").warn = function(m) if tostring(m):find("boom", 1, true) then seen_warn = true end end
  stream(n, "c2", "after boom\n")
  wait_frames(b, f2, 1)
  vim.wait(60)
  Notebook.prefetch = p0
  require("jupynvim.log").warn = lw
  chk("C4 a prefetch that fails is logged and the sync and the render still run",
      seen_warn and #rec.sync == 1 and #rec.render == 1 and same(region(b, 2), want_region(n, 2)))
  quiet(b)
  local f3 = frames(b)
  Render.refresh(n, w)
  chk("C4 the clock goes on after a failed step", wait_frames(b, f3, 1) and not Frame.pending(b))

  -- a render that fails is logged, and the repaint after it still runs
  quiet(b)
  local f4 = frames(b)
  local real_fr = Render.frame_render
  Render.frame_render = function() error("render boom") end
  local warned = false
  local lw2 = require("jupynvim.log").warn
  require("jupynvim.log").warn = function(m) if tostring(m):find("render boom", 1, true) then warned = true end end
  Frame.request(n, { render = true, win = w, repaint = true })
  wait_frames(b, f4, 1)
  vim.wait(60)
  Render.frame_render = real_fr
  require("jupynvim.log").warn = lw2
  chk("C4 a render that fails is logged, and the repaint after it still runs", warned and #rec.redraw == 1 and not Frame.pending(b),
      vim.inspect({ warned, rec.redraw }))

  -- a buffer that goes away with a frame pending
  local b2, n2 = new_nb()
  quiet(b2)
  stream(n2, "c2", "gone\n")
  chk("C5 setup: a frame is pending", Frame.pending(b2))
  vim.v.errmsg = ""
  -- the wipe asks the image module to clear the terminal; no terminal here
  local Image = require("jupynvim.notebook.image")
  local del = Image.delete_all
  Image.delete_all = function() end
  vim.api.nvim_buf_delete(b2, { force = true })
  vim.wait(120)
  Image.delete_all = del
  chk("C5 a buffer wiped with a frame pending: no frame, no error, no state", vim.v.errmsg == "" and Frame._stats[b2] == nil
      and not Frame.pending(b2), vim.v.errmsg)
  local b3, n3 = new_nb()
  quiet(b3)
  stream(n3, "c2", "gone\n")
  Notebook.remove(b3)
  vim.wait(120)
  chk("C5 Notebook.remove drops the clock", Frame._stats[b3] == nil and not Frame.pending(b3))
  vim.api.nvim_set_current_buf(b)
end

-- ═══ D. what is not on the clock ════════════════════════════════════════════
section("D. refresh_sync and the render a frame makes")
do
  local function read(path)
    local f = io.open(path, "r"); if not f then return "" end
    local s = f:read("*a"); f:close(); return s
  end
  local files = vim.fn.globpath(ROOT .. "/lua/jupynvim", "**/*.lua", false, true)
  local sync_users, frame_users, scheduled = {}, {}, {}
  for _, f in ipairs(files) do
    local s = read(f)
    local rel = f:sub(#ROOT + 2)
    for _ in s:gmatch("refresh_sync") do sync_users[rel] = (sync_users[rel] or 0) + 1 end
    for _ in s:gmatch("frame_render") do frame_users[rel] = (frame_users[rel] or 0) + 1 end
    if s:find("_refresh_pending", 1, true) and not rel:find("explorer", 1, true) then scheduled[#scheduled + 1] = rel end
  end
  local allowed = {
    ["lua/jupynvim/notebook/render.lua"] = true,     -- its definition
    ["lua/jupynvim/init.lua"] = true,                -- the layout toggles (explorer, terminal)
    ["lua/jupynvim/notebook/cellmode.lua"] = true,   -- a layout change
    ["lua/jupynvim/notebook/frame.lua"] = true,      -- its header says it is not a member
  }
  local strays = {}
  for rel in pairs(sync_users) do if not allowed[rel] then strays[#strays + 1] = rel end end
  chk("D1 Render.refresh_sync is named only by its definition and the layout changes", #strays == 0, vim.inspect(strays))
  local fr = {}
  for rel in pairs(frame_users) do fr[#fr + 1] = rel end
  table.sort(fr)
  chk("D2 the render a frame makes is named only by render.lua and frame.lua",
      vim.deep_equal(fr, { "lua/jupynvim/notebook/frame.lua", "lua/jupynvim/notebook/render.lua" }), vim.inspect(fr))
  chk("D3 Render.refresh keeps no clock of its own (no pending table, no scheduled call to the render)", #scheduled == 0, vim.inspect(scheduled))
  local init = read(ROOT .. "/lua/jupynvim/init.lua")
  chk("D4 the 150 ms output sync timer is gone", not init:find("q.timer:start(150", 1, true) and not init:find("_out_sync", 1, true))
  local widgets = read(ROOT .. "/lua/jupynvim/notebook/widgets.lua")
  chk("D5 widget redraws ask for a keep-clean output sync", widgets:find("_queue_output_sync(nb.buf, nb, cell.id, { keep_clean = true })", 1, true) ~= nil)
end

-- ═══ E. a picture that has just arrived, or just gone up ═════════════════════
-- A picture's output is asked for when its cell event arrives (not by the frame's render),
-- so it is made while the clock waits; the frame of a picture that has just gone up to the
-- terminal (Frame.request's `now`, the image hook's `up`) runs on the next main loop tick,
-- not after the rest of the 33 ms; and no frame starts while 30 started in the last second,
-- `now` frames included (E3 holds them to the 32 in any 1 s window that A4 holds a flood of
-- text to). Together they keep a 5 MB PNG's arrival to its placement under
-- the 40 ms the proposal sets with the clock in place (image_measure.sh big_png).
section("E. a picture that has just arrived, or just gone up")
do
  local png_fixture = dofile(ROOT .. "/tests/lib/outputs/png_fixture.lua")
  local bufE, nbE, winE = new_nb()
  quiet(bufE)
  -- E1: right after a frame, a `now` request is served on the next tick
  Render.refresh(nbE, winE)
  vim.wait(300, function() return #rec.render >= 1 and not Frame.pending(bufE) end, 1)
  local f0 = frames(bufE)
  Frame.request(nbE, { render = true, win = winE, now = true })
  local seen
  vim.schedule(function() seen = frames(bufE) - f0 end)
  vim.wait(300, function() return seen ~= nil end, 1)
  chk("E1 a `now` request within 33 ms of a frame is served on the next main loop tick", seen == 1, tostring(seen))
  -- E2: a frame that waits on the timer runs at the next tick when a `now` request comes,
  -- as one frame with the work of both
  quiet(bufE)
  Render.refresh(nbE, winE)
  vim.wait(300, function() return #rec.render >= 1 and not Frame.pending(bufE) end, 1)
  f0 = frames(bufE)
  stream(nbE, "c2", "waiting\n")
  local at_tick
  vim.schedule(function() at_tick = frames(bufE) - f0 end)
  vim.wait(300, function() return at_tick ~= nil end, 1)
  chk("E2 setup: the cell event's frame waits on the timer", at_tick == 0 and Frame.pending(bufE), tostring(at_tick))
  Frame.request(nbE, { render = true, win = winE, now = true })
  local after
  vim.schedule(function() after = frames(bufE) - f0 end)
  vim.wait(300, function() return after ~= nil end, 1)
  chk("E2 a `now` request runs the frame that waited, at the next tick, as one frame with its work",
    after == 1 and same(region(bufE, 2), want_region(nbE, 2)), ("frames at the tick %s"):format(tostring(after)))
  -- E3: a flood of `now` requests: at most 32 frames in any 1 s window, the last one served
  quiet(bufE)
  local t0, stop, last_req = hr(), false, nil
  local timer = vim.uv.new_timer()
  timer:start(0, 1, vim.schedule_wrap(function()
    if hr() - t0 > 1200 * MS then stop = true; return end
    Frame.request(nbE, { render = true, win = winE, now = true }); last_req = hr()
  end))
  vim.wait(3000, function() return stop end, 5)
  timer:stop(); timer:close()
  vim.wait(1200, function() return not Frame.pending(bufE) end, 5)
  local ts = {}
  for _, r in ipairs(rec.render) do if r.buf == bufE then ts[#ts + 1] = r.t end end
  local worst, j = 0, 1
  for i = 1, #ts do
    while ts[j] <= ts[i] - 1000 * MS do j = j + 1 end
    worst = math.max(worst, i - j + 1)
  end
  chk("E3 a flood of `now` requests every ms for 1.2 s makes at most 32 frames in any 1 s window",
    #ts >= 20 and worst <= 32, "frames " .. #ts .. ", worst window " .. worst)
  chk("E3 the last `now` request is served", ts[#ts] and last_req and ts[#ts] >= last_req and not Frame.pending(bufE),
    "last frame minus last request " .. ms((ts[#ts] or 0) - (last_req or 0)))
  -- E4: the image hook's `up` (a picture that has just gone up) asks for a `now` frame (a
  -- notebook of its own: E3's flood holds the first one's frames to the cap for a second)
  bufE, nbE, winE = new_nb()
  quiet(bufE)
  Render.refresh(nbE, winE)
  vim.wait(300, function() return #rec.render >= 1 and not Frame.pending(bufE) end, 1)
  f0 = frames(bufE)
  local key = require("jupynvim.notebook.image").output_key(require("jupynvim.notebook.image").output_owner(bufE, "c2"), 1)
  local cellE = nbE:get_cell("c2")
  cellE.outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                      data = { ["image/png"] = png_fixture(4, 4, 1) } } }
  Render.request_images(nbE, cellE)
  local h = nbE.image_hooks[key]
  chk("E4 setup: the output's hooks are made", h ~= nil and type(h.refresh) == "function",
    vim.inspect(nbE.image_hooks and vim.tbl_keys(nbE.image_hooks)))
  local seen_up, seen_plain
  if h then
    quiet(bufE)
    Render.refresh(nbE, winE)
    vim.wait(300, function() return #rec.render >= 1 and not Frame.pending(bufE) end, 1)
    f0 = frames(bufE)
    h.refresh(key, true)
    vim.schedule(function() seen_up = frames(bufE) - f0 end)
    vim.wait(300, function() return seen_up ~= nil end, 1)
    quiet(bufE)
    Render.refresh(nbE, winE)
    vim.wait(300, function() return #rec.render >= 1 and not Frame.pending(bufE) end, 1)
    f0 = frames(bufE)
    h.refresh(key, false)
    vim.schedule(function() seen_plain = frames(bufE) - f0 end)
    vim.wait(300, function() return seen_plain ~= nil end, 1)
  end
  chk("E4 the image hook's refresh for a picture that has just gone up runs its frame at the next tick",
    seen_up == 1, tostring(seen_up))
  chk("E4 and its plain refresh keeps the clock's wait", seen_plain == 0, tostring(seen_plain))
  -- E5: the cell event of an output with a picture asks for the picture at once, before
  -- its frame runs
  quiet(bufE)
  Render.refresh(nbE, winE)
  vim.wait(300, function() return #rec.render >= 1 and not Frame.pending(bufE) end, 1)
  cellE.outputs = {}
  require("jupynvim.notebook.image").release(key)
  local png = png_fixture(8, 8, 3)
  J._handle_cell_event({ session_id = nbE.session_id, cell_id = "c2",
    event = { kind = "display_data", data = { ["image/png"] = png, ["text/plain"] = "<img>" }, metadata = {} } })
  local R = require("jupynvim.notebook.image")._registry
  local asked = R.entries[key] ~= nil
  chk("E5 a cell event with a picture asks for it before its frame runs",
    Frame.pending(bufE) and asked, ("frame pending %s, entry %s"):format(tostring(Frame.pending(bufE)), tostring(asked)))
  vim.wait(300, function() return not Frame.pending(bufE) end, 1)
  -- E6: a `now` request while the clock is held (a notebook's save events hold it,
  -- Frame.hold) runs no frame until the release, and the release serves it at the next
  -- tick, as the request would have been served without the hold (not after the rest of
  -- the 33 ms; a notebook of its own, away from E3's cap)
  local bufH, nbH, winH = new_nb()
  quiet(bufH)
  Render.refresh(nbH, winH)
  vim.wait(300, function() return #rec.render >= 1 and not Frame.pending(bufH) end, 1)
  local h0 = frames(bufH)
  Frame.hold(bufH)
  Frame.request(nbH, { render = true, win = winH, now = true })
  local held_seen
  vim.schedule(function() held_seen = frames(bufH) - h0 end)
  vim.wait(300, function() return held_seen ~= nil end, 1)
  Frame.release(bufH)
  local rel_seen
  vim.schedule(function() rel_seen = frames(bufH) - h0 end)
  vim.wait(300, function() return rel_seen ~= nil end, 1)
  chk("E6 a `now` request while the clock is held runs no frame", held_seen == 0, tostring(held_seen))
  chk("E6 and the release serves it at the next tick", rel_seen == 1, tostring(rel_seen))
  vim.wait(300, function() return not Frame.pending(bufH) end, 1)
  vim.api.nvim_set_current_buf(buf)
end

io.write("\n")
if fails == 0 then
  io.write("ALL FRAME CLOCK CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("%d FRAME CLOCK CHECKS FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
