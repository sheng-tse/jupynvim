-- VSCode-style cell interaction model.
--
-- A notebook buffer is always in one of two modes:
--
--   COMMAND (default)  j/k select whole cells (thick gutter bar, like
--                      VSCode's blue selection bar; the text cursor is
--                      hidden). The buffer is non-modifiable so stray keys
--                      can't edit text. Enter (or i) dives into the
--                      selected cell, restoring the cursor where you last
--                      left it in that cell. a/b add cells, dd deletes,
--                      yy/p copy/paste cells, gg/G first/last.
--
--   EDIT               normal vim INSIDE the cell: motions are confined to
--                      the cell (G/gg go to the cell's last/first line and
--                      anything that strays is clamped back). Esc returns
--                      to COMMAND.
--
-- The statuscolumn IS the left side of each cell's frame: per-cell line
-- numbers (relative distances anchored on the line the cursor last sat
-- on; the anchor line keeps its in-cell absolute number, highlighted),
-- the selection bar, and the box's left border. Markdown cells and
-- output rows get bar-only gutters, exactly like VSCode. Keeping the
-- border out of the text area also means the insert cursor aligns
-- correctly on empty lines.

local M = {}

local Notebook = require("jupynvim.notebook")

local ns = vim.api.nvim_create_namespace("jupynvim.notebook.cellmode")

-- Gutter geometry: [bar 1][num 3][sp 1][border 1][sp 1] = 7 cells.
M.GUTTER = 7

-- buf -> { mode = "command"|"edit", edit_idx = n, pos = {idx -> {l, c}} }
local state = {}

-- ── cell ranges (cached by changedtick) ────────────────────────────────────
local _range_cache = {}  -- buf -> { tick, ranges }

-- Ranges are 0-based [start, stop) over buffer lines; sep lines excluded.
function M.ranges(buf)
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local c = _range_cache[buf]
  if c and c.tick == tick then return c.ranges end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ranges = {}
  local cur, out_sep = 0, nil
  for i, line in ipairs(lines) do
    if line == Notebook.CELL_SEP then
      table.insert(ranges, {
        start = cur,
        stop = out_sep or (i - 1),          -- SOURCE end (exclusive)
        out_sep = out_sep,                   -- 0-based OUT_SEP line, if any
        out_stop = out_sep and (i - 1) or nil, -- output end (exclusive)
      })
      cur, out_sep = i, nil
    elseif line == Notebook.OUT_SEP and not out_sep then
      out_sep = i - 1
    end
  end
  table.insert(ranges, {
    start = cur,
    stop = out_sep or #lines,
    out_sep = out_sep,
    out_stop = out_sep and #lines or nil,
  })
  _range_cache[buf] = { tick = tick, ranges = ranges }
  return ranges
end

-- Cell index (1-based) containing 1-based line `lnum`; sep lines belong to
-- the cell ABOVE them (feels right when scanning down).
function M.cell_idx_at(buf, lnum)
  local ranges = M.ranges(buf)
  for i, r in ipairs(ranges) do
    if lnum - 1 < r.stop or i == #ranges then return i, r end
    local next_start = ranges[i + 1] and ranges[i + 1].start or r.stop
    if lnum - 1 < next_start then return i, r end  -- on the separator below cell i
  end
  return #ranges, ranges[#ranges]
end

function M.mode(buf) return (state[buf] or {}).mode or "edit" end
-- The mode a notebook opens in: command, with no cell being edited. The open
-- sets it before its first render (which comes before attach, and is what
-- the redraw attach ends with paints), so that render draws every cell as the
-- notebook stays. Read before it, the "edit" above (a buffer not known yet)
-- or the mode a notebook read again in place was left in drew the selected
-- markdown or raw cell as its edit box for the first frame.
function M.opening(buf)
  state[buf] = { mode = "command", pos = {}, region = "src" }
end
function M._state_for_test(buf) return state[buf] or {} end
function M.is_command(buf) return M.mode(buf) == "command" end

function M.selected_idx(buf)
  local win = vim.fn.bufwinid(buf)
  if win == -1 then return 1 end
  local lnum = vim.api.nvim_win_get_cursor(win)[1]
  local idx = M.cell_idx_at(buf, lnum)
  return idx
end

-- Per-cell remembered cursor positions (idx -> {line, col}), for the
-- cursor-persistence module to save and restore across reopen.
function M.get_positions(buf)
  return (state[buf] or {}).pos or {}
end

function M.set_position(buf, idx, line, col)
  state[buf] = state[buf] or { pos = {} }
  state[buf].pos = state[buf].pos or {}
  state[buf].pos[idx] = { line, col or 0 }
end

-- ── statuscolumn ───────────────────────────────────────────────────────────
-- Per-cell gutter. Every branch renders exactly M.GUTTER display cells so
-- the text area never shifts between lines.
--
-- `buf` is baked into each window's option string: the expression can be
-- evaluated while a DIFFERENT window is current (file explorer focused,
-- for example), so resolving "the current buffer" here used to blank the
-- whole gutter and visually break every frame's left side.
function M.statuscol(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    buf = vim.api.nvim_get_current_buf()
  end
  local lnum, virtnum = vim.v.lnum, vim.v.virtnum
  local win = vim.g.statusline_winid
  local at = M._stc_at[win]
  if virtnum >= 0 then
    -- The topline's own rows (see M._stc_top): a row Neovim numbers with a line above the window's topline and a
    -- virtual number that counts on from 0 is a row of the topline.
    local top = M._stc_top[win]
    if top and lnum < top then lnum = top end
    if M._stc_measure[win] then
      M._stc_measure[win] = nil     -- the measurement of the gutter's width: no row of the window
    elseif at and (at <= 0 or vim.v.lnum == at or vim.v.lnum == at - 1) then
      local rest = M._stc_rest[win]
      if not rest and win == vim.api.nvim_get_current_win() and vim.wo[win].foldenable then
        rest = math.max(vim.fn.foldclosedend(lnum), lnum)   -- the next line drawn is the one after the fold
      end
      M._stc_at[win] = -(rest or lnum)
    end
  elseif at then
    -- A filler row: its line is worked out (see M._stc_at), v:lnum may be any line's.
    local below = at > 0 and at or 1 - at
    local over, framed = M._rows_over(buf, below)
    if -virtnum <= over then return M._statuscol_for(buf, below, virtnum, -virtnum <= framed) end
    lnum = below - 1
  end
  return M._statuscol_for(buf, lnum, virtnum)
end

-- The topline (1-based) of each window of the redraw that is drawing it. With the filler rows under the line above the
-- topline hidden in whole or part (a view that starts at a cell separator, with the previous cell's blank row, bottom
-- border and gap scrolled off above it), Neovim evaluates the first rows of the topline with the number of the line
-- above it and a virtual number that counts on from 0 (as many rows as filler rows are hidden; plain Neovim 0.11 and
-- 0.12 do the same under any line that has virtual lines), so the statuscolumn drew that line's gutter, its relative
-- number and left border, over the next cell's top border. Of the lines above the topline only filler rows are on
-- the screen, and they have v:virtnum < 0, so a row with v:virtnum >= 0 and a v:lnum below the topline is a row of
-- the topline: the rule in M.statuscol. The border provider (render.lua) records the window it is asked to draw in
-- on_win, for every window and before its early returns, and clears the table in on_end, so an evaluation outside a
-- redraw cycle (a test, nvim_eval_statusline) is never remapped. g:statusline_winid is the window being drawn for the
-- 'statuscolumn' this module sets (the "%!" form), on Neovim 0.11 and 0.12.
M._stc_top = {}

-- Where the redraw that is drawing each window has come to, which gives a filler row its line.
--
-- v:lnum does not give it (plain Neovim 0.11 and 0.12). Neovim sets v:lnum for the first filler row between two lines
-- and for the first one of the line below. A row that covers the gutter (virt_lines_leftcol) is never evaluated, so when
-- the first row is such a one, the rows after it see the v:lnum of whatever was drawn before them. In a redraw of a few
-- lines that can be any line of the window.
--
-- _stc_at[win] says which line comes next:
--   L > 0    on_line of the border provider (render.lua) came for line L: its filler rows are drawn now, then its text.
--   -L or 0  no on_line came since the text of line L: the filler rows are those between L and the next line.
--   nil      outside a redraw, or a notebook with no boxed cell: v:lnum is taken as it is.
-- No on_line comes in two cases:
--   - Neovim draws only the gutter of a line, not its text. It does so for every line when the cursor is on another line
--     than in the last redraw ('relativenumber'), and for every line below an edit that put lines in or took lines out.
--     _stc_at then moves along with the text rows (M.statuscol).
--   - The rows are under the last line of the buffer, which every redraw draws. _stc_rest[win] is that line in a redraw
--     that does not go through every gutter, and nil in one that does.
-- _stc_measure[win]: Neovim does not know the gutter's width yet (after a popup, a split or a resize) and evaluates the
-- expression once, with a line of its own choice, before the first row. That call is no row.
-- on_win sets all of them, on_end clears them.
M._stc_at, M._stc_rest, M._stc_measure = {}, {}, {}

-- The filler rows above line `lnum` (1-based) that belong to it (virt_lines_above, of any plugin), which are the last ones
-- before its text: how many there are, and how many of them are inside the frame. The top border is one of them, so a row
-- before it is outside; above a line without one all are inside.
function M._rows_over(buf, lnum)
  local ok, marks = pcall(vim.api.nvim_buf_get_extmarks, buf, -1, { lnum - 1, 0 }, { lnum - 1, -1 },
    { details = true, type = "virt_lines" })
  if not ok then return 0, 0 end
  local nb = Notebook.get(buf)
  local over, framed = 0, nil
  for _, m in ipairs(marks) do
    local d = m[4]
    if d.virt_lines and d.virt_lines_above then
      over = over + #d.virt_lines
      if nb and d.ns_id == nb.border_ns and d.virt_lines_leftcol then
        framed = 0
      elseif framed then
        framed = framed + #d.virt_lines
      end
    end
  end
  return over, framed or over
end

-- The filler rows between line `lnum` (1-based) and the next one, all of
-- them: the virtual rows of any plugin under this line and above the next.
-- Neovim gives each of them v:virtnum = -(the rows left, itself included),
-- so the first one is virtnum = -rows. A leftcol row
-- counts here and is never evaluated by the statuscolumn. Inside a pcall
-- because an error in a 'statuscolumn' expression makes Neovim drop the
-- option.
function M._rows_after(buf, lnum)
  local win = vim.fn.bufwinid(buf)
  if win == -1 then return 0 end
  local th = vim.api.nvim_win_text_height
  local ok, n = pcall(function()
    if lnum < vim.api.nvim_buf_line_count(buf) then
      return th(win, { start_row = lnum, end_row = lnum }).fill
    end
    -- rows under the last line count only in a call with no end_row
    return th(win, { start_row = lnum - 1 }).fill
      - th(win, { start_row = lnum - 1, end_row = lnum - 1 }).fill
  end)
  return ok and n or 0
end

-- Pure form (testable): gutter content for (buf, lnum, virtnum). A filler row (virtnum < 0) is one under the line, or
-- with `framed` one above it: true inside the frame, false outside.
function M._statuscol_for(buf, lnum, virtnum, framed)
  local nb = Notebook.get(buf)
  if not nb then return "" end
  local ranges = M.ranges(buf)
  local line0 = lnum - 1
  local r, idx
  for i, range in ipairs(ranges) do
    if line0 >= range.start and line0 < (range.out_stop or range.stop) then
      r, idx = range, i
      break
    end
  end
  if not r then return string.rep(" ", M.GUTTER) end  -- separator line
  local sel = M.selected_idx(buf)
  local st = state[buf]
  local cell = nb.cells[idx]
  local command = M.is_command(buf)
  local editing = (not command) and idx == ((st and st.edit_idx) or sel)
  local boxed = (cell and cell.cell_type == "code") or editing
  -- selection indicator: far-left bar (VSCode), same for every cell type;
  -- frames themselves stay calm and identical. Every row this function draws
  -- has the bar: source and output lines, the messages of diagnostics shown as
  -- rows, the blank row under a code cell's last line, markdown's virtual rows
  -- (table borders, images). The rows that cover the gutter (virt_lines_leftcol: the header and footer
  -- borders, images, the gap before them) are never evaluated here and have
  -- none; that is also why the blank row is not one of them.
  local bar = (idx == sel) and "%#JupynvimBarSel#▌%*" or " "
  local in_src = line0 < r.stop
  -- The filler rows inside the frame get the left border too: every one under
  -- a line in the middle of the cell (a diagnostic's message, another plugin's
  -- rows: the cell goes on below them), one above a line when it comes after
  -- the top border (`framed`), and under the last line those of the
  -- cell's lead mark (render.lua: messages, then the blank row), which are the
  -- first ones. Neovim numbers the filler rows under a line up to -1, so the
  -- first is virtnum = -the rows under the line.
  local inside = framed ~= false
  if framed == nil and virtnum < 0 and in_src and boxed and lnum == r.stop then
    local lead = nb._lead_rows and nb._lead_rows[cell.id] or 1
    inside = virtnum < lead - M._rows_after(buf, lnum)
  end
  if not inside or not in_src or not boxed then
    return bar .. string.rep(" ", M.GUTTER - 1)
  end
  local cbusy = cell and nb.cell_state and nb.cell_state[cell.id]
    and nb.cell_state[cell.id].exec_state == "busy"
  local edge = "%#" .. (cbusy and "JupynvimBusy" or "JupynvimBorder") .. "#│%* "
  if virtnum ~= 0 then
    -- wrap continuation rows (virtnum > 0) carry no number; the filler rows
    -- inside the frame (virtnum < 0) none either
    return bar .. "    " .. edge
  end
  -- RELATIVE numbering in EVERY cell, anchored on the cell's "current line",
  -- which is ALWAYS highlighted ORANGE. The current line is, in order: the live
  -- cursor while you're editing this cell; else the line you last sat on once
  -- you've edited it (remembered across Esc and across moving away); else, by
  -- default, the cell's FIRST line. So a cell you've never entered still shows
  -- its first line as the current line in orange, like VSCode. Other lines show
  -- their distance to it. In command mode the orange is a stable per-cell marker
  -- (first/remembered): j/k moves the selection bar, not the orange; only the
  -- live cursor while editing moves it.
  local n, num_hl = line0 - r.start + 1, "LineNr"
  local anchor = r.start + 1
  local saved = st and st.pos and st.pos[idx]
  if saved and saved[1] - 1 >= r.start and saved[1] - 1 < r.stop then
    anchor = saved[1]
  end
  if not command then
    local win = vim.fn.bufwinid(buf)
    if win ~= -1 then
      local cl = vim.api.nvim_win_get_cursor(win)[1]
      if cl - 1 >= r.start and cl - 1 < r.stop then anchor = cl end
    end
  end
  if lnum == anchor then
    num_hl = "CursorLineNr"                      -- the current line, in orange
  else
    n = math.abs(lnum - anchor)                  -- distance to the current line
  end
  return bar .. "%#" .. num_hl .. "#" .. string.format("%3d", n) .. "%* " .. edge
end

-- ── selection / cursor visibility ──────────────────────────────────────────
local _saved_guicursor = nil

local function hide_cursor()
  if _saved_guicursor == nil then
    _saved_guicursor = vim.go.guicursor
  end
  vim.go.guicursor = "a:JupynvimHiddenCursor"
end

local function show_cursor()
  if _saved_guicursor ~= nil then
    vim.go.guicursor = _saved_guicursor
    _saved_guicursor = nil
  end
end

local function refresh_render(buf, opts)
  local nb = Notebook.get(buf)
  if nb then
    require("jupynvim.notebook.render").refresh(nb, vim.fn.bufwinid(buf), opts)
  end
end

-- ── mode switching ─────────────────────────────────────────────────────────
local function with_modifiable(buf, fn)
  local was = vim.bo[buf].modifiable
  vim.bo[buf].modifiable = true
  local ok, err = pcall(fn)
  vim.bo[buf].modifiable = was
  if not ok then error(err) end
end
M.with_modifiable = with_modifiable

function M.enter_command(buf, opts)
  buf = buf or vim.api.nvim_get_current_buf()
  state[buf] = state[buf] or { pos = {} }
  local win = vim.fn.bufwinid(buf)
  if state[buf].mode ~= "command" then
    -- remember where the cursor was inside the cell we're leaving (source
    -- positions only: the anchor and Enter-restore both live in the source)
    if win ~= -1 and state[buf].edit_idx then
      local cur = vim.api.nvim_win_get_cursor(win)
      local r = M.ranges(buf)[state[buf].edit_idx]
      if r and cur[1] - 1 >= r.start and cur[1] - 1 < r.stop then
        state[buf].pos[state[buf].edit_idx] = cur
      end
    end
  end
  state[buf].mode = "command"
  state[buf].edit_idx = nil
  vim.bo[buf].modifiable = false
  if win ~= -1 and vim.api.nvim_get_current_buf() == buf then
    hide_cursor()
  end
  -- The hidden command-mode cursor must not paint a line: with the user's
  -- 'cursorline' on, Neovim would light up the parked cursor's first line (its
  -- number in CursorLineNr + the CursorLine background), competing with the
  -- per-cell orange anchor, which is the SOLE current-line indicator here.
  -- j/k select whole cells; the cursor's exact line is irrelevant in command
  -- mode, so it must not be highlighted. Restored on edit (see enter_edit).
  if win ~= -1 then pcall(function() vim.wo[win].cursorline = false end) end
  refresh_render(buf)
  -- opts.redraw == false: the caller paints when its frames exist (the open)
  if not (opts and opts.redraw == false) then vim.cmd("redraw") end
end

-- Show the virtual lines above buffer line 1 (the first cell's top border) in
-- window `win`: the view goes to topline 1 with exactly that many filler rows
-- above it. The count is read from the extmarks and must be exact: Neovim's
-- update_topline drops a topfill larger than the filler rows that exist (a
-- topfill of 5 over one border row came back as 0 and the border stayed
-- hidden). With `keep_cursor` the cursor line and column are kept, and only a
-- window that is still at topline 1 is touched (the user may have scrolled
-- away); without it the cursor is left where the caller put it. Returns false
-- when no filler rows exist above line 1, i.e. the border is not drawn yet:
-- call this after the render that draws it (a scheduled callback queued after
-- the scheduled render, as enter_edit and goto_cell do). A render that changes
-- the count takes the view along by itself (render.lua, follow_fill), which is
-- also what shows the border on open.
function M.reveal_first_border(buf, win, keep_cursor)
  -- it also runs from queued callbacks: the buffer or window may be gone by then
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then return false end
  local n = require("jupynvim.notebook.render").fill_above(buf, 1)
  if n == 0 then return false end
  vim.api.nvim_win_call(win, function()
    if keep_cursor then
      local v = vim.fn.winsaveview()
      -- winrestview redraws the window: not for a view that is already there
      if v.topline == 1 and v.topfill ~= n then
        pcall(vim.fn.winrestview, { topline = 1, topfill = n, lnum = v.lnum, col = v.col })
      end
    else
      pcall(vim.fn.winrestview, { topline = 1, topfill = n })
    end
  end)
  return true
end

-- ── the search preview ────────────────────────────────────────────────────
-- 'incsearch' and 'inccommand' preview what is typed in the command line (/, ?, :g/, :%s/) with the view its match
-- needs: near the top of the notebook that is line 1 at topfill 0, the first cell's top border above it hidden,
-- and no WinScrolled fires until the command line ends (Enter lands with the border by the handler on
-- WinScrolled). A decoration provider's on_start runs before any window of a redraw is drawn, so the view is set
-- there, in the redraw that would have shown the row without the border; a scheduled callback comes after that
-- redraw (a frame without the border on every key). The view is only set where the preview moved it to line 1
-- short of the rows: a view the command line was opened in and that the preview left alone (a match in sight, a
-- border a scroll key hid) is not touched, and nothing is set outside command-line mode (one nil test a redraw).
-- It asks for as many rows as fit with the cursor line (the match) on screen, below 'scrolloff'.
local preview_ns = vim.api.nvim_create_namespace("jupynvim.cellmode.preview")
local preview_group = vim.api.nvim_create_augroup("jupynvim.cellmode.preview", { clear = true })
local cmd_view   -- the notebook window the command line was opened from and its view: { win, buf, topline, topfill }
M._preview_reveals = 0   -- test hook: the views the provider set

vim.api.nvim_create_autocmd("CmdlineEnter", {
  group = preview_group,
  callback = function()
    local win = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_win_get_buf(win)
    if not Notebook.get(buf) then
      cmd_view = nil
      return
    end
    local v = vim.fn.winsaveview()
    cmd_view = { win = win, buf = buf, topline = v.topline, topfill = v.topfill }
  end,
})
vim.api.nvim_create_autocmd("CmdlineLeave", {
  group = preview_group,
  callback = function() cmd_view = nil end,
})

local function preview_on_start()
  local cv = cmd_view
  if not cv then return end
  local win = vim.api.nvim_get_current_win()
  if win ~= cv.win or vim.api.nvim_win_get_buf(win) ~= cv.buf then return end
  local v = vim.fn.winsaveview()
  if v.topline ~= 1 or (v.topline == cv.topline and v.topfill == cv.topfill) then return end
  local n = require("jupynvim.notebook.render").fill_above(cv.buf, 1)
  if v.topfill >= n then return end
  local H = vim.api.nvim_win_get_height(win)
  local so = vim.wo[win].scrolloff
  if so < 0 then so = vim.o.scrolloff end
  so = math.min(so, math.floor((H - 1) / 2))
  local ok, th = pcall(vim.api.nvim_win_text_height, win, { start_row = 0, end_row = v.lnum - 1 })
  if not ok or type(th) ~= "table" or not th.all then return end
  local k = math.min(n, H - (th.all - n) - so)
  if k <= v.topfill then return end
  if pcall(vim.fn.winrestview, { topline = 1, topfill = k, lnum = v.lnum, col = v.col }) then
    M._preview_reveals = M._preview_reveals + 1
  end
end
-- as the border's provider: interpreted, no trace
if jit then jit.off(preview_on_start, true) end
vim.api.nvim_set_decoration_provider(preview_ns, { on_start = preview_on_start })

function M.enter_edit(buf, keys)
  buf = buf or vim.api.nvim_get_current_buf()
  state[buf] = state[buf] or { pos = {} }
  state[buf].mode = "edit"
  vim.bo[buf].modifiable = true
  show_cursor()
  local win = vim.fn.bufwinid(buf)
  -- active-line highlight for editing (like VSCode): the visible cursor and the
  -- orange anchor are on the same line, so cursorline agrees with it. Turned off
  -- again on Esc (enter_command), so the hidden command cursor never paints a line.
  if win ~= -1 then pcall(function() vim.wo[win].cursorline = true end) end
  local idx = M.selected_idx(buf)
  state[buf].edit_idx = idx
  state[buf].region = "src"
  -- restore the cursor to where it last was in THIS cell
  local saved = state[buf].pos[idx]
  local r = M.ranges(buf)[idx]
  if win ~= -1 and r then
    if saved and saved[1] - 1 >= r.start and saved[1] - 1 < r.stop then
      pcall(vim.api.nvim_win_set_cursor, win, saved)
    end
  end
  refresh_render(buf)
  -- editing the FIRST cell: its new top border is a virt line above buffer
  -- line 1; pull it into view
  if idx == 1 and win ~= -1 then
    vim.schedule(function()
      M.reveal_first_border(buf, win, true)
    end)
  end
  if keys then
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "n", false)
  end
  vim.cmd("redraw")
end

-- ── command-mode actions ───────────────────────────────────────────────────
local function select_cell(buf, idx)
  local ranges = M.ranges(buf)
  idx = math.max(1, math.min(idx, #ranges))
  local r = ranges[idx]
  local win = vim.fn.bufwinid(buf)
  if win == -1 or not r then return end
  -- Just move the cursor. NO extmark re-render (bars are statuscolumn-only,
  -- redrawn live with the cursor) and NO reveal-scroll: forcing a layout
  -- pass via line("w$") + normal! <C-e> on every j/k thrashed redraws
  -- (badly, against the gif's continuous frame writes) and made cell
  -- navigation laggy. nvim's own scrolloff keeps the cell in view. The one
  -- exception is the arrival at the first cell, where a cursor move does not
  -- bring its top border along: j and k elsewhere cost nothing, and a view
  -- already there is left alone.
  pcall(vim.api.nvim_win_set_cursor, win, { r.start + 1, 0 })
  if idx == 1 then M.reveal_first_border(buf, win, true) end
end

function M.move_selection(buf, delta)
  select_cell(buf, M.selected_idx(buf) + delta)
end

function M.select_first(buf) select_cell(buf, 1) end
function M.select_last(buf) select_cell(buf, #M.ranges(buf)) end

-- Put the cursor on cell `idx` from code: ]c/[c, ]i/[i, a new cell, a moved
-- cell. Command mode selects it. Edit mode keeps editing, in that cell: the
-- edited cell has to change BEFORE the cursor moves, or clamp_to_cell sees a
-- cursor outside the edited cell and snaps it back, which is why ]c while
-- editing only scrolled the view once and then did nothing (#27).
function M.goto_cell(buf, idx)
  local st = state[buf]
  if not st or st.mode == "command" then return select_cell(buf, idx) end
  local ranges = M.ranges(buf)
  idx = math.max(1, math.min(idx, #ranges))
  local r = ranges[idx]
  local win = vim.fn.bufwinid(buf)
  if not (r and win ~= -1) then return end
  st.edit_idx = idx
  st.region = "src"
  pcall(vim.api.nvim_win_set_cursor, win, { r.start + 1, 0 })
  refresh_render(buf)  -- the edited-cell frame follows, and markdown shows raw
  if idx == 1 then
    vim.schedule(function() M.reveal_first_border(buf, win, true) end)
  end
end

-- whole-cell clipboard (source lines + type), VSCode yy/p semantics
local _clip = nil

function M.yank_cell(buf, opts)
  local nb = Notebook.get(buf)
  if not nb then return end
  local idx = M.selected_idx(buf)
  local r = M.ranges(buf)[idx]
  if not r then return end
  local lines = vim.api.nvim_buf_get_lines(buf, r.start, r.stop, false)
  local cell = nb.cells[idx]
  _clip = { lines = lines, cell_type = cell and cell.cell_type or "code" }
  vim.fn.setreg('"', table.concat(lines, "\n"))
  if not (opts and opts.quiet) then
    vim.notify("jupynvim: cell " .. idx .. " yanked", vim.log.levels.INFO)
  end
end

-- Cell-level undo and redo stacks. Vim's own undo cannot put a deleted cell
-- back: the delete also mutates nb.cells and tells the backend, and command
-- mode makes the buffer nomodifiable, so `u` did nothing at all.
--
-- Every cell-level mutation is recorded IN ORDER, not just deletes. Recording
-- deletes alone made `u` mean "re-insert the last deleted cell", so dd then p
-- then u re-applied the delete's inverse a second time and left a duplicate.
--   { op = "delete", id, index, lines, cell_type } -> undo re-inserts it
--   { op = "insert", id }                       -> undo removes that cell
--   { op = "move", id, delta }                  -> undo moves it back
-- The redo stack holds what <C-r> does again:
--   { op = "insert", id, index, lines, cell_type } -> redo re-inserts it
--   { op = "delete", id }                       -> redo removes that cell
--   { op = "move", id, delta }                  -> redo moves it by delta
-- Both live as long as the opened notebook: attach starts them empty and a
-- wipe drops them.
local _undo = {}
local _redo = {}

local function find_cell(buf, id)
  local nb = Notebook.get(buf)
  for i, c in ipairs(nb and nb.cells or {}) do
    if c.id == id then return i end
  end
end

-- Whether the cell at index `at` has anywhere to go by `delta`. A move that
-- stays in place never lands, so its entry would never leave its stack.
local function can_move(buf, at, delta)
  local nb = Notebook.get(buf)
  local n = nb and #nb.cells or 0
  return math.max(1, math.min(n, at + delta)) ~= at
end

-- A re-inserted cell gets a new id; older entries on BOTH stacks follow it.
local function remap_id(buf, old, new)
  if not old then return end
  for _, stack in ipairs({ _undo[buf] or {}, _redo[buf] or {} }) do
    for _, x in ipairs(stack) do
      if x.id == old then x.id = new end
    end
  end
end

local function raw_push(buf, entry)
  _undo[buf] = _undo[buf] or {}
  table.insert(_undo[buf], entry)
  if #_undo[buf] > 50 then table.remove(_undo[buf], 1) end
end

local function push_redo(buf, entry)
  _redo[buf] = _redo[buf] or {}
  table.insert(_redo[buf], entry)
end

-- An entry leaves its stack when the operation that replays it has landed,
-- and the matching entry goes onto the other stack then. A backend that
-- refuses the operation changes neither stack, so the same key tries again.
local function take(stack, e)
  for i = #stack, 1, -1 do
    if stack[i] == e then table.remove(stack, i); return end
  end
end

-- Called for every fresh cell mutation: a new action invalidates redo history.
function M.push_undo(buf, entry)
  _redo[buf] = nil
  raw_push(buf, entry)
end

-- the undo and the redo stack of a buffer, nil once dropped
function M._history_for_test(buf) return _undo[buf], _redo[buf] end

function M.undo_cell(buf, api)
  -- the operation before this one has landed, and its entry with it
  if api._settle then api._settle(buf) end
  local stack = _undo[buf]
  local e = stack and stack[#stack]
  if not e then
    vim.notify("jupynvim: nothing to undo", vim.log.levels.INFO)
    return
  end
  if e.op == "insert" or e.op == "move" then
    -- Find the cell by id. An insert used to be remembered by its index, so
    -- moving the new cell and pressing u deleted whichever cell had taken
    -- that index, unrecorded, so a second u could not bring it back.
    local at = find_cell(buf, e.id)
    if not at or (e.op == "move" and not can_move(buf, at, -e.delta)) then
      table.remove(stack)  -- already gone, or already back: undo the one before
      return M.undo_cell(buf, api)
    end
    select_cell(buf, at)
    if e.op == "insert" then
      -- `done` is the delete as it landed: the cell's index, lines and type
      with_modifiable(buf, function()
        api.delete_cell(buf, function(done)
          take(stack, e)
          push_redo(buf, vim.tbl_extend("force", done, { op = "insert" }))
        end)
      end)
    else
      api.move_cell(buf, -e.delta, function(done)
        take(stack, e)
        push_redo(buf, { op = "move", id = done.id, delta = -done.delta })
      end)
    end
  else
    -- record = false: replaying must not push its own inverse back on. The
    -- cell comes back under a new id, so older entries that name it follow.
    M.insert_cell_with(buf, api, e.index, e.lines, e.cell_type, {
      record = false,
      on_cell = function(new_id)
        take(stack, e)
        remap_id(buf, e.id, new_id)
        push_redo(buf, { op = "delete", id = new_id })
      end,
    })
  end
end

function M.redo_cell(buf, api)
  if api._settle then api._settle(buf) end
  local stack = _redo[buf]
  local e = stack and stack[#stack]
  if not e then
    vim.notify("jupynvim: nothing to redo", vim.log.levels.INFO)
    return
  end
  if e.op == "insert" then
    M.insert_cell_with(buf, api, e.index, e.lines, e.cell_type, {
      record = false,
      on_cell = function(new_id)
        take(stack, e)
        remap_id(buf, e.id, new_id)
        raw_push(buf, { op = "insert", id = new_id })
      end,
    })
    return
  end
  local at = find_cell(buf, e.id)
  if not at or (e.op == "move" and not can_move(buf, at, e.delta)) then
    table.remove(stack)
    return M.redo_cell(buf, api)
  end
  select_cell(buf, at)
  if e.op == "move" then
    api.move_cell(buf, e.delta, function(done)
      take(stack, e)
      raw_push(buf, done)
    end)
  else -- "delete"
    with_modifiable(buf, function()
      api.delete_cell(buf, function(done)
        take(stack, e)
        raw_push(buf, done)
      end)
    end)
  end
end

-- Insert a cell at `index` (1-based; the position it should END UP at) and
-- fill it. add_cell is async, so the content is written from its callback via
-- the model, never by scheduling a buffer write that races the RPC and then
-- gets wiped by the repopulate.
function M.insert_cell_with(buf, api, index, lines, cell_type, opts)
  local total = #M.ranges(buf)
  local where = "below"
  if index and index > 1 then
    select_cell(buf, math.min(index - 1, total))
  else
    select_cell(buf, 1)
    where = "above"
  end
  with_modifiable(buf, function()
    api.add_cell(buf, where, function(new_idx)
      with_modifiable(buf, function()
        api.set_cell_content(buf, new_idx, lines, cell_type)
      end)
      select_cell(buf, new_idx)
      local nb = Notebook.get(buf)
      local cell = nb and nb.cells[new_idx]
      if cell and opts and opts.on_cell then opts.on_cell(cell.id) end
    end, opts and opts.record == false)
  end)
end

function M.paste_cell(buf, api, opts)
  if not _clip then
    vim.notify("jupynvim: no yanked cell", vim.log.levels.INFO)
    return
  end
  -- p pastes below the current cell, P above it, like vim's line-wise put.
  local idx = M.selected_idx(buf)
  local at = (opts and opts.above) and idx or (idx + 1)
  M.insert_cell_with(buf, api, at, _clip.lines, _clip.cell_type)
end

-- ── edit-mode confinement ──────────────────────────────────────────────────

-- The last key typed was a scroll. Scrolling drags the cursor along to keep
-- it on screen, into whatever cell sits at the edge, and that is not a jump
-- to follow. vim.on_key sees the key itself, so the user's own scroll maps
-- (snacks.scroll, neoscroll) keep working untouched.
local SCROLL_KEYS = {}
for _, k in ipairs({ "<PageUp>", "<PageDown>", "<kPageUp>", "<kPageDown>", "<S-Up>", "<S-Down>",
                     "<S-PageUp>", "<S-PageDown>", "<S-kPageUp>", "<S-kPageDown>" }) do
  SCROLL_KEYS[vim.keycode(k)] = true
end
for _, dir in ipairs({ "Up", "Down", "Left", "Right" }) do
  for _, mod in ipairs({ "", "S-", "C-", "M-", "D-", "C-S-", "S-M-", "C-M-", "C-S-M-" }) do
    SCROLL_KEYS[vim.keycode("<" .. mod .. "ScrollWheel" .. dir .. ">")] = true
  end
end
-- These scroll only outside insert mode. In it <C-u> and <C-w> delete, <C-d>
-- dedents and <C-e> and <C-y> copy a character, and <C-u> at a cell's start
-- joins it onto the separator, which is no reason to leave the cursor where
-- a broken layout put it. After CTRL-X, <C-e> and <C-y> scroll in insert and
-- Replace mode too, and go on scrolling while that submode lasts
-- (i_CTRL-X_CTRL-E): complete_info() reads "ctrl_x" when the first comes and
-- "scroll" from the second on, "" for a plain <C-e> or <C-y>.
local CTRL_SCROLL, CTRLX_SCROLL = {}, {}
for _, k in ipairs({ "<C-e>", "<C-y>", "<C-d>", "<C-u>", "<C-f>", "<C-b>" }) do
  CTRL_SCROLL[vim.keycode(k)] = true
end
CTRLX_SCROLL[vim.keycode("<C-e>")], CTRLX_SCROLL[vim.keycode("<C-y>")] = true, true
local function scrolls(k)
  if not k or k == "" then return false end
  if SCROLL_KEYS[k] then return true end
  if not CTRL_SCROLL[k] then return false end
  local m = vim.api.nvim_get_mode().mode:sub(1, 1)
  if m ~= "i" and m ~= "R" then return true end
  if not CTRLX_SCROLL[k] then return false end
  local cm = vim.fn.complete_info({ "mode" }).mode
  return cm == "ctrl_x" or cm == "scroll"
end
-- A mouse button, with or without modifiers or a multi-click prefix.
local CLICK_KEYS = {}
for _, b in ipairs({ "Left", "Middle", "Right" }) do
  for _, a in ipairs({ "Mouse", "Drag", "Release" }) do
    CLICK_KEYS[vim.keycode("<" .. b .. a .. ">")] = true
  end
end
local function clicks(k)
  if not k or k:byte(1) ~= 0x80 then return false end
  if k:byte(2) == 0xfc then k = k:sub(4) end
  return CLICK_KEYS[k] == true
end
-- u, <C-r>, g- and g+: one step of undo, which the cell guard lets go on
-- past an output the plugin wrote. :undo N and :earlier land where sent.
local function steps(k) return k == "u" or k == "\18" end
local last_key_scrolled, last_key_clicked, last_key_stepped, last_key_undid, prev_key = false, false, false, false, nil
vim.on_key(function(key, typed)
  if (key and key ~= "") or (typed and typed ~= "") then
    -- typed catches a map ON a scroll key (neoscroll), key a map TO one
    last_key_scrolled = scrolls(key) or scrolls(typed)
    last_key_clicked = clicks(key) or clicks(typed)
    last_key_stepped = steps(key) or steps(typed)
      or ((key == "-" or key == "+") and prev_key == "g")
    last_key_undid = key == "u" or typed == "u"
    prev_key = key
    -- a <C-r> an output written after u may have cut off, see _redo_after_branch
    if (key == "\18" or typed == "\18") and vim.api.nvim_get_mode().mode == "n" then
      local buf = vim.api.nvim_get_current_buf()
      local nb = Notebook.get(buf)
      -- Command mode: <C-r> redoes a cell operation and the text is locked.
      -- The target of a text redo stays for the next <C-r> while editing.
      if nb and not M.is_command(buf) and nb._redo_to and #nb._redo_to > 0 then
        local before = vim.fn.changenr()
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(buf) then require("jupynvim")._redo_after_branch(buf, before) end
        end)
      end
    end
  end
end, vim.api.nvim_create_namespace("jupynvim.cellmode.keys"))
function M.last_key_stepped() return last_key_stepped end
function M.last_key_undid() return last_key_undid end

local function selecting()
  local m = vim.api.nvim_get_mode().mode:sub(1, 1)
  return m == "v" or m == "V" or m == "\22" or m == "s" or m == "S" or m == "\19"
end
-- VSCode can't move focus out of a cell editor with plain motions: clamp
-- the cursor back into the edited cell whenever it strays (covers G, gg,
-- }, searches, everything). The clamp is REGION-aware: while the cursor
-- is in the cell's output region, motions clamp to the OUTPUT's bounds
-- (G goes to the output's last line, not back into the source).
local function clamp_to_cell(buf)
  local st = state[buf]
  if not st or st.mode ~= "edit" or not st.edit_idx then return end
  if vim.api.nvim_get_current_buf() ~= buf then return end
  local win = vim.api.nvim_get_current_win()
  -- CursorMoved fires before TextChanged, so a change the cell guard has not
  -- checked yet can have merged two cells. Ranges read from it would move
  -- the edit or the cursor into the wrong cell. The guard's TextChanged
  -- handler calls this again once the layout holds.
  local nb = Notebook.get(buf)
  if nb and nb._guard_tick and vim.api.nvim_buf_get_changedtick(buf) ~= nb._guard_tick then return end
  local ranges = M.ranges(buf)
  -- cells were removed under the edited one: edit the last that is left
  if st.edit_idx > #ranges then st.edit_idx = #ranges end
  local r = ranges[st.edit_idx]
  if not r then return end
  local cur = vim.api.nvim_win_get_cursor(win)
  local lnum = cur[1]
  local in_src = lnum - 1 >= r.start and lnum - 1 < r.stop
  local in_out = r.out_sep and lnum - 1 > r.out_sep and r.out_stop and lnum - 1 < r.out_stop
  -- Motions inside the cell are kept inside it (j/k and the paragraph keys
  -- stop at its edges on their own). Anything that still lands in ANOTHER
  -- cell's text is a jump someone asked for: a search match, a diagnostic,
  -- go-to-definition, a mouse click. Follow it and edit that cell, the way
  -- VSCode moves the editor focus, instead of snapping back. Two moves are
  -- not jumps. In visual mode the cursor is the far end of a selection, and
  -- following it let ggVGd select and delete every cell below. A scroll
  -- drags the cursor to the window edge. Both snap back as before.
  -- A scroll of this window while another had focus dragged the cursor to
  -- where WinScrolled recorded it. Coming back to find it there is no jump;
  -- a click or a jump elsewhere is, and so is a click on that very spot.
  local drag = st.dragged and st.dragged[win]
  local dragged = false
  if drag then
    st.dragged[win] = nil
    dragged = cur[1] == drag[1] and cur[2] == drag[2]
    if dragged and last_key_clicked then
      local m = vim.fn.getmousepos()
      dragged = not (m.winid == win and m.line == cur[1])
    end
  end
  if not in_src and not in_out and not selecting() and not last_key_scrolled and not dragged then
    local idx, other = M.cell_idx_at(buf, lnum)
    if idx ~= st.edit_idx and other then
      local o_src = lnum - 1 >= other.start and lnum - 1 < other.stop
      local o_out = other.out_sep and lnum - 1 > other.out_sep
        and other.out_stop and lnum - 1 < other.out_stop
      if o_src or o_out then
        st.edit_idx, r = idx, other
        in_src, in_out = o_src, o_out
        refresh_render(buf)
      end
    end
  end
  if in_src then
    st.region = "src"
  elseif in_out then
    st.region = "out"
  else
    local lo, hi
    if st.region == "out" and r.out_sep and r.out_stop then
      lo, hi = r.out_sep + 2, math.max(r.out_stop, r.out_sep + 2)
    else
      lo, hi = r.start + 1, math.max(r.stop, r.start + 1)
    end
    pcall(vim.api.nvim_win_set_cursor, win, { lnum < lo and lo or hi, cur[2] })
  end
  -- live anchor for the gutter's hybrid numbers + Enter's cursor memory
  -- (source positions only; output hops shouldn't move the anchor)
  local now = vim.api.nvim_win_get_cursor(win)
  if now[1] - 1 >= r.start and now[1] - 1 < r.stop then
    st.pos[st.edit_idx] = now
  end
end
M.clamp_to_cell = clamp_to_cell

-- Run a buffer rewrite without it moving the edit. set_lines keeps the
-- cursor's line NUMBER, so when an output above or under the cursor shrinks
-- (a clear, a collapse, a re-run), that number lands in the next cell and the
-- jump follower in clamp_to_cell would switch the edited cell. This puts the
-- cursor back at the same place in the same cell before CursorMoved sees it.
function M.keep_edit_cursor(buf, fn)
  local st = state[buf]
  local win = vim.fn.bufwinid(buf)
  if not (st and st.mode == "edit" and st.edit_idx and win ~= -1) then return fn() end
  local r = M.ranges(buf)[st.edit_idx]
  if not r then return fn() end
  local cur = vim.api.nvim_win_get_cursor(win)
  local l0 = cur[1] - 1
  local in_out = r.out_sep and l0 > r.out_sep and r.out_stop and l0 < r.out_stop
  local off = in_out and (l0 - r.out_sep) or (l0 - r.start)
  local ret = fn()
  local n = M.ranges(buf)[st.edit_idx]
  if n then
    local lnum
    if in_out and n.out_sep and n.out_stop and n.out_stop > n.out_sep + 1 then
      lnum = math.min(n.out_sep + off, n.out_stop - 1) + 1
    elseif in_out then
      -- the output it sat in is gone: back to the end of the source
      st.region = "src"
      lnum = math.max(n.stop, n.start + 1)
    else
      lnum = math.min(n.start + off, math.max(n.stop - 1, n.start)) + 1
    end
    pcall(vim.api.nvim_win_set_cursor, win, { lnum, cur[2] })
  end
  return ret
end

-- C-j/C-k inside a cell: hop between the source editor and its output
-- region (both are real buffer lines).
function M.focus_output(buf)
  local st = state[buf]
  local idx = (st and st.edit_idx) or M.selected_idx(buf)
  local r = M.ranges(buf)[idx]
  local win = vim.fn.bufwinid(buf)
  if not (r and r.out_sep and win ~= -1) then
    vim.notify("jupynvim: this cell has no output", vim.log.levels.INFO)
    return
  end
  if st then st.region = "out" end
  pcall(vim.api.nvim_win_set_cursor, win, { math.min(r.out_sep + 2, r.out_stop), 2 })
end

function M.focus_source(buf)
  local st = state[buf]
  local idx = (st and st.edit_idx) or M.selected_idx(buf)
  local r = M.ranges(buf)[idx]
  local win = vim.fn.bufwinid(buf)
  if not (r and win ~= -1) then return end
  if st then st.region = "src" end
  pcall(vim.api.nvim_win_set_cursor, win, { math.max(r.stop, r.start + 1), 0 })
end

-- ── keys passed on while editing ───────────────────────────────────────────
-- u, <C-r>, dd, p, i, <CR> and the other keys cell mode takes are maps of the
-- notebook buffer, so while editing they hid the user's own global map of the
-- same key: <C-r> ran plain redo where the user had mapped it to a redo that
-- highlights the change. Passed on, a key does what it does in any other
-- buffer: the user's global map when there is one, else vim's own command.
-- The maps return keys (expr), so vim itself keeps the count and register
-- typed before them, runs them in order with the rest of a macro, and stops
-- a loop of maps with E223 as it does anywhere.
local PASS_ON, PASS_KEY = "<Plug>(jupynvim-pass-on)", "<Plug>(jupynvim-pass-key)"
local PASS_ON_RAW, PASS_KEY_RAW = vim.keycode(PASS_ON), vim.keycode(PASS_KEY)
local pass_lhs -- the keys of the map being passed on, for M._pass_skip

-- The user's global normal mode map the keys `raw` start with, the longest
-- (dd finds a map of d when there is none of dd), and the keys it matched.
-- lhsrawalt is the form a typed <C-r> has; lhsraw keeps the modifier.
local function global_map(raw)
  local best, keys
  for _, m in ipairs(vim.api.nvim_get_keymap("n")) do
    for _, l in ipairs({ m.lhsraw, m.lhsrawalt }) do
      if l ~= "" and #l <= #raw and raw:sub(1, #l) == l and #l > #(keys or "") then
        best, keys = m, l
      end
    end
  end
  return best, keys
end

-- Vim maps the keys of a recursive map again, but not the first one when
-- they start with the map's own keys: nmap <C-r> <C-r>zz redoes, then zz.
-- Run under PASS_ON, the map's keys are not its own any more, so this does
-- it: the first key goes through PASS_KEY, which is not mapped again. Every
-- key cell mode passes on starts with a one-byte key.
function M._pass_skip(keys)
  keys = keys == nil and "" or tostring(keys)
  if pass_lhs and keys:sub(1, #pass_lhs) == pass_lhs then
    return PASS_KEY_RAW .. keys:sub(2)
  end
  return keys
end

-- The keys `lhs` stands for with cell mode's map out of the way. The user's
-- map is copied to PASS_ON in this buffer, with its flags and script, and
-- PASS_ON is returned with the keys typed after the part it matched.
local function pass_on(lhs)
  local raw = vim.keycode(lhs)
  local m, keys = global_map(raw)
  -- vim's own command: a map's keys that start with its own are not mapped again
  if not m then return raw end
  local recursive = m.noremap ~= 1
  pass_lhs = keys
  if recursive then
    vim.api.nvim_buf_set_keymap(0, "n", PASS_KEY, vim.fn.keytrans(keys:sub(1, 1)),
      { noremap = true, nowait = true })
  end
  if m.callback and m.expr == 1 then
    -- an expr map in Lua: its keys come back here, for <> notation and the rule above
    vim.api.nvim_buf_set_keymap(0, "n", PASS_ON, "", { expr = true, noremap = not recursive,
      silent = m.silent == 1, nowait = true, replace_keycodes = false, callback = function()
        local out = m.callback()
        if m.replace_keycodes == 1 and type(out) == "string" then out = vim.keycode(out) end
        if recursive then return M._pass_skip(out) end
        return out == nil and "" or out
      end })
  else
    local d = vim.deepcopy(m)
    d.lhs, d.lhsraw, d.lhsrawalt, d.buffer, d.nowait = PASS_ON, PASS_ON_RAW, nil, 1, 1
    if recursive and m.expr == 1 then
      d.rhs = "v:lua.require'jupynvim.notebook.cellmode'._pass_skip(" .. m.rhs .. ")"
    elseif recursive and m.rhs then -- a Lua function map has no keys to look at
      local r = vim.keycode(m.rhs)
      if r:sub(1, #keys) == keys then d.rhs = PASS_KEY .. vim.fn.keytrans(r:sub(2)) end
    end
    vim.fn.mapset("n", false, d)
  end
  return PASS_ON_RAW .. raw:sub(#keys + 1)
end

-- ── attach ─────────────────────────────────────────────────────────────────
function M.attach(buf, api)
  state[buf] = { mode = "edit", pos = {}, region = "src" }
  -- a notebook read again (:e!) is another cell list: its history starts over
  _undo[buf], _redo[buf] = nil, nil

  -- Notebook navigation should be instant (one-shot cell-to-cell), not the
  -- smooth-scroll "dragging" animation. snacks.scroll (a LazyVim default) runs
  -- in the LOCAL frontend and animates every scroll; over a remote backend that
  -- per-frame animation competes with the gif's main-loop frame writes and
  -- feels laggy, while a bare nvim (no snacks.scroll) felt snappy. Disable it
  -- for the notebook buffer unless the user opts back in with smooth_scroll=true.
  if not (api and api.config and api.config.smooth_scroll) then
    vim.b[buf].snacks_scroll = false
  end

  local function map(mode, lhs, fn, desc)
    vim.keymap.set(mode, lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  -- What a key below does, as a map of its own that the key's map returns.
  -- Returned keys run in place, with the count and register typed before
  -- the key, so a macro or fast typing runs them in order.
  local n_actions = 0
  local function action(fn)
    n_actions = n_actions + 1
    local plug = "<Plug>(jupynvim-cell-" .. n_actions .. ")"
    vim.keymap.set("n", plug, fn, { buffer = buf })
    return vim.keycode(plug)
  end
  -- a key whose map returns the keys route() gives (see pass_on)
  local function keymap(lhs, route, desc)
    vim.keymap.set("n", lhs, route, { buffer = buf, nowait = true, expr = true, remap = true,
      replace_keycodes = false, desc = desc })
  end

  -- command-mode key, falling through to a custom edit-mode behavior, or
  -- passed on while editing
  local function cmdmap(lhs, fn, desc, edit_fn)
    local cmd = action(function()
      fn()
      -- a cell add, delete or move lands when the backend answers: the
      -- keys typed after it wait for that, or b then dd deleted the cell
      -- b was adding to
      if api and api._settle then api._settle(buf) end
    end)
    local edit = edit_fn and action(edit_fn)
    keymap(lhs, function()
      if M.is_command(buf) then return cmd end
      return edit or pass_on(lhs)
    end, desc)
  end

  local function edit_cell_range()
    local st = state[buf]
    local idx = (st and st.edit_idx) or M.selected_idx(buf)
    return M.ranges(buf)[idx]
  end

  -- j/k in edit mode stop at the cell's edges (VSCode editors don't bleed
  -- into the next cell)
  local function edit_down()
    local r = edit_cell_range()
    if not r then return end
    local l = vim.api.nvim_win_get_cursor(0)[1]
    local in_out = r.out_sep and l - 1 > r.out_sep
    local limit = in_out and (r.out_stop or r.stop) or r.stop
    -- Honour a count, clamped to the region: feeding a bare "j" threw away
    -- v:count, so 5j moved one line.
    local n = math.min(vim.v.count1, math.max(0, limit - l))
    if n > 0 then vim.cmd("normal! " .. n .. "j") end
  end
  local function edit_up()
    local r = edit_cell_range()
    if not r then return end
    local l = vim.api.nvim_win_get_cursor(0)[1]
    local in_out = r.out_sep and l - 1 > r.out_sep
    local floor = in_out and (r.out_sep + 2) or (r.start + 1)
    local n = math.min(vim.v.count1, math.max(0, l - floor))
    if n > 0 then vim.cmd("normal! " .. n .. "k") end
  end
  -- Paragraph and sentence motions reach for the next blank line or full
  -- stop wherever it is, which is usually several cells away. In a cell they
  -- stop at its edge, like j/k. Unclamped they would read as a jump and move
  -- the editing into whatever cell they landed in.
  local function edit_clamped(motion)
    return function()
      local r = edit_cell_range()
      if not r then return end
      local st = state[buf]
      local lo, hi
      if st and st.region == "out" and r.out_sep and r.out_stop then
        lo, hi = r.out_sep + 2, math.max(r.out_stop, r.out_sep + 2)
      else
        lo, hi = r.start + 1, math.max(r.stop, r.start + 1)
      end
      pcall(vim.cmd, "normal! " .. vim.v.count1 .. motion)
      local l = vim.api.nvim_win_get_cursor(0)[1]
      if l > hi then
        local last = vim.api.nvim_buf_get_lines(buf, hi - 1, hi, false)[1] or ""
        pcall(vim.api.nvim_win_set_cursor, 0, { hi, math.max(0, #last - 1) })
      elseif l < lo then
        pcall(vim.api.nvim_win_set_cursor, 0, { lo, 0 })
      end
    end
  end
  for _, m in ipairs({ "}", "{", ")", "(" }) do
    -- synchronous: feedkeys would queue it behind keys already typed or in a
    -- macro, and run them out of order
    local passthrough = function()
      pcall(vim.cmd, "normal! " .. vim.v.count1 .. m)
    end
    cmdmap(m, passthrough, "jupynvim: " .. m .. " within the cell", edit_clamped(m))
  end

  cmdmap("j", function() M.move_selection(buf, 1) end, "jupynvim: next cell", edit_down)
  cmdmap("k", function() M.move_selection(buf, -1) end, "jupynvim: prev cell", edit_up)
  cmdmap("<Down>", function() M.move_selection(buf, 1) end, "jupynvim: next cell", edit_down)
  cmdmap("<Up>", function() M.move_selection(buf, -1) end, "jupynvim: prev cell", edit_up)
  -- gg/G: first/last cell in command mode, first/last line OF THE REGION
  -- the cursor is in while editing (source editor or output region)
  cmdmap("gg", function() M.select_first(buf) end, "jupynvim: first cell", function()
    local r = edit_cell_range()
    if not r then return end
    local st = state[buf]
    if st and st.region == "out" and r.out_sep and r.out_stop then
      pcall(vim.api.nvim_win_set_cursor, 0, { r.out_sep + 2, 0 })
    else
      pcall(vim.api.nvim_win_set_cursor, 0, { r.start + 1, 0 })
    end
  end)
  cmdmap("G", function() M.select_last(buf) end, "jupynvim: last cell", function()
    local r = edit_cell_range()
    if not r then return end
    local st = state[buf]
    if st and st.region == "out" and r.out_sep and r.out_stop then
      pcall(vim.api.nvim_win_set_cursor, 0, { math.max(r.out_stop, r.out_sep + 2), 0 })
    else
      pcall(vim.api.nvim_win_set_cursor, 0, { math.max(r.stop, r.start + 1), 0 })
    end
  end)
  cmdmap("dd", function()
    -- vim's dd yanks what it deletes; without this p had nothing to paste
    -- back (only yy filled the clipboard) and a deleted cell was gone.
    M.yank_cell(buf, { quiet = true })
    with_modifiable(buf, function() api.delete_cell(buf) end)
  end, "jupynvim: delete cell")
  cmdmap("u", function() M.undo_cell(buf, api) end, "jupynvim: undo cell delete")
  cmdmap("<C-r>", function() M.redo_cell(buf, api) end, "jupynvim: redo cell action")
  -- U takes back the changes on the line changed last, which vim knows by
  -- number only. An output written since, above that line, shifted the
  -- lines, and U rewrote whatever line took the number, in another cell.
  local shifted_U = action(function()
    vim.notify("jupynvim: an output moved the lines since that change, so U could hit another line. Use u.",
      vim.log.levels.WARN)
  end)
  keymap("U", function()
    if M.is_command(buf) then return "" end
    local nb = Notebook.get(buf)
    if nb and nb._shifted then return shifted_U end
    return pass_on("U")
  end, "jupynvim: U, unless an output moved the lines")
  cmdmap("yy", function() M.yank_cell(buf) end, "jupynvim: yank cell")
  cmdmap("p", function() M.paste_cell(buf, api) end, "jupynvim: paste cell below")
  cmdmap("P", function() M.paste_cell(buf, api, { above = true }) end,
    "jupynvim: paste cell above")
  cmdmap("a", function()
    with_modifiable(buf, function() api.add_cell(buf, "above") end)
  end, "jupynvim: add cell above")
  cmdmap("b", function()
    with_modifiable(buf, function() api.add_cell(buf, "below") end)
  end, "jupynvim: add cell below")

  -- Enter edit mode. Enter = plain focus; i/o/O carry their editing intent.
  local enter = action(function() M.enter_edit(buf) end)
  keymap("<CR>", function()
    if M.is_command(buf) then return enter end
    return pass_on("<CR>")
  end, "jupynvim: edit cell")
  cmdmap("i", function() M.enter_edit(buf) end, "jupynvim: edit cell")
  cmdmap("I", function() M.enter_edit(buf, "I") end, "jupynvim: edit cell")
  cmdmap("A", function() M.enter_edit(buf, "A") end, "jupynvim: edit cell")
  cmdmap("o", function() M.enter_edit(buf, "o") end, "jupynvim: edit cell")
  cmdmap("O", function() M.enter_edit(buf, "O") end, "jupynvim: edit cell")

  -- Mouse: a single click on a rendered markdown link opens it. Rendered
  -- markdown isn't cursor-addressable in command mode (j/k jump whole
  -- cells), so the mouse is how links get followed, like VSCode's
  -- rendered view. Falls through to the normal click everywhere else.
  vim.keymap.set("n", "<LeftRelease>", function()
    if M.is_command(buf) and api.click_link and api.click_link(buf) then
      return "<Ignore>"
    end
    return "<LeftRelease>"
  end, { buffer = buf, expr = true, silent = true, desc = "jupynvim: open link under mouse" })

  -- Esc: edit -> command (VSCode). In command mode it clears search
  -- highlight so the global Esc habit still works.
  map("n", "<Esc>", function()
    if M.is_command(buf) then
      vim.cmd("nohlsearch")
    else
      M.enter_command(buf)
    end
  end, "jupynvim: cell command mode")

  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    buffer = buf,
    callback = function()
      if not M.is_command(buf) then
        clamp_to_cell(buf)
      end
      -- command-mode selection needs no re-render: extmarks are
      -- selection-independent and the statuscolumn bar follows the
      -- cursor on the same redraw
    end,
  })
  -- cursor visibility follows window focus: hidden only while the notebook
  -- window is current AND in command mode
  vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
    buffer = buf,
    callback = function()
      if M.is_command(buf) then hide_cursor() end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
    buffer = buf,
    callback = function() show_cursor() end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      show_cursor()
      state[buf] = nil
      _range_cache[buf] = nil
      _undo[buf], _redo[buf] = nil, nil
    end,
  })
  -- Any layout change (opening/closing the explorer or a terminal, a manual
  -- :vsplit, GUI resize) does TWO bad things to the notebook window:
  --   1. if the width changed, the full-width frame strings are stale, and
  --   2. closing a terminal/float does only a PARTIAL screen repaint, so the
  --      notebook's cells show stale pixels even when the frame data is fine
  --      (verified via :JupynvimDebugFrames — the extmarks are correct; the
  --      SCREEN isn't repainted).
  -- These are GLOBAL events (a buffer-local autocmd never fires for them) and
  -- this handler fires regardless of how a key like <C-/> is routed (snacks
  -- may swallow it inside its own terminal, bypassing our dispatcher). So:
  -- re-render (fixes width) AND force a redraw (flushes the stale screen).
  -- The redraw is what actually repairs the "broken after C-/" case.
  local function resize_refresh()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    local win = vim.fn.bufwinid(buf)
    if win == -1 then return end
    -- Skip while the cmdline is open. Typing ":" pops a completion float, which
    -- fires WinNew/WinClosed; re-rendering the frames then (with the cmdline
    -- popup as the active window) drew them off-shape until Esc.
    if vim.fn.getcmdtype() ~= "" then return end
    local nb = Notebook.get(buf)
    if not nb then return end
    -- One request: the buffer's frame clock coalesces a burst of these events into
    -- one render, then the redraw that follows it. The left frame is the
    -- statuscolumn, which a plain redraw leaves stale on undirtied source lines;
    -- force it to re-evaluate too, after the render and not before it.
    require("jupynvim.notebook.frame").request(nb, {
      render = true, win = win, repaint = { redraw = true, statuscolumn = true },
    })
  end
  local resize_group = vim.api.nvim_create_augroup("jupynvim_resize_" .. buf, { clear = true })
  -- The mouse wheel scrolls the window under it, even when another window has
  -- focus, and drags that window's cursor along. The next CursorMoved there
  -- comes with the key that brought focus back, not a scroll key, so record
  -- where the cursor was left, per window. WinScrolled also fires for a
  -- window that only changed size, which moves no cursor.
  -- A cursor motion that brings the view up to line 1 (gg in a long first cell,
  -- k, a search, :1, <C-o>, a jump into the first cell) leaves the rows above
  -- line 1 scrolled off, the first cell's top border among them: Neovim shows
  -- them for a scroll key only. zz, z. and zt near the top (n mapped to nzzzv
  -- among them) leave the view on line 1 and drop the rows, which moves no
  -- topline, only topfill. A window made shorter cuts them to keep the cursor
  -- line on screen, and made taller again (:cclose, a split closed, a terminal
  -- grown back) it gets none of them back. They come back here, before the
  -- redraw, so no frame goes without them; where they do not all fit with the
  -- cursor line, Neovim keeps the cursor line and shows what fits. A scroll key
  -- stops where the user asked: a view it left on line 1 short of the rows
  -- (`hidden`) keeps that through keys that move no view and through resizes,
  -- until a key moves the view. Where Neovim cuts the rows a reveal asks for
  -- (a window too short for them and the cursor line, a large 'scrolloff'), it
  -- cuts them the same way each time: one more WinScrolled, never a loop.
  local hidden = {}
  local function short_at_top(id)
    if vim.fn.line("w0", id) ~= 1 then return false end
    local tf = vim.api.nvim_win_call(id, vim.fn.winsaveview).topfill
    return tf < require("jupynvim.notebook.render").fill_above(buf, 1)
  end
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = resize_group,
    callback = function()
      for w, ev in pairs(vim.v.event or {}) do
        local id = tonumber(w)
        if id and vim.api.nvim_win_is_valid(id) and vim.api.nvim_win_get_buf(id) == buf then
          local moved = ev.topline ~= 0 or ev.topfill ~= 0
          local want
          if (ev.width or 0) ~= 0 or (ev.height or 0) ~= 0 then
            -- a resize (no key scrolls a window and sizes it)
            want = not hidden[id]
          elseif last_key_scrolled then
            if moved then hidden[id] = short_at_top(id) or nil end
          elseif moved then
            hidden[id] = nil
            want = true
          end
          -- line("w0") is a fast path: a view away from the top needs no count
          -- of the rows and no look at its view
          if want and vim.fn.line("w0", id) == 1 then
            M.reveal_first_border(buf, id, true)
          end
        end
      end
      local st = state[buf]
      if not st or st.mode ~= "edit" then return end
      local cur = vim.api.nvim_get_current_win()
      for w in pairs(vim.v.event or {}) do
        local id = tonumber(w)
        if id and id ~= cur and vim.api.nvim_win_is_valid(id) and vim.api.nvim_win_get_buf(id) == buf then
          st.dragged = st.dragged or {}
          st.dragged[id] = vim.api.nvim_win_get_cursor(id)
        end
      end
    end,
  })
  -- A notebook shown again in a window (:e #, :bnext, <C-^>, a buffer picker)
  -- gets the cursor of its last visit back, not the rows above line 1: shown at
  -- line 1, it gets them back as on open, before the redraw. (On open the
  -- rows are not drawn yet; the first render takes the view to them.)
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = resize_group,
    buffer = buf,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_get_buf(win) ~= buf then return end
      if vim.fn.line("w0", win) == 1 then M.reveal_first_border(buf, win, true) end
    end,
  })
  vim.api.nvim_create_autocmd(
    { "WinResized", "VimResized", "WinNew", "WinClosed" },
    { group = resize_group, callback = resize_refresh }
  )

  -- Anything that overlaps or relayouts around the notebook (notify popups, the
  -- <leader>n history, the <leader><leader> picker, a <C-/> terminal split, the
  -- explorer) leaves the frame's virt_line borders visually broken. A plain
  -- redraw does NOT repaint stale virt_lines (verified: the user's working fix
  -- is i/a, which goes through enter_edit -> refresh_render, a real re-render).
  -- So when focus lands back on the notebook, rebuild the borders. Crucially we
  -- pass no_image=true: this rebuilds the frame extmarks (fixing the screen)
  -- WITHOUT re-asserting kitty placements, which is what made an earlier
  -- re-render-on-WinEnter rework disturb images. Border rebuild is cheap and
  -- debounced, so doing it on every focus-return is fine.
  vim.api.nvim_create_autocmd("WinEnter", {
    group = resize_group,
    callback = function()
      if vim.fn.getcmdtype() ~= "" then return end
      if vim.api.nvim_get_current_buf() ~= buf then return end
      local win = vim.fn.bufwinid(buf)
      if win == -1 then return end
      local nb = Notebook.get(buf)
      if not nb then return end
      -- SYNCHRONOUS rebuild (not the debounced refresh, which gets dropped when
      -- another refresh is already pending — that is the "sometimes it fixes,
      -- sometimes it doesn't"). Rebuilds the virt_line borders AND the output
      -- virt_lines (where the stale selection bar lived). no_image so kitty
      -- placements are untouched.
      pcall(require("jupynvim.notebook.render").refresh_sync, nb, win, { no_image = true })
      -- Force a full window repaint: the left frame is the statuscolumn, which a
      -- plain redraw leaves stale on undirtied lines (real AND output-virtline),
      -- so invalidate the whole window and re-evaluate its statuscolumn.
      pcall(vim.api.nvim__redraw, { win = win, valid = false, statuscolumn = true })
    end,
  })

  -- the first cell's top border is a virt line ABOVE buffer line 1: the first
  -- render, which draws it, takes a view on line 1 to it (render.lua,
  -- follow_fill), so the open shows it with no reveal of its own. The open
  -- renders the notebook and paints it once its frames exist.
  M.enter_command(buf, { redraw = false })
end

function M.setup_hl()
  local hl = vim.api.nvim_set_hl
  hl(0, "JupynvimBarSel", { default = true, link = "DiagnosticInfo" })
  hl(0, "JupynvimHiddenCursor", { default = true, blend = 100, nocombine = true })
end

return M
