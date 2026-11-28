-- Floats for the right border on the rows no extmark can reach.
--
-- The right border is a mark per screen row (render.lua, "The right border"), drawn where Neovim
-- reaches a byte of the line. A row whose cells are a tab's, or inline text's, or the end-of-line
-- text's, holds no byte, so no mark of the line lands there; a blank of other text on the last cell
-- is under that text's own priority. The walk gives such a row's index in the list it makes for the
-- line (`floats`, with the highlight of the text whose blank is there, `float_hl`) and this module
-- puts a one cell float over exactly that cell: the border's glyph, its color and the row's own
-- background, opaque, so that nothing is blended with what is under it and nothing is read from the
-- grid.
--
-- A visible float makes Neovim send the whole grid again on every scroll, so floats exist only while
-- some row needs one: they are made when a redraw wants more than there are, hidden when a redraw
-- needs fewer, and closed two to three seconds after the last of them was hidden (or after they were
-- made, if none was ever shown). A float on the screen is in use for as long as it is shown, whether or
-- not anything redraws its window (a screen nothing redraws keeps its border for as long as it is
-- there), and no timer runs while one is shown: the timer ticks once a second only while some window
-- keeps floats of which none is shown. The floats of a window that is gone are closed however it went:
-- by WinClosed, or by the redraw that follows the close when no WinClosed came (finish); those of a
-- window in a tab page that is not the current one, by the redraw that follows the change of tab page,
-- and the redraw that shows the window again makes them anew. A float cannot be opened inside a
-- decoration callback (E565), so one is made in a scheduled call and the window is redrawn; everything
-- else a callback needs to do (move, size, hide, redraw a float, set a highlight) is allowed there and
-- takes effect in the same update.
--
-- Per notebook window (S[win]):
--   anchors  the lines with floats, by 0-based row: { ks = the rows of the line, hls = their
--            highlights, bares = which of them are text drawn with hl_mode "replace" (render.lua
--            rb_float), border = the border's highlight }. A redraw replaces what it redraws; a line
--            that Neovim scrolls without drawing it again keeps its entry, and the floats are placed
--            from the entries again on every redraw of the window (so they move with their lines).
--            The buffer's on_lines moves the entries of lines below a change and drops the changed
--            ones; the view's edges drop those that left it.
--   rows     the lines whose rows Neovim may count wrong, by 0-based row: { the rows the walk counts for the line
--            (what is drawn), the ones of those above the view's skipcol or nil, memo = the layout's memo,
--            d = Neovim's count less the walk's once read } (the walk's `rows` and `rows_above`, set for a line
--            with a tab that starts a row or reaches a row end, or with inline text). A float's line below such
--            a line is placed by the walk's count, not Neovim's. Kept, dropped and moved like `anchors`.
--   pool     the floats: { win = float window, buf = its buffer, row, height, group, shown }.
--   last     when the window's last shown float was hidden (or its floats were made), hrtime: what the timer
--            measures the two seconds from, when none of its floats is shown.
--   view     what a redraw read of the window: top, bot, skip, topfill, height (its rows of text, a winbar's not
--            among them), width, W.
--   seen     a redraw of the window is in progress (begin has run, finish has not).
-- Calls from render.lua's provider: begin and idle (on_win), note (on_line), finish (on_end), attach
-- (do_render).
local M = {}

M.char = "\226\148\130"          -- the box's vertical edge; render.lua sets it
M._enabled = true                -- a test turns it off to compare the bytes a scroll sends

local api = vim.api
local NS = api.nvim_create_namespace("jupynvim.notebook.rborder_float")
local AU = api.nvim_create_augroup("jupynvim.rborder_float", { clear = true })
local IDLE_NS = 2000 * 1e6       -- a window with floats not needed this long gives them up
local S = {}                     -- notebook window -> state
local OWN = {}                   -- float window -> its pool entry
local attached = {}              -- buffer -> true, once its on_lines is on
local groups = {}                -- key -> a highlight group made for a float: { name, and what it is made from }
local group_n = 0
local timer
local checked = false            -- this redraw has read the floats' source groups again (begin)
local parked = {}                -- notebook window in another tab page -> how many floats it showed when it left
local hrtime = vim.uv.hrtime

local BASE = "JupynvimBorderFloatBase"

-- ── colors ─────────────────────────────────────────────────────────────────────────
-- A float's cell is what the border's mark would show there: the mark is drawn with hl_mode "combine",
-- so what its group sets is over the cell's, and the cell's are the background of the hint whose blank it
-- covers (if there is one) over the line's own, the window's Normal (NormalNC in a window that is not the
-- current one) with CursorLine over it on the rows 'cursorline' paints. The groups are made from the resolved
-- attributes of the window's own groups (as its highlight namespace has them), named JupynvimBorderFloat<n>, one for
-- each set of what they are made from, and they follow those groups: a redraw that places floats first reads the
-- groups they come from again (a handful, hl_of) and sets every one anew when one has changed (a
-- plugin that sets FloatBorder as it loads, :hi by hand), and a ColorScheme, which clears them even when it sets
-- the same colors, sets them anew. Nothing is ever read from the grid: its attributes are not the ones drawn.
-- The highlight namespace window `win` draws with (`ns`, 0 for the global one), and a key for what it draws with:
-- 'winhighlight' makes a namespace of its own, whose groups link to the ones it maps them to, and another plugin
-- can set one with nvim_win_set_hl_ns (as window dimming plugins do), which is then the one drawn with, the
-- window's 'winhighlight' or not; a group the namespace does not define is the global one. The key has the
-- 'winhighlight' text too: Neovim defines the groups of the window's own namespace anew when it changes.
local winhl_maps = {}
local function winhl_map(win)
  local ok, s = pcall(api.nvim_get_option_value, "winhighlight", { win = win })
  if not ok then s = "" end
  local ok2, ns = pcall(api.nvim_get_hl_ns, { winid = win })
  if not ok2 or type(ns) ~= "number" or ns < 0 then ns = 0 end
  local key = ns == 0 and s or (s .. "\1" .. ns)
  local map = winhl_maps[key]
  if not map then
    map = { key = key, ns = ns }
    winhl_maps[key] = map
  end
  return map
end

local srcs = {}                   -- a group the floats' groups are made from -> { its name, namespace, attributes then }

-- The attributes of group `name` as highlight namespace `ns` has them (0: the global one; a group it does not
-- define is the global one), its links followed. A read that resolves the links itself (link = false) answers
-- through the namespace of the window being drawn: the groups made again in the redraw of a notebook window whose
-- 'winhighlight' maps Normal would give that Normal to the floats of a notebook in another window (case 18, two
-- notebooks). A read with the links kept is the group's own definition.
local function hl_of(name, ns)
  for _ = 1, 16 do
    local d
    if ns ~= 0 then
      local ok, x = pcall(api.nvim_get_hl, ns, { name = name })
      if ok and next(x) then d = x end
    end
    if not d then
      local ok, x = pcall(api.nvim_get_hl, 0, { name = name })
      if not ok then return {} end
      d = x
    end
    if not d.link then
      -- a group a plugin defines with default = true (in its ColorScheme handler, say) reads back with it, and a
      -- float's group set with it would keep its old attributes when it is set anew (refresh, case 18)
      d.default = nil
      return d
    end
    name = d.link
  end
  return {}
end

local function attrs(name, map)
  if not name then return {} end
  local a = hl_of(name, map.ns)
  srcs[map.ns .. "\0" .. name] = { name, map.ns, a }
  return a
end

-- The attributes of a float's group `g`: the border mark is drawn with hl_mode "combine", so what its group
-- sets is over the cell's, and the cell's are the text's over the line's (CursorLine over the window's Normal,
-- NormalNC over that in a window that is not the current one): the float takes the same layers in that order.
local function spec_of(g)
  local map = g.map
  local spec = attrs("Normal", map)
  if g.other then spec = vim.tbl_extend("force", spec, attrs("NormalNC", map)) end
  if g.cursor then spec = vim.tbl_extend("force", spec, attrs("CursorLine", map)) end
  if g.text then spec = vim.tbl_extend("force", spec, attrs(g.text, map)) end
  return vim.tbl_extend("force", spec, attrs(g.border, map))
end

-- The name of the group for a border highlight `border`, the highlight `text` of a hint's blank (nil if the
-- cell is the line's own), a window that is not the current one (`other`), a row 'cursorline' paints
-- (`cursor`) and what the window draws with (winhl_map).
local function group(border, text, other, cursor, map)
  text = type(text) == "string" and text or nil
  local key = table.concat({ tostring(border), text or "", other and "o" or "c", cursor and "l" or "", map.key }, "\0")
  local g = groups[key]
  if g then return g.name end
  group_n = group_n + 1
  g = { name = "JupynvimBorderFloat" .. group_n, border = border, text = text, other = other, cursor = cursor, map = map }
  api.nvim_set_hl(0, g.name, spec_of(g))
  groups[key] = g
  return g.name
end

-- Every group made for the floats set again from what it is made from now.
M._refreshes = 0                 -- a test counts them
local function refresh()
  M._refreshes = M._refreshes + 1
  srcs = {}
  for _, g in pairs(groups) do pcall(api.nvim_set_hl, 0, g.name, spec_of(g)) end
end

local function same(a, b)
  for k, v in pairs(a) do
    local w = b[k]
    if w ~= v then
      if type(v) ~= "table" or type(w) ~= "table" then return false end
      for k2, v2 in pairs(v) do if w[k2] ~= v2 then return false end end
      for k2 in pairs(w) do if v[k2] == nil then return false end end
    end
  end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

-- The groups the floats' groups are made from, read again: when one has changed, every float group is set anew.
local function check_groups()
  for _, e in pairs(srcs) do
    if not same(e[3], hl_of(e[1], e[2])) then
      refresh()
      return
    end
  end
end

-- ── the floats ─────────────────────────────────────────────────────────────────────
local function drop_float(f)
  OWN[f.win] = nil
  if api.nvim_win_is_valid(f.win) then pcall(api.nvim_win_close, f.win, true) end
  if f.buf and api.nvim_buf_is_valid(f.buf) then pcall(api.nvim_buf_delete, f.buf, { force = true }) end
end

local function close_all(win)
  local st = S[win]
  if not st then return end
  S[win] = nil
  local save = vim.o.eventignore
  vim.o.eventignore = "all"
  pcall(function() for _, f in ipairs(st.pool) do drop_float(f) end end)
  vim.o.eventignore = save
end

-- Whether a float of the window is shown.
local function any_shown(st)
  for _, f in ipairs(st.pool) do
    if f.shown then return true end
  end
  return false
end

-- One pass of the timer at the time `now` (hrtime): a window that is gone is closed, and so is one whose floats none
-- is shown and none was needed for two seconds. A float shown is in use, whatever the time since a redraw placed it (a
-- screen nothing redraws keeps its floats), and so is a window being drawn. Returns whether some window keeps floats
-- that wait to be closed.
local function tick(now)
  local waiting = false
  for win, st in pairs(S) do
    if not api.nvim_win_is_valid(win) then
      close_all(win)
    elseif any_shown(st) or st.seen then
      -- in use: nothing to time
    elseif #st.pool == 0 then
      -- nothing to close
    elseif st.last and now - st.last > IDLE_NS then
      close_all(win)
    else
      waiting = true
    end
  end
  return waiting
end

-- The timer runs only while a window keeps floats of which none is shown: it ticks once a second and stops itself
-- when no window waits (never while a float is shown).
local function ensure_timer()
  if timer then return end
  timer = vim.uv.new_timer()
  timer:start(1000, 1000, vim.schedule_wrap(function()
    if not tick(hrtime()) and timer then
      timer:stop()
      timer:close()
      timer = nil
    end
  end))
end

local function define_base()
  api.nvim_set_hl(0, BASE, {})
end

-- Make floats for window `win` until it has `n` (outside any callback), then draw it again.
local function create(win, n)
  local st = S[win]
  if not st then return end
  st.creating = false
  if not api.nvim_win_is_valid(win) then return close_all(win) end
  define_base()
  local save = vim.o.eventignore
  vim.o.eventignore = "all"
  pcall(function()
  local H = math.max(vim.o.lines, api.nvim_win_get_height(win))
  while #st.pool < n do
    local buf = api.nvim_create_buf(false, true)
    api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
    local lines = {}
    for i = 1, H do lines[i] = M.char end
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local ok, fw = pcall(api.nvim_open_win, buf, false, {
      relative = "win", win = win, row = 0, col = math.max(api.nvim_win_get_width(win) - 1, 0), width = 1, height = 1,
      focusable = false, mouse = false, style = "minimal", zindex = 1, noautocmd = true, hide = true,
    })
    if not ok then
      pcall(api.nvim_buf_delete, buf, { force = true })
      break
    end
    api.nvim_set_option_value("winhighlight", "Normal:" .. BASE .. ",NormalNC:" .. BASE .. ",EndOfBuffer:" .. BASE, { win = fw })
    local f = { win = fw, buf = buf, shown = false }
    OWN[fw] = f
    st.pool[#st.pool + 1] = f
  end
  end)
  vim.o.eventignore = save
  st.last = hrtime()
  ensure_timer()
  if api.nvim_win_is_valid(win) then pcall(api.nvim__redraw, { win = win, valid = false }) end
end

local function hide(f)
  if f.shown and api.nvim_win_is_valid(f.win) then
    pcall(api.nvim_win_set_config, f.win, { hide = true })
  end
  f.shown, f.row, f.height, f.group = false, nil, nil, nil
end

-- How many rows Neovim counts for each line of `st.rows` above row `last` in the view, more than the walk
-- does: nvim_win_text_height is the cursor code's, which counts a tab that 'linebreak' pads past a row end
-- with its padding, one row more than win_line draws (case 19, a smooth scroll can make it one less).
-- Read once per place: a list of { row, difference } of the lines where they differ, or nil.
local function rows_drift(win, st, v, last)
  if next(st.rows) == nil then return nil end
  local list
  for l, e in pairs(st.rows) do
    if l >= v.top and l < last then
      local d = e.d
      if l == v.top then
        -- from where the view's smooth scroll left it: read every time
        local th = api.nvim_win_text_height(win, { start_row = l, start_vcol = v.skip, end_row = l })
        d = th.all - th.fill - (e[1] - (e[2] or 0))
      elseif d == nil then
        -- the difference of a line is kept with its entry (note keeps the entry while the line, its rows and
        -- its layout are what they were): Neovim's count of it does not change with the scroll
        local th = api.nvim_win_text_height(win, { start_row = l, end_row = l })
        d = th.all - th.fill - e[1]
        e.d = d
      end
      if d ~= 0 then
        list = list or {}
        list[#list + 1] = { l, d }
      end
    end
  end
  return list
end

-- The window row of the first row the line at `row0` has on the screen, and the row of the line the view
-- starts with: from the view the redraw read. Neovim's rows of the lines above are less what its count of a
-- line in `drift` (rows_drift) has too many.
local function first_row(win, v, row0, drift)
  if row0 == v.top then return v.topfill, math.floor(v.skip / v.W) end
  local th = api.nvim_win_text_height(win, { start_row = v.top, start_vcol = v.skip, end_row = row0 - 1 })
  local own = api.nvim_win_text_height(win, { start_row = row0, end_row = row0 })
  local first = v.topfill + th.all + own.fill
  for _, e in ipairs(drift or {}) do
    if e[1] < row0 then first = first - e[2] end
  end
  return first, 0
end

-- The screen row and column (from 1) of the first cell of window `win`'s text: a float relative to the window is
-- placed from there, below a winbar (win_screenpos is the window's top row, the winbar's).
local function text_origin(win)
  local wi = vim.fn.getwininfo(win)[1]
  return { wi.winrow + wi.winbar, wi.wincol }
end

-- Whether the cell of text row `r` and column `col` (from text_origin `pos`) shows a blank on the screen as drawn.
-- Neovim's own count of the rows of a line is the cursor code's, and for a line with a tab that it pads past the
-- next row it differs from the drawn rows, so a line below such a line could be placed a row off: a float is
-- never put over a cell that holds text.
local function cell_is_blank(pos, r, col)
  local ok, cell = pcall(api.nvim__inspect_cell, 1, pos[1] - 1 + r, pos[2] - 1 + col)
  return not ok or cell[1] == " " or cell[1] == ""
end

-- The text row (from 0) of the cursor's character in window `win` (from text_origin `pos`), the row Neovim's
-- 'cursorlineopt' "screenline" paints; false when it is off the view or runs over a row end (a tab whose cells
-- reach the next row: Neovim then paints no row of the line, case 19).
local function cursor_screen_row(win, pos, width)
  local c = api.nvim_win_get_cursor(win)
  local sp = vim.fn.screenpos(win, c[1], c[2] + 1)
  if sp.row == 0 or sp.endcol > pos[2] + width - 1 then return false end
  return sp.row - pos[1]
end

-- Place the floats of window `win` from its anchors: runs of consecutive rows of one group are one float.
M._places = 0                    -- a test counts the calls
local function place(win, st)
  M._places = M._places + 1
  local v = st.view
  local map = winhl_map(win)
  local pos = text_origin(win)
  local other = win ~= api.nvim_get_current_win()
  -- 'cursorline' paints the cursor's line in every window that has it on: all its rows with "line" or "both",
  -- only the cursor's own row with "screenline", none with "number" alone
  local cul_line, cul_screen, cur_row, cur_scr = false, false, nil, nil
  if api.nvim_get_option_value("cursorline", { win = win }) then
    for flag in api.nvim_get_option_value("cursorlineopt", { win = win }):gmatch("[^,]+") do
      if flag == "line" or flag == "both" then
        cul_line = true
      elseif flag == "screenline" then
        cul_screen = true
      end
    end
    if cul_line or cul_screen then cur_row = api.nvim_win_get_cursor(win)[1] - 1 end
  end
  local list = {}
  local last = -1
  for row0 in pairs(st.anchors) do
    if row0 > last then last = row0 end
  end
  local drift = rows_drift(win, st, v, last)
  for row0, a in pairs(st.anchors) do
    local cursor = cul_line and row0 == cur_row
    local nbase = (other and "o" or "c") .. (cursor and "l" or "")
    local names = a.names
    if not names or a.nbase ~= nbase or a.nmap ~= map.key then
      names = {}
      a.names, a.nbase, a.nmap = names, nbase, map.key
    end
    local first, k0 = first_row(win, v, row0, drift)
    for j, k in ipairs(a.ks) do
      local r = first + k - k0
      if r >= 0 and r < v.height and cell_is_blank(pos, r, v.width - 1) then
        local hl = a.hls and a.hls[j]
        local bare = a.bares and a.bares[j]
        local g
        if bare then
          -- the blank of text drawn with hl_mode "replace": its colors over the window's, never the cursor line's
          g = group(a.border, hl, other, false, map)
        else
          local hk = type(hl) == "string" and hl or false
          g = names[hk]
          if not g then
            g = group(a.border, hl, other, cursor, map)
            names[hk] = g
          end
        end
        if cul_screen and row0 == cur_row and not bare then
          if cur_scr == nil then cur_scr = cursor_screen_row(win, pos, v.width) end
          if cur_scr == r then g = group(a.border, hl, other, true, map) end
        end
        list[#list + 1] = { r = r, g = g }
      end
    end
  end
  table.sort(list, function(a, b) return a.r < b.r end)
  local runs = {}
  for _, e in ipairs(list) do
    local last = runs[#runs]
    if last and last.g == e.g and last.r + last.n == e.r then
      last.n = last.n + 1
    elseif not (last and last.r == e.r) then
      runs[#runs + 1] = { r = e.r, n = 1, g = e.g }
    end
  end
  local col = math.max(v.width - 1, 0)
  local used = 0
  for i, run in ipairs(runs) do
    local f = st.pool[i]
    if f and not api.nvim_win_is_valid(f.win) then
      OWN[f.win] = nil
      table.remove(st.pool, i)
      f = st.pool[i]
    end
    if not f then
      st.want = math.max(st.want or 0, #runs)
    else
      used = used + 1
      local moved = not f.shown or f.row ~= run.r or f.height ~= run.n or f.col ~= col
      if moved then
        pcall(api.nvim_win_set_config, f.win, {
          relative = "win", win = win, row = run.r, col = col, width = 1, height = run.n, hide = false,
        })
      end
      -- a float that only moved keeps its cells; one that came, grew or changed its group is drawn again
      local redraw = not f.shown or f.height ~= run.n or f.group ~= run.g
      f.row, f.height, f.group, f.col, f.shown = run.r, run.n, run.g, col, true
      if redraw then pcall(api.nvim__redraw, { win = f.win, valid = false }) end
    end
  end
  local hid = false
  for i = used + 1, #st.pool do
    local f = st.pool[i]
    if f.shown then
      hide(f)
      hid = true
    end
  end
  -- the last shown float is gone: from now the window's floats wait to be closed
  if used == 0 and hid then
    st.last = hrtime()
    ensure_timer()
  end
end

-- ── what the provider calls ───────────────────────────────────────────────────────────
-- A redraw of `win` begins (ctx: render.lua's context of it). The first window of a redraw that has floats reads the
-- groups they are made from again before any float is drawn (check_groups).
function M.begin(win, ctx)
  local st = S[win]
  if not st then return end
  if not checked and #st.pool > 0 then
    checked = true
    check_groups()
  end
  st.seen = true
  st.view = { top = ctx.top, bot = ctx.bot, skip = ctx.skip, topfill = ctx.topfill, height = ctx.H, width = ctx.width, W = ctx.W }
  st.want = nil
  for row0 in pairs(st.anchors) do
    if row0 < ctx.top or row0 > ctx.bot then st.anchors[row0] = nil end
  end
  for row0 in pairs(st.rows) do
    if row0 < ctx.top or row0 > ctx.bot then st.rows[row0] = nil end
  end
end

-- The line at `row0` has been walked: `cols.floats` (nil when it has none) are its rows that need one, and
-- `cols.rows` (nil unless Neovim counts the line's rows wrong, see render.lua rb_rows) its rows as drawn.
-- cols is nil for a line that is not boxed, or has no border this redraw.
function M.note(win, row0, cols, ctx, border)
  local fl, rows = cols and cols.floats, cols and cols.rows
  local st = S[win]
  if not (fl or rows) then
    if st then
      if st.anchors[row0] then st.anchors[row0] = nil end
      if st.rows[row0] then st.rows[row0] = nil end
    end
    return
  end
  if not M._enabled then return end
  if not st then
    st = { pool = {}, anchors = {}, rows = {} }
    S[win] = st
    st.buf = api.nvim_win_get_buf(win)
    st.view = { top = ctx.top, bot = ctx.bot, skip = ctx.skip, topfill = ctx.topfill, height = ctx.H, width = ctx.width, W = ctx.W }
    st.seen = true
    M.attach(st.buf)
  end
  if rows then
    -- the entry stays (with the difference it has read, rows_drift) while the walk gives the same cols: the memo's
    -- entry of the line as it was, its text, its marks and the layout (any change of them makes another, and Neovim's
    -- count of the line can change with its marks while the drawn rows do not); an edit drops it (on_lines)
    local old = st.rows[row0]
    if not (old and old.cols == cols) then
      st.rows[row0] = { rows, cols.rows_above, cols = cols }
    end
  else
    st.rows[row0] = nil
  end
  st.anchors[row0] = fl and { ks = fl, hls = cols.float_hl, bares = cols.float_bare, border = border } or nil
end

-- Whether window `win` is off the screen for good or for now: gone, or in a tab page that is not the current one.
local function away(win)
  return not api.nvim_win_is_valid(win) or api.nvim_win_get_tabpage(win) ~= api.nvim_get_current_tabpage()
end

-- The floats of window `win` closed, outside any callback; a window that is still there keeps the number it showed, and
-- entering its tab page makes that many again before the redraw that places them (TabEnter).
local function park(win)
  local st = S[win]
  if st and api.nvim_win_is_valid(win) then
    local n = 0
    for _, f in ipairs(st.pool) do
      if f.shown then n = n + 1 end
    end
    if n > 0 then parked[win] = n end
  end
  close_all(win)
end

-- The floats of a window that is away, closed if it still is.
local function close_away(win)
  if away(win) then park(win) end
end

-- The redraw is over (on_end): place the floats of every window it drew that has a line needing one or a float
-- shown (to hide it); a window that only keeps the rows of its lines has nothing to place. A window that is away has its
-- floats closed after the redraw, whether or not this redraw drew it. Gone: Neovim fires no WinClosed for a window closed
-- under :noautocmd or an 'eventignore' that holds it, or inside another autocommand's callback that is not nested, and no
-- timer runs while a float is shown, so the redraw that follows the close is what drops such a window. In another tab page:
-- nothing of it is on the screen, and Neovim 0.11.5 crashes when nvim_win_close closes the last window of another tab page
-- that holds a float; the redraw that shows the window again makes its floats anew.
function M.finish()
  checked = false
  for win, st in pairs(S) do
    if away(win) then
      st.seen = false
      vim.schedule(function() close_away(win) end)
    elseif st.seen then
      st.seen = false
      if next(st.anchors) == nil and next(st.rows) == nil and #st.pool == 0 then
        S[win] = nil
      elseif next(st.anchors) ~= nil or any_shown(st) then
        place(win, st)
        if (st.want or 0) > #st.pool and not st.creating then
          st.creating = true
          local n = st.want
          vim.schedule(function() create(win, n) end)
        end
      end
    end
  end
end

-- Whether the window has floats or lines that need them: a redraw made while the statuscolumn width is the bare
-- number width (render.lua's ctx.transient) places them from the API's counts of rows, which are for the stale
-- width, so render.lua asks for another redraw of the window (its on_end).
function M.active(win)
  local st = S[win]
  return st ~= nil and (#st.pool > 0 or next(st.anchors) ~= nil)
end

-- The window draws no boxed cell now (another buffer, or none): its floats are not needed.
function M.idle(win)
  local st = S[win]
  if not st then return end
  st.anchors, st.rows = {}, {}
  local hid = false
  for _, f in ipairs(st.pool) do
    if f.shown then hid = true end
    hide(f)
  end
  if hid then
    st.last = hrtime()
    ensure_timer()
  end
end

-- Lines moved: the entries of lines below a change move with them, those that were changed go.
function M.attach(buf)
  if attached[buf] then return end
  attached[buf] = true
  api.nvim_buf_attach(buf, false, {
    on_lines = function(_, b, _, first, last_old, last_new)
      for _, st in pairs(S) do
        if st.buf == b then
          local shift = last_new - last_old
          for _, key in ipairs({ "anchors", "rows" }) do
            local map = st[key]
            if next(map) then
              local moved = {}
              for row0, a in pairs(map) do
                if row0 >= last_old then
                  moved[row0 + shift] = a
                elseif row0 < first then
                  moved[row0] = a
                end
              end
              st[key] = moved
            end
          end
        end
      end
    end,
    on_detach = function() attached[buf] = nil end,
  })
end

if jit then
  for _, fn in ipairs({ M.begin, M.note, M.finish, M.idle, M.attach, place, first_row, rows_drift, group, winhl_map, attrs, hide, cell_is_blank,
      text_origin, spec_of, refresh, same, check_groups, cursor_screen_row, any_shown, hl_of, away }) do
    jit.off(fn, true)
  end
end

-- A test reads the time begin and finish take (os.clock, the process's CPU time) with M._time on:
-- M._cpu is the seconds so far, M._calls how many redraws finished. note is not timed: it does a
-- table lookup or two, and is called once per drawn line, so timing it would be most of what it measured.
M._cpu, M._calls = 0, 0
for _, name in ipairs({ "begin", "finish" }) do
  local fn = M[name]
  M[name] = function(...)
    if not M._time then return fn(...) end
    local t = os.clock()
    local a, b = fn(...)
    M._cpu = M._cpu + os.clock() - t
    if name == "finish" then M._calls = M._calls + 1 end
    return a, b
  end
end

if jit then
  for _, fn in ipairs({ M.begin, M.finish }) do jit.off(fn, true) end
end

-- The float's own windows: they draw the border's glyph in their group.
local PROVIDER = {
  on_win = function(_, fw)
    if not OWN[fw] then return false end
  end,
  on_line = function(_, fw, fbuf, row)
    local f = OWN[fw]
    if f and f.group then
      api.nvim_buf_set_extmark(fbuf, NS, row, 0, { ephemeral = true, end_col = #M.char, hl_group = f.group, priority = 4096 })
    end
  end,
}
api.nvim_set_decoration_provider(NS, PROVIDER)
-- test hooks: a test times this provider's callbacks by registering its own table (wrapping these) for the namespace
-- and puts this one back after
M._provider, M._ns = PROVIDER, NS

-- Windows that close take their floats along; a new colorscheme, which clears the floats' groups, sets them
-- again. (A window that shows another buffer hides its floats in its next redraw: render.lua's on_win calls idle.)
api.nvim_create_autocmd("WinClosed", {
  group = AU,
  callback = function(args)
    local w = tonumber(args.match)
    if S[w] then
      vim.schedule(function() close_all(w) end)
    elseif OWN[w] then
      OWN[w] = nil
    end
  end,
})
-- A tab page left: the floats of its windows are closed at once (a script that leaves a tab page and closes its last window
-- with nvim_win_close before any redraw would crash Neovim 0.11.5 with them there); a change of tab page under :noautocmd
-- leaves them to the redraw that follows (finish).
api.nvim_create_autocmd("TabLeave", {
  group = AU,
  callback = function()
    local tab = api.nvim_get_current_tabpage()
    for w in pairs(S) do
      if api.nvim_win_is_valid(w) and api.nvim_win_get_tabpage(w) == tab then park(w) end
    end
  end,
})
-- A tab page entered: the windows of it whose floats were closed when it was left get as many as they showed, before the
-- redraw that shows them (which places them in the same update).
api.nvim_create_autocmd("TabEnter", {
  group = AU,
  callback = function()
    local tab = api.nvim_get_current_tabpage()
    for w, n in pairs(parked) do
      if not api.nvim_win_is_valid(w) then
        parked[w] = nil
      elseif api.nvim_win_get_tabpage(w) == tab then
        parked[w] = nil
        if not S[w] then S[w] = { pool = {}, anchors = {}, rows = {}, buf = api.nvim_win_get_buf(w) } end
        create(w, n)
      end
    end
  end,
})
api.nvim_create_autocmd("ColorScheme", {
  group = AU,
  callback = function() refresh() end,
})

-- Test hooks.
function M._windows()
  local n = 0
  for _, st in pairs(S) do n = n + #st.pool end
  return n
end
function M._state(win) return S[win] end
-- whether the timer exists: it runs only while a window keeps floats of which none is shown; and one pass of it at the
-- time `now` (hrtime), which returns whether a window keeps floats waiting to be closed
function M._timer_on() return timer ~= nil end
M._tick = tick
M._rows_drift = rows_drift
function M._close_all()
  for win in pairs(S) do close_all(win) end
  for win in pairs(parked) do parked[win] = nil end
end
-- how many floats window `win` showed when its tab page was left (nil when none is kept for it)
function M._parked(win) return parked[win] end

return M
