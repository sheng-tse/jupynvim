-- Headless checks of the cell box layout (header, right border, spacing).
--
--   K1  the kitty renderer places a cell's images from the rows recorded where
--       the virtual lines are built: under the cell's last source line there
--       are a blank row, the bottom border and a blank row before the first
--       image, then the images one blank row apart
--   K2  the same under a last source line that wraps: the images start after
--       all of its screen rows
--   K3  a last line added to the cell (one that wraps to two rows) after a
--       render asked for the placements: each image is placed from the
--       cell's range when its placement is made, not from the one the render
--       had
--       (the old last line is a row above the new one, one row tall: the
--       placement is right only when the new line is one row too)
--
--   S1  the blank row under a code cell's last line is the first filler row
--       after that line: the statuscolumn gives it the bar (selected cell) and
--       the left border, the filler rows below it the bar only, those under a
--       line in the middle of the cell the left border too (diag_rows_spec has
--       the messages of diagnostics there), and every gutter is 7 cells
--   S2  a running cell's blank row is in the busy color, gutter and right edge
--   S3  the blank row is its own left-gravity mark, before the bottom border's
--       mark, one row as wide as the text area and not over the gutter
--   S4  no row a render hangs on the buffer names the Normal group (a blank row,
--       the lead of an image row of each renderer, an image in text): that
--       group paints Normal's background in a window drawn with NormalNC, a dot
--       or a band on the row
--   F1  a render that changes the rows above line 1 takes along a view on all of
--       them and leaves every other view; a move to the first cell asks for no
--       window redraw when the view is already there
--   B5  CellMode._rows_after takes at most 5 microseconds (it runs in the
--       statuscolumn once per visible cell)
--
--   R1 to R28  the right border's screen columns for a line (Render._rborder_cols
--       over Render._rborder_ctx), in a window with the notebook's options and
--       a 7 cell statuscolumn, 73 cells of text: none for a line that fills its
--       row (exactly, a dot in the last column, a wide character that fits, a
--       tab line, a line an inline hint fills), one per screen row that ends
--       before the last column (a padded row, a hard-wrapped token's end, a
--       wide character that does not fit, a blank last cell), none for the rows
--       a scroll hides, the whole row-end rule for nowrap, one for an empty
--       line, the rows as drawn around a tab that crosses a row end, no more
--       marks than the window has rows, and none where the layout cannot tell
--   R29 to R33  the marks on the drawn screen, the same view with them and
--       without them: a smooth scroll's first row inside a moved double-width
--       character, a tab, a character of several cells or inline text, the
--       words that row's offset moves, and text behind inline text
--   R34, R35  a hint's own blank in a row's last cell keeps the border, and with
--       'nowrap' a double-width character across the window's edge is a filler
--   R36 a line's marks are kept from one redraw to the next, for the same text
--       and layout, not on a smooth scroll's first row (with marks on it, R46); every
--       setting the walk reads, directly or through Neovim's columns, is part
--       of the layout; what is kept stays small
--   R37 a row at a time and a character at a time place every mark alike, on
--       text of every script, with tabs, control characters and broken bytes
--   R38 the warm-up: after a redraw the lines of a notebook's code cells are
--       walked in idle time, in slices, nearest the view first, so that a page
--       of new text costs a table lookup. It starts one pass per redraw that
--       needs one and none for a keystroke, a scroll through walked text or
--       nowrap; it stops (both ends reached, half the memo added, a layout
--       change, a window or buffer gone); it walks only the rows the provider
--       draws (no output, no rendered markdown, no line with an inline mark);
--       a key waits at most one slice (p95 at most 1 ms) and no slice falls
--       between keys typed 100 ms apart, whatever is queued when a key comes
--   R39 a mark straight after a soft hyphen: the row walk and the exact walk
--       agree (the row walk walks the line again, exactly, where its end
--       check fails)
--   R41 text at a line's end that runs on, as ghost text draws it: the row it ends in has
--       the border unless it reaches the last cell, for any head, which is asked of Neovim;
--       double-width text moves whole
--   R42 what 'list' draws in the last cell is text, wrap and nowrap: only the blanks it
--       draws as something else (Neovim's rule for space, lead, multispace, leadmultispace,
--       trail and nbsp, a tab by its "tab" characters, ^I without), every other blank keeps
--       the border; exact against the drawn screen with the default 'listchars' too
--   R43 'breakat' with no printable character (a blank, a blank and a tab): the head is not
--       asked, it is Neovim's rule (R43b), and every row of ghost text at a line's end has its
--       border, a mark or a float
--   R43b the head by Neovim's own rule (get_breakindent_win) is the head asked of Neovim, on
--       300 random settings of 'breakindent', 'breakindentopt', 'showbreak', tabs and 'list'
--   R48 a tab in end-of-line text runs to the next multiple of 'tabstop' (or 'vartabstop') of the
--       row's own column, its head included: a blank of the text in the last cell has the
--       border, a letter keeps the cell
--   R49 rows no byte of the line stands on (all inline text between two row ends, a tab's cells,
--       a hint of the highest priority) get a float: the walk lists their rows (`floats`, with
--       the highlight of the hint whose blank it is, `float_hl`), exactly the rows the drawn
--       screen has no mark on; the row walk and the exact walk list the same
--   R50 the last cell beside other virtual text (right_align, eol_right_align, overlay and
--       win_col text of other plugins, with end-of-line text): a letter of theirs keeps the
--       cell, a blank of theirs or of the line's gets the border, a float where a mark would
--       join their stack; R50b a float over text drawn with hl_mode "replace" is bare (no CursorLine
--       under it), over inline text or "combine" text it is not
--   R49c a line with a tab that Neovim pads past a row end is counted by the walk: `rows`
--       (and `rows_above` under a smooth scroll) are the rows the drawn screen has, and a
--       line without `rows` has the rows Neovim counts, on the lines of R49 and R42
--   R33 (hint of the highest priority) the row behind it is a float when its last cell is
--       blank, in neither list when it shows text
--   R43c a line whose indent reaches the text width, with inline text, after a smooth scroll,
--       and indents of 40 to 80 at text widths of 33 to 60 with 'breakindent' and
--       'showbreak' on and off: every blank last cell has a mark or a float, no text has
--   R52 a line that holds NULs and spells out another line's text and marks does not share a
--       memo entry with it
--   R53 the floats' module keeps the rows the walk counts for a line (`rows`, `rows_above`): they move
--       with the lines below an edit, a changed line loses its own, an entry stays while the walk gives
--       the same cols (with the difference read for it); a window with floats or lines that need them
--       is active (render.lua redraws it after a transient redraw), and is placed only then or to hide
--       a float shown; R53b it
--       takes off the rows of a line below what Neovim counts more (or less) than the screen has,
--       for the view's top line from where a smooth scroll left it
--   R53c the windows a redraw asks to have drawn again, never twice running, a closed one forgotten; R53d through the provider's
--       callbacks: a transient redraw leaves an unseen wrapped line unmarked and asks for the window again
--   R36 (transient) a statuscolumn below the gutter's width is the gutter's layout: a line the memo
--       has is read from it, any other gets no mark, is not kept and asks for a redraw
--   B8  a line with such text, walked
--   R44 text another provider sets in its own on_win, as vim.lsp.inlay_hint does, counts in the
--       redraw that draws it: the first paint is the one a full redraw gives
--   R45 end-of-line text, as vim.diagnostic draws it: its blank or nothing in the last cell keeps
--       the border, a letter keeps the cell, wrap and nowrap, whichever marks are on the line
--   R46 a line with inline or end-of-line text is kept like any other, by its text and those marks
--   B9  a line with such marks: short, seen before, a page of them, and a page of them never seen
--   R47 with inline text a row at a time stops at each hint and a character at a time places
--       every mark alike, also on text of every script
--   R40 a blank that carries a mark is text: on a row's last cell the border
--       leaves it, on the drawn screen, in both walks and with 'nowrap'
--   B1  _rborder_cols takes at most 5 us for a one row line, 50 us to walk a line
--       that wraps to four rows, 2 us for one it has seen (median of 20 batches of
--       100), 2 ms to walk a line of 100,000 characters, and with the view at that line's far end one walk of
--       the line by Neovim and 2 ms more; none of it can be traced by the JIT;
--       B2  _rborder_ctx at most 40 us, B2b at most 150 us with a setcellwidths()
--       table of 400 ranges
--   B3  the cold path, warm-up off: a page of wrapped text never seen before,
--       English and Chinese, at 80x60, 240x70 and 380x100: inside the 4 ms
--       budget with Neovim's own redraw
--   B4  a render sets no right border mark on the source rows (the provider
--       draws it), and Render.right_border_hl names the color the provider
--       uses for each cell: the border color for a code cell, the busy color
--       while it runs, nothing for a markdown cell not being edited
--
-- The kitty renderer is stubbed (no terminal here): what it is asked to draw,
-- and at which screen row, is recorded. The stub keeps the first placement of
-- a key too (`first`), as the real renderer does: a placed image stays.
--
--   nvim --headless -u NONE -c "luafile tests/spec/cells/cellbox_spec.lua" -c "cquit 3"
local here = debug.getinfo(1, "S").source:sub(2)
vim.opt.runtimepath:prepend(vim.fn.fnamemodify(here, ":p:h:h:h:h"))
local TMPD = vim.fn.tempname(); vim.fn.mkdir(TMPD, "p")

local J = require("jupynvim")
J.setup({})
local Notebook = require("jupynvim.notebook")
local Render = require("jupynvim.notebook.render")
local CellMode = require("jupynvim.notebook.cellmode")
local Image = require("jupynvim.notebook.image")
-- the sections below count walks and time pages, so nothing walks a line before
-- it is asked for; R38 turns the warm-up on
Render._rborder_warm_on = false

local fails = {}
local function chk(name, cond, detail)
  if cond then
    io.write("  ok " .. name .. "\n")
  else
    io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n")
    fails[#fails + 1] = name
  end
end
-- each check in its own pcall, so one that errors does not hide the others
local function section(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name .. " (ran without an error)", false, err) end
end

-- The clock of every timed check (tests/lib/cells/perfclock.lua, section PC): CPU time of the thread, and only the
-- samples the host left alone when the figures are over a limit (UNDECIDED passes, and says so).
local PC = dofile(vim.fn.fnamemodify(here, ":p:h") .. "/../../lib/cells/perfclock.lua")
-- An upper bound on a measured time that a check compares by hand (D24): within it, at any load; over it, a measurement
-- only at a 1-minute load of at most the host's cores, else the check passes and its name says so (UNDECIDED load). A
-- lower bound ("no slice in the first 100 ms") is exact and stays a plain chk.
local function tchk(name, ok, detail)
  local good, note = PC.time_ok(ok)
  chk(note and (name .. "  " .. note) or name, good, detail)
end
-- The load a section's checks read is fixed at `value` while `fn` runs, whatever JNV_PC_LOAD says: a section that proves
-- how the clock judges made-up samples reads the same on every host (and when a run sets JNV_PC_LOAD to show a time check
-- failing, or passing UNDECIDED, the section's own checks stay as they are).
local function with_load(value, fn)
  local env, was, was_f, was_r = vim.env.JNV_PC_LOAD, PC._load, PC._factor, PC._runner
  vim.env.JNV_PC_LOAD = nil
  PC._load = function() return value end
  -- (and the machine factor at 1, off a GitHub runner: the made-up samples are judged against their limits as written
  -- on every machine, a miss a FAIL)
  PC._factor, PC._runner = 1, false
  local ok, err = pcall(fn)
  PC._load, vim.env.JNV_PC_LOAD, PC._factor, PC._runner = was, env, was_f, was_r
  if not ok then error(err, 0) end
end
-- The machine factor a section's checks read is fixed at `f` while `fn` runs (PC._factor), whatever the run measured,
-- off a GitHub runner (PC._runner) unless `runner` says otherwise.
local function with_factor(f, fn, runner)
  local was, was_r = PC._factor, PC._runner
  PC._factor, PC._runner = f, runner == true
  local ok, err = pcall(fn)
  PC._factor, PC._runner = was, was_r
  if not ok then error(err, 0) end
end
-- the budget of fn per call, in us: samples of `calls` calls each (20 at least, more while undecided up to 3 s),
-- the quantile q (the median by default) of the CPU time against the limit; returns the verdict and its line
local function budget_us(name, fn, limit_us, calls, q)
  local samples, v = PC.collect(function() return PC.run(fn, calls or 100) end, 20, 3000, limit_us * PC.us, q or 0.5)
  local line = PC.report(name, v, samples, limit_us * PC.us, "us")
  io.write("  " .. line .. "\n")
  return v, line
end
-- the same for a span measured by hand (a whole page): `run()` returns one sample, `n` of them; ms
local function budget_ms(name, run, n, limit_ms, q)
  local samples, v = PC.collect(run, n, 3000, limit_ms * PC.ms, q or 0.5)
  local line = PC.report(name, v, samples, limit_ms * PC.ms, "ms")
  io.write("  " .. line .. "\n")
  return v, line
end
-- the median CPU time of fn per call, in us (a figure to compare with another, no limit of its own)
local function cpu_us(fn, n)
  local ts = {}
  for i = 1, n or 21 do ts[i] = PC.run(fn, 1).cpu / PC.us end
  table.sort(ts)
  return ts[math.ceil(#ts / 2)]
end

-- 4x4 red png
local PNG = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGP4z8AARwzEcQCukw/x0F8jngAAAABJRU5ErkJggg=="

local IMAGE_ROWS = 6

-- Image functions the kitty renderer needs, stubbed on the module table while
-- `fn` runs. place_at_screen_row records { key, row, col }.
-- The images go through the real pipeline (libjupynvim draws them; the
-- terminal is told nothing it would show here): only the support answer and
-- the placement are stubbed. The kitty renderer reserves blank rows for each
-- image (its box) and places it over them once it is in the terminal.
local function with_kitty_stub(fn)
  local names = { "supported", "place_at_screen_row" }
  local saved = {}
  for _, n in ipairs(names) do saved[n] = Image[n] end
  local placed, first = {}, {}
  Image.supported = function() return true end
  Image.place_at_screen_row = function(key, row, col)
    placed[#placed + 1] = { key = key, row = row, col = col }
    first[key] = first[key] or row
  end
  local old_renderer, old_rows = J.config.image_renderer, J.config.image_rows
  J.config.image_renderer = "kitty"
  J.config.image_rows = IMAGE_ROWS
  local ok, err = pcall(fn, placed, first)
  J.config.image_renderer, J.config.image_rows = old_renderer, old_rows
  for _, n in ipairs(names) do Image[n] = saved[n] end
  if not ok then error(err, 0) end
end

local function png_output() return { output_type = "display_data", metadata = vim.empty_dict(),
  data = { ["image/png"] = PNG, ["text/plain"] = "<Figure>" } } end

-- A notebook of one code cell (`src` its source, two png outputs) in the
-- current window; returns buf, nb, win, the anchor line and the two keys.
local function open_cell(src, name)
  vim.cmd("silent! only")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local snapshot = { cells = {
    { id = "k1", cell_type = "code", source = src, execution_count = 1, outputs = { png_output(), png_output() } },
    { id = "k2", cell_type = "code", source = "tail = 1", outputs = {} },
  } }
  local nb = Notebook.create(buf, TMPD .. "/" .. name .. ".ipynb", "sess", snapshot)
  J._populate_buffer(nb)
  CellMode.attach(buf, J)
  local win = vim.api.nvim_get_current_win()
  local r = CellMode.ranges(buf)[1]
  local owner = Image.output_owner(buf, "k1")
  return buf, nb, win, math.max(r.stop, r.start + 1), { Image.output_key(owner, 1), Image.output_key(owner, 2) }
end

-- Render the cell and wait for the two placements the kitty renderer asks
-- for; returns them by key, and the screen row of the anchor line's first
-- text row.
local function place(buf, nb, win, anchor, keys, placed)
  vim.fn.line("w$", win)    -- a valid view, so screenpos answers
  Render.refresh_sync(nb, win)
  vim.wait(10000, function() return Image.image_id_of(keys[1]) ~= nil and Image.image_id_of(keys[2]) ~= nil end, 10)
  Render.refresh_sync(nb, win)
  vim.wait(2000, function() return #placed >= 2 end, 10)
  vim.fn.line("w$", win)
  local by = {}
  for _, p in ipairs(placed) do by[p.key] = p.row end
  return by, vim.fn.screenpos(win, anchor, 1).row
end

section("K1", function()
  with_kitty_stub(function(placed)
    local buf, nb, win, anchor, keys = open_cell("x = 1", "k1")
    local by, row = place(buf, nb, win, anchor, keys, placed)
    chk("K1 the anchor line is in view and is one screen row", row > 0
      and vim.api.nvim_win_text_height(win, { start_row = anchor - 1, end_row = anchor - 1 }).all
        - (vim.api.nvim_win_text_height(win, { start_row = anchor - 1, end_row = anchor - 1 }).fill or 0) == 1,
      "row " .. tostring(row))
    chk("K1 image 1 is placed 4 rows under the anchor line's row (blank row, bottom border, blank row)",
      by[keys[1]] == row + 4, ("got %s, want %s"):format(tostring(by[keys[1]]), tostring(row + 4)))
    local rows1 = (Image.box(keys[1]) or {}).rows or -1
    chk("K1 image 2 is placed one blank row under image 1's last row (its box)",
      by[keys[2]] == row + 4 + rows1 + 1,
      ("got %s, want %s"):format(tostring(by[keys[2]]), tostring(row + 4 + rows1 + 1)))
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)
end)

section("K2", function()
  with_kitty_stub(function(placed)
    local buf, nb, win, anchor, keys = open_cell(string.rep("w", 100), "k2")
    local by, row = place(buf, nb, win, anchor, keys, placed)
    local th = vim.api.nvim_win_text_height(win, { start_row = anchor - 1, end_row = anchor - 1 })
    local rows = th.all - (th.fill or 0)
    chk("K2 the anchor line wraps to two screen rows", rows == 2, "rows " .. tostring(rows))
    chk("K2 image 1 is placed 5 rows under the anchor line's first row (its 2 rows, then the 3 above the image)",
      by[keys[1]] == row + 5, ("got %s, want %s"):format(tostring(by[keys[1]]), tostring(row + 5)))
    local rows1 = (Image.box(keys[1]) or {}).rows or -1
    chk("K2 image 2 is placed one blank row under image 1's last row (its box)",
      by[keys[2]] == row + 5 + rows1 + 1,
      ("got %s, want %s"):format(tostring(by[keys[2]]), tostring(row + 5 + rows1 + 1)))
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)
end)

section("K3", function()
  with_kitty_stub(function(placed, first)
    local buf, nb, win, anchor, keys = open_cell("x = 1", "k3")
    vim.fn.line("w$", win)
    Render.refresh_sync(nb, win)
    vim.wait(10000, function() return Image.image_id_of(keys[1]) ~= nil and Image.image_id_of(keys[2]) ~= nil end, 10)
    -- the render asks for the placements; they are made later, from the cell as it is then
    vim.fn.line("w$", win)
    Render.refresh_sync(nb, win)
    chk("K3 the placements are on their way (none made inside the render)", #placed == 0, #placed)
    -- a last line that wraps is added to the cell, and the view renders again
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, anchor, anchor, false, { string.rep("w", 100) })
    vim.fn.line("w$", win)
    Render.refresh_sync(nb, win)
    vim.fn.line("w$", win)
    local r = CellMode.ranges(buf)[1]
    chk("K3 the cell has the new last line", r.stop == anchor + 1, "stop " .. tostring(r.stop))
    local th = vim.api.nvim_win_text_height(win, { start_row = anchor, end_row = anchor })
    chk("K3 the new last line wraps to two screen rows", th.all - (th.fill or 0) == 2, vim.inspect(th))
    -- the placements are made: the first one is the one that stays. The screen
    -- row is read after the wait, as place() does: work the open scheduled
    -- (the first border's reveal) moves the view while the loop runs.
    vim.wait(2000, function() return first[keys[1]] ~= nil and first[keys[2]] ~= nil end, 10)
    vim.fn.line("w$", win)
    local row = vim.fn.screenpos(win, anchor + 1, 1).row
    chk("K3 image 1 is placed 5 rows under the new last line's first row (its 2 rows, then the 3 above the image)",
      first[keys[1]] == row + 5, ("got %s, want %s"):format(tostring(first[keys[1]]), tostring(row + 5)))
    local rows1 = (Image.box(keys[1]) or {}).rows or -1
    chk("K3 image 2 is placed one blank row under image 1's last row (its box)",
      first[keys[2]] == row + 5 + rows1 + 1,
      ("got %s, want %s"):format(tostring(first[keys[2]]), tostring(row + 5 + rows1 + 1)))
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)
end)

-- A notebook of code `a1`/`a2`, markdown `# m` and code `z1` in the current
-- (80 column) window, rendered; returns buf, nb, win and the 1-based last
-- source lines of the two code cells.
local function open_three(name)
  vim.cmd("silent! only")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local snapshot = { cells = {
    { id = "s1", cell_type = "code", source = "a1\na2", execution_count = 1, outputs = {} },
    { id = "s2", cell_type = "markdown", source = "# m" },
    { id = "s3", cell_type = "code", source = "z1", outputs = {} },
  } }
  local nb = Notebook.create(buf, TMPD .. "/" .. name .. ".ipynb", "sess", snapshot)
  J._populate_buffer(nb)
  CellMode.attach(buf, J)
  local win = vim.api.nvim_get_current_win()
  vim.fn.line("w$", win)
  Render.refresh_sync(nb, win)
  local rs = CellMode.ranges(buf)
  return buf, nb, win, rs[1].stop, rs[3].stop, rs[2].start + 1
end

-- the statuscolumn string without its highlight switches
local function strip(str) return (str:gsub("%%#[^#]*#", ""):gsub("%%%*", "")) end
-- the marks of the border namespace under a line that carry virtual lines
-- below it, in nvim_buf_get_extmarks order
local function rows_marks(buf, nb, lnum)
  local out = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, { lnum - 1, 0 }, { lnum - 1, -1 }, { details = true })) do
    local d = m[4]
    if d.virt_lines and not d.virt_lines_above then out[#out + 1] = d end
  end
  return out
end

section("S1", function()
  local buf, nb, win, last1, last3, md = open_three("s1")
  local n = CellMode._rows_after(buf, last1)
  chk("S1 three filler rows under the first cell's last line (blank row, bottom border, gap before the next cell)",
    n == 3, n)
  local g = function(l, v) return strip(CellMode._statuscol_for(buf, l, v)) end
  chk("S1 selected cell: the first filler row has the bar, 4 spaces and the left border",
    g(last1, -n) == "\u{258C}    \u{2502} ", vim.inspect(g(last1, -n)))
  chk("S1 selected cell: the next filler row has the bar only", g(last1, -n + 1) == "\u{258C}      ",
    vim.inspect(g(last1, -n + 1)))
  chk("S1 selected cell: the last filler row has the bar only", g(last1, -1) == "\u{258C}      ",
    vim.inspect(g(last1, -1)))
  local n3 = CellMode._rows_after(buf, last3)
  chk("S1 the last cell's last line is the buffer's last line, with three filler rows too", n3 == 3, n3)
  chk("S1 an unselected cell, the buffer's last line: the first filler row has the left border and no bar",
    g(last3, -n3) == "     \u{2502} ", vim.inspect(g(last3, -n3)))
  chk("S1 an unselected cell: the next filler row is blank", g(last3, -n3 + 1) == string.rep(" ", 7),
    vim.inspect(g(last3, -n3 + 1)))
  chk("S1 a row under a line in the middle of the cell is inside the frame: the bar and the left border, no number",
    g(last1 - 1, -1) == "\u{258C}    \u{2502} ", vim.inspect(g(last1 - 1, -1)))
  chk("S1 the markdown cell's line: seven spaces", g(md, 0) == string.rep(" ", 7), vim.inspect(g(md, 0)))
  local all = {}
  for _, lv in ipairs({ { last1, -n }, { last1, -n + 1 }, { last1, -1 }, { last3, -n3 }, { last3, -1 },
    { last1, 0 }, { last1, 1 }, { md, 0 }, { md, -1 } }) do
    all[#all + 1] = vim.fn.strwidth(g(lv[1], lv[2]))
  end
  chk("S1 every gutter is 7 cells wide", vim.deep_equal(all, { 7, 7, 7, 7, 7, 7, 7, 7, 7 }), vim.inspect(all))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

section("S2", function()
  local buf, nb, win, last1 = open_three("s2")
  local n = CellMode._rows_after(buf, last1)
  nb.cell_state["s1"] = nb.cell_state["s1"] or {}
  nb.cell_state["s1"].exec_state = "busy"
  Render.refresh_sync(nb, win)
  local raw = CellMode._statuscol_for(buf, last1, -n)
  chk("S2 a running cell: the blank row's gutter holds the busy highlight", raw:find("%#JupynvimBusy#", 1, true) ~= nil, raw)
  local marks = rows_marks(buf, nb, last1)
  local spacer = marks[1]
  local chunk = spacer and spacer.virt_lines[1][#spacer.virt_lines[1]]
  chk("S2 a running cell: the blank row's right border is in the busy color",
    chunk ~= nil and chunk[1] == "\u{2502}" and chunk[2] == "JupynvimBusy", vim.inspect(chunk))
  nb.cell_state["s1"].exec_state = nil
  Render.refresh_sync(nb, win)
  local chunk2 = rows_marks(buf, nb, last1)[1].virt_lines[1]
  chk("S2 idle again: the right border is in the border color",
    chunk2[#chunk2][2] == "JupynvimBorder", vim.inspect(chunk2[#chunk2]))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

section("S3", function()
  local buf, nb, win, last1 = open_three("s3")
  local marks = rows_marks(buf, nb, last1)
  chk("S3 two marks hang under the cell's last line (the blank row, then the bottom border and the rest)",
    #marks == 2, #marks)
  local sp, rest = marks[1], marks[2]
  chk("S3 the blank row is the first mark and has left gravity (it stays the first row)",
    sp ~= nil and sp.right_gravity == false, sp and tostring(sp.right_gravity))
  chk("S3 the blank row is not over the gutter (the statuscolumn draws its left side)",
    sp ~= nil and not sp.virt_lines_leftcol, sp and tostring(sp.virt_lines_leftcol))
  local row = sp and sp.virt_lines[1] or {}
  local w = 0
  for _, ch in ipairs(row) do w = w + vim.fn.strwidth(ch[1]) end
  chk("S3 the blank row is one row as wide as the text area (80 less the gutter's 7)",
    sp ~= nil and #sp.virt_lines == 1 and w == 73 and row[#row][1] == "\u{2502}", ("rows %s, width %d"):format(sp and #sp.virt_lines or "-", w))
  local first = rest and rest.virt_lines[1] or {}
  local txt = ""
  for _, ch in ipairs(first) do txt = txt .. ch[1] end
  chk("S3 the second mark covers the gutter and starts with the bottom border",
    rest ~= nil and rest.virt_lines_leftcol == true and txt:find("\u{2570}", 1, true) ~= nil, txt)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

section("S4", function()
  local Embedded = require("jupynvim.notebook.embedded")
  local orig_list = Embedded.list_images
  Embedded.list_images = function() return { { idx = 1, b64 = PNG, mime = "image/png" } } end
  local function names_normal(buf, nb)
    local rows, bad = 0, {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, -1, { details = true })) do
      for _, row in ipairs(m[4].virt_lines or {}) do
        rows = rows + 1
        for _, ch in ipairs(row) do
          if ch[2] == "Normal" then bad[#bad + 1] = ch[1] end
        end
      end
    end
    return rows, bad
  end
  -- the image rows of each renderer once the pictures are drawn: the placeholder cells of the kitty unicode
  -- renderer, the half blocks of text mode, the blank rows the kitty renderer reserves; under a code cell's
  -- images and a markdown cell's
  for _, renderer in ipairs({ "placeholder", "text", "kitty" }) do
    with_kitty_stub(function()
      J.config.image_renderer = renderer
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_set_current_buf(buf)
      local snapshot = { cells = {
        { id = "n1", cell_type = "code", source = "x = 1", execution_count = 1, outputs = { png_output(), png_output() } },
        { id = "n2", cell_type = "markdown", source = "text ![a](jupynvim-img:1)" },
        { id = "n3", cell_type = "code", source = "print(1)", execution_count = 2,
          outputs = { { output_type = "stream", name = "stdout", text = "one\n" } } },
        { id = "n4", cell_type = "code", source = "tail = 1", outputs = {} },
      } }
      local nb = Notebook.create(buf, TMPD .. "/s4" .. renderer .. ".ipynb", "sess", snapshot)
      J._populate_buffer(nb)
      CellMode.attach(buf, J)
      local win = vim.api.nvim_get_current_win()
      vim.fn.line("w$", win)
      Render.refresh_sync(nb, win)
      local owner = Image.output_owner(buf, "n1")
      local keys = { Image.output_key(owner, 1), Image.output_key(owner, 2), "n2_md_1" }
      local up = vim.wait(10000, function()
        for _, k in ipairs(keys) do if Image.image_state(k) ~= "up" then return false end end
        return true
      end, 10)
      Render.refresh_sync(nb, win)
      local rows, bad = names_normal(buf, nb)
      local img_rows = 0
      for _, k in ipairs(keys) do img_rows = img_rows + #(Image.rows(k, "") or {}) end
      chk("S4 " .. renderer .. ": the three pictures are drawn and the render hangs their rows", up and img_rows >= 3 and rows > 10,
        ("up %s, image rows %d, rows %d"):format(tostring(up), img_rows, rows))
      chk("S4 " .. renderer .. ": none of them names the Normal group", #bad == 0, vim.inspect(bad))
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end)
  end
  Embedded.list_images = orig_list
end)

section("F1", function()
  vim.cmd("silent! only")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local head, rule, row = {}, {}, {}
  for n = 0, 7 do
    head[#head + 1] = "column number " .. n .. " heading"
    rule[#rule + 1] = "---"
    row[#row + 1] = "value " .. n
  end
  local tbl = "| " .. table.concat(head, " | ") .. " |\n|" .. table.concat(rule, "|") .. "|\n| " .. table.concat(row, " | ") .. " |"
  local nb = Notebook.create(buf, TMPD .. "/f1.ipynb", "sess", { cells = {
    { id = "f1", cell_type = "markdown", source = tbl },
    { id = "f2", cell_type = "code", source = "a = 1\nb = 2\nc = 3", outputs = {} },
    { id = "f3", cell_type = "code", source = "d = 4", outputs = {} },
  } })
  J._populate_buffer(nb)
  CellMode.attach(buf, J)
  local win = vim.api.nvim_get_current_win()
  vim.fn.line("w$", win)
  Render.refresh_sync(nb, win)
  local view = function()
    local v = vim.fn.winsaveview()
    return v.topline .. ":" .. v.topfill
  end
  local rows = Render.fill_above(buf, 1)
  local all = "1:" .. rows
  chk("F1 the table renders several rows above line 1", rows > 1, rows)
  vim.fn.winrestview({ topline = 1, topfill = rows })
  CellMode.enter_edit(buf)
  Render.refresh_sync(nb, win)
  chk("F1 a view on all the rows follows them into the box's one", Render.fill_above(buf, 1) == 1 and view() == "1:1", view())
  CellMode.enter_command(buf)
  Render.refresh_sync(nb, win)
  chk("F1 and back to all the table's", view() == all, view())

  -- a view on the rows above another line that just has as many as line 1 had
  CellMode.enter_edit(buf)
  Render.refresh_sync(nb, win)
  local l2 = CellMode.ranges(buf)[2].start + 1
  vim.fn.winrestview({ topline = l2, topfill = 1, lnum = l2, col = 0 })
  Render.refresh_sync(nb, win)
  chk("F1 a view further down is left alone (the count changed under it)",
    Render.fill_above(buf, 1) == rows and view() == l2 .. ":1", view())
  vim.fn.winrestview({ topline = 1, topfill = 0, lnum = 1, col = 0 })
  Render.refresh_sync(nb, win)
  chk("F1 the box again, its border scrolled off: a view with none of the rows stays",
    Render.fill_above(buf, 1) == 1 and view() == "1:0", view())

  CellMode.enter_command(buf)
  Render.refresh_sync(nb, win)
  vim.fn.winrestview({ topline = 1, topfill = rows, lnum = 1, col = 0 })
  local calls, orig = 0, vim.fn.winrestview
  vim.fn.winrestview = function(...) calls = calls + 1 return orig(...) end
  local ok, err = pcall(function()
    CellMode.move_selection(buf, -1)
    CellMode.select_first(buf)
    chk("F1 k and gg on the first cell with the view already there redraw no window", calls == 0, calls)
    orig({ topline = 1, topfill = 0, lnum = 1, col = 0 })
    CellMode.select_first(buf)
    chk("F1 gg with the rows scrolled off brings them back", calls == 1 and view() == all, calls .. " " .. view())
  end)
  vim.fn.winrestview = orig
  if not ok then error(err, 0) end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

section("B5", function()
  local buf, nb, win, last1 = open_three("b5")
  local v, line = budget_us("B5 CellMode._rows_after", function() CellMode._rows_after(buf, last1) end, 5)
  chk("B5 CellMode._rows_after takes at most 5 us (CPU, median of 20 batches of 100)", PC.ok(v), line)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- ── the right border's columns (R1 to R33) and their cost (B1, B2) ─────────
-- A scratch buffer in an 80 column window with the notebook window's options
-- and a 7 cell statuscolumn, so the text area is 73 cells, one line per case.
local W = 73
local function rb_lines()
  return {
    "e1 = '" .. string.rep("a", 66) .. "'",                        -- 1: 73 cells, exactly the text width
    "e2 = '" .. string.rep("b", 65) .. "'",                        -- 2: 72
    "e3 = '" .. string.rep("c", 200) .. "'",                       -- 3: a 202 cell word, moved to a row of its own
    "e4 = " .. string.rep("word ", 30),                            -- 4: padded rows
    "e5 = obj." .. string.rep("d", 63) .. ".method(1)",            -- 5: a dot in column 73
    "e6='" .. string.rep("f", 67) .. "\u{4e16}'",                  -- 6: a wide character in columns 72 and 73
    "e7='" .. string.rep("g", 68) .. "\u{4e16}\u{754c}'",          -- 7: a wide character that does not fit
    "\te8 = '" .. string.rep("h", 58) .. "'",                      -- 8: a tab (8 cells) and 65 more
    "e9 = 1",                                                       -- 9
    "e10 = 2",                                                      -- 10
    "e11='" .. string.rep("k", 150) .. "'",                        -- 11: a token from the row start, three rows
    "",                                                             -- 12: empty
  }
end

local function open_rb()
  vim.cmd("silent! only")
  vim.o.columns = 80
  vim.o.lines = 60
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, rb_lines())
  vim.cmd("setlocal nolist signcolumn=no conceallevel=0 wrap linebreak breakindent breakindentopt=min:2,list:-1 nofoldenable nonumber norelativenumber tabstop=8")
  vim.cmd([[setlocal showbreak=\ ]])
  vim.wo.statuscolumn = "%#LineNr#123456 "
  local win = vim.api.nvim_get_current_win()
  -- a redraw gives the statuscolumn its width (textoff 7) and the lines their
  -- layout; headless Neovim has neither before one
  vim.cmd("redraw!")
  return buf, win
end

local function rb_ctx(win, buf, over)
  local ctx = Render._rborder_ctx(win, buf, 0, vim.api.nvim_buf_line_count(buf) - 1)
  for k, v in pairs(over or {}) do ctx[k] = v end
  return ctx
end
-- The walk's list as the checks read it: the marks and what goes with them (`late`, `floats`, `float_hl`),
-- without the rows the walk counts for the line (`rows`, `rows_above`), which R49c and the lists that name
-- them (chk_cols with `rows`) read through cols_rows.
local function bare(c)
  if c.rows == nil then return c end
  local b = {}
  for k, v in pairs(c) do
    if k ~= "rows" and k ~= "rows_above" then b[k] = v end
  end
  return b
end
local function cols(win, buf, row, ctx) return bare(Render._rborder_cols(win, buf, row, ctx)) end
local function cols_rows(win, buf, row, ctx) return Render._rborder_cols(win, buf, row, ctx) end
-- nothing kept from any line before
local function rb_fresh_memo() return { cols = {}, cells = {}, widths = {}, steps = {}, heads = {} } end
local function has(list, v) return vim.tbl_contains(list, v) end

section("R", function()
  chk("R0 the provider's two functions exist",
    type(Render._rborder_ctx) == "function" and type(Render._rborder_cols) == "function")
  local buf, win = open_rb()
  chk("R0 the window is 80 columns and the statuscolumn 7 cells", vim.api.nvim_win_get_width(win) == 80
    and vim.fn.getwininfo(win)[1].textoff == 7, vim.api.nvim_win_get_width(win) .. " " .. vim.fn.getwininfo(win)[1].textoff)
  local ctx = rb_ctx(win, buf)
  chk("R0 the context has the text width, the view and the wrap setting",
    ctx.W == W and ctx.wrap == true and ctx.skip == 0 and ctx.left == 0, vim.inspect({ ctx.W, ctx.wrap, ctx.skip, ctx.left }))
  local function at(row) return cols(win, buf, row, ctx) end
  local function show(v) return vim.inspect(v) end

  chk("R1 e1 fills its row to the last column: no border", vim.deep_equal(at(0), {}), show(at(0)))
  chk("R2 e2 leaves the last column free: a border at the line start", vim.deep_equal(at(1), { 0 }), show(at(1)))
  -- "e3 = " ends row 1 (the word does not fit after it, so it is padded and
  -- its border is at the line start); the word's two rows end in text; its
  -- end is on row 4. A continuation row holds 72 characters and the showbreak
  -- cell, so row 2 has the word's characters 1 to 72, row 3 73 to 144 and row
  -- 4 starts at character 145, byte 150 (1-based) after "e3 = "
  chk("R3 e3: a border on the padded first row and on the last row, none on the word's two full rows",
    vim.deep_equal(at(2), { 0, 149 }), show(at(2)))
  local th = vim.api.nvim_win_text_height(win, { start_row = 3, end_row = 3 }).all
  local c4 = at(3)
  local inc = #c4 > 1
  for i = 2, #c4 do inc = inc and c4[i] > c4[i - 1] end
  chk("R4 e4: one border per screen row, at increasing columns", #c4 == th and th >= 3 and inc, show(c4) .. " rows " .. th)
  chk("R5 e5: no border on row 1 (a dot is in its last column), one on row 2 (at the m of method)",
    vim.deep_equal(at(4), { 73 }), show(at(4)))
  chk("R6 e6: no border on row 1 (the wide character fits), one on row 2 (at the quote)",
    vim.deep_equal(at(5), { 74 }), show(at(5)))
  -- e7: the wide character does not fit row 1, which ends in a blank cell: a
  -- border at the line start; the second row starts with the two wide characters
  -- and its border is anchored on the second one (the first is the row's break cell)
  chk("R7 e7: a border on row 1 (a blank filler cell ends it) and on row 2, anchored on the second wide character",
    vim.deep_equal(at(6), { 0, 75 }), show(at(6)))
  chk("R8 the tab line is 73 cells: no border", vim.deep_equal(at(7), {}), show(at(7)))
  chk("R9 e9 without a hint: a border", vim.deep_equal(at(8), { 0 }), show(at(8)))
  local hns = vim.api.nvim_create_namespace("cbx_hint")
  vim.api.nvim_buf_set_extmark(buf, hns, 8, 6, { virt_text = { { string.rep("H", 67), "Comment" } }, virt_text_pos = "inline" })
  local ctx9 = rb_ctx(win, buf)
  chk("R9 the context finds the inline hint's row", ctx9.marks[8] ~= nil, show(ctx9.marks))
  chk("R9 e9 with an end-of-line hint that makes it 73 cells: no border",
    vim.deep_equal(cols(win, buf, 8, ctx9), {}), show(cols(win, buf, 8, ctx9)))
  -- the last row Neovim names to a redraw is a guess: one past it reads its own marks
  local ctx9b = Render._rborder_ctx(win, buf, 0, 3)
  chk("R9 a row past the view's last one has its hint seen", vim.deep_equal(cols(win, buf, 8, ctx9b), {}), show(cols(win, buf, 8, ctx9b)))
  vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
  chk("R9 and with the hint removed: a border again", vim.deep_equal(cols(win, buf, 8, rb_ctx(win, buf)), { 0 }))
  -- scrolled: the view starts one screen row into the line, so the first
  -- row's border would stack on the first row that is drawn
  local top_ctx = rb_ctx(win, buf, { top = 2, skip = W })
  local c3 = cols(win, buf, 2, top_ctx)
  chk("R10 e3 at the top with its first screen row scrolled off: no border at the line start, the last row's stays",
    vim.deep_equal(c3, { 149 }), show(c3))
  local top4 = rb_ctx(win, buf, { top = 3, skip = W })
  local c4s = cols(win, buf, 3, top4)
  chk("R10 e4 at the top with its first row scrolled off: borders for the rows left only",
    not has(c4s, 0) and #c4s == th - 1, show(c4s))
  local top_ctx2 = rb_ctx(win, buf, { top = 3, skip = 2 * W })
  chk("R10 e4 with two rows scrolled off: two borders fewer", #cols(win, buf, 3, top_ctx2) == th - 2,
    show(cols(win, buf, 3, top_ctx2)))
  vim.wo[win].wrap = false
  local nw = rb_ctx(win, buf)
  chk("R11 the context follows the window's wrap setting", nw.wrap == false)
  chk("R11 nowrap: e2 has a border, e3 (wider than the window) none",
    vim.deep_equal(cols(win, buf, 1, nw), { 0 }) and vim.deep_equal(cols(win, buf, 2, nw), {}),
    show({ cols(win, buf, 1, nw), cols(win, buf, 2, nw) }))
  chk("R11 nowrap: e1 (exactly the window) has none", vim.deep_equal(cols(win, buf, 0, nw), {}), show(cols(win, buf, 0, nw)))
  local nw2 = rb_ctx(win, buf, { left = 140 })
  chk("R11 nowrap scrolled 140 columns: e3 (207 cells wide, the window shows up to 213) has one, e1 too",
    vim.deep_equal(cols(win, buf, 2, nw2), { 0 }) and vim.deep_equal(cols(win, buf, 0, nw2), { 0 }),
    show({ cols(win, buf, 2, nw2), cols(win, buf, 0, nw2) }))
  local nw3 = rb_ctx(win, buf, { left = 100 })
  chk("R11 nowrap scrolled 100 columns: e3 still reaches the last column (207 > 173): none",
    vim.deep_equal(cols(win, buf, 2, nw3), {}), show(cols(win, buf, 2, nw3)))
  vim.wo[win].wrap = true
  chk("R12 the empty line: a border", vim.deep_equal(at(11), { 0 }), show(at(11)))
  chk("R3b e11 (a token from the row start): a border on its last row only",
    vim.deep_equal(at(10), { 145 }), show(at(10)))
  -- a line of fewer bytes than the row has cells and that shows as more: the
  -- 8 invisible characters show as <200b> (6 cells) each, so its 61 bytes are
  -- 85 cells and two screen rows, the first ending in a z in column 73
  local zl = string.rep("z", 20) .. string.rep("\u{200b}", 8) .. string.rep("z", 17)
  vim.api.nvim_buf_set_lines(buf, 12, 12, false, { zl })
  vim.cmd("redraw!")
  local zc = cols(win, buf, 12, rb_ctx(win, buf))
  local zrows = vim.api.nvim_win_text_height(win, { start_row = 12, end_row = 12 }).all
  chk("R13 a line of 61 bytes that shows as 85 cells is measured by its cells: no border on the full first row, one on the second",
    #zl < W and vim.fn.strdisplaywidth(zl) > W and zrows == 2 and vim.deep_equal(zc, { 49 }),
    show({ #zl, vim.fn.strdisplaywidth(zl), zrows, zc }))
  -- a hint attached to the space where a row breaks: the hint ends before the
  -- row's last column, which is still padding, so the row keeps its border
  local hns2 = vim.api.nvim_create_namespace("cbx_hint2")
  local b4 = vim.fn.virtcol2col(win, 4, W)
  vim.api.nvim_buf_set_extmark(buf, hns2, 3, b4 - 1, { virt_text = { { "XY", "Comment" } }, virt_text_pos = "inline" })
  vim.cmd("redraw!")
  local h4 = cols(win, buf, 3, rb_ctx(win, buf))
  chk("R14 an inline hint on the space that ends row 1, short of the last column: all three rows keep their border",
    has(h4, 0) and #h4 == 3, show(h4))
  vim.api.nvim_buf_clear_namespace(buf, hns2, 0, -1)

  -- one line at a time under the others, read from a fresh context
  local function line_cols(line, over, hint_at, hint_w)
    vim.api.nvim_buf_set_lines(buf, 13, -1, false, { line })
    vim.api.nvim_buf_clear_namespace(buf, hns2, 0, -1)
    if hint_at then
      local chunks = type(hint_w) == "table" and hint_w
        or { { type(hint_w) == "string" and hint_w or string.rep("H", hint_w), "Comment" } }
      vim.api.nvim_buf_set_extmark(buf, hns2, 13, hint_at, { virt_text = chunks, virt_text_pos = "inline" })
    end
    vim.cmd("redraw!")
    local c = cols_rows(win, buf, 13, rb_ctx(win, buf, over))
    vim.api.nvim_buf_clear_namespace(buf, hns2, 0, -1)
    return c
  end
  local function chk_cols(name, want, ...)
    local got = line_cols(...)
    if want.rows == nil then got = bare(got) end
    chk(name, vim.deep_equal(got, want), show(got) .. " want " .. show(want))
  end
  chk_cols("R14 a hint that fills row 1 to its last column at the space: no border there, the b's row has one",
    { 61 }, string.rep("a", 60) .. " " .. string.rep("b", 30), nil, 60, 13)
  chk_cols("R14 an end-of-line hint that runs onto a row of its own: that row's mark is at the line's end and outranks the hint",
    { 70, late = { 4097 } }, string.rep("a", 70), nil, 70, 10)
  chk_cols("R14 a hint over the row end: the next row counts its head after it, and is full",
    {}, string.rep("a", 72) .. "b" .. string.rep("c", 67), nil, 72, 5)
  chk_cols("R14 a double width character behind a hint that leaves it one cell: a filler ends row 1, not a head",
    { 0 }, string.rep("a", 60) .. "\u{4e16}" .. string.rep("b", 70), nil, 60, 12)

  -- a tab across a row end: Neovim draws it to the next tab stop, its column
  -- functions pad it past the next row when the word after it does not fit
  local tabline = string.rep("a", 72) .. "\t" .. string.rep("b", 66) .. " tail"
  chk_cols("R15 tabstop 8: the tab's row, then a full row of b's, then the last row, anchored on the last b", { 0, 138, rows = 3 }, tabline)
  vim.bo[buf].tabstop = 4
  chk_cols("R15 tabstop 4: the tab's row, the b's padded row, the tail's row", { 0, 73, 140, rows = 3 }, tabline)
  vim.bo[buf].tabstop = 8
  chk_cols("R15 a tab first on a continuation row stops a cell before Neovim's columns say: 66 d's fill that row",
    { rows = 2 }, string.rep("c", 73) .. "\t" .. string.rep("d", 66))
  chk_cols("R15 a tab first on a continuation row before a break character counts its stop without 'showbreak'",
    { rows = 2 }, string.rep("c", 73) .. "\t-" .. string.rep("d", 64))
  -- over the end of a continuation row: Neovim 0.12.6 draws it on to its stop
  -- (66 b's then fill the next row), older ones cut it at the row end
  -- (`rows` are the rows drawn, R49c reads them against the screen)
  local cut = vim.version.ge(vim.version(), { 0, 12, 6 }) and { 73, rows = 3 } or { 73, 144, rows = 3 }
  chk_cols("R15 a tab over the end of a continuation row, as this Neovim draws it", cut,
    string.rep("a", 143) .. "\t" .. string.rep("b", 66))

  -- a blank in a row's last cell is no text, on a last row like on any other
  chk_cols("R16 a line that ends in a space in the last column: a border", { 0 }, string.rep("x", 72) .. " ")
  chk_cols("R16 a space before a break character in the last column: a border", { 0, 73 }, string.rep("x", 72) .. " ,")
  chk_cols("R16 a wrapped line whose last row ends in a space in the last column: a border on that row",
    { 73 }, string.rep("x", 144) .. " ")
  chk_cols("R16 a tab that ends the line over the row end: a border on both rows", { 0, 73, rows = 2 }, string.rep("x", 72) .. "\t")

  -- an invisible character shown as several cells runs over the row end like
  -- text does, its first cell in the last column: only double width moves whole
  chk_cols("R17 <200b> starting in the last column: its first cell is text, no border on row 1",
    { 75 }, string.rep("a", 72) .. "\u{200b}b")
  chk_cols("R17 ^[ starting in the last column: the same", { 73 }, string.rep("a", 72) .. "\27b")

  vim.wo[win].wrap = false
  chk_cols("R18 nowrap, a space at the window's edge: a border", { 0 }, string.rep("a", 72) .. " " .. string.rep("b", 10))
  chk_cols("R18 nowrap, a tab across the window's edge: a border", { 0 }, string.rep("a", 72) .. "\t" .. string.rep("b", 10))
  chk_cols("R18 nowrap, a character at the window's edge: none", {}, string.rep("a", 80))
  chk_cols("R18 nowrap, a hint across the window's edge: none", {}, string.rep("a", 80), nil, 60, 20)
  chk_cols("R18 nowrap, an end-of-line hint that reaches the window's edge: none", {}, string.rep("a", 60), nil, 60, 13)
  chk_cols("R18 nowrap, an end-of-line hint short of it: a border", { 0 }, string.rep("a", 60), nil, 60, 12)
  vim.wo[win].wrap = true

  -- only rows that can be on screen are decided
  local biglist = "data = [" .. string.rep("1234, ", 16666) .. "]"
  local big = line_cols(biglist)
  local H = vim.api.nvim_win_get_height(win)
  chk("R19 a line of 100,000 characters: a mark for each row the window can show and no more", #big == H, show(#big) .. " want " .. H)
  -- a winbar is one of the window's rows (nvim_win_get_height counts it) and shows no text
  vim.wo[win].winbar = "WINBAR"
  local big_wb = line_cols(biglist)
  local text_h = vim.fn.getwininfo(win)[1].height
  vim.wo[win].winbar = ""
  chk("R19 the same with a winbar: a mark for each text row and no more", #big_wb == text_h and text_h == H - 1,
    show(#big_wb) .. " want " .. text_h .. " (window height " .. H .. ")")

  -- a smooth scroll's first row inside a tab: what is left of it is drawn from
  -- the tab's start, the row is its padding and the b's move to the next row
  chk_cols("R20 a smooth scroll's first row starts inside a tab: that row and the next have their marks",
    { 72, 73, rows = 3, rows_above = 1 }, tabline, { top = 13, skip = W })
  -- what the layout cannot place gets no mark
  vim.bo[buf].vartabstop = "4,8"
  chk_cols("R21 'vartabstop': a tab line that ends in its row has its border", { 0 }, "a\tb")
  chk_cols("R21 'vartabstop': a wrapped line has the marks of the rows before its first tab, no more",
    { 0 }, string.rep("word ", 20) .. "\tz " .. string.rep("word ", 20))
  vim.bo[buf].vartabstop = ""
  vim.wo[win].list = true
  -- with a "tab" in 'listchars' a tab is as wide as ever, without one it is ^I: the walk goes on behind it
  -- either way (R42 holds the rows against the drawn screen)
  chk_cols("R22 'list': a tab with the \"tab\" characters of 'listchars': the rows behind it have their marks", { 0, 70, 133 },
    string.rep("word ", 20) .. "\tz " .. string.rep("word ", 20))
  vim.wo[win].listchars = "eol:$"
  chk_cols("R22 'list' with no \"tab\": a tab is ^I, two cells of text", { 0, 70, 138 }, string.rep("word ", 20) .. "\tz " .. string.rep("word ", 20))
  vim.wo[win].listchars = vim.o.listchars
  vim.wo[win].list = false
  -- 'cpoptions' n wraps text into the gutter, which the layout does not count:
  -- the check against Neovim's columns gives the line no marks
  local cpo = vim.o.cpoptions
  vim.o.cpoptions = cpo .. "n"
  chk_cols("R23 a layout Neovim's columns contradict: no marks", {}, string.rep("word ", 60))
  vim.o.cpoptions = cpo
  local brk = vim.o.breakat
  vim.o.breakat = " "
  local dotted = string.rep("a", 70) .. "." .. string.rep("b", 5)
  chk_cols("R24 'breakat' is read: with only a space in it a dot breaks nothing, row 1 is full", { 73 }, dotted)
  vim.o.breakat = brk
  chk_cols("R24 and as it was: the word after the dot moves to row 2", { 0, 71 }, dotted)
  chk_cols("R25 leading blanks are no place to break: a long word after them starts on row 1, which it fills",
    { 73 }, "        " .. string.rep("x", 80))
  chk_cols("R25 a tab after inline text that ran over a row end: the rows go on", { 0, 103 },
    string.rep("a", 60) .. " " .. string.rep("b", 40) .. " cc\tdd", nil, 102, 40)
  chk_cols("R25 a tab behind inline text over the row start: the head comes through the tab's stop after the text", { 1, 41, 101 },
    "\tword " .. string.rep("word ", 30), nil, 0, 90)
  -- a base character and what combines with it is one step of the line, also
  -- where a chunk of the walk ends inside it
  chk_cols("R26 73 letters with a combining accent fill the row", {}, string.rep("e\u{301}", 73))
  chk_cols("R26 72 leave the last cell free", { 0 }, string.rep("e\u{301}", 72))
  local zwj = "\u{1f469}\u{200d}\u{1f4bb}"
  chk_cols("R26 a joined emoji is one double width step: in columns 72 and 73 it fills the row",
    { 71 + #zwj }, string.rep("a", 71) .. zwj .. "b")
  local function last_row_mark(s)
    local c = line_cols(s)
    local rows = vim.api.nvim_win_text_height(win, { start_row = 13, end_row = 13 }).all
    local want = vim.fn.virtcol2col(win, 14, (rows - 1) * W + 1) - 1
    return #c == 1 and c[1] == want, show({ c, rows, want })
  end
  chk("R27 a long line of accented letters over several chunks of the walk: only its last row has a border",
    last_row_mark(string.rep("e\u{301}", 500)))
  chk("R27 and of two byte letters", last_row_mark(string.rep("\u{e9}", 500)))
  -- a chunk of the walk that ends inside a step of three characters: what is left
  -- of its cut last character is no step of its own
  local fresh = function() return { exact = true, memo = rb_fresh_memo() } end
  for _, c in ipairs({ { "\u{915}\u{94d}\u{937}", "a Hindi conjunct", { 0, 168, 336, 504 } },
    { "\u{1112}\u{1161}\u{11ab}", "Hangul jamo", { 0, 150, 290, 430 } } }) do
    local parts = {}
    for i = 1, 37 do parts[i] = c[1] .. " abc" end
    chk_cols("R27 " .. c[2] .. " over a chunk's end, a character at a time: the line keeps its marks", c[3], table.concat(parts, " "), fresh())
  end
  chk_cols("R27 double width characters: 36 and a filler on row 1, 36 after the head fill the next rows, the last ends short",
    { 0, 468 * 3 }, string.rep("\u{4e16}", 500))
  -- a row break looks ahead over the word after it: when that word starts in
  -- the next chunk of the walk, what the walk has yet to read stays as it is
  local chunked = string.rep("\u{4e2d}", 160) .. " " .. string.rep("\u{6587}", 9) .. "abcdefghij"
    .. " tail of the line goes on with plain words so the row is padded " .. string.rep("\u{5b57}", 10)
  chk_cols("R28 a look-ahead over a chunk end, 80 columns: the rows of the characters it passed", { 0, 432, 527, 582 }, chunked)
  vim.o.columns = 100
  chk_cols("R28 and at 100 columns, where the end of the walk disagreed with Neovim", { 0, 414, 536 }, chunked)
  vim.o.columns = 80

  -- a cell of inline text holds text unless it is a blank: a type hint starts
  -- with one, and where a blank lands on a row's last cell the row keeps its border
  local typed = string.rep("a", 72) .. "(1)"
  chk_cols("R34 a hint's own blank in the last cell: row 1 has a border", { 0, 73 }, typed, nil, 72, " -> str")
  chk_cols("R34 the hint's text there: none", { 72 }, typed, nil, 71, " -> str")
  chk_cols("R34 and the blank read across the hint's chunks", { 0, 72 }, typed, nil, 71,
    { { "x", "Comment" }, { " ", "Comment" }, { "-> str", "Comment" } })
  chk_cols("R34 a double-width character of the hint before the blank counts two cells", { 0, 71 }, typed, nil, 70,
    { { "\u{4e16} -> str", "Comment" } })
  chk_cols("R34 a blank inside the hint, on a row 'linebreak' padded before it", { 0, 4, 73 },
    "h = " .. string.rep("a", 68) .. "(1)", nil, 72, " -> str")
  chk_cols("R34 the text after the line's last character: its blank in the last cell, a border, and one on the row it ends in",
    { 0, 72, late = { [2] = 4097 } }, string.rep("a", 72), nil, 72, " x")
  chk_cols("R34 and its text there: none on that row, one on the row it ends in", { 72, late = { 4097 } },
    string.rep("a", 72), nil, 72, "x ")

  -- nowrap: a double-width character that starts in the window's last cell shows
  -- as a filler, as it does at a row end with 'wrap'; other characters of several
  -- cells show their first cell there
  vim.wo[win].wrap = false
  chk_cols("R35 nowrap, a double-width character across the window's edge: the filler has a border",
    { 0 }, string.rep("a", 72) .. "\u{4e16}" .. string.rep("b", 10))
  chk_cols("R35 and one that ends on the last cell: none", {}, string.rep("a", 71) .. "\u{4e16}" .. string.rep("b", 10))
  chk_cols("R35 a string of them: the 73rd cell starts one", { 0 }, string.rep("\u{4e16}", 60))
  chk_cols("R35 scrolled one cell: one ends there", {}, string.rep("\u{4e16}", 60), { left = 1 })
  chk_cols("R35 scrolled two: the filler again", { 0 }, string.rep("\u{4e16}", 60), { left = 2 })
  chk_cols("R35 ^[ in the last cell is text: none", {}, string.rep("a", 72) .. "\27b")
  chk_cols("R35 <200b> in the last cell is text: none", {}, string.rep("a", 72) .. "\u{200b}b")
  chk_cols("R35 a blank with a mark on it in the last cell is text: none", {}, string.rep("a", 72) .. " \u{301}b")
  chk_cols("R35 a blank with the mark on the character after it: a border", { 0 }, string.rep("a", 72) .. " e\u{301}b")
  chk_cols("R35 a hint's own blank at the window's edge: a border", { 0 }, string.rep("a", 80), nil, 72, " -> str")
  chk_cols("R35 a hint's text there: none", {}, string.rep("a", 80), nil, 71, " -> str")
  chk_cols("R35 the blank of the text after the line's end: a border", { 0 }, string.rep("a", 72), nil, 72, " x")
  vim.wo[win].wrap = true
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- ── a line with text at its end that runs on, drawn on every redraw (B8) ───
section("B8", function()
  local buf, win = open_rb()
  local line = string.rep("a", 60)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line, "z" })
  local hns = vim.api.nvim_create_namespace("cbx_b8")
  vim.api.nvim_buf_set_extmark(buf, hns, 0, #line, { virt_text = { { string.rep("H", 30), "Comment" } }, virt_text_pos = "inline" })
  vim.cmd("redraw!")
  local ctx = Render._rborder_ctx(win, buf, 0, 1)
  local function walked()
    ctx.memo.cols = {}   -- the line is walked each time, not taken from the last one
    Render._rborder_cols(win, buf, 0, ctx)
  end
  local here, here_line = budget_us("B8 current window", walked, 100)
  vim.cmd("rightbelow new")
  local there, there_line = budget_us("B8 another window current", walked, 150)
  vim.cmd("close")
  chk("B8 ghost text over a row end, its head asked: at most 100 us, current window (CPU)", PC.ok(here), here_line)
  chk("B8 and with another window current, at most 150 us (CPU)", PC.ok(there), there_line)
end)

-- ── text set while the window is drawn (R44) ──────────────────────────────
-- vim.lsp.inlay_hint sets its marks in its own provider's on_win, and on_win runs provider by provider
-- in the order they were registered, the right border's first: render.lua loads with setup(), the
-- hint module when something first touches it. By the first on_line every on_win has run.
section("R44", function()
  vim.cmd("silent! only")
  vim.o.columns, vim.o.lines = 80, 24
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local nb = Notebook.create(buf, TMPD .. "/r44.ipynb", "sess", { cells = {
    { id = "r44", cell_type = "code", source = "x = 1\nprobe\ny = 2", execution_count = 1, outputs = {} } } })
  J._populate_buffer(nb)
  CellMode.attach(buf, J)
  local win = vim.api.nvim_get_current_win()
  vim.fn.line("w$", win)
  Render.refresh_sync(nb, win)
  vim.cmd("redraw!")
  local row0 = CellMode.ranges(buf)[1].start + 1
  local hns = vim.api.nvim_create_namespace("cbx_r44")
  local pending
  vim.api.nvim_set_decoration_provider(hns, { on_win = function(_, _, b)
    if b == buf and pending then
      local p = pending
      pending = nil
      vim.api.nvim_buf_set_extmark(b, hns, p[1], p[2], { virt_text_pos = "inline", ephemeral = false, virt_text = { { p[3], "Comment" } } })
    end
  end })
  local function grid()
    local g = {}
    for r = 1, 12 do
      local cells = {}
      for c = 1, 80 do cells[c] = vim.fn.screenstring(r, c) end
      g[r] = table.concat(cells)
    end
    return g
  end
  vim.bo[buf].modifiable = true
  local bad, seen = {}, 0
  for len = 61, 74 do
    for _, hint in ipairs({ " -> None", ": int", " -> tuple[int, int]" }) do
      local t = "v = " .. string.rep("a", len - 5) .. ")"
      vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
      vim.api.nvim_buf_set_lines(buf, row0, row0 + 1, false, { t })
      vim.cmd("redraw!")    -- the line as it was: walked and kept with no hint
      pending = { row0, #t - 1, hint }
      vim.api.nvim__redraw({ buf = buf, valid = true, flush = true })
      local first = grid()
      seen = seen + (pending == nil and 1 or 0)
      vim.cmd("redraw!")
      local again = grid()
      for r = 1, 12 do
        if first[r] ~= again[r] then
          bad[#bad + 1] = ("%d cells, %q, row %d: %s against %s"):format(len, hint, r, first[r], again[r])
          break
        end
      end
    end
  end
  chk("R44 every hint arrived in the redraw that drew it", seen == 42, seen)
  chk("R44 a hint set in a later provider's on_win is in the first paint, source and hint under no border", #bad == 0,
    #bad .. " of 42: " .. table.concat(bad, "; "):sub(1, 400))
end)

-- ── lines with marks are kept, by their text and their marks (R46) ────────
section("R46", function()
  local buf, win = open_rb()
  local line = string.rep("a", 60) .. " " .. string.rep("word ", 40)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line, "z" })
  local ns = vim.api.nvim_create_namespace("cbx_r46")
  local function mark(col, text, over)
    return vim.api.nvim_buf_set_extmark(buf, ns, 0, col, vim.tbl_extend("force",
      { virt_text = { { text, "Comment" } }, virt_text_pos = "inline" }, over or {}))
  end
  local function walks(fn)
    local before = Render._rborder_walks
    fn()
    return Render._rborder_walks - before
  end
  -- what the line comes to from nothing kept
  local function fresh()
    local ctx = rb_ctx(win, buf)
    ctx.memo = vim.tbl_extend("force", ctx.memo, { cols = {} })
    return cols(win, buf, 0, ctx)
  end
  -- the marks of a line asked for the first time, for the second, and from nothing kept: each set of
  -- marks is its own entry, and what is kept is what a walk gives
  local function same(name, set)
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    set()
    vim.cmd("redraw!")
    Render._rborder_forget()
    local a, b
    local n1 = walks(function() a = cols(win, buf, 0, rb_ctx(win, buf)) end)
    local n2 = walks(function() b = cols(win, buf, 0, rb_ctx(win, buf)) end)
    chk(name .. ": walked once, then kept", n1 == 1 and n2 == 0 and vim.deep_equal(a, b), n1 .. " " .. n2 .. " " .. vim.inspect(b))
    return a
  end
  -- the same marks, kept beside the others: asked again with nothing forgotten, each gets its own
  local kinds = {
    { "a hint", function() mark(66, " -> str") end },
    { "the same hint a byte on", function() mark(67, " -> str") end },
    { "a hint of other letters where it meets the row end", function() mark(66, " ->   r") end },
    { "a hint of a higher priority behind a row end", function() mark(70, string.rep("H", 8), { priority = 5000 }) end },
    { "the same at the usual priority", function() mark(70, string.rep("H", 8)) end },
    { "two hints on one byte", function() mark(66, " -> ") mark(66, "str") end },
    { "text at the line's end", function() mark(#line, string.rep("H", 40)) end },
  }
  local function each_kept(kinds_of)
    for _, kind in ipairs(kinds_of) do same("R46 " .. kind[1], kind[2]) end
    Render._rborder_forget()
    for _, kind in ipairs(kinds_of) do
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
      kind[2]()
      vim.cmd("redraw!")
      cols(win, buf, 0, rb_ctx(win, buf))
    end
    local bad = {}
    for _, kind in ipairs(kinds_of) do
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
      kind[2]()
      vim.cmd("redraw!")
      local kept = cols(win, buf, 0, rb_ctx(win, buf))
      if not vim.deep_equal(kept, fresh()) then bad[#bad + 1] = kind[1] .. ": " .. vim.inspect(kept) end
    end
    chk("R46 each set of marks has what a walk gives, with the others kept beside it", #bad == 0, table.concat(bad, "; "))
  end
  each_kept(kinds)
  -- a line whose last row has four cells left: end-of-line text reaches its last cell
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  line = string.rep("word ", 15) .. string.rep("a", W - 5)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line, "z" })
  local function eol_mark(text, priority) mark(0, text, { virt_text_pos = "eol", priority = priority }) end
  each_kept({
    { "end-of-line text, a blank in the last cell", function() eol_mark("    x") end },
    { "end-of-line text, a letter there", function() eol_mark("  xyz") end },
    { "end-of-line text of a higher priority", function() eol_mark("    x", 5000) end },
    { "end-of-line text beside text at the right edge", function()
      eol_mark("    x")
      mark(0, "R", { virt_text_pos = "right_align" })
    end },
  })
  -- marks that end on the same row but differ in what they ask of the row must not read each other's entry
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { string.rep("a", 60), "z" })
  line = string.rep("a", 60)
  local function eol_cols(text)
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    mark(0, text, { virt_text_pos = "eol" })
    vim.cmd("redraw!")
    return cols(win, buf, 0, rb_ctx(win, buf))
  end
  chk("R46 a one row line and end-of-line text: its marks are read every time, and differ by the text",
    vim.deep_equal(eol_cols(string.rep("H", 30)), {}) and eol_cols(string.rep(" ", 30)).late ~= nil and vim.deep_equal(eol_cols("H"), { 0 }))
  -- a first row a smooth scroll moved is not kept with or without marks
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { string.rep("word ", 60), "z" })
  mark(100, " -> str")
  vim.cmd("redraw!")
  local n = walks(function()
    local ctx = rb_ctx(win, buf, { top = 0, skip = W })
    cols(win, buf, 0, ctx)
    cols(win, buf, 0, ctx)
  end)
  chk("R46 a smooth scroll's first row with a hint is walked every time", n == 2, n)
  -- a pass of the warm-up walks no line with marks: the redraw that shows it keeps it
  local ctx = rb_ctx(win, buf)
  ctx.warm = true
  chk("R46 and the warm-up leaves a line with marks to the redraw", walks(function() cols(win, buf, 0, ctx) end) == 0)
  -- a mark the text under it was deleted from stays in the buffer, invalid, and draws nothing
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "gone", "e = 1" })
  vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { end_col = 4, invalidate = true, virt_text = { { string.rep("H", 80), "Comment" } }, virt_text_pos = "inline" })
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
  vim.cmd("redraw!")
  chk("R46 a mark whose text was deleted counts for nothing", vim.deep_equal(cols(win, buf, 0, rb_ctx(win, buf)), { 0 }), vim.inspect(cols(win, buf, 0, rb_ctx(win, buf))))
end)

-- ── lines with marks on a page, on every redraw (B9) ──────────────────────
section("B9", function()
  local buf, win = open_rb()
  local short = "total = compute_the_statistics(frame, 2)"
  local long = string.rep("the quick brown fox jumps ", 8)
  local page = {}
  for i = 1, 60 do page[i] = i % 3 == 0 and long .. i or short .. i end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, page)
  local ns = vim.api.nvim_create_namespace("cbx_b9")
  for row = 0, 59, 2 do
    vim.api.nvim_buf_set_extmark(buf, ns, row, 5, { virt_text = { { ": DataFrame", "Comment" } }, virt_text_pos = "inline" })
  end
  vim.api.nvim_buf_set_extmark(buf, ns, 1, 0, { virt_text = { { "    ", "" }, { "E short", "Comment" } }, virt_text_pos = "eol" })
  vim.cmd("redraw!")
  local ctx = Render._rborder_ctx(win, buf, 0, 59)
  local before = Render._rborder_walks
  Render._rborder_cols(win, buf, 0, ctx)
  Render._rborder_cols(win, buf, 1, ctx)
  chk("B9 a one row line with a hint or end-of-line text is not walked, the first time either", Render._rborder_walks == before)
  Render._rborder_cols(win, buf, 2, ctx)
  local one, one_line = budget_us("B9 a hint", function() Render._rborder_cols(win, buf, 0, ctx) end, 8)
  local eol, eol_line = budget_us("B9 end-of-line text", function() Render._rborder_cols(win, buf, 1, ctx) end, 8)
  local seen, seen_line = budget_us("B9 a wrapped line with a hint, seen", function() Render._rborder_cols(win, buf, 2, ctx) end, 8)
  chk("B9 a one row line with a hint: at most 8 us, no walk (CPU)", PC.ok(one), one_line)
  chk("B9 a one row line with end-of-line text: at most 8 us (CPU)", PC.ok(eol), eol_line)
  chk("B9 a line with a hint that wraps, seen before: at most 8 us (CPU)", PC.ok(seen), seen_line)
  -- a keystroke's p95 is where the collector runs, so what a page leaves behind counts: a one row line
  -- with a hint builds nothing of its marks
  local function bytes_of(row)
    collectgarbage("collect")
    collectgarbage("stop")
    local k0 = collectgarbage("count")
    for _ = 1, 1000 do Render._rborder_cols(win, buf, row, ctx) end
    local per = (collectgarbage("count") - k0) * 1024 / 1000
    collectgarbage("restart")
    return per
  end
  local plain_bytes, hint_bytes = bytes_of(3), bytes_of(0)
  chk(("B9 a one row line with a hint leaves no more behind than one without (%.0f, %.0f bytes)"):format(hint_bytes, plain_bytes),
    hint_bytes <= plain_bytes + 16, hint_bytes)
  -- a whole redraw: the context, the marks read once, every row
  local function redraw_all()
    local c = Render._rborder_ctx(win, buf, 0, 59, true)
    for row = 0, 59 do Render._rborder_cols(win, buf, row, c) end
  end
  redraw_all()
  local all, all_line = budget_us("B9 a page of 60 lines", redraw_all, 400)
  chk("B9 a page of 60 lines, a hint on every second one: at most 400 us (CPU)", PC.ok(all), all_line)
  -- a page of wrapped text never seen, a hint on every line, at the largest window: B3's page with marks.
  -- The best of the rounds, as in B3: a machine under load stalls whole rounds
  vim.o.columns, vim.o.lines = 380, 100
  local words = { "training", "the", "model", "on", "data", "takes", "a", "while", "so", "we", "log", "validation", "loss", "per", "epoch" }
  local lines, seed = {}, 7
  for i = 1, 40 do
    local p, n = {}, 0
    while n < 373 * 2.5 do
      seed = (seed * 75 + 74) % 65537
      local w = words[seed % #words + 1]
      p[#p + 1] = w
      n = n + #w + 1
    end
    lines[i] = table.concat(p, " ")
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  for row = 0, 39 do
    vim.api.nvim_buf_set_extmark(buf, ns, row, 30, { virt_text = { { ": int", "Comment" } }, virt_text_pos = "inline" })
    vim.api.nvim_buf_set_extmark(buf, ns, row, 500, { virt_text = { { " -> None", "Comment" } }, virt_text_pos = "inline" })
  end
  vim.cmd("redraw!")
  local bot = vim.fn.line("w$", win) - 1
  local v9, line9 = budget_ms("B9 a cold page at 380x100 with two hints on every line", function()
    local c = Render._rborder_ctx(win, buf, 0, bot, true)
    c.memo = vim.tbl_extend("force", c.memo, { cols = {} })
    local tok = PC.begin()
    for row = 0, bot do Render._rborder_cols(win, buf, row, c) end
    return PC.finish(tok, 1)
  end, 12, 3)
  chk("B9 a page of wrapped text never seen at 380x100, two hints on every line: at most 3 ms (CPU)", PC.ok(v9), line9)
  vim.o.columns, vim.o.lines = 80, 60
end)

-- ── the marks on the drawn screen (R29 to R33) ─────────────────────────────
-- A smooth scroll starts the line's first shown row where Neovim's own loop
-- lands, so these read what it draws: the same view with the marks and without
-- them. A row keeps its cells, a free last cell (or the filler of a double-width
-- character that moved) holds the border and text keeps its cell.
section("R29", function()
  local buf, win = open_rb()
  vim.wo[win].smoothscroll = true
  local ns = vim.api.nvim_create_namespace("cbx_draw")
  local hns = vim.api.nvim_create_namespace("cbx_draw_hint")
  local on, ctx = false, nil
  local first_cols    -- the list the provider made for line 1 in the last redraw
  vim.api.nvim_set_decoration_provider(ns, {
    on_win = function(_, w, b, top, bot)
      if b ~= buf or not on then return false end
      ctx = Render._rborder_ctx(w, b, top, bot)
    end,
    on_line = function(_, w, b, row)
      local marks = Render._rborder_cols(w, b, row, ctx)
      if row == 0 then first_cols = marks end
      for i, col in ipairs(marks) do
        vim.api.nvim_buf_set_extmark(b, ns, row, col, { ephemeral = true, virt_text = { { "|", "Normal" } },
          virt_text_pos = "right_align", hl_mode = "combine", priority = marks.late and marks.late[i] or 100 })
      end
    end,
  })
  local function screen()
    vim.cmd("redraw!")
    local C, g = vim.o.columns, {}
    for r = 1, vim.api.nvim_win_get_height(win) do
      g[r] = { vim.fn.screenstring(r, C - 1), vim.fn.screenstring(r, C), vim.fn.screenstring(r, 8) .. vim.fn.screenstring(r, 9) }
    end
    return g
  end
  -- what is wrong with `line` when the view is `ce` rows into it; hints as
  -- { byte, cells } pairs, pos and priority for another kind of mark
  local function wrong(line, ce, hints)
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line, "ZZ", "" })
    for _, h in ipairs(hints or {}) do
      vim.api.nvim_buf_set_extmark(buf, hns, 0, h[1], vim.tbl_extend("force", {
        virt_text = { { type(h[2]) == "string" and h[2] or string.rep("H", h[2]), h.hl or "Comment" } }, virt_text_pos = h.pos or "inline",
        priority = h.priority }, h.opts or {}))
    end
    vim.fn.winrestview({ topline = 1, lnum = 1, col = 0, skipcol = 0, topfill = 0 })
    vim.cmd("redraw!")
    for _ = 1, ce do
      vim.cmd("normal! " .. string.char(5))
      vim.cmd("redraw!")
    end
    if ce > 0 and (vim.fn.line("w0") ~= 1 or vim.fn.winsaveview().skipcol == 0) then return { "the view is not inside the line" } end
    on = false
    local off = screen()
    on = true
    local with = screen()
    on = false
    local bad = {}
    -- the rows the walk gives a float: its row index counts from the line's first row, so a view
    -- scrolled into the line starts at the row its skipcol is in (the walk's k)
    local fl = {}
    for j, k in ipairs(first_cols and first_cols.floats or {}) do fl[k] = j end
    local k0 = ce > 0 and math.floor(vim.fn.winsaveview().skipcol / (vim.api.nvim_win_get_width(win) - 7)) or 0
    local seen = {}
    for r = 1, #off do
      local a, b = with[r], off[r]
      if b[3] == "ZZ" then break end
      local k = k0 + r - 1
      seen[k] = true
      if a[1] ~= b[1] then bad[#bad + 1] = "row " .. r .. " has two borders" end
      if fl[k] then
        -- a float draws the border here: a cell with text is not its to take, and no mark is on it too
        if b[2] ~= " " and b[2] ~= ">" then bad[#bad + 1] = "row " .. r .. ": a float is over " .. b[2] end
        if a[2] == "|" then bad[#bad + 1] = "row " .. r .. " has a float and a mark" end
      elseif b[2] == " " or b[2] == ">" then
        if a[2] ~= "|" and b[2] == " " then bad[#bad + 1] = "row " .. r .. " has no border" end
      elseif a[2] ~= b[2] then
        bad[#bad + 1] = "row " .. r .. ": the border covers " .. b[2]
      end
    end
    return bad
  end
  local function chk_views(name, line, upto, hints, from, no_anchor)
    local bad = {}
    for ce = from or 1, upto do
      for _, m in ipairs(wrong(line, ce, hints)) do
        if not (no_anchor and m:find("has no border", 1, true)) then bad[#bad + 1] = ce .. " rows in: " .. m end
      end
    end
    chk(name, #bad == 0, table.concat(bad, "; "))
  end

  -- R29: every row of a line of double-width characters ends in a filler or
  -- fills up, so most first rows start at a character that moved
  local cjk = string.rep("\u{8bad}\u{7ec3}\u{6570}\u{636e}\u{7684}\u{5e73}\u{5747}\u{635f}\u{5931}", 13)
  chk_views("R29 a string of Chinese, 80 columns: the rows after a first row that starts at a moved character", 'msg = "' .. cjk .. '"', 3)
  chk_views("R29 even columns of text: every row a filler", "\u{8bad}" .. cjk, 3)
  chk_views("R29 Chinese with words in it: a first row that starts at a moved character, and plain characters behind it",
    string.rep("\u{7ec3}", 36) .. "\u{6570}, plain words here " .. string.rep("\u{8bad}\u{7ec3} and more ", 30), 3)
  vim.o.columns = 50
  chk_views("R29 and at 50 columns", 'msg = "' .. cjk .. '"', 6)
  vim.o.columns = 80
  -- R30: from a first row that starts at a moved character the rows run one
  -- virtual column short of where Neovim's own measure puts them, and a word's
  -- padding goes by the measure
  chk_views("R30 words behind a run of double-width characters: 80 columns", 'msg = "' .. cjk .. '" and some plain words '
    .. string.rep("that go on past the end of the row ", 8), 7)
  chk_views("R30 a word that only just fits or does not", "\u{8bad}" .. string.rep("\u{7ec3}", 72) .. string.rep(" word", 40), 4)
  vim.o.columns = 62
  chk_views("R30 and at 62 columns", "\u{8bad}" .. string.rep("\u{7ec3}", 72) .. string.rep(" a longer word", 40), 6)
  vim.o.columns = 80

  -- R31: a first row inside a tab is the rest of it, measured from the tab's
  -- start, and what it leaves hidden runs on into the characters behind it
  chk_views("R31 a tab over the row end, a word that does not fit behind it", string.rep("a", 72) .. "\t" .. string.rep("b", 66) .. " tail", 2)
  chk_views("R31 tab separated data", string.rep("2021-11-02\tnan\t0.0001\talpha\t1.2345\tTrue\t", 8), 4)
  chk_views("R31 an indented line: the head moves the tab's stop", "    " .. string.rep("a", 68) .. "\tbb cc " .. string.rep("word ", 30), 3)
  chk_views("R31 and accents behind it", "        " .. string.rep("a", 64) .. "\t\u{e9}\u{e8}\u{ea} " .. string.rep("word ", 30), 3)
  vim.o.columns = 50
  -- with 'linebreak' Neovim's measure always leaves a tab or the break character
  -- behind it long enough to hide what it has to
  vim.wo[win].linebreak = false
  chk_views("R31 'nolinebreak', a tab shorter than the cells to hide: an accent behind it is hidden and takes two cells, so the z's fill the row",
    "    " .. string.rep("a", 71) .. "\t\u{e9}" .. string.rep("z", 38), 2, nil, 2)
  vim.wo[win].linebreak = true
  vim.o.columns = 80
  vim.bo[buf].tabstop = 4
  chk_views("R31 tabstop 4", string.rep("2021-11-02\tnan\t0.0001\talpha\t1.2345\tTrue\t", 8), 4)
  vim.bo[buf].tabstop = 8

  -- R32: the other characters of several cells run over the row end
  chk_views("R32 ^[ across the row start", string.rep("a", 72) .. "\27" .. string.rep("b", 100), 2)
  chk_views("R32 <200b> across the row start", string.rep("a", 71) .. "\u{200b}" .. string.rep("b", 100), 2)

  -- R33: inline text: a first row inside it, its cells hidden one by one or
  -- all of them with the character behind it read first; the text after the
  -- line's last character; tabs behind text that ran over a row end
  chk_views("R33 a first row inside inline text", string.rep("a", 60) .. string.rep("b", 80), 2, { { 60, 30 } })
  vim.o.columns = 50
  chk_views("R33 inline text wholly hidden, a blank behind it", "0.0001 | 2021-11-02 | True | True | 2021-11-02 ", 3,
    { { 8, 75 }, { 22, 3 }, { 13, 1 } })
  -- no character starts in that text's last row, so nothing can anchor a mark
  chk_views("R33 a first row in the text after the line's end: nothing covers it", "                ob.indent = obj.indent + indent_level ", 5,
    { { 28, 40 }, { 54, 100 } }, 5, true)
  vim.bo[buf].tabstop = 4
  chk_views("R33 tabs behind text that ran over a row end", "\t\t\" read functionality here ", 1, { { 0, 75 } })
  vim.bo[buf].tabstop = 8
  chk_views("R33 tabs behind text a smooth scroll hides",
    "    2021-11-02\tnan\tnan\tnan\t0.0001\talpha\t\u{4e2d}\u{6587}\u{5217}\t1.2345\tTrue\tTrue\t2021-11-02\t\u{4e2d}\u{6587}\u{5217}\talpha\tnan\talpha\t0.0001\tbeta_gamma\talpha\tnan\t", 6,
    { { 29, 75 } })
  vim.o.columns = 80
  -- a hint that runs over a row end and ends inside the next row: the character behind it is reached
  -- there, so it carries that row's mark even when 'linebreak' leaves it alone on the row
  chk_views("R33 a hint over a row end, one character behind it and 'linebreak' padding the rest", string.rep("a", 71) .. "x-" .. string.rep("y", 80), 0,
    { { 72, 5 } }, 0)
  chk_views("R33 a hint longer than a row: no row of the line can show the head, it is asked for, and each row has its border",
    string.rep("a", 71) .. "x-" .. string.rep("y", 80), 0, { { 72, 80 } }, 0)
  -- the character behind the hint anchors its own row, no other: a tab there that fills the next row too
  vim.bo[buf].tabstop = 300
  chk_views("R33 a tab behind a hint, over a row of its own: the row after it takes no second mark", string.rep("a", 71) .. "x\t" .. string.rep("y", 80), 0,
    { { 72, 5 } }, 0, true)
  vim.bo[buf].tabstop = 8
  -- a mark only lands behind a hint if it can outrank it: at the highest priority there is none
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { string.rep("a", 71) .. "x-" .. string.rep("y", 80), "ZZ", "" })
  vim.api.nvim_buf_set_extmark(buf, hns, 0, 72, { virt_text = { { "HHHHH", "Comment" } }, virt_text_pos = "inline", priority = 65535 })
  vim.cmd("redraw!")
  local top_rank = cols(win, buf, 0, rb_ctx(win, buf))
  chk("R33 a hint of the highest priority: the row behind it gets no mark, which cannot cover it", not has(top_rank, 72) and top_rank.late == nil, vim.inspect(top_rank))
  vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
  vim.api.nvim_buf_set_extmark(buf, hns, 0, 72, { virt_text = { { "HHHHH", "Comment" } }, virt_text_pos = "inline", priority = 5000 })
  vim.cmd("redraw!")
  local ranked = cols(win, buf, 0, rb_ctx(win, buf))
  chk("R33 a hint of priority 5000: the mark behind it takes 5001", has(ranked, 72) and ranked.late and ranked.late[#ranked - 1] == 5001, vim.inspect(ranked))
  vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
  chk_views("R33 the same, a double-width character behind it at the row's last cell",
    string.rep("a", 71) .. "x\u{4e16}" .. string.rep("y", 80), 0, { { 72, 73 } }, 0)
  chk_views("R33 a hint that ends on the row end leaves the character behind it no mark of its own",
    string.rep("a", 71) .. "x-" .. string.rep("y", 80), 0, { { 72, 1 } }, 0, true)
  vim.o.columns = 41
  chk_views("R33 a line of tabs with a hint over a row end", "\t\t\tdddddddd\t\u{4e16}\u{754c}\tccc\t\t\u{4e16}\u{754c}\t\tk=v;\t\tbb \tx-y\t\t\t\t\u{e9}\t\u{e9}\t1.5\tccc\t\u{4e16} ccc\t\t\u{4e16}\u{754c} \u{4e16} k=v;\t\t",
    0, { { 43, 5 } }, 0)
  vim.o.columns = 80
  -- R34 as drawn: a hint's blank in a row's last cell holds the border, its text
  -- keeps the cell, with the line at the top of the window and after a smooth
  -- scroll that leaves it there
  local typed = string.rep("a", 72) .. "(1)"
  for byte_at = 66, 72 do
    chk_views("R34 as drawn, ' -> str' at byte " .. byte_at, typed, 0, { { byte_at, " -> str" } }, 0)
  end
  chk_views("R34 as drawn, the row 'linebreak' padded before the hint", "h = " .. string.rep("a", 68) .. "(1)", 0, { { 72, " -> str" } }, 0)
  chk_views("R34 as drawn, a smooth scroll into the row after it", "h = " .. string.rep("a", 68) .. "(1) " .. string.rep("word ", 30), 1,
    { { 72, " -> str" } })
  -- R41: text at a line's end that runs over a row end, as ghost text draws it. Its last row has the
  -- border unless the text reaches the last cell. That turns on the head, which no row of the line can
  -- show: a row of cells one too many or too few covers a character or drops the border.
  local function ghost_sweep(name, start, lens, hint_of)
    local bad = {}
    local W = vim.api.nvim_win_get_width(win) - 7
    for _, len in ipairs(lens) do
      local line = start .. string.rep("a", len - vim.fn.strdisplaywidth(start))
      for cells = W - len, 2 * W - len + 3 do
        for _, m in ipairs(wrong(line, 0, { { #line, hint_of(cells) } })) do
          -- only a row that is all inline text, between two others, can go without
          if not m:find("has no border", 1, true) or cells <= 2 * W - len then
            bad[#bad + 1] = len .. " + " .. cells .. ": " .. m
          end
        end
      end
    end
    chk(name, #bad == 0, table.concat(bad, "; "):sub(1, 400))
  end
  local cjk_ghost = function(cells)
    return string.rep("\u{8ba1}", math.floor(cells / 2)) .. (cells % 2 == 1 and "x" or "")
  end
  ghost_sweep("R41 ghost text from a line of no indent: the head is 'showbreak'", "", { 40, 63, 70, 72 }, function(c) return c end)
  ghost_sweep("R41 from an indented line: the head is its indent too", "        ", { 40, 63, 70, 72 }, function(c) return c end)
  ghost_sweep("R41 from a list line: the head is what 'formatlistpat' matches", "    1. ", { 40, 63, 70, 72 }, function(c) return c end)
  ghost_sweep("R41 from a line with a tab indent", "\t", { 40, 63, 70, 72 }, function(c) return c end)
  ghost_sweep("R41 double-width ghost text moves whole over the row end", "", { 40, 63, 70, 72 }, cjk_ghost)
  ghost_sweep("R41 double-width ghost text on an indented line", "        ", { 40, 63, 70, 72 }, cjk_ghost)
  chk_views("R41 double-width text inside a line, a character behind it", string.rep("a", 60) .. ")", 0,
    { { 60, string.rep("\u{8ba1}", 40) } }, 0)
  chk_views("R41 a hint of two row ends in a line of tabs", "\t\ta", 0, { { 3, 100 } }, 0)
  -- the mark over text of the highest priority: none can outrank it, so that row goes without
  do
    local line = string.rep("a", 70)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line, "ZZ", "" })
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
    vim.api.nvim_buf_set_extmark(buf, hns, 0, #line, { priority = 65535, virt_text = { { string.rep("H", 10), "Comment" } }, virt_text_pos = "inline" })
    vim.cmd("redraw!")
    local top_rank = Render._rborder_cols(win, buf, 0, Render._rborder_ctx(win, buf, 0, 2))
    chk("R41 ghost text of the highest priority: no mark on its row, and no priority past the limit", #top_rank == 0 and not top_rank.late,
      vim.inspect(top_rank))
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
  end
  -- asked in the notebook's window, whichever is current: another with its own head does not answer
  do
    local line = string.rep("a", 63)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line, "ZZ", "" })
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
    vim.api.nvim_buf_set_extmark(buf, hns, 0, #line, { virt_text = { { string.rep("H", 82), "Comment" } }, virt_text_pos = "inline" })
    vim.cmd("redraw!")
    local here = Render._rborder_cols(win, buf, 0, Render._rborder_ctx(win, buf, 0, 2))
    vim.cmd("rightbelow new")
    local other = vim.api.nvim_get_current_win()
    vim.wo[other].showbreak = ">>>>"
    local there = Render._rborder_cols(win, buf, 0, Render._rborder_ctx(win, buf, 0, 2))
    chk("R41 the head is asked in the notebook's window, not the current one", vim.deep_equal(here, there) and #here == 0,
      vim.inspect(here) .. " " .. vim.inspect(there))
    chk("R41 and the current window stays current", vim.api.nvim_get_current_win() == other)
    vim.cmd("close")
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
  end

  -- R43: 'breakat' with no printable character (a blank alone). The head is asked with a break character
  -- as filler, so that 'linebreak' pads nothing; with none there is nothing to ask with, and a line with
  -- inline text keeps the head its rows show, as it did before text was asked. Inline text in a list line,
  -- ghost text in a line that no row can show the head of: nothing is covered, and a hint inside a line
  -- keeps its borders.
  do
    local saved = vim.o.breakat
    for _, breakat in ipairs({ " ", " \t" }) do
      vim.o.breakat = breakat
      local label = ("R43 breakat %q"):format(breakat)
      local list_line = "1. " .. string.rep("word ", 40)
      chk_views(label .. ": a hint inside a list line over a row end, every row has its border", list_line, 3, { { 30, 50 } }, 0)
      chk_views(label .. ": and a hint of two row ends in it", list_line, 3, { { 30, 90 } }, 0)
      for _, start in ipairs({ "", "        ", "    1. " }) do
        local line = start .. string.rep("a", 70 - #start)
        for _, cells in ipairs({ 10, 40, 85 }) do
          chk_views((label .. ": ghost text of %d cells at the end of %q: every row of it has its border, mark or float"):format(cells, start), line, 0, { { #line, cells } }, 0)
        end
      end
      -- the same in a list line and with 'breakindent' off and a 'showbreak'
      for _, cells in ipairs({ 40, 85 }) do
        local line = "1. " .. string.rep("a", 67)
        chk_views((label .. ": ghost text of %d cells at the end of a list line"):format(cells), line, 0, { { #line, cells } }, 0)
      end
    end
    vim.o.breakat = saved
  end

  local r42_lines, r42_sets   -- R42's lines and 'listchars' sets, read again by R49c
  -- R42: 'list' turned on by hand: what it draws in the last cell is text. A blank it leaves alone
  -- goes without the border, which covers nothing, so only a covered cell fails here.
  do
    local x = string.rep("x", 72)
    local y = string.rep("y", 70)
    local lines
    lines = { x .. " tail words", x, x .. " ", x .. "  ", "    " .. string.rep("x", 68) .. " ", string.rep(" ", 72) .. "z", x .. "x" .. string.rep("y", 9),
      -- a plain blank in the last cell with words behind it (a border), trailing ones ('trail'), a run of blanks over the cell
      y .. "  tail", y .. "   tail", y .. " ", "  " .. string.rep("y", 69) .. " tail", "  " .. string.rep("y", 70) .. "  ",
      -- a no-break space there, a tab that ends there and one that starts there
      string.rep("y", 72) .. "\u{a0}tail", string.rep("y", 64) .. "\ttail", string.rep("y", 72) .. "\ttail", "\t" .. string.rep("y", 64) .. " tail",
      string.rep("word ", 20) .. "\tz " .. string.rep("word ", 20) }
    r42_lines, r42_sets = lines, { vim.o.listchars, "space:\u{b7}", "trail:-", "eol:$", "lead:.", "multispace:ab", "leadmultispace:cd", "tab:>-,eol:\u{ac},trail:\u{b7}",
      "extends:\u{bb}", "tab:> ,trail:-,nbsp:+", "tab:>\u{b7},lead:.,multispace:+-,space:_", "tab:<->,leadmultispace:abc,trail:=", "tab:> ,multispace: x" }
    for _, wrapped in ipairs({ true, false }) do
      vim.wo[win].wrap = wrapped
      for _, set in ipairs(r42_sets) do
        vim.wo[win].list, vim.wo[win].listchars = true, set
        for i, line in ipairs(lines) do
          chk_views(("R42 'listchars' %s, %s, line %d"):format(set, wrapped and "wrap" or "nowrap", i), line, 0, nil, 0)
        end
      end
    end
    vim.wo[win].wrap, vim.wo[win].list = true, false
    vim.wo[win].listchars = vim.o.listchars
    -- 'list' draws nothing of this: a hint's blank on the window's edge keeps the border with nowrap
    vim.wo[win].wrap = false
    chk_views("R42 nowrap and no 'list': a hint that ends in a blank on the last cell keeps the border", string.rep("x", 60), 0,
      { { 60, string.rep("H", 12) .. " " } }, 0)
    vim.wo[win].wrap = true
  end

  -- R45: end-of-line text starts a cell past the line's end and is drawn over a mark of a lower priority,
  -- at any priority where it is the later: the blanks it starts with (vim.diagnostic's 'spacing') would
  -- leave a row with nothing in its last cell. There the border goes above it; a letter keeps its cell.
  do
    local W = 73
    local diag = "    \u{25a0} short message"
    local function eol(text, over) return vim.tbl_extend("force", { 0, text, pos = "eol" }, over or {}) end
    -- the line that ends `free` cells from its row's end, each of the sets of marks made of it
    local function eol_sweep(name, make, upto, no_anchor)
      local bad = {}
      for free = 0, 26 do
        local line, marks = make(free)
        for ce = upto or 0, upto or 0 do
          for _, m in ipairs(wrong(line, ce, marks)) do
            if not (no_anchor and m:find("has no border", 1, true)) then bad[#bad + 1] = free .. " free, " .. ce .. " rows in: " .. m end
          end
        end
      end
      chk(name, #bad == 0, table.concat(bad, "; "):sub(1, 400))
    end
    local function plain(free) return string.rep("a", W - free) end
    eol_sweep("R45 a diagnostic's text on a line of one row", function(f) return plain(f), { eol(diag) } end)
    eol_sweep("R45 on the last row of a line that wraps", function(f) return string.rep("word ", 15) .. string.rep("a", W - 1 - f), { eol(diag) } end)
    eol_sweep("R45 on the third row, an indented line", function(f)
      return "    " .. string.rep("word ", 28) .. string.rep("b", W - 1 - 4 - f), { eol(diag) }
    end)
    eol_sweep("R45 with a hint inside the line", function(f) return plain(f + 7), { { 10, " -> str" }, eol(diag) } end)
    eol_sweep("R45 with a hint at the line's end", function(f) return plain(f + 7), { { W - f - 7, " -> str" }, eol(diag) } end)
    eol_sweep("R45 behind a hint that runs onto the line's last row", function(f)
      local l = string.rep("a", 70)
      return l, { { 70, W - 70 + W - 1 - f - 1 }, eol(diag) }
    end)
    eol_sweep("R45 a line the row walk misreads: the walk again, a character at a time, reads the text too", function(f)
      return "abc \u{ad}\u{301} " .. string.rep("the model takes data ", 12) .. string.rep("a", f), { eol(diag) }
    end)
    eol_sweep("R45 a hint inside what Neovim steps over at once is not drawn, and takes no cells from the row", function(f)
      local start = "\u{915}\u{94d}\u{937}"
      return start .. string.rep("a", W - f - vim.fn.strdisplaywidth(start)), { { 3, "HHHHH" }, eol(diag) }
    end)
    eol_sweep("R45 a line of double-width characters", function(f)
      return string.rep("\u{8ba1}", math.floor((W - f) / 2)) .. ((W - f) % 2 == 1 and "x" or ""), { eol(diag) }
    end)
    eol_sweep("R45 a line with a tab", function(f) return "\t" .. string.rep("a", W - f - 8), { eol(diag) } end)
    eol_sweep("R45 a line that ends in a blank", function(f) return string.rep("a", W - f - 1) .. " ", { eol(diag) } end)
    vim.bo[buf].vartabstop = "8"
    eol_sweep("R45 a line with a tab and 'vartabstop'", function(f) return "\t" .. string.rep("a", W - f - 8), { eol(diag) } end)
    vim.bo[buf].vartabstop = ""
    eol_sweep("R45 text of several chunks' worth of blanks and letters", function(f) return plain(f), { eol("  x y  z   w  ") } end)
    eol_sweep("R45 double-width text: one that does not fit the last cell leaves a blank", function(f)
      return plain(f), { eol("  \u{8ba1}\u{7b97}\u{8bad} \u{7ec3}\u{6570}\u{636e}\u{7684}\u{5e73}\u{5747}") }
    end)
    eol_sweep("R45 the same a cell on", function(f)
      return plain(f), { eol("   \u{8ba1}\u{7b97}\u{8bad} \u{7ec3}\u{6570}\u{636e}\u{7684}\u{5e73}\u{5747}") }
    end)
    eol_sweep("R45 two texts: the second starts a cell past the first", function(f) return plain(f), { eol("  abc"), eol("  de") } end)
    eol_sweep("R45 two texts, the later priority first on the line", function(f)
      return plain(f), { eol("  abc", { priority = 5000 }), eol(" d e", { priority = 200 }) }
    end)
    eol_sweep("R45 two texts on different bytes", function(f)
      return plain(f), { eol("  abc"), { 2, "  de", pos = "eol" } }
    end)
    eol_sweep("R45 text of a priority under the border's: its letter keeps the cell", function(f) return plain(f), { eol(diag, { priority = 50 }) } end)
    eol_sweep("R45 text of the border's priority", function(f) return plain(f), { eol(diag, { priority = 100 }) } end)
    eol_sweep("R45 text of the highest priority: nothing is covered, and no priority past the limit", function(f)
      return plain(f), { eol(diag, { priority = 65535 }) }
    end, 0, true)
    vim.wo[win].wrap = false
    eol_sweep("R45 nowrap", function(f) return plain(f), { eol(diag) } end)
    eol_sweep("R45 nowrap with a hint at the line's end", function(f) return plain(f + 3), { { W - f - 3, " ->" }, eol(diag) } end)
    eol_sweep("R45 nowrap, a line with a tab", function(f) return "\t" .. string.rep("a", W - f - 8), { eol(diag) } end)
    eol_sweep("R45 nowrap, a hint at the end of a line of double-width characters", function(f)
      local l = string.rep("\u{8ba1}", math.floor((W - f - 3) / 2)) .. ((W - f - 3) % 2 == 1 and "x" or "")
      return l, { { #l, " ->" }, eol(diag) }
    end)
    -- nowrap, scrolled: the line's end moved left, and a line that ends left of the window starts its
    -- text in the window's second cell
    local scrolled = {}
    for _, view in ipairs({ { 30, { 0, 10, 30, 31, 60, 90, 100 } }, { 100, { 80, 99, 100, 101, 130 } } }) do
      local left = view[1]
      for _, len in ipairs(view[2]) do
        for letters = 30, 76, 2 do
          local text = string.rep("H", letters) .. "   "
          vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, { string.rep("a", len), string.rep("z", 300) })
          vim.api.nvim_buf_set_extmark(buf, hns, 0, 0, { virt_text = { { text, "Comment" } }, virt_text_pos = "eol" })
          vim.fn.winrestview({ topline = 1, lnum = 2, col = left + 10, leftcol = left, skipcol = 0, topfill = 0 })
          on = false
          local off = screen()
          on = true
          local with = screen()
          on = false
          local tag = left .. "/" .. len .. "/" .. letters
          if vim.fn.winsaveview().leftcol ~= left then scrolled[#scrolled + 1] = tag .. ": the view moved" end
          if off[1][2] ~= " " and with[1][2] ~= off[1][2] then
            scrolled[#scrolled + 1] = tag .. ": covers " .. off[1][2]
          elseif off[1][2] == " " and with[1][2] ~= "|" then
            scrolled[#scrolled + 1] = tag .. ": no border"
          end
        end
      end
    end
    chk("R45 nowrap, a window scrolled sideways", #scrolled == 0, table.concat(scrolled, "; "):sub(1, 300))
    vim.wo[win].wrap = true
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
    -- 'list' puts its end of line in the cell before the text: where the text goes does not change
    vim.wo[win].list, vim.wo[win].listchars = true, "eol:$"
    eol_sweep("R45 'list' with an end of line character", function(f) return plain(f), { eol(diag) } end, 0)
    eol_sweep("R45 'list', on the last row of a line that wraps", function(f) return string.rep("word ", 15) .. string.rep("a", W - 1 - f), { eol(diag) } end, 0)
    vim.wo[win].wrap = false
    eol_sweep("R45 and with nowrap", function(f) return plain(f), { eol(diag) } end, 0)
    vim.wo[win].wrap, vim.wo[win].list = true, false
    vim.wo[win].listchars = vim.o.listchars
    -- text after a smooth scroll: the line's last row, one row in
    eol_sweep("R45 a smooth scroll into the line", function(f) return string.rep("word ", 15) .. string.rep("a", W - 1 - f), { eol(diag) } end, 1)
    -- text whose cells Neovim counts by where they land: a row without a border, nothing covered
    eol_sweep("R45 a tab in the text: every row has its border or a float", function(f) return plain(f), { eol("  a\tb  c") } end, 0)
    eol_sweep("R45 a tab in the text under the border's priority", function(f)
      return plain(f), { eol("  a\tb  c", { priority = 50 }) }
    end, 0)
    -- text at the row's right edge: raising the border over the end-of-line text would put it over that
    eol_sweep("R45 beside eol_right_align text", function(f)
      return plain(f), { eol(diag), { 0, "RIGHT", pos = "eol_right_align" } }
    end, 0)
    eol_sweep("R45 beside overlay text over the last cell", function(f)
      return plain(f + 1), { eol(diag), { W - f - 2, string.rep("X", f + 3), pos = "overlay", priority = 5000 } }
    end, 0)
    -- what the list says, on the line's one row
    local function eol_cols(line, marks)
      vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line, "ZZ", "" })
      for _, m in ipairs(marks) do
        vim.api.nvim_buf_set_extmark(buf, hns, 0, m[1], { virt_text = { { m[2], "Comment" } }, virt_text_pos = m.pos, priority = m.priority })
      end
      vim.cmd("redraw!")
      return cols(win, buf, 0, Render._rborder_ctx(win, buf, 0, 2))
    end
    chk("R45 a blank in the last cell: the mark goes above the text", vim.deep_equal(eol_cols(string.rep("a", 70), { eol(diag) }), { 0, late = { 4097 } }),
      vim.inspect(eol_cols(string.rep("a", 70), { eol(diag) })))
    chk("R45 a letter there: no mark", vim.deep_equal(eol_cols(string.rep("a", 67), { eol(diag) }), {}), vim.inspect(eol_cols(string.rep("a", 67), { eol(diag) })))
    chk("R45 past its end: the mark as ever", vim.deep_equal(eol_cols(string.rep("a", 20), { eol(diag) }), { 0 }), vim.inspect(eol_cols(string.rep("a", 20), { eol(diag) })))
    chk("R45 one free cell: the text does not show", vim.deep_equal(eol_cols(string.rep("a", 72), { eol(diag) }), { 0 }), vim.inspect(eol_cols(string.rep("a", 72), { eol(diag) })))
    chk("R45 text of the highest priority: no mark can outrank it, so its blank in the last cell gets a float, no mark",
      vim.deep_equal(eol_cols(string.rep("a", 70), { eol(diag, { priority = 65535 }) }), { floats = { 0 }, float_hl = { "Comment" }, float_bare = { true } }),
      vim.inspect(eol_cols(string.rep("a", 70), { eol(diag, { priority = 65535 }) })))
    -- a hint at the line's end outranks the text: the mark has to stay above the hint to be reached on its row
    do
      local line = string.rep("a", 70)
      local list = eol_cols(line, { { 70, string.rep("H", 70), priority = 5000, pos = "inline" }, eol(diag) })
      chk("R45 with a hint of a higher priority on the line's end, over a row end: the mark outranks both",
        list.late and list.late[#list] == 5001, vim.inspect(list))
      eol_sweep("R45 and as drawn", function(f)
        return line, { { 70, 3 + 73 - 1 - f - 1, priority = 5000 }, eol(diag) }
      end)
      -- no mark can outrank a hint of the highest priority: its row has none, and the row before keeps its own
      local top_rank = eol_cols(string.rep("a", 60), { { 60, string.rep("H", 12) .. " " .. string.rep("H", 12), priority = 65535, pos = "inline" }, eol(string.rep("E", 80)) })
      chk("R45 a hint of the highest priority over a row end: the row before keeps its mark, the end-of-line text holds the last row's cell",
        vim.deep_equal(top_rank, { 0 }), vim.inspect(top_rank))
      -- without end-of-line text that cell is empty and no mark can outrank the hint: a float
      local top_float = eol_cols(string.rep("a", 60), { { 60, string.rep("H", 12) .. " " .. string.rep("H", 12), priority = 65535, pos = "inline" } })
      chk("R45 and with none, the last row's border is a float", vim.deep_equal(top_float, { 0, floats = { 1 } }), vim.inspect(top_float))
    end
    local right = { eol(diag), { 0, "RIGHT", pos = "right_align", priority = 200 } }
    chk("R45 right_align text on the row: a blank of the end-of-line text in the last cell gets a float, no mark joins the stack",
      vim.deep_equal(eol_cols(string.rep("a", 70), right), { floats = { 0 }, float_hl = { "Comment" }, float_bare = { true } }),
      vim.inspect(eol_cols(string.rep("a", 70), right)))
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
  end


  -- ── T7: rows no mark can reach, and the last cell beside other virtual text ───────────────────────
  -- What `wrong` reads is the drawn screen with the border off and on, and the rows the walk gives a
  -- float (`floats`, by row of the line): a row whose last cell is blank has the border (a mark on
  -- screen) or a float, a row with text in it has neither, and no row has both.
  local W7 = 73
  local function walk7(line, marks)
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line, "ZZ", "" })
    for _, m in ipairs(marks or {}) do
      vim.api.nvim_buf_set_extmark(buf, hns, 0, m[1], vim.tbl_extend("force", {
        virt_text = { { type(m[2]) == "string" and m[2] or string.rep("H", m[2]), m.hl or "Comment" } }, virt_text_pos = m.pos or "inline",
        priority = m.priority }, m.opts or {}))
    end
    vim.fn.winrestview({ topline = 1, lnum = 1, col = 0, skipcol = 0, topfill = 0 })
    vim.cmd("redraw!")
    return cols(win, buf, 0, Render._rborder_ctx(win, buf, 0, 2))
  end
  local function floats_of(line, marks) return walk7(line, marks).floats end
  local function sweep7(name, make, ces)
    local bad = {}
    for free = 0, 26 do
      local line, marks = make(free)
      for _, ce in ipairs(ces or { 0 }) do
        for _, m in ipairs(wrong(line, ce, marks)) do bad[#bad + 1] = free .. " free, " .. ce .. " rows in: " .. m end
      end
    end
    chk(name, #bad == 0, table.concat(bad, "; "):sub(1, 400))
  end

  -- R49: rows no byte of the line reaches: a row all of inline text, between two row ends, or of a tab's
  -- cells, whose last cell is blank gets a float over exactly that cell; a letter there, none.
  do
    local line62 = string.rep("a", 62)
    -- rows of the hint after the first take 72 cells (the head is 'showbreak'): cell 82 is the middle row's last cell
    local gap = string.rep("H", 82) .. " " .. "HHH"
    chk("R49 ghost text of 85 cells after a 62 cell line, a blank on the middle row's last cell: a float on row 1",
      vim.deep_equal(floats_of(line62, { { #line62, gap } }), { 1 }), vim.inspect(walk7(line62, { { #line62, gap } })))
    local letter = string.rep("H", 85)
    chk("R49 and a letter there: no float", floats_of(line62, { { #line62, letter } }) == nil, vim.inspect(walk7(line62, { { #line62, letter } })))
    chk("R49 the hint's own highlight is the float's", vim.deep_equal(walk7(line62, { { #line62, gap, hl = "Special" } }).float_hl, { "Special" }),
      vim.inspect(walk7(line62, { { #line62, gap, hl = "Special" } })))
    chk_views("R49 as drawn: that blank", line62, 0, { { #line62, gap } }, 0)
    chk_views("R49 as drawn: that letter", line62, 0, { { #line62, letter } }, 0)
    chk_views("R49 as drawn: a smooth scroll into the line", line62 .. string.rep(" word", 20), 1, { { #line62, gap } }, 1)
    for _, blank_at in ipairs({ 11, 40, 82, 83 }) do
      local hint = string.rep("H", blank_at) .. " " .. string.rep("H", 85 - blank_at - 1)
      chk_views("R49 as drawn: ghost text of 85 cells with a blank at cell " .. blank_at, line62, 0, { { #line62, hint } }, 0)
    end
    -- a line of tabs: 7 tabs and a tag at 55 cells wide, 6 at 43, tabs of 8
    for _, case in ipairs({ { 62, 7 }, { 50, 6 } }) do
      vim.o.columns = case[1]
      local tabs = string.rep("\t", case[2]) .. "*tag*"
      local fl = floats_of(tabs, nil)
      chk(("R49 %d tabs and a tag at %d cells wide: a row of tab cells gets a float"):format(case[2], case[1] - 7), fl ~= nil and #fl >= 1, vim.inspect(walk7(tabs)))
      chk_views(("R49 as drawn: %d tabs and a tag at %d columns"):format(case[2], case[1]), tabs, 3, nil, 0)
    end
    vim.o.columns = 80
    -- a 70 cell line with a hint of 10 cells that runs onto a row of its own, and one of the highest priority
    local line70 = string.rep("a", 70)
    chk_views("R49 as drawn: a hint of 10 cells at the end of a 70 cell line", line70, 0, { { #line70, 10 } }, 0)
    chk_views("R49 as drawn: a hint of 80 cells in it", line70, 0, { { #line70, 80 } }, 0)
    chk_views("R49 as drawn: the same at priority 65535", line70, 0, { { #line70, 10, priority = 65535 } }, 0)
    local top = walk7(line70, { { #line70, "HHHHHHHHHH ", priority = 65535 } })
    chk("R49 a hint of the highest priority ending in a blank in the last cell: a float", top.floats ~= nil, vim.inspect(top))
    -- rows between two row ends of inline text inside a line
    chk_views("R49 as drawn: a hint of 200 cells inside a 40 cell line", string.rep("a", 40), 0, { { 20, 200 } }, 0)
    chk_views("R49 as drawn: two hints of 100 cells in a line", string.rep("a", 40) .. string.rep(" word", 20), 0, { { 20, 100 }, { 60, 100 } }, 0)
    chk_views("R49 as drawn: a hint ending in a blank on a row end", string.rep("a", 40), 0, { { 20, string.rep("H", 150) .. " " .. string.rep("H", 10) } }, 0)
    -- R37 as walks: the row walk and the exact one give the same floats (the lists are compared whole)
    local sets = { { line62, { { #line62, gap } } }, { string.rep("\t", 7) .. "*tag*", {}, 62 }, { line70, { { #line70, 80 } }, 80, true } }
    local bad = {}
    for _, set in ipairs(sets) do
      vim.o.columns = set[3] or 80
      walk7(set[1], set[2])
      local lane = cols_rows(win, buf, 0, rb_ctx(win, buf, { memo = rb_fresh_memo() }))
      local exact = cols_rows(win, buf, 0, rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() }))
      if not vim.deep_equal(lane, exact) then bad[#bad + 1] = vim.inspect(lane) .. " against " .. vim.inspect(exact) end
      -- the lists hold floats where the line needs them (the 70 cell line's last row has a mark)
      if not set[4] and lane.floats == nil then bad[#bad + 1] = "no floats in " .. vim.inspect(lane) end
    end
    vim.o.columns = 80
    chk("R37 a row at a time and a character at a time give the same floats", #bad == 0, table.concat(bad, "; "))
  end

  -- R50: the last cell beside other virtual text: right_align, eol_right_align, overlay and win_col text
  -- of other plugins, with the end-of-line text. A letter of theirs in the cell keeps it; a blank of theirs
  -- or of the line's gets the border, by a float where a mark beside theirs would join their stack.
  do
    local line70 = string.rep("a", 70)
    local ra = function(text, over) return vim.tbl_extend("force", { 0, text, pos = "right_align" }, over or {}) end
    local eol = function(text, over) return vim.tbl_extend("force", { 0, text, pos = "eol" }, over or {}) end
    chk("R50 a right_align text ending in a letter: no border, nothing", vim.deep_equal(walk7(line70, { ra("abc") }), {}), vim.inspect(walk7(line70, { ra("abc") })))
    chk("R50 a right_align text ending in a blank: a float", vim.deep_equal(floats_of(line70, { ra("ab ") }), { 0 }), vim.inspect(walk7(line70, { ra("ab ") })))
    chk("R50 right_align texts at priorities 10 and 20: the lower one holds the edge, a letter there",
      vim.deep_equal(walk7(line70, { ra("A ", { priority = 20 }), ra("BB", { priority = 10 }) }), {}))
    chk("R50 and a blank there", vim.deep_equal(floats_of(line70, { ra("AA", { priority = 20 }), ra("B ", { priority = 10 }) }), { 0 }))
    -- an end-of-line text whose blank is in the last cell, with an overlay at column 4
    local ov = { 4, "......", pos = "overlay", priority = 1 }
    chk("R50 end-of-line text with a blank in the last cell and an overlay on the row: a float",
      vim.deep_equal(floats_of(string.rep("a", 68), { eol(" xx "), ov }), { 0 }), vim.inspect(walk7(string.rep("a", 68), { eol(" xx "), ov })))
    chk("R50 the same with a letter there: none", vim.deep_equal(walk7(string.rep("a", 68), { eol(" xxx"), ov }), {}))
    chk("R50 the overlay alone leaves the mark as ever", vim.deep_equal(walk7(line70, { ov }), { 0 }), vim.inspect(walk7(line70, { ov })))
    chk("R50 eol_right_align text that fits after the line, ending in a letter: nothing",
      vim.deep_equal(walk7(string.rep("a", 30), { { 0, "end", pos = "eol_right_align" } }), {}))
    chk("R50 ending in a blank: a float", vim.deep_equal(floats_of(string.rep("a", 30), { { 0, "en ", pos = "eol_right_align" } }), { 0 }))
    -- text drawn with hl_mode "replace" (the default) has its colors over the window's and not the cursor line's: its
    -- float is marked bare; with "combine" it is not, and the two lines are two memo entries
    local rep_c = walk7(line70, { ra("ab ") })
    local comb_c = walk7(line70, { ra("ab ", { opts = { hl_mode = "combine" } }) })
    local eol_c = walk7(string.rep("a", 68), { eol(" xx "), ov })
    local inl_c = walk7(string.rep("a", 71) .. "x-" .. string.rep("y", 67) .. "zzzzz", { { 72, "HHHHH", priority = 65535 } })
    chk("R50b a right_align text of hl_mode replace ending in a blank: its float is bare",
      vim.deep_equal(rep_c.floats, { 0 }) and vim.deep_equal(rep_c.float_bare, { true }), vim.inspect(rep_c))
    chk("R50b the same text with hl_mode combine: a float that is not bare", vim.deep_equal(comb_c.floats, { 0 }) and comb_c.float_bare == nil, vim.inspect(comb_c))
    chk("R50b end-of-line text (replace) beside an overlay: bare", vim.deep_equal(eol_c.float_bare, { true }), vim.inspect(eol_c))
    chk("R50b the row behind an inline hint: not bare", vim.deep_equal(inl_c.floats, { 1 }) and inl_c.float_bare == nil, vim.inspect(inl_c))
    for _, name_marks in ipairs({
      { "right_align texts of two priorities", function(f) return string.rep("a", W7 - f), { ra("one", { priority = 20 }), ra("t o", { priority = 10 }) } end },
      { "a right_align text ending in a blank", function(f) return string.rep("a", W7 - f), { ra("abc ") } end },
      { "a right_align text that repeats", function(f) return string.rep("a", W7 - f), { ra("ab ", { opts = { virt_text_repeat_linebreak = true } }) } end },
      { "eol_right_align text, fitting", function(f) return string.rep("a", W7 - f), { { 0, "end ", pos = "eol_right_align" } } end },
      { "eol_right_align text, cut by the edge", function(f) return string.rep("a", W7 - f), { { 0, "end of the text ", pos = "eol_right_align" } } end },
      { "end-of-line text and eol_right_align text", function(f) return string.rep("a", W7 - f), { eol("  note "), { 0, "end ", pos = "eol_right_align" } } end },
      { "end-of-line text and an overlay", function(f) return string.rep("a", W7 - f), { eol("    \u{25a0} message"), ov } end },
      { "end-of-line text and win_col text", function(f) return string.rep("a", W7 - f), { eol("    \u{25a0} message"), { 0, "w", pos = "eol", opts = { virt_text_win_col = 5 } } } end },
      { "win_col text on the last cells", function(f) return string.rep("a", W7 - f), { { 0, "xy ", pos = "eol", opts = { virt_text_win_col = W7 - 3 } } } end },
      { "an overlay over the last cells", function(f) return string.rep("a", W7 - f), { { math.max(W7 - f - 2, 0), "xy ", pos = "overlay" } } end },
      { "a diagnostic beside indent guides", function(f)
        return "        " .. string.rep("a", W7 - 8 - f), { eol("    \u{25a0} message"),
          { 0, "\u{2502}", pos = "overlay", priority = 1, opts = { virt_text_win_col = 0, virt_text_repeat_linebreak = true } },
          { 0, "\u{2502}", pos = "overlay", priority = 1, opts = { virt_text_win_col = 4, virt_text_repeat_linebreak = true } } } end },
    }) do
      sweep7("R50 as drawn: " .. name_marks[1], name_marks[2])
    end
  end

  -- R48: a tab in end-of-line text runs to the next multiple of 'tabstop' of the row's own column, the row's head
  -- included: its cells are known, and a blank of it in the last cell has the border, a letter keeps the cell.
  do
    local function tabtext(text, over) return vim.tbl_extend("force", { 0, text, pos = "eol" }, over or {}) end
    sweep7("R48 end-of-line text ' a<tab>b c' on a line of one row", function(f) return string.rep("a", W7 - f), { tabtext(" a\tb c") } end)
    sweep7("R48 a wrapped row with a head", function(f) return string.rep("word ", 15) .. string.rep("a", W7 - 1 - f), { tabtext(" a\tb c") } end)
    sweep7("R48 an indented wrapped row", function(f) return "    " .. string.rep("word ", 28) .. string.rep("b", W7 - 1 - 4 - f), { tabtext(" a\tb\tc d") } end)
    vim.bo[buf].tabstop = 4
    sweep7("R48 at tabstop 4", function(f) return string.rep("a", W7 - f), { tabtext(" a\tb\tc") } end)
    vim.bo[buf].tabstop = 8
    vim.bo[buf].vartabstop = "4,12,3"
    sweep7("R48 with 'vartabstop' 4,12,3", function(f) return string.rep("a", W7 - f), { tabtext(" a\tb\tc d") } end)
    vim.bo[buf].vartabstop = ""
    local at_edge = walk7(string.rep("a", 70), { tabtext(" \tb c") })
    chk("R48 a tab of the text over the last cell is blanks: the border, a mark above the text", at_edge[1] == 0 and at_edge.late ~= nil, vim.inspect(at_edge))
    local letter_edge = walk7(string.rep("a", 62), { tabtext(" a\tb c") })
    chk("R48 the b a tab leads to in the last cell is a letter: none", vim.deep_equal(letter_edge, {}), vim.inspect(letter_edge))
  end

  -- R43b: the head by Neovim's own rule (get_breakindent_win) is the head asked of Neovim, wherever asking works
  chk("R43b the head by the rule can be asked for", type(Render._rborder_head_formula) == "function" and type(Render._rborder_head_asked) == "function")
  if Render._rborder_head_formula and Render._rborder_head_asked then
    local seed7 = 777
    local function rnd7(n)
      seed7 = (seed7 * 1103515245 + 12345) % 2147483648
      return math.floor(seed7 / 65536) % n + 1
    end
    local saved_cols = vim.o.columns
    local bad, checked = {}, 0
    local sbrs = { "", ">>", "\u{21aa} ", " " }
    local opts = { "", "min:2", "shift:2", "shift:-2,min:5", "sbr", "sbr,shift:3", "list:-1", "list:4,min:2", "min:2,list:-1", "column:12", "shift:1,sbr,list:2" }
    local lines7 = { "", "    x", "\tx", "\t\tx", "  \tx", "1. item", "    2) item", "    - item", "        text", "\t3. item", " \t 1. a b" }
    for _ = 1, 300 do
      vim.o.columns = 40 + rnd7(80)
      vim.wo[win].breakindent = rnd7(4) > 1
      vim.wo[win].breakindentopt = opts[rnd7(#opts)]
      vim.wo[win].showbreak = sbrs[rnd7(#sbrs)]
      vim.bo[buf].tabstop = ({ 2, 4, 8 })[rnd7(3)]
      vim.bo[buf].vartabstop = rnd7(8) == 1 and "3,6,9" or ""
      vim.wo[win].list = rnd7(3) == 1
      vim.wo[win].listchars = rnd7(2) == 1 and "tab:> ,trail:-" or "eol:$"
      local t = lines7[rnd7(#lines7)] .. string.rep("w", 30)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { t, "ZZ", "" })
      vim.cmd("redraw!")
      local ctx = Render._rborder_ctx(win, buf, 0, 2)
      local asked = Render._rborder_head_asked(win, t, ctx)
      local formula = Render._rborder_head_formula(win, t, ctx)
      if asked then
        checked = checked + 1
        if asked ~= formula and #bad < 4 then
          bad[#bad + 1] = ("%q W %d bri %s opt %q sbr %q ts %d list %s: asked %s formula %s"):format(t, ctx.W, tostring(vim.wo[win].breakindent), vim.wo[win].breakindentopt,
            vim.wo[win].showbreak, vim.bo[buf].tabstop, tostring(vim.wo[win].list), tostring(asked), tostring(formula))
        end
      end
    end
    vim.o.columns = saved_cols
    vim.wo[win].breakindent, vim.wo[win].breakindentopt, vim.wo[win].showbreak = true, "min:2,list:-1", " "
    vim.bo[buf].tabstop, vim.bo[buf].vartabstop, vim.wo[win].list = 8, "", false
    vim.wo[win].listchars = vim.o.listchars
    chk("R43b the head by the rule is the head asked of Neovim (" .. checked .. " settings)", #bad == 0 and checked > 150, table.concat(bad, "\n"))
  end

  -- R33, a hint of the highest priority (65535): no mark can outrank it, so the row behind it, which holds
  -- the tail of the hint and the one character behind it and no other byte, has no byte a mark can stand on.
  -- Its last cell is blank: a float; a letter of the hint or the line: in neither list.
  do
    local hint = { { 72, "HHHHH", priority = 65535 } }
    -- row 2 is the hint's tail and '-', the word behind it moves on to row 3: blank last cell
    local blank_row = string.rep("a", 71) .. "x-" .. string.rep("y", 67) .. "zzzzz"
    local c1 = walk7(blank_row, hint)
    chk("R33 the row behind a hint of priority 65535 that ends in a blank: a float, and no mark on the byte behind the hint",
      vim.deep_equal(c1.floats, { 1 }) and not has(c1, 72) and c1.late == nil, vim.inspect(c1))
    chk_views("R33 as drawn: the row behind a hint of priority 65535, its last cell blank", blank_row, 0, hint, 0)
    -- the same with a letter in that cell: the hint of 76 cells fills row 2, nothing but its letters
    local full_row = string.rep("a", 71) .. "x-" .. string.rep("y", 20)
    local c2 = walk7(full_row, { { 72, string.rep("H", 76), priority = 65535 } })
    local drawn_cell
    vim.cmd("redraw!")
    drawn_cell = vim.fn.screenstring(2, 80)
    chk("R33 a hint of priority 65535 over a whole row: the row's last cell is a letter, and it is in neither list",
      drawn_cell == "H" and c2.floats == nil and not vim.tbl_contains(c2, 0) and #c2 <= 1, vim.inspect(c2) .. " cell " .. drawn_cell)
    chk_views("R33 as drawn: a hint of priority 65535 over a whole row", full_row, 0, { { 72, string.rep("H", 76), priority = 65535 } }, 0)
    -- one blank inside the hint, on row 2's last cell: a float
    local gap = string.rep("H", 72) .. " " .. string.rep("H", 4)
    local c3 = walk7(full_row, { { 72, gap, priority = 65535 } })
    chk("R33 a hint of priority 65535 with a blank on row 2's last cell: a float on row 1 and its own highlight",
      c3.floats ~= nil and vim.tbl_contains(c3.floats, 1), vim.inspect(c3))
    chk_views("R33 as drawn: that blank", full_row, 0, { { 72, gap, priority = 65535 } }, 0)
  end

  -- R49c: how many rows a line has. Neovim counts a line with a tab it pads past a row end (7 tabs and a tag at
  -- 43 cells wide) one row more than win_line draws, and a float under that line is placed from the rows above it.
  -- The walk's count is what is drawn: `rows` (the line's rows from its first, set only for a line where a tab was
  -- padded across a row end and the walk reached the line's end) and, for the view's top line under a smooth scroll,
  -- `rows_above` (those above the skipcol). A line without `rows` has the rows Neovim counts.
  do
    local saved_cols = vim.o.columns
    -- the rows the screen shows of line 1: those above the ZZ line
    local function drawn()
      vim.cmd("redraw!")
      for r = 1, vim.api.nvim_win_get_height(win) do
        if vim.fn.screenstring(r, 8) .. vim.fn.screenstring(r, 9) == "ZZ" then return r - 1 end
      end
    end
    -- `line` with `marks`, the view `ce` rows into it: { walk, Neovim's count, the screen's, scrolled }
    local function rows_read(line, marks, ce)
      walk7(line, marks)
      for _ = 1, ce do
        vim.cmd("normal! " .. string.char(5))
        vim.cmd("redraw!")
      end
      local skip = vim.fn.winsaveview().skipcol
      if ce > 0 and (vim.fn.line("w0") ~= 1 or skip == 0) then return nil end
      local c = cols_rows(win, buf, 0, Render._rborder_ctx(win, buf, 0, 2))
      local th = vim.api.nvim_win_text_height(win, { start_row = 0, start_vcol = skip, end_row = 0 }).all
      local shown = drawn()
      -- a line taller than the window never shows the ZZ line below it
      if not shown then return nil end
      return { c = c, th = th, shown = shown }
    end
    -- what is wrong with the rows of a line: the walk's `rows` less `rows_above` is the drawn rows, and where it
    -- has none Neovim's count is
    local function rows_wrong(line, marks, ce)
      local r = rows_read(line, marks, ce)
      if not r then return nil end
      local c = r.c
      if c.rows then
        if c.rows - (c.rows_above or 0) ~= r.shown then
          return ("rows %s above %s are %d rows on the screen"):format(tostring(c.rows), tostring(c.rows_above), r.shown)
        end
        if ce == 0 and c.rows_above ~= nil then return "rows_above on a view with no smooth scroll" end
        if ce > 0 and c.rows_above == nil then return "no rows_above under a smooth scroll" end
      elseif r.th ~= r.shown then
        return ("Neovim counts %d rows, the screen has %d, and the walk gives no rows"):format(r.th, r.shown)
      end
    end
    -- the premise: 7 tabs and a tag at 50 columns is a line Neovim counts one row too many
    vim.o.columns = 50
    local drift = rows_read(string.rep("\t", 7) .. "*tag*", nil, 0)
    chk("R49c 7 tabs and a tag at a text width of 43: Neovim counts a row more than the screen has", drift and drift.th == drift.shown + 1, vim.inspect(drift))
    chk("R49c and the walk gives the rows the screen has", drift and drift.c.rows == drift.shown and drift.c.rows_above == nil, vim.inspect(drift))
    -- a sweep of tab lines: every width and number of tabs, behind-the-tab text, and a view one to three rows into the line
    local bad, seen_rows = {}, 0
    for _, columns in ipairs({ 41, 50, 62, 80 }) do
      vim.o.columns = columns
      for n = 1, 12 do
        for _, tail in ipairs({ "*tag*", "tag", " tail words here and there", "\tz" }) do
          for ce = 0, 3 do
            local line = string.rep("\t", n) .. tail
            local m = rows_wrong(line, nil, ce)
            if m then bad[#bad + 1] = ("%d columns, %d tabs, %q, %d rows in: %s"):format(columns, n, tail, ce, m) end
          end
        end
      end
    end
    -- a tab that ends inside a row, with a word behind it that does not fit: 'linebreak' pads the tab to the row end
    -- in Neovim's columns
    local bad_pad = {}
    for _, columns in ipairs({ 41, 50, 62, 80 }) do
      vim.o.columns = columns
      for before = 3, columns - 8, 3 do
        for _, word in ipairs({ string.rep("w", 12), string.rep("w", 30), string.rep("w", 60) .. " tail" }) do
          for ce = 0, 1 do
            local m = rows_wrong(string.rep("a", before) .. "\t" .. word .. " end", nil, ce)
            if m and #bad_pad < 6 then bad_pad[#bad_pad + 1] = ("%d columns, %d a's, tab, %d: %s"):format(columns, before, #word, m) end
          end
        end
      end
    end
    chk("R49c a tab that 'linebreak' pads before a word that does not fit: rows are the screen's, and where there are none Neovim's count is", #bad_pad == 0, table.concat(bad_pad, "; "):sub(1, 600))
    -- the lines of R49 and R42
    vim.o.columns = 80
    chk("R49c tab lines, 41 to 80 columns, 1 to 12 tabs, a view up to three rows in: rows are the screen's, and where there are none Neovim's count is", #bad == 0, table.concat(bad, "; "):sub(1, 600))
    bad = {}
    local line62, line70 = string.rep("a", 62), string.rep("a", 70)
    local gap = string.rep("H", 82) .. " " .. "HHH"
    local sets = {
      { line62, { { #line62, gap } } }, { line62, { { #line62, string.rep("H", 85) } } }, { line62 .. string.rep(" word", 20), { { #line62, gap } } },
      { line70, { { #line70, 10 } } }, { line70, { { #line70, 80 } } }, { line70, { { #line70, 10, priority = 65535 } } },
      { line70, { { #line70, "HHHHHHHHHH ", priority = 65535 } } }, { string.rep("a", 40), { { 20, 200 } } },
      { string.rep("a", 40) .. string.rep(" word", 20), { { 20, 100 }, { 60, 100 } } },
      { string.rep("a", 40), { { 20, string.rep("H", 150) .. " " .. string.rep("H", 10) } } },
      { string.rep("\t", 7) .. "*tag*" }, { string.rep("\t", 6) .. "*tag*" },
      -- end-of-line and other text: diagnostics, right_align, overlay, win_col
      { line70, { { 0, "    \u{25a0} Import or name could not be resolved", pos = "eol" } } },
      { line62 .. string.rep(" word", 20), { { 0, "    \u{25a0} Import could not be resolved in this module at all", pos = "eol" } } },
      { line70, { { 0, "abc", pos = "right_align" } } }, { line62, { { 0, "end of it all here", pos = "eol_right_align" } } },
      { line70, { { 4, "......", pos = "overlay" } } }, { line62 .. string.rep(" word", 20), { { 0, "xy ", pos = "eol", opts = { virt_text_win_col = 70 } } } },
      -- the tab lines of R15 and R16, whose lists carry `rows`
      { string.rep("a", 72) .. "\t" .. string.rep("b", 66) .. " tail" }, { string.rep("a", 143) .. "\t" .. string.rep("b", 66) }, { string.rep("x", 72) .. "\t" },
      { string.rep("c", 73) .. "\t" .. string.rep("d", 66) }, { string.rep("c", 73) .. "\t-" .. string.rep("d", 64) },
    }
    for _, columns in ipairs({ 80, 62, 50 }) do
      vim.o.columns = columns
      for i, set in ipairs(sets) do
        for ce = 0, 2 do
          local m = rows_wrong(set[1], set[2], ce)
          if m then bad[#bad + 1] = ("R49 line %d, %d columns, %d rows in: %s"):format(i, columns, ce, m) end
        end
      end
    end
    vim.o.columns = 80
    local list_bad = {}
    for _, set in ipairs(r42_sets or {}) do
      vim.wo[win].list, vim.wo[win].listchars = true, set
      for i, line in ipairs(r42_lines or {}) do
        local m = rows_wrong(line, nil, 0)
        if m then list_bad[#list_bad + 1] = ("R42 %s line %d: %s"):format(set, i, m) end
      end
    end
    vim.wo[win].list = false
    vim.wo[win].listchars = vim.o.listchars
    chk("R49c the lines of R49 at 80, 62 and 50 columns: rows are the screen's, and where there are none Neovim's count is",
      #bad == 0, table.concat(bad, "; "):sub(1, 600))
    chk("R49c the lines of R42 under every 'listchars' set: the same", #list_bad == 0 and r42_lines ~= nil, table.concat(list_bad, "; "):sub(1, 600))
    vim.o.columns = saved_cols
  end

  -- R43c: a line whose indent reaches the text width. rb_asked_head has no answer (the start does not fit a row), and
  -- with inline text rb_head reads none past the hint: the head is then Neovim's rule (rb_formula_head), the last
  -- fallback of all three ways a head is asked (with hints, exact, and from the memo). Every row's border is on the
  -- drawn screen: a blank last cell has a mark or a float, and text has neither.
  do
    local saved_cols = vim.o.columns
    vim.o.columns = 67
    local line = string.rep(" ", 66) .. "nextchar))"
    local long = " -> dict[str, Any]"
    local cjk = " \u{7136}\u{540e}\u{8fd4}\u{56de}\u{7ed3}\u{679c}\u{7ed9}\u{8c03}\u{7528}\u{8005},\u{6ce8}\u{610f}\u{7f3a}\u{5931}\u{7684}\u{6570}\u{636e}\u{8981}\u{5148}\u{5904}\u{7406}"
    local hints = { { 45, long }, { 76, cjk } }
    chk_views("R43c an indent of 66 at a text width of 60, hints at bytes 45 and 76, a smooth scroll of one row", line, 1, hints, 1)
    chk_views("R43c the same, the view up to three rows in", line, 3, hints, 0)
    chk_views("R43c the same with no hint", line, 3, nil, 0)
    chk_views("R43c an indent of 66 and one hint after it", line, 3, { { 76, " -> str" } }, 0)
    -- a line of nothing but an indent as wide as the text, ghost text after it with blanks in it: the indent leaves
    -- no row to read the head from, and the rows of the ghost text are one cell wide (a head of the text width less
    -- 'breakindentopt' min, and the 'showbreak'), the blank ones need a float
    local gap_hint = "h h h h h h h h h h h h"
    for _, columns in ipairs({ 40, 53, 67, 80 }) do
      vim.o.columns = columns
      local w = columns - 7
      for _, lead in ipairs({ string.rep(" ", w), string.rep(" ", w + 1), string.rep(" ", w - 1) }) do
        chk_views(("R43c a line of %d blanks at a text width of %d, ghost text with blanks in it"):format(#lead, w), lead, 0, { { #lead, gap_hint } }, 0)
      end
      chk_views(("R43c tab indent and ghost text at a text width of %d"):format(w), string.rep("\t", math.ceil(w / 8)), 0, { { math.ceil(w / 8), gap_hint } }, 0)
    end
    vim.o.columns = 67
    -- indents 40 to 80, spaces and tabs, widths 40 to 67 (text widths 33 to 60), 'breakindent' and 'showbreak' on and off
    local saved = { bri = vim.wo[win].breakindent, sbr = vim.wo[win].showbreak }
    local bad, runs = {}, 0
    for _, columns in ipairs({ 40, 47, 53, 60, 67 }) do
      vim.o.columns = columns
      for _, bri in ipairs({ true, false }) do
        for _, sbr in ipairs({ " ", "" }) do
          vim.wo[win].breakindent, vim.wo[win].showbreak = bri, sbr
          for indent = 40, 80 do
            for _, kind in ipairs({ "spaces", "tabs" }) do
              local lead = kind == "spaces" and string.rep(" ", indent) or string.rep("\t", math.ceil(indent / 8))
              for _, hs in ipairs({ false, true, "gap" }) do
                for ce = 0, 1 do
                  runs = runs + 1
                  local text = (hs == "gap" and lead or (lead .. "nextchar)) tail"))
                  local h = hs == true and { { #lead + 3, long }, { #lead + 9, cjk } } or hs == "gap" and { { #lead, gap_hint } } or nil
                  for _, m in ipairs(wrong(text, ce, h)) do
                    -- a line of one row has no view inside it
                    if #bad < 6 and not m:find("the view is not inside the line", 1, true) then
                      bad[#bad + 1] = ("%d columns, breakindent %s, showbreak %q, %d %s%s, %d rows in: %s"):format(
                        columns, tostring(bri), sbr, indent, kind, hs and (" with hints " .. tostring(hs)) or "", ce, m)
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
    vim.wo[win].breakindent, vim.wo[win].showbreak = saved.bri, saved.sbr
    chk(("R43c a sweep of %d views of lines indented 40 to 80 at 33 to 60 text width: every blank last cell has a mark or a float, no text has"):format(runs),
      #bad == 0, table.concat(bad, "; "):sub(1, 700))
    vim.o.columns = saved_cols
  end

  -- R52: a line that holds NULs can spell out another line's text and the name of its marks (the memo's key is the
  -- line's text and then that name), so the key carries the line's length before its text: two lines never share an entry
  do
    local A = string.rep("a", 68)
    local hintA = { { #A, ": int", hl = "Comment" } }
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { A, "ZZ", "" })
    vim.api.nvim_buf_set_extmark(buf, hns, 0, #A, { virt_text = { { ": int", "Comment" } }, virt_text_pos = "inline" })
    vim.cmd("redraw!")
    -- the name Neovim's line A and its mark have in the memo, behind A's text: the key before the fix is A followed by it
    local probe = rb_ctx(win, buf, { memo = rb_fresh_memo() })
    cols(win, buf, 0, probe)
    local sig
    for key in pairs(probe.memo.cols) do
      if key:sub(1, #A) == A and #key > #A then sig = key:sub(#A + 1) end
    end
    if not sig then
      -- the key now carries the length first: the name is what follows the text
      for key in pairs(probe.memo.cols) do
        local at = key:find("\0", 1, true)
        if at and key:sub(at + 1, at + #A) == A then sig = key:sub(at + 1 + #A) end
      end
    end
    chk("R52 the line with a hint has its marks named in its memo key", sig ~= nil and sig:find(": int", 1, true) ~= nil, vim.inspect(sig))
    local B = A .. (sig or "")
    chk("R52 the other line spells out that text, NULs and all", B:find("\0", 1, true) ~= nil and #B > #A)
    local function lines_of(order)
      vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { A, B, "ZZ", "" })
      vim.api.nvim_buf_set_extmark(buf, hns, 0, #A, { virt_text = { { ": int", "Comment" } }, virt_text_pos = "inline" })
      vim.cmd("redraw!")
      local shared = rb_ctx(win, buf, { memo = rb_fresh_memo() })
      local got = {}
      for _, row in ipairs(order) do got[row] = cols(win, buf, row, shared) end
      return got
    end
    local alone = rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() })
    for _, order in ipairs({ { 0, 1 }, { 1, 0 } }) do
      local got = lines_of(order)
      local exact = {}
      for row = 0, 1 do exact[row] = cols(win, buf, row, rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() })) end
      chk(("R52 line A (a hint ': int' at its end) and line B (NULs) walked %s, one memo: each has what its own walk gives"):format(order[1] == 0 and "A then B" or "B then A"),
        vim.deep_equal(got[0], exact[0]) and vim.deep_equal(got[1], exact[1]),
        vim.inspect(got) .. " against " .. vim.inspect(exact))
    end
    chk("R52 the two lines differ in what they have, so a shared entry shows", not vim.deep_equal(cols(win, buf, 0, alone), cols(win, buf, 1, alone)))
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
  end

  -- R53: what the floats' module keeps of the rows the walk counts (`rows`): moved with the lines below an edit,
  -- dropped with a changed line, and left as it was by a redraw made while the statuscolumn has the bare number
  -- width (ctx.transient), whose walks are for another text width
  do
    local BF = require("jupynvim.notebook.rborder_float")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b", "c", "d", "e", "f", "" })
    vim.cmd("redraw!")
    local ctx = { top = 0, bot = 6, skip = 0, topfill = 0, H = 20, width = 80, W = 73 }
    BF._close_all()
    BF.note(win, 3, { rows = 5 }, ctx, "FloatBorder")
    BF.note(win, 4, { rows = 7, rows_above = 2 }, ctx, "FloatBorder")
    local st = BF._state(win)
    chk("R53 a line with `rows` is kept, with `rows_above` when it has one", st ~= nil and st.rows[3] ~= nil and st.rows[3][1] == 5 and st.rows[3][2] == nil
      and st.rows[4] ~= nil and st.rows[4][1] == 7 and st.rows[4][2] == 2, vim.inspect(st and st.rows))
    BF.note(win, 5, {}, ctx, "FloatBorder")
    chk("R53 a line walked without `rows` has none kept", st ~= nil and st.rows[5] == nil)
    -- the entry of a line is kept while the walk gives the same cols (the memo's own entry: the line, its marks and
    -- the layout are as they were), with the difference read for it (rows_drift); other cols make it new, also with
    -- the same rows (a change of the line's inline marks makes a new memo entry, and Neovim's count of the line can
    -- change with it while the drawn rows do not)
    local c3 = { rows = 5 }
    BF.note(win, 3, c3, ctx, "FloatBorder")
    local kept = st.rows[3]
    kept.d = 4
    BF.note(win, 3, c3, ctx, "FloatBorder")
    chk("R53 the entry of a line walked to the same cols is kept, with its difference", st.rows[3] == kept and st.rows[3].d == 4)
    BF.note(win, 3, { rows = 5 }, ctx, "FloatBorder")
    chk("R53 and made new for other cols with the same rows", st.rows[3] ~= kept and st.rows[3][1] == 5 and st.rows[3].d == nil)
    BF.note(win, 3, { rows = 6 }, ctx, "FloatBorder")
    chk("R53 and for other rows", st.rows[3][1] == 6 and st.rows[3].d == nil)
    BF.note(win, 3, { rows = 5 }, ctx, "FloatBorder")
    -- two lines in at row 1: the entries of the lines below move down by two
    vim.api.nvim_buf_set_lines(buf, 1, 1, false, { "x", "y" })
    chk("R53 lines inserted above move the rows of the lines below with them", st.rows[5] ~= nil and st.rows[5][1] == 5 and st.rows[6] ~= nil and st.rows[6][1] == 7
      and st.rows[3] == nil and st.rows[4] == nil, vim.inspect(st.rows))
    -- a change of the line itself drops its entry, a line above it keeps its own
    vim.api.nvim_buf_set_lines(buf, 5, 6, false, { "C" })
    chk("R53 a changed line loses its entry, the others keep theirs", st.rows[5] == nil and st.rows[6] ~= nil and st.rows[6][1] == 7, vim.inspect(st.rows))
    -- a redraw of the window takes the line's new count in, and one with no `rows` clears it
    BF.begin(win, ctx)
    BF.note(win, 6, { rows = 9 }, ctx, "FloatBorder")
    chk("R53 a redraw takes a line's new count in", st.rows[6] ~= nil and st.rows[6][1] == 9, vim.inspect(st.rows))
    BF.note(win, 6, {}, ctx, "FloatBorder")
    chk("R53 and clears a line that has none now", st.rows[6] == nil, vim.inspect(st.rows))
    BF.finish()
    BF._close_all()
    -- a window is active when it has floats or lines that need them: render.lua asks for another redraw of it after
    -- one made while the statuscolumn width was the bare number width, which placed them from the API's stale counts
    chk("R53 a window with no float and no line that needs one is not active", BF.active(win) == false)
    BF.begin(win, ctx)
    BF.note(win, 1, { floats = { 1 }, float_hl = { "Comment" } }, ctx, "FloatBorder")
    chk("R53 a window with a line that needs a float is active", BF.active(win) == true)
    BF.finish()
    vim.wait(500, function() return BF._windows() > 0 end, 5)
    chk("R53 and the redraw makes its float", BF._windows() >= 1, BF._windows())
    BF._close_all()
    chk("R53 a window whose floats are closed is not active", BF.active(win) == false)
    -- a redraw places the floats of a window only when it has a line that needs one or a float shown to hide: a
    -- window with lines whose rows are kept and nothing else costs no placing
    local p0 = BF._places
    BF.begin(win, ctx)
    BF.note(win, 3, { rows = 5 }, ctx, "FloatBorder")
    BF.finish()
    chk("R53 a redraw of a window with kept rows, no float line and no float shown places nothing", BF._places == p0, BF._places - p0)
    BF.begin(win, ctx)
    BF.note(win, 1, { floats = { 1 }, float_hl = { "Comment" } }, ctx, "FloatBorder")
    BF.finish()
    vim.wait(500, function() return BF._windows() > 0 end, 5)
    vim.cmd("redraw!")
    BF.begin(win, ctx)
    BF.note(win, 1, { floats = { 1 }, float_hl = { "Comment" } }, ctx, "FloatBorder")
    BF.finish()
    local shown = 0
    for _, f in ipairs(BF._state(win).pool) do if f.shown then shown = shown + 1 end end
    chk("R53 a window with a float line is placed: its float is shown", shown == 1, shown)
    local p1 = BF._places
    BF.begin(win, ctx)
    BF.note(win, 1, {}, ctx, "FloatBorder")
    BF.finish()
    shown = 0
    for _, f in ipairs(BF._state(win).pool) do if f.shown then shown = shown + 1 end end
    chk("R53 and placed once more when the line needs it no more: the float is hidden", BF._places == p1 + 1 and shown == 0, (BF._places - p1) .. " " .. shown)
    BF.begin(win, ctx)
    BF.finish()
    chk("R53 and then not at all", BF._places == p1 + 1, BF._places - p1)
    BF._close_all()
  end

  -- R53c: the windows a redraw asks to have drawn again: those that left a line for it or have floats placed while the
  -- statuscolumn width was the bare number width; a redraw asked for that was transient too is not asked for again
  do
    local ask = Render._rborder_repaint_wins
    local function wins(l) local t = l and vim.list_extend({}, l) or {} table.sort(t) return table.concat(t, ",") end
    chk("R53c a window with a line left for the redraw is asked for", wins(ask({ [9001] = { repaint = true } })) == "9001")
    chk("R53c and not again when the redraw it asked for was transient too", ask({ [9001] = { repaint = true } }) == nil)
    chk("R53c but again after that", wins(ask({ [9001] = { repaint = true } })) == "9001")
    ask({ [9001] = {} })
    chk("R53c a redraw that needs nothing clears it", wins(ask({ [9001] = { repaint = true } })) == "9001")
    ask({ [9001] = {} })
    chk("R53c a transient redraw of a window with no float asks for nothing", ask({ [9002] = { transient = true } }) == nil)
    local BF = require("jupynvim.notebook.rborder_float")
    local w2 = vim.api.nvim_get_current_win()
    BF._close_all()
    BF.note(w2, 1, { floats = { 1 }, float_hl = { "Comment" } }, { top = 0, bot = 6, skip = 0, topfill = 0, H = 20, width = 80, W = 73 }, "FloatBorder")
    chk("R53c a transient redraw of a window with floats asks for the window", wins(ask({ [w2] = { transient = true } })) == tostring(w2))
    chk("R53c and a real one asks for nothing", ask({ [w2] = {} }) == nil)
    BF._close_all()
    -- a window asked for and closed before its next redraw leaves nothing behind
    vim.cmd("split")
    local w3 = vim.api.nvim_get_current_win()
    ask({ [w3] = { repaint = true } })
    local had = Render._rborder_repainted[w3]
    vim.api.nvim_win_close(w3, true)
    ask({})
    chk("R53c a window asked for and closed is dropped by the next redraw", had == true and Render._rborder_repainted[w3] == nil, tostring(had))
  end

  -- R53d: through the provider's callbacks, as a redraw calls them: while the statuscolumn width is the bare number width
  -- a wrapped line the memo has not seen gets no mark, and the window is asked to be drawn again when the redraw ends
  do
    vim.cmd("silent! only")
    local nbuf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(nbuf)
    local nb = Notebook.create(nbuf, TMPD .. "/transient.ipynb", "sess", { cells = {
      { id = "t1", cell_type = "code", source = string.rep("word ", 60), execution_count = 1, outputs = {} } } })
    J._populate_buffer(nb)
    CellMode.attach(nbuf, J)
    -- the open's paint: cell mode's attach paints nothing since v0.5.0
    -- w2-fastopen (the open paints once the notebook's frames exist), so the
    -- window's first redraw, the one that first evaluates its statuscolumn, is
    -- made here, as the open makes it
    vim.cmd("redraw")
    local nwin = vim.api.nvim_get_current_win()
    Render.refresh_sync(nb, nwin)
    vim.cmd("redraw!")
    local P = Render._rborder_provider
    local row = CellMode.ranges(nbuf)[1].start
    local top, bot = vim.fn.line("w0", nwin) - 1, vim.fn.line("w$", nwin) - 1
    local saved_sc = vim.wo[nwin].statuscolumn
    local asked = {}
    local orig = vim.api.nvim__redraw
    vim.api.nvim__redraw = function(o)
      asked[#asked + 1] = o
      return orig(o)
    end
    -- (a real line sets ephemeral marks, which only a redraw may: the line is given to on_line when it has none)
    local function round(with_line)
      asked = {}
      Render._rborder_forget()
      P.on_win(nil, nwin, nbuf, top, bot)
      if with_line then P.on_line(nil, nwin, nbuf, row) end
      P.on_end()
      vim.wait(300, function() return #asked > 0 end, 5)
    end
    -- the real width: nothing is asked for
    local function again_asked()
      local n = 0
      for _, o in ipairs(asked) do
        if o.win == nwin and o.valid == false then n = n + 1 end
      end
      return n
    end
    round(false)
    local real_asked, real_detail = again_asked(), vim.inspect(asked)
    -- the bare number width
    vim.wo[nwin].statuscolumn = "%#LineNr#12 "
    vim.cmd("redraw!")
    local seen_transient = Render._rborder_ctx(nwin, nbuf, top, bot).transient
    round(true)
    local redrawn = again_asked() > 0
    vim.api.nvim__redraw = orig
    vim.wo[nwin].statuscolumn = saved_sc
    vim.cmd("redraw!")
    chk("R53d a redraw of the real width asks for no other", real_asked == 0, real_detail)
    chk("R53d a redraw with the bare number width, a line the memo has not seen: the window is asked to be drawn again", seen_transient == true and redrawn, vim.inspect(asked))
    pcall(vim.api.nvim_buf_delete, nbuf, { force = true })
  end

  -- R53b: how many rows the floats' module takes off the rows Neovim counts above a float line: for a line the walk
  -- counted (`rows`), Neovim's count of the line (for the view's top line, of what a smooth scroll left of it) less
  -- the walk's, which is the screen's (R49c): 7 tabs and a tag at 50 columns, the view at the top and one to three rows in
  do
    local BF = require("jupynvim.notebook.rborder_float")
    local saved_cols = vim.o.columns
    vim.o.columns = 50
    local bad, nonzero = {}, 0
    for ce = 0, 3 do
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { string.rep("\t", 7) .. "*tag*", "ZZ", "" })
      vim.fn.winrestview({ topline = 1, lnum = 1, col = 0, skipcol = 0, topfill = 0 })
      vim.cmd("redraw!")
      for _ = 1, ce do
        vim.cmd("normal! " .. string.char(5))
        vim.cmd("redraw!")
      end
      local v = vim.fn.winsaveview()
      if ce == 0 or (vim.fn.line("w0") == 1 and v.skipcol > 0) then
        local ctx = Render._rborder_ctx(win, buf, 0, 1)
        BF._close_all()
        local c0 = cols_rows(win, buf, 0, ctx)
        BF.note(win, 0, c0, ctx, "FloatBorder")
        local st = BF._state(win)
        local view = { top = 0, bot = 1, skip = ctx.skip, topfill = ctx.topfill, height = ctx.H, width = ctx.width, W = ctx.W }
        local drift = BF._rows_drift(win, st, view, 1)
        -- the screen's rows of line 1 and Neovim's from the same start
        local shown
        for r = 1, vim.api.nvim_win_get_height(win) do
          if vim.fn.screenstring(r, 8) .. vim.fn.screenstring(r, 9) == "ZZ" then shown = r - 1 break end
        end
        local th = vim.api.nvim_win_text_height(win, { start_row = 0, start_vcol = ctx.skip, end_row = 0 })
        local got = drift and drift[1] and drift[1][1] == 0 and drift[1][2] or 0
        -- (a view of Neovim's that draws no ZZ line is no view to read)
        if shown then
          local want = th.all - th.fill - shown
          if got ~= want then bad[#bad + 1] = ("%d rows in: drift %s, Neovim %d less the screen's %d is %d"):format(ce, tostring(got), th.all, shown, want) end
          if want ~= 0 then nonzero = nonzero + 1 end
        end
        BF._close_all()
      end
    end
    vim.o.columns = saved_cols
    chk("R53b the rows taken off a line below are Neovim's count of the top line less the screen's, with and without a smooth scroll", #bad == 0 and nonzero >= 2,
      table.concat(bad, "; ") .. " nonzero " .. nonzero)
  end

  -- R40 as drawn: a blank that carries a mark is text: on a row's last cell it keeps the cell,
  -- with 'linebreak', without it, and with a 'breakat' that has no blank, which the row walk takes
  for _, mark in ipairs({ "\u{20dd}", "\u{301}" }) do
    local line = string.rep("x", 72) .. " " .. mark .. " tail of the line goes on here"
    local name = ("U+%04X"):format(vim.fn.char2nr(mark))
    chk_views("R40 as drawn, a blank with " .. name .. " on the last cell, 'linebreak'", line, 0, nil, 0)
    vim.wo[win].linebreak = false
    chk_views("R40 as drawn, the same, 'nolinebreak'", line, 0, nil, 0)
    local breakat = vim.go.breakat
    vim.go.breakat = "-"
    chk_views("R40 as drawn, the same, a 'breakat' with no blank", line, 0, nil, 0)
    vim.wo[win].linebreak = true
    chk_views("R40 as drawn, the same, 'linebreak' and that 'breakat'", line, 0, nil, 0)
    vim.go.breakat = breakat
    vim.go.breakat = "-"
    chk_views("R40 as drawn, the line ends on it, a 'breakat' with no blank", string.rep("x", 72) .. " " .. mark, 0, nil, 0)
    vim.go.breakat = breakat
    -- 'linebreak' draws a blank it may pad as a plain one: nothing shows of the mark, the border may have the cell
    chk_views("R40 as drawn, the line ends on it, 'linebreak'", string.rep("x", 72) .. " " .. mark, 0, nil, 0)
    chk_views("R40 as drawn, a word behind it, 'linebreak'", string.rep("x", 72) .. " " .. mark .. "tail of the line goes on", 0, nil, 0)
    vim.wo[win].linebreak = false
    chk_views("R40 as drawn, the line ends on it, 'nolinebreak'", string.rep("x", 72) .. " " .. mark, 0, nil, 0)
    chk_views("R40 as drawn, a word behind it, 'nolinebreak'", string.rep("x", 72) .. " " .. mark .. "tail of the line goes on", 0, nil, 0)
    vim.wo[win].linebreak = true
    vim.wo[win].list = true
    chk_views("R40 as drawn, 'list', a word behind it, 'linebreak'", string.rep("x", 72) .. " " .. mark .. "tail of the line goes on", 0, nil, 0)
    chk_views("R40 as drawn, 'list', a blank behind it, 'linebreak'", string.rep("x", 72) .. " " .. mark .. " tail of the line goes on", 0, nil, 0)
    vim.wo[win].list = false
    chk_views("R40 as drawn, a blank with " .. name .. " in the middle of a row is no change",
      "start " .. mark .. " " .. string.rep("word ", 40), 0, nil, 0)
  end
  chk_views("R40 as drawn, a plain blank on the last cell still holds the border", string.rep("x", 72) .. " tail of the line goes on here", 0, nil, 0)
  -- behind a tab a smooth scroll cut, hidden like any character of several bytes
  vim.o.columns = 50
  vim.wo[win].linebreak = false
  chk_views("R40 as drawn, a blank with a mark hidden behind a tab: it takes two cells, so the z's fill the row",
    "    " .. string.rep("a", 71) .. "\t \u{301}" .. string.rep("z", 38), 2, nil, 2)
  vim.wo[win].linebreak = true
  vim.o.columns = 80
  vim.api.nvim_set_decoration_provider(ns, {})
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- ── what a redraw keeps from the one before (R36) ───────────────────────────
-- A page is drawn again on every keystroke, so a line's marks are kept: same
-- text, same layout, no hint, not a smooth scroll's first row. The layout is
-- everything the walk reads, directly or through Neovim's columns.
section("R36", function()
  local buf, win = open_rb()
  local para = string.rep("the quick brown fox ", 12)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { para, para .. "x", "", para })
  vim.cmd("redraw!")
  local function walks(fn)
    local before = Render._rborder_walks
    fn()
    return Render._rborder_walks - before
  end
  local ctx = rb_ctx(win, buf)
  local first
  chk("R36 a line seen for the first time is walked", walks(function() first = cols(win, buf, 0, ctx) end) == 1)
  local again
  chk("R36 the same line again is not, in the same redraw", walks(function() again = cols(win, buf, 0, ctx) end) == 0
    and vim.deep_equal(again, first), vim.inspect(again))
  chk("R36 nor in the next one", walks(function() again = cols(win, buf, 0, rb_ctx(win, buf)) end) == 0 and vim.deep_equal(again, first))
  chk("R36 nor a line of the same text on another row", walks(function() again = cols(win, buf, 3, rb_ctx(win, buf)) end) == 0
    and vim.deep_equal(again, first))
  chk("R36 a line of other text is", walks(function() cols(win, buf, 1, rb_ctx(win, buf)) end) == 1)
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "a" .. para })
  vim.cmd("redraw!")
  chk("R36 a line that changed is, once", walks(function()
    local c = rb_ctx(win, buf)
    cols(win, buf, 0, c)
    cols(win, buf, 0, c)
  end) == 1)
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, { para })
  vim.cmd("redraw!")

  -- a hint makes an entry of its own (R46), and a first row a smooth scroll moved is read each time
  local ns = vim.api.nvim_create_namespace("cbx_memo")
  vim.api.nvim_buf_set_extmark(buf, ns, 0, 200, { virt_text = { { string.rep("H", 90), "Comment" } }, virt_text_pos = "inline" })
  vim.cmd("redraw!")
  local hinted = cols(win, buf, 0, rb_ctx(win, buf))
  chk("R36 a hint on a line seen without it is read", not vim.deep_equal(hinted, first), vim.inspect(hinted))
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.cmd("redraw!")
  chk("R36 and without it again the line is as it was", vim.deep_equal(cols(win, buf, 0, rb_ctx(win, buf)), first))
  local scrolled = cols(win, buf, 0, rb_ctx(win, buf, { top = 0, skip = W }))
  chk("R36 a smooth scroll's first row is not taken for the whole line", #scrolled == #first - 1 and not has(scrolled, 0), vim.inspect(scrolled))

  -- every setting that lays a row out names a layout of its own
  local cases = {
    { "'linebreak'", function() vim.wo[win].linebreak = false end, function() vim.wo[win].linebreak = true end },
    { "'breakindent'", function() vim.wo[win].breakindent = false end, function() vim.wo[win].breakindent = true end },
    { "'breakindentopt'", function() vim.wo[win].breakindentopt = "min:3,shift:2" end, function() vim.wo[win].breakindentopt = "min:2,list:-1" end },
    { "'showbreak'", function() vim.wo[win].showbreak = ">>" end, function() vim.wo[win].showbreak = " " end },
    { "'list'", function() vim.wo[win].list = true end, function() vim.wo[win].list = false end },
    { "'listchars'", function() vim.wo[win].listchars = "tab:>-" end, function() vim.wo[win].listchars = "" end },
    { "'tabstop'", function() vim.bo[buf].tabstop = 4 end, function() vim.bo[buf].tabstop = 8 end },
    { "'vartabstop'", function() vim.bo[buf].vartabstop = "4,8" end, function() vim.bo[buf].vartabstop = "" end },
    { "'formatlistpat'", function() vim.bo[buf].formatlistpat = "^x" end, function() vim.bo[buf].formatlistpat = "" end },
    { "'ambiwidth'", function() vim.o.ambiwidth = "double" end, function() vim.o.ambiwidth = "single" end },
    { "'arabicshape'", function() vim.o.arabicshape = false end, function() vim.o.arabicshape = true end },
    { "'breakat'", function() vim.o.breakat = " " end, function() vim.o.breakat = " \t!@*-+;:,./?" end },
    { "'cpoptions'", function() vim.o.cpoptions = vim.o.cpoptions .. "n" end, function() vim.o.cpoptions = vim.o.cpoptions:gsub("n", "") end },
    { "'display'", function() vim.o.display = "uhex" end, function() vim.o.display = "lastline" end },
    { "'emoji'", function() vim.o.emoji = false end, function() vim.o.emoji = true end },
    { "'isprint'", function() vim.o.isprint = "@,128-255" end, function() vim.o.isprint = "@,161-255" end },
    { "'termbidi'", function() vim.o.termbidi = true end, function() vim.o.termbidi = false end },
    { "the width", function() vim.o.columns = 81 end, function() vim.o.columns = 80 end },
    { "the height", function() vim.o.lines = 50 end, function() vim.o.lines = 60 end },
    { "the statuscolumn", function() vim.wo[win].statuscolumn = "%#LineNr#1234567 " end, function() vim.wo[win].statuscolumn = "%#LineNr#123456 " end },
    { "setcellwidths()", function() vim.fn.setcellwidths({ { 0x4e16, 0x4e16, 1 } }) end, function() vim.fn.setcellwidths({}) end },
  }
  for _, c in ipairs(cases) do
    vim.cmd("redraw!")
    local before = rb_ctx(win, buf).memo
    c[2]()
    vim.cmd("redraw!")
    local during = rb_ctx(win, buf).memo
    c[3]()
    vim.cmd("redraw!")
    chk("R36 " .. c[1] .. " is part of the layout", during ~= before)
  end
  -- a statuscolumn below the gutter's width is the bare number width Neovim reports until the statuscolumn is
  -- evaluated again: no layout of its own, the real one's memo, and the context says it is transient
  do
    vim.cmd("redraw!")
    local before = rb_ctx(win, buf)
    vim.wo[win].statuscolumn = "%#LineNr#12 "
    vim.cmd("redraw!")
    local during = rb_ctx(win, buf)
    chk("R36 a statuscolumn below the gutter's width is the gutter's layout, and is transient",
      before.transient == false and during.transient == true and during.memo == before.memo and during.W == before.W)
    vim.wo[win].statuscolumn = "%#LineNr#123456 "
    vim.cmd("redraw!")
  end
  vim.cmd("redraw!")
  local unchanged = rb_ctx(win, buf).memo
  vim.cmd("redraw!")
  chk("R36 an unchanged layout keeps what it knows", rb_ctx(win, buf).memo == unchanged)
  vim.api.nvim_win_set_cursor(win, { 2, 3 })
  vim.cmd("redraw!")
  chk("R36 the cursor is no part of it", rb_ctx(win, buf).memo == unchanged)
  -- a setting read through Neovim's columns: the answer follows it
  local dotted = string.rep("a", 70) .. "." .. string.rep("b", 5)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { dotted, string.rep("word ", 60) })
  vim.cmd("redraw!")
  chk("R36 'breakat' as it is, the line is read", vim.deep_equal(cols(win, buf, 0, rb_ctx(win, buf)), { 0, 71 }))
  local brk = vim.o.breakat
  vim.o.breakat = " "
  vim.cmd("redraw!")
  chk("R36 'breakat' changed, the same text is read again", vim.deep_equal(cols(win, buf, 0, rb_ctx(win, buf)), { 73 }))
  vim.o.breakat = brk
  vim.cmd("redraw!")
  chk("R36 'cpoptions' as it is, a wrapped line has its marks", #cols(win, buf, 1, rb_ctx(win, buf)) > 0)
  local cpo = vim.o.cpoptions
  vim.o.cpoptions = cpo .. "n"
  vim.cmd("redraw!")
  chk("R36 'cpoptions' n, which only Neovim's columns show: the same text has none", #cols(win, buf, 1, rb_ctx(win, buf)) == 0)
  vim.o.cpoptions = cpo
  vim.cmd("redraw!")
  -- a line read while the statuscolumn is a moment too narrow is no answer for
  -- the window once it has its width
  local wrapped = string.rep("word ", 60)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { wrapped })
  vim.cmd("redraw!")
  local whole = cols(win, buf, 0, rb_ctx(win, buf, { memo = rb_fresh_memo() }))
  vim.wo[win].statuscolumn = "%#LineNr#12 "
  vim.cmd("redraw!")
  cols(win, buf, 0, rb_ctx(win, buf))
  vim.wo[win].statuscolumn = "%#LineNr#123456 "
  vim.cmd("redraw!")
  chk("R36 after a statuscolumn below the gutter's width the line has its marks", #whole > 1
    and vim.deep_equal(cols(win, buf, 0, rb_ctx(win, buf)), whole), vim.inspect(cols(win, buf, 0, rb_ctx(win, buf))))
  -- while it lasts: a line the memo has for the real layout is as it was, a line it does not have gets no mark, is not
  -- kept, and the context asks for a redraw (`repaint`)
  do
    local other = wrapped .. "x"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { wrapped, other })
    vim.cmd("redraw!")
    local real = cols(win, buf, 0, rb_ctx(win, buf))
    vim.wo[win].statuscolumn = "%#LineNr#12 "
    vim.cmd("redraw!")
    local tc = rb_ctx(win, buf)
    local seen = cols(win, buf, 0, tc)
    chk("R36 a line the memo has is read from it while the statuscolumn is too narrow", tc.transient and #real > 1 and vim.deep_equal(seen, real) and not tc.repaint, vim.inspect(seen))
    local unseen = cols(win, buf, 1, tc)
    chk("R36 a line it has not has no mark then, is not kept and asks for a redraw", tc.transient and #unseen == 0 and unseen.floats == nil and tc.repaint == true
      and tc.memo.cols[Render._rborder_key(other)] == nil, vim.inspect(unseen))
    -- a smooth scroll's first row is no memo line: it is left for the redraw too
    local sc = rb_ctx(win, buf, { top = 0, skip = W })
    sc.repaint = nil
    chk("R36 and a view cut by a smooth scroll is left for it", #cols(win, buf, 0, sc) == 0 and sc.repaint == true)
    vim.wo[win].statuscolumn = "%#LineNr#123456 "
    vim.cmd("redraw!")
    local back = rb_ctx(win, buf)
    chk("R36 with the width back the line not seen then is read", not back.transient and #cols(win, buf, 1, back) > 0)
  end
  -- what a continuation row starts with is kept per indent and list marker, for
  -- every line of a page, in any order
  vim.bo[buf].formatlistpat = [[^\s*\(\d\+[.)]\|[-*+]\)\s\+]]
  local body = string.rep("word ", 40)
  local kinds = { "", "- ", "1. ", "12) ", "  ", "  - ", "    1. ", "\t", "\t- ", "* " }
  local lines, n = {}, 0
  for pass = 1, 3 do
    for k = 1, #kinds do
      n = n + 1
      lines[n] = kinds[(k * pass) % #kinds + 1] .. n .. " " .. body
    end
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.cmd("redraw!")
  local kept_ctx = rb_ctx(win, buf)
  local odd = {}
  for row = 0, n - 1 do
    local got = cols(win, buf, row, kept_ctx)
    local want = cols(win, buf, row, rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() }))
    if not vim.deep_equal(got, want) then odd[#odd + 1] = lines[row + 1]:sub(1, 12) .. " " .. vim.inspect(got) .. " want " .. vim.inspect(want) end
  end
  chk("R36 lines of every indent and list marker on one page, in any order, each with its own head", #odd == 0, table.concat(odd, "; "))
  vim.bo[buf].formatlistpat = ""
  -- an empty local 'formatlistpat' is the global one to Neovim: '1 ' and '10 ' are list heads of
  -- their own widths, and neither line is walked twice for the other's head
  local numbered = { "1 " .. string.rep("the quick brown fox ", 12), "10 " .. string.rep("the quick brown fox ", 12) }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, numbered)
  vim.cmd("redraw!")
  if Render._rborder_forget then Render._rborder_forget() end
  local listed = rb_ctx(win, buf)
  local listed_walks = walks(function() cols(win, buf, 0, listed) cols(win, buf, 1, listed) end)
  chk("R36 an empty local 'formatlistpat' goes by the global one: each list head read as its own", listed_walks == 2, listed_walks)
  local with_global = rb_ctx(win, buf).memo
  local old_global = vim.go.formatlistpat
  vim.go.formatlistpat = [[^\s*\d\+\.\s\+]]
  chk("R36 the global 'formatlistpat' is part of the layout of a buffer that has no local one", rb_ctx(win, buf).memo ~= with_global)
  vim.go.formatlistpat = old_global
  -- what is kept stays small: text a page will not show again is let go
  local big = {}
  for i = 1, 2000 do big[i] = i .. string.rep("z", 3000) end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, big)
  vim.cmd("redraw!")
  local mctx = rb_ctx(win, buf)
  local kept = 0
  for i = 0, 1999 do cols(win, buf, i, mctx) end
  for _ in pairs(mctx.memo.cols) do kept = kept + 1 end
  chk("R36 six megabytes of lines leave at most two megabytes kept", kept > 0 and kept * 3000 <= 2 * 1024 * 1024, kept .. " lines")
  -- a line over RB_MEMO_LINE is not kept: ten wrapped lines and one of 300 KB
  -- (pasted base64) on a page, drawn twice, the second redraw walks the one
  -- line and not the eleven the memo would be cleared for
  if Render._rborder_forget then Render._rborder_forget() end
  local page = {}
  for i = 1, 10 do page[i] = i .. " " .. string.rep("the quick brown fox ", 12) end
  local huge = string.rep("lorem ipsum ", 25000)
  page[11] = huge
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, page)
  vim.cmd("redraw!")
  local function redraw_walks()
    local c = rb_ctx(win, buf)
    return walks(function() for row = 0, 10 do cols(win, buf, row, c) end end)
  end
  local first_walks = redraw_walks()
  local second_walks = redraw_walks()
  chk("R36 a page of ten lines and one of 300 KB: the first redraw walks all eleven", first_walks == 11, first_walks)
  chk("R36 the second walks the one line over the size and none of the ten", second_walks == 1, second_walks)
  chk("R36 the memo has an entry for each of the ten and none for the 300 KB line",
    rb_ctx(win, buf).memo.cols[Render._rborder_key(huge)] == nil and rb_ctx(win, buf).memo.cols[Render._rborder_key(page[1])] ~= nil)
  vim.wo[win].statuscolumn = "%#LineNr#123456 "
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- ── a row at a time against a character at a time (R37) ─────────────────────
-- The walk takes a whole row in one step where every character on it is known;
-- ctx.exact turns that off. Both place every mark alike on the text real notebooks
-- have. On a character the row walk misreads (a mark after a soft hyphen: R39) its
-- end check fails and the line is walked again a character at a time, so even there
-- the marks are the exact walk's: the corpus below has such a line, and the check
-- is that nothing differs.
section("R37", function()
  local buf, win = open_rb()
  local seed = 12345
  local function rnd(n)
    seed = (seed * 1103515245 + 12345) % 2147483648
    return math.floor(seed / 65536) % n + 1
  end
  local pools = {
    ascii = { "the", "quick", "brown", "fox", "a", "of", "training", "validation", "x", "-", ",", ".", "(1)", "a/b", "::", "e.g.", "foo-bar", "!!" },
    latin = { "caf\u{e9}", "na\u{ef}ve", "\u{fc}ber", "stra\u{df}e", "ni\u{f1}o", "\u{e0}", "\u{153}uvre" },
    nfd = { "e\u{301}", "cafe\u{301}", "n\u{303}o", "a\u{308}", "\u{1ea1}\u{302}" },
    cyr = { "\u{43f}\u{440}\u{438}\u{432}\u{435}\u{442}", "\u{43c}\u{438}\u{440}", "\u{434}\u{430}" },
    greek = { "\u{3b1}\u{3b2}\u{3b3}", "\u{3a9}", "\u{3bb}\u{3cc}\u{3b3}\u{3bf}\u{3c2}" },
    cjk = { "\u{4e2d}\u{6587}", "\u{8bad}\u{7ec3}\u{6570}\u{636e}", "\u{ff0c}", "\u{3002}", "\u{300c}\u{5b57}\u{300d}", "\u{ff08}\u{7b2c}\u{ff09}" },
    kana = { "\u{3072}\u{3089}\u{304c}\u{306a}", "\u{30ab}\u{30bf}\u{30ab}\u{30ca}", "\u{304c}", "\u{304b}\u{3099}" },
    hangul = { "\u{d55c}\u{ae00}", "\u{c548}\u{b155}\u{d558}\u{c138}\u{c694}", "\u{1112}\u{1161}\u{11ab}", "\u{ac00}\u{11a8}" },
    quote = { "\u{201c}", "\u{201d}", "\u{2019}", "\u{2014}", "\u{2026}", "\u{2192}", "\u{2264}" },
    emoji = { "\u{1f600}", "\u{1f469}\u{200d}\u{1f4bb}", "\u{1f44b}\u{1f3fd}", "\u{1f1e8}\u{1f1f3}", "\u{2764}\u{fe0f}", "1\u{fe0f}\u{20e3}", "\u{2705}",
      "\u{261d}\u{1f3fd}", "\u{2764}\u{fe0e}", "\u{1f600}\u{fe0e}", "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}\u{200d}\u{1f466}" },
    arabic = { "\u{627}\u{644}\u{633}\u{644}\u{627}\u{645}", "\u{644}\u{627}", "\u{645}\u{631}\u{62d}\u{628}\u{627}", "\u{644}\u{64e}\u{627}", "\u{644}\u{623}" },
    hebrew = { "\u{5e9}\u{5c1}\u{5b8}\u{5dc}\u{5d5}\u{5b9}\u{5dd}", "\u{5e2}\u{5d1}\u{5e8}\u{5d9}\u{5ea}" },
    hindi = { "\u{915}\u{94d}\u{937}", "\u{928}\u{92e}\u{938}\u{94d}\u{924}\u{947}", "\u{939}\u{93f}\u{928}\u{94d}\u{926}\u{940}" },
    thai = { "\u{e01}\u{e33}", "\u{e2a}\u{e27}\u{e31}\u{e2a}\u{e14}\u{e35}", "\u{e20}\u{e32}\u{e29}\u{e32}" },
    tsv = { "2021-11-02\t", "nan\t", "0.0001\t", "alpha\t", "1.2345\t", "True\t", "\u{4e2d}\u{6587}\u{5217}\t", "\t\t", "\t" },
    odd = { "\t", "\t\t", "\27", "\127", "\u{200b}", "\u{feff}", "\u{ad}", "\u{a0}", "\u{85}", "\228a", "\195", "\237\160\128", "\u{3000}", "\u{1100}\u{1100}" },
  }
  local names = vim.tbl_keys(pools)
  table.sort(names)
  local function line(kinds, words)
    local p = {}
    for i = 1, words do
      local pool = pools[kinds[rnd(#kinds)]]
      p[i] = pool[rnd(#pool)]
      local gap = rnd(10)
      if gap <= 7 then p[i] = p[i] .. " " elseif gap == 8 then p[i] = p[i] .. "  " end
    end
    return table.concat(p)
  end
  local checked, wrong = 0, {}
  local function compare(s)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { s })
    vim.cmd("redraw!")
    local lane = cols_rows(win, buf, 0, rb_ctx(win, buf, { memo = rb_fresh_memo() }))
    local exact = cols_rows(win, buf, 0, rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() }))
    checked = checked + 1
    if not vim.deep_equal(lane, exact) and #wrong < 4 then
      wrong[#wrong + 1] = ("%q at %d columns: %s, exact %s"):format(s, vim.o.columns, vim.inspect(lane), vim.inspect(exact))
    end
  end
  for _, width in ipairs({ 80, 37, 121, 12, 14 }) do
    vim.o.columns = width
    for _, ts in ipairs({ 8, 4 }) do
      vim.bo[buf].tabstop = ts
      for _, name in ipairs(names) do
        for _ = 1, 6 do compare(line({ name }, 10 + rnd(90))) end
        for _ = 1, 6 do compare(line({ name, "ascii" }, 10 + rnd(90))) end
        for _ = 1, 3 do compare(line({ name, names[rnd(#names)], "cjk" }, 10 + rnd(90))) end
      end
    end
  end
  vim.bo[buf].tabstop = 8
  vim.o.columns = 80
  vim.wo[win].linebreak = false
  for _, name in ipairs(names) do
    for _ = 1, 6 do compare(line({ name, "ascii" }, 10 + rnd(90))) end
  end
  vim.wo[win].linebreak = true
  local brk = vim.o.breakat
  vim.o.breakat = " %^]-"
  for _, name in ipairs(names) do
    for _ = 1, 3 do compare(line({ name, "ascii" }, 10 + rnd(90))) end
  end
  vim.o.breakat = ""
  for _ = 1, 10 do compare(line({ "ascii" }, 10 + rnd(90))) end
  vim.o.breakat = brk
  -- the edges of a row: a word, a break character or a wide one around its last cell
  for pad = 60, 76 do
    for _, tail in ipairs({ " b", "- b", "-- b", " ", ".", " \u{4e16}", "\u{4e16}", "\u{4e16}\u{4e16} x", "e\u{301} x", " e\u{301}x", "\t", "a\tb",
      "\u{304b}\u{3099}\u{20dd} x", "\u{1f469}\u{200d}\u{1f4bb}x", " \u{301}x", ".\u{301}.x" }) do
      compare(string.rep("a", pad) .. tail .. string.rep(" word", 20))
      compare("   " .. string.rep("a", pad) .. tail .. string.rep("\u{4e16}", 50))
    end
  end
  vim.o.breakat = " -"
  compare("a b\tc\t\u{301}d " .. string.rep("word ", 30))
  compare(string.rep("a", 20) .. "\t\u{301}" .. string.rep(" word", 30))
  vim.o.breakat = brk
  -- a tab near a row's end: Neovim's look-ahead from a break character a tab's
  -- width before that end, for every way the two can fall
  for pad = 40, 76 do
    for _, ts in ipairs({ 8, 4, 3 }) do
      vim.bo[buf].tabstop = ts
      for _, tail in ipairs({ "\tb", " b\tc", "-b\tc d", "\t\tb", "\tbb cc\tdd", " \tb", "b \t c", "\t\u{4e16}b" }) do
        compare(string.rep("a", pad) .. tail .. string.rep(" word", 20))
        compare("a b c\td e\tf " .. string.rep("a", pad - 12) .. tail .. string.rep("\tword", 20))
      end
    end
  end
  vim.bo[buf].tabstop = 8
  -- a smooth scroll's first row short of its virtual column: the rows after it
  -- too, on a line that starts inside a double-width character that moved
  local function compare_at(s, skip)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { s })
    vim.cmd("redraw!")
    local lane = cols_rows(win, buf, 0, rb_ctx(win, buf, { top = 0, skip = skip, memo = rb_fresh_memo() }))
    local exact = cols_rows(win, buf, 0, rb_ctx(win, buf, { top = 0, skip = skip, exact = true, memo = rb_fresh_memo() }))
    checked = checked + 1
    if not vim.deep_equal(lane, exact) and #wrong < 4 then
      wrong[#wrong + 1] = ("%q at %d columns, skip %d: %s, exact %s"):format(s, vim.o.columns, skip, vim.inspect(lane), vim.inspect(exact))
    end
  end
  for _, name in ipairs({ "cjk", "kana", "hangul", "emoji", "quote" }) do
    for _ = 1, 5 do
      for _, skip in ipairs({ W, 2 * W, 3 * W }) do
        compare_at(line({ name }, 60), skip)
        compare_at(line({ name, "cjk" }, 60), skip)
        compare_at(line({ name, "ascii" }, 60), skip)
        compare_at(line({ name, "tsv" }, 60), skip)
      end
    end
  end
  -- a row left short by more than a tab is wide: on it a tab is no longer well
  -- inside the row, however far from its end it stands
  local bits = { "\u{4e2d}", "\u{4e2d}\u{6587}", "\u{4e2d}\u{6587}\u{5b57}", "\t", "\t", "\u{e9}", "\u{e9}\u{e8}", "\u{ff0c}" }
  local starts = { "\u{200b}", "\u{feff}", "\t", "\u{4e16}" }
  for _, ts in ipairs({ 1, 2 }) do
    vim.bo[buf].tabstop = ts
    for _ = 1, 120 do
      local p = { string.rep("a", 66 + rnd(7)), starts[rnd(#starts)] }
      for k = 1, 10 + rnd(60) do p[#p + 1] = bits[rnd(#bits)] end
      for skip = W + 1, W + 4 do compare_at(table.concat(p), skip) end
    end
  end
  vim.bo[buf].tabstop = 8
  -- what a continuation row starts with goes by the line's indent and list marker
  local heads = { "", "  ", "    ", "\t", "- ", "* ", "1. ", "12) ", "  - ", "    1. ", "\t- " }
  for _, head in ipairs(heads) do
    for k = 1, 4 do compare(head .. line({ "ascii" }, 30 + k * 10)) end
    compare(head .. line({ "cjk" }, 30))
    compare(head .. string.rep("x", 200))
  end
  -- R47: with inline text: a row at a time up to each hint, and a character at a time, with the hints
  -- anywhere: over a row end, at a break character, at the line's end. A line with inline text has no end
  -- check to fall back on, so on one the row walk leaves whatever can join to the walk
  do
    local hns = vim.api.nvim_create_namespace("cbx_r47")
    local texts = { ": int", " -> None", "x=", " ", "  ", " -> list[str]", string.rep("H", 90), "\u{8ba1}\u{7b97}", ": " .. string.rep("T", 40) }
    local hinted, bad = 0, {}
    local function with_hints(s, marks)
      vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { s })
      -- every character's start, also inside what Neovim steps over at once (a conjunct, a mark on a letter)
      local starts = vim.str_utf_pos(s)
      for i, b in ipairs(starts) do starts[i] = b - 1 end
      starts[#starts + 1] = #s
      for _ = 1, marks do
        local at = rnd(5) == 1 and #s or starts[rnd(#starts)]
        vim.api.nvim_buf_set_extmark(buf, hns, 0, at, { virt_text = { { texts[rnd(#texts)], "Comment" } }, virt_text_pos = "inline",
          priority = rnd(4) == 1 and 5000 or nil })
      end
      vim.cmd("redraw!")
      local lane = cols_rows(win, buf, 0, rb_ctx(win, buf, { memo = rb_fresh_memo() }))
      local exact = cols_rows(win, buf, 0, rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() }))
      hinted = hinted + 1
      if not vim.deep_equal(lane, exact) and #bad < 4 then
        bad[#bad + 1] = ("%q at %d columns: %s, exact %s"):format(s, vim.o.columns, vim.inspect(lane), vim.inspect(exact))
      end
    end
    for _, width in ipairs({ 80, 37, 121, 14 }) do
      vim.o.columns = width
      for _, ts in ipairs({ 8, 4 }) do
        vim.bo[buf].tabstop = ts
        for marks = 1, 4 do
          for _ = 1, 15 do with_hints(line({ "ascii" }, 10 + rnd(90)), marks) end
          for _ = 1, 5 do with_hints(line({ "ascii" }, 10 + rnd(40)):gsub(" ", "\t", rnd(4)), marks) end
          with_hints("    " .. string.rep("x", 200), marks)
          for _, name in ipairs(names) do
            with_hints(line({ name }, 10 + rnd(60)), marks)
            with_hints(line({ name, "ascii" }, 10 + rnd(60)), marks)
          end
        end
      end
    end
    vim.bo[buf].tabstop = 8
    vim.o.columns = 80
    vim.wo[win].linebreak = false
    for marks = 1, 4 do
      for _ = 1, 15 do with_hints(line({ "ascii" }, 10 + rnd(90)), marks) end
    end
    vim.wo[win].linebreak = true
    -- what the row walk misreads and the end check cannot catch behind a hint
    with_hints("abc \u{ad}\u{301} " .. string.rep("the model takes data ", 12), 1)
    with_hints("abc \u{ad}\u{301} " .. string.rep("the model takes data ", 12), 2)
    for at = 0, 40, 4 do
      vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
      local s = "abc \u{ad}\u{301} " .. string.rep("the model takes data ", 12)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { s })
      vim.api.nvim_buf_set_extmark(buf, hns, 0, #s - at, { virt_text = { { ": int", "Comment" } }, virt_text_pos = "inline" })
      vim.cmd("redraw!")
      local lane = cols_rows(win, buf, 0, rb_ctx(win, buf, { memo = rb_fresh_memo() }))
      local exact = cols_rows(win, buf, 0, rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() }))
      if not vim.deep_equal(lane, exact) then bad[#bad + 1] = "soft hyphen, hint " .. at .. " from the end: " .. vim.inspect(lane) .. " " .. vim.inspect(exact) end
    end
    -- and behind the line's last hint too
    for pad = 1, 40 do
      vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
      local s = string.rep("x", pad) .. " \u{ad}\u{301} " .. string.rep("data ", 60)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { s })
      vim.api.nvim_buf_set_extmark(buf, hns, 0, 0, { virt_text = { { ": int", "Comment" } }, virt_text_pos = "inline" })
      vim.cmd("redraw!")
      local lane = cols_rows(win, buf, 0, rb_ctx(win, buf, { memo = rb_fresh_memo() }))
      local exact = cols_rows(win, buf, 0, rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() }))
      if not vim.deep_equal(lane, exact) then bad[#bad + 1] = "soft hyphen behind a hint, " .. pad .. " cells in: " .. vim.inspect(lane) .. " " .. vim.inspect(exact) end
    end
    vim.api.nvim_buf_clear_namespace(buf, hns, 0, -1)
    chk(("R47 a row at a time up to each hint and a character at a time place every mark alike (%d lines)"):format(hinted), #bad == 0, table.concat(bad, "\n"))
  end
  -- a mark straight after a soft hyphen, which Neovim does not join to it (R39)
  vim.o.columns = 80
  compare("abc \u{ad}\u{301} " .. string.rep("the model takes data ", 12))
  -- a blank that carries a mark, on the last cell of a row and around it (R40)
  for w = 70, 74 do
    compare(string.rep("x", w) .. " \u{301} tail of the line goes on here, and on past the next row's end, " .. string.rep("word ", 20))
    compare(string.rep("x", w) .. " \u{20dd}" .. string.rep(" and", 40))
    compare(string.rep("x", w) .. " \u{301}")
    compare(string.rep("\u{4e16}", math.floor(w / 2)) .. " \u{301}" .. string.rep(" \u{4e16}\u{754c}", 30))
    compare(string.rep("\u{4e16}", math.floor(w / 2)) .. " \u{301}")
  end
  local breakat = vim.go.breakat
  vim.go.breakat = "-"
  for w = 70, 74 do
    compare(string.rep("x", w) .. " \u{301} tail of the line goes on here, and on past the next row's end, " .. string.rep("word ", 20))
    compare(string.rep("x", w) .. " \u{301}")
    -- what stops the row behind it: a character of another script, a tab, a control character
    compare(string.rep("x", w) .. " \u{301}\u{4e16}\u{754c} and on past the end " .. string.rep("word ", 20))
    compare(string.rep("x", w) .. " \u{301}\t and on past the end " .. string.rep("word ", 20))
    compare(string.rep("x", w) .. " \u{301}\1 and on past the end " .. string.rep("word ", 20))
    compare(string.rep("\u{4e16}", math.floor(w / 2)) .. " \u{301}" .. string.rep(" \u{4e16}\u{754c}", 30))
    compare(string.rep("\u{4e16}", math.floor(w / 2)) .. " \u{301}")
  end
  vim.go.breakat = breakat
  chk(("R37 a row at a time and a character at a time place every mark alike (%d lines)"):format(checked), #wrong == 0, table.concat(wrong, "\n"))
  -- a character that is a step of its own is told by Neovim, not by a list
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { string.rep("\u{4e16}", 73) .. "\u{4e16}" })
  vim.cmd("redraw!")
  local before = cols(win, buf, 0, rb_ctx(win, buf))
  vim.fn.setcellwidths({ { 0x4e16, 0x4e16, 1 } })
  vim.cmd("redraw!")
  local after = cols(win, buf, 0, rb_ctx(win, buf))
  vim.fn.setcellwidths({})
  vim.cmd("redraw!")
  chk("R37 setcellwidths() is what a character measures", not vim.deep_equal(before, after), vim.inspect({ before, after }))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- ── a mark after a soft hyphen (R39) ────────────────────────────────────────
-- Neovim does not join a combining mark to U+00AD, so the row walk, which counts
-- a mark with the character before it, ends a cell off and its end check fires.
-- The line is then walked again a character at a time: the marks are the exact
-- walk's, not none.
section("R39", function()
  local buf, win = open_rb()
  vim.o.columns = 80
  local line = "abc \u{ad}\u{301} " .. string.rep("the model takes data ", 12)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
  vim.cmd("redraw!")
  local want = { 0, 72, 139, 208 }
  local lane = cols_rows(win, buf, 0, rb_ctx(win, buf, { memo = rb_fresh_memo() }))
  local exact = cols_rows(win, buf, 0, rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() }))
  chk("R39 the exact walk puts a border at the end of each of the four rows", vim.deep_equal(exact, want), vim.inspect(exact))
  chk("R39 the row walk gives the same", vim.deep_equal(lane, want), vim.inspect(lane))
  -- and what it came to is what is kept: the next redraw has the same marks, no walk
  local ctx = rb_ctx(win, buf, { memo = rb_fresh_memo() })
  cols(win, buf, 0, ctx)
  local before = Render._rborder_walks
  chk("R39 the line is kept as the exact walk gave it", vim.deep_equal(cols(win, buf, 0, ctx), want)
    and Render._rborder_walks == before)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- a call that walks the line: nothing is kept from the call before
local function walk(win, buf, row, ctx)
  ctx.memo = vim.tbl_extend("force", ctx.memo, { cols = {} })
  return Render._rborder_cols(win, buf, row, ctx)
end

section("B1", function()
  local buf, win = open_rb()
  local ctx = rb_ctx(win, buf)
  local fast, fast_line = budget_us("B1 one row", function() Render._rborder_cols(win, buf, 8, ctx) end, 5)
  local wrapped, wrapped_line = budget_us("B1 four rows", function() walk(win, buf, 2, ctx) end, 50)
  local before = Render._rborder_walks
  walk(win, buf, 2, ctx)
  chk("B1 and that call does walk the line", Render._rborder_walks == before + 1)
  Render._rborder_cols(win, buf, 2, ctx)
  local kept, kept_line = budget_us("B1 seen before", function() Render._rborder_cols(win, buf, 2, ctx) end, 2)
  chk("B1 _rborder_cols on a one row line takes at most 5 us (CPU, median of 20 batches of 100)", PC.ok(fast), fast_line)
  chk("B1 _rborder_cols on a line that wraps to four rows takes at most 50 us (CPU, median of 20 batches of 100)", PC.ok(wrapped), wrapped_line)
  chk("B1 and on a line it has seen, at most 2 us (CPU, median of 20 batches of 100)", PC.ok(kept), kept_line)
  -- a long line: what a redraw pays is what the window shows, not the line's
  -- length; the far end adds one walk of the line by Neovim, timed beside it so
  -- that the load of the machine counts on both sides
  local list = "data = [" .. string.rep("1234, ", 16666) .. "]"
  local token = "x = '" .. string.rep("a", 100000) .. "'"
  for _, c in ipairs({ { "a list", list }, { "one token", token } }) do
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { c[2] })
    vim.cmd("redraw!")
    local lctx = rb_ctx(win, buf)
    local top = cpu_us(function() walk(win, buf, 0, lctx) end, 31)
    local fctx = rb_ctx(win, buf, { top = 0, skip = 1200 * W })
    local far = cpu_us(function() Render._rborder_cols(win, buf, 0, fctx) end, 31)
    local walk = cpu_us(function() vim.fn.virtcol2col(win, 1, 1200 * W + 1) end, 31)
    chk("B1 _rborder_cols on 100,000 characters, " .. c[1] .. ": at most 2 ms from the line's start", top <= 2000, ("%.1f us"):format(top))
    chk("B1 and from row 1,200 of it, one walk of the line and at most 2 ms more", far - walk <= 2000,
      ("%.1f us, the walk %.1f us"):format(far, walk))
    io.write(("  B1 measured %.1f us (100,000 characters, %s), %.1f us (its far end, of which the walk %.1f us)\n"):format(top, c[1], far, walk))
  end
  -- the budget holds on a start of a Neovim whose JIT finishes no trace (some
  -- starts of the prebuilt 0.11.5 for macOS arm64: Lua it keeps trying to trace
  -- runs many times slower) only if the walk is never traced
  if jit then
    local jutil = require("jit.util")
    local started = {}
    local function on_trace(what, _, func)
      if what == "start" then
        local info = jutil.funcinfo(func)
        if info.source and info.source:find("notebook/render.lua", 1, true) then
          started[info.source:match("[^/]*$") .. ":" .. (info.linedefined or 0)] = true
        end
      end
    end
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { rb_lines()[3] })
    vim.cmd("redraw!")
    local tctx = rb_ctx(win, buf)
    jit.flush()
    jit.attach(on_trace, "trace")
    for _ = 1, 3000 do
      walk(win, buf, 0, tctx)
      Render._rborder_ctx(win, buf, 0, 11)
    end
    jit.attach(on_trace)
    chk("B1 the JIT starts no trace in the right border's functions", next(started) == nil, vim.inspect(vim.tbl_keys(started)))
  end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- A page of wrapped text seen for the first time, which is what a half page
-- scroll draws: the cost of its lines goes with the window, so it is read at the
-- sizes a large screen has. Neovim's own redraw of such a page takes 0.8 to 1.9 ms
-- of the 4 ms budget; these limits leave it that with room to spare.
section("B3", function()
  local words = { "training", "the", "model", "on", "data", "takes", "a", "while", "so", "we", "log", "validation", "loss", "per", "epoch" }
  local cjk = "\u{8fd9}\u{4e2a}\u{51fd}\u{6570}\u{8ba1}\u{7b97}\u{8bad}\u{7ec3}\u{6570}\u{636e}\u{7684}\u{5e73}\u{5747}\u{635f}\u{5931}\u{ff0c}\u{7136}\u{540e}\u{5199}\u{5165}\u{65e5}\u{5fd7}\u{3002}"
  local function page(kind, width, rows)
    local ls, seed = {}, 7
    for i = 1, rows do
      if kind == "ascii" then
        local p, n = {}, 0
        while n < width * 2.5 do
          seed = (seed * 75 + 74) % 65537
          local w = words[seed % #words + 1]
          p[#p + 1] = w
          n = n + #w + 1
        end
        ls[i] = table.concat(p, " ")
      else
        -- no two lines alike: a line seen once is not walked again
        seed = (seed * 75 + 74) % 65537
        local at = 3 * (seed % 22)
        ls[i] = cjk:sub(at + 1) .. cjk:rep(math.ceil(width * 1.25 / 22) + 1) .. cjk:sub(1, at)
      end
    end
    return ls
  end
  for _, size in ipairs({ { 80, 60, 0.6 }, { 240, 70, 1.5 }, { 380, 100, 2.2 } }) do
    for _, kind in ipairs({ "ascii", "cjk" }) do
      local buf, win = open_rb()
      vim.o.columns, vim.o.lines = size[1], size[2]
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, page(kind, size[1], size[2]))
      vim.cmd("redraw!")
      local bot = vim.fn.line("w$", win) - 1
      local name = ("%dx%d %s"):format(size[1], size[2], kind)
      -- a try is one page walked cold; the median of twelve, more while the host left too few clean ones
      local v3, line3 = budget_ms("B3 " .. name .. " (" .. (bot + 1) .. " lines)", function()
        local ctx = Render._rborder_ctx(win, buf, 0, bot)
        ctx.memo = vim.tbl_extend("force", ctx.memo, { cols = {} })
        local tok = PC.begin()
        for row = 0, bot do Render._rborder_cols(win, buf, row, ctx) end
        return PC.finish(tok, 1)
      end, 12, size[3])
      chk(("B3 a page of wrapped text never seen before, %s: at most %.1f ms (CPU)"):format(name, size[3]), PC.ok(v3), line3)
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
  vim.o.columns, vim.o.lines = 80, 60
end)

section("B2", function()
  local buf, win = open_rb()
  local v, line = budget_us("B2 _rborder_ctx", function() Render._rborder_ctx(win, buf, 0, 11) end, 40)
  chk("B2 _rborder_ctx takes at most 40 us (CPU, median of 20 batches of 100)", PC.ok(v), line)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- a long setcellwidths() table (icon fonts, ambiguous width characters) is read
-- by every redraw: the layout key names it by one Vim expression, not a table
-- walked in Lua. The best of three medians: a stall of the machine cannot fail it.
section("B2b", function()
  local buf, win = open_rb()
  local ranges = {}
  for i = 0, 399 do ranges[#ranges + 1] = { 0xE000 + i * 8, 0xE000 + i * 8 + 3, 2 } end
  local set_ok, set_err = pcall(vim.fn.setcellwidths, ranges)
  chk("B2b setcellwidths() takes 400 ranges", set_ok, set_err)
  -- outside a redraw cycle every call reads the table: 400 ranges are read, compared with the last table element
  -- by element, and no key string is built while they are the same
  local v, line = budget_us("B2b _rborder_ctx with 400 setcellwidths() ranges", function() Render._rborder_ctx(win, buf, 0, 11) end, 150)
  chk("B2b _rborder_ctx with 400 setcellwidths() ranges takes at most 150 us (CPU, median of 20 batches of 100)", PC.ok(v), line)
  -- inside a cycle (the provider's on_start) the table is read once, however many contexts the cycle makes
  local reads = 0
  local real = vim.fn.getcellwidths
  vim.fn.getcellwidths = function(...)
    reads = reads + 1
    return real(...)
  end
  local P = Render._rborder_provider
  P.on_start()
  Render._rborder_ctx(win, buf, 0, 11)
  Render._rborder_ctx(win, buf, 0, 11)
  Render._rborder_ctx(win, buf, 0, 11)
  P.on_end()
  local in_cycle = reads
  reads = 0
  Render._rborder_ctx(win, buf, 0, 11)
  Render._rborder_ctx(win, buf, 0, 11)
  local outside = reads
  -- the next cycle reads again, and sees a change
  local key_before = Render._rborder_ctx(win, buf, 0, 11).memo
  vim.fn.setcellwidths({})
  P.on_start()
  local key_after = Render._rborder_ctx(win, buf, 0, 11).memo
  P.on_end()
  vim.fn.getcellwidths = nil
  chk("B2b three contexts of one cycle read getcellwidths() once", in_cycle == 1, in_cycle)
  chk("B2b contexts outside a cycle read it each time", outside == 2, outside)
  chk("B2b a table that changed is another layout in the next cycle", key_before ~= key_after)
  vim.fn.setcellwidths({})
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

section("B4", function()
  local buf, nb, win, last1, last3, md = open_three("b4")
  local rs = CellMode.ranges(buf)
  local stray = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, -1, { details = true })) do
    if m[4].virt_text_pos == "right_align" then stray[#stray + 1] = m[2] end
  end
  chk("B4 after a render no border-namespace mark is a right_align mark (the provider draws the right border)",
    #stray == 0, vim.inspect(stray))
  chk("B4 Render.right_border_hl: the border color for both code cells",
    Render.right_border_hl(nb, 1) == "JupynvimBorder" and Render.right_border_hl(nb, 3) == "JupynvimBorder",
    vim.inspect({ Render.right_border_hl(nb, 1), Render.right_border_hl(nb, 3) }))
  chk("B4 Render.right_border_hl: nothing for the markdown cell", Render.right_border_hl(nb, 2) == nil,
    vim.inspect(Render.right_border_hl(nb, 2)))
  nb.cell_state["s1"] = nb.cell_state["s1"] or {}
  nb.cell_state["s1"].exec_state = "busy"
  Render.refresh_sync(nb, win)
  chk("B4 a running cell: the busy color", Render.right_border_hl(nb, 1) == "JupynvimBusy"
    and Render.right_border_hl(nb, 3) == "JupynvimBorder", vim.inspect(Render.right_border_hl(nb, 1)))
  nb.cell_state["s1"].exec_state = nil
  Render.refresh_sync(nb, win)
  chk("B4 idle again: the border color", Render.right_border_hl(nb, 1) == "JupynvimBorder")
  chk("B4 an index with no cell: nothing", Render.right_border_hl(nb, 9) == nil)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- ── walking ahead (R38) ─────────────────────────────────────────────────────
-- After a redraw the lines of the code cells are walked in idle time, in slices
-- (Render._rborder_warm_step is one), so that a page of new text is a table
-- lookup. The tests step it by hand: nothing here waits for a timer, except the
-- ones that read what the timer does and does not do.
local warm_n = 0
-- a notebook of the given snapshot cells in the current 80x30 window, rendered
local function open_warm(cells)
  warm_n = warm_n + 1
  vim.cmd("silent! only")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local nb = Notebook.create(buf, TMPD .. "/warm" .. warm_n .. ".ipynb", "sess", { cells = cells })
  J._populate_buffer(nb)
  CellMode.attach(buf, J)
  local win = vim.api.nvim_get_current_win()
  vim.wo[win].smoothscroll = false   -- the window keeps it from the sections that set it
  vim.o.columns, vim.o.lines = 80, 30
  vim.fn.line("w$", win)
  Render.refresh_sync(nb, win)
  vim.cmd("redraw!")
  return buf, nb, win
end
-- slices until the pass says it is done; false if it still has work after 100,000 (a pass that never ends)
-- The lines a redraw left for the redraw that follows (its walk budget, D12) are drawn by that one: let the
-- scheduled completion redraws run, as the event loop does for a user.
local function settle_completion()
  for _ = 1, 100 do
    if not Render._rborder_completing() then return end
    vim.wait(20)
    vim.cmd("redraw")
  end
end
local function warm_to_end()
  settle_completion()
  for _ = 1, 100000 do
    if not Render._rborder_warm_step() then
      settle_completion()
      return true
    end
  end
  return false
end
-- open_warm, then the passes it started in the layouts the window had for a moment ended and one
-- pass run in the window's own layout, so that what a test does next meets a finished pass of it
local function open_warm_settled(cells)
  local buf, nb, win = open_warm(cells)
  warm_to_end()
  Render._rborder_forget()
  vim.cmd("redraw!")
  warm_to_end()
  return buf, nb, win
end
-- is the text of buffer row `row` in the memo of the window's layout?
local function known(win, buf, row)
  local text = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
  return Render._rborder_ctx(win, buf, 0, 0).memo.cols[Render._rborder_key(text)] ~= nil
end
local function memo_count(win, buf)
  local n = 0
  for _ in pairs(Render._rborder_ctx(win, buf, 0, 0).memo.cols) do n = n + 1 end
  return n
end
-- how many of the rows first to last (0-based) are known
local function known_in(win, buf, first, last)
  local n = 0
  for row = first, last do if known(win, buf, row) then n = n + 1 end end
  return n
end

local WARM_WORDS = { "training", "the", "model", "on", "data", "takes", "a", "while", "so", "we", "log", "validation", "loss",
  "per", "epoch", "and", "keep", "best", "weights" }
-- `tag`, the number and about 200 cells of text: no two lines alike (seeded by the number)
local function warm_line(tag, i)
  local p, n, seed = { ("%s%d = "):format(tag, i) }, 0, i * 7919 + #tag
  while n < 200 do
    seed = (seed * 75 + 74) % 65537
    local w = WARM_WORDS[seed % #WARM_WORDS + 1]
    p[#p + 1] = w
    n = n + #w + 1
  end
  return table.concat(p, " ")
end
-- the base notebook of R38: a code cell of 300 lines with a stream output of one
-- line of 500 characters, a markdown cell of 20 lines of 200 characters, a code
-- cell of 300 lines
local function warm_cells()
  local a, b, m = {}, {}, {}
  for i = 1, 300 do a[i] = warm_line("x", i) end
  for i = 1, 300 do b[i] = warm_line("y", i) end
  for i = 1, 20 do m[i] = warm_line("m", i):sub(1, 200) end
  return {
    { id = "w1", cell_type = "code", source = table.concat(a, "\n"), execution_count = 1,
      outputs = { { output_type = "stream", name = "stdout", text = string.rep("o", 500) .. "\n" } } },
    { id = "w2", cell_type = "markdown", source = table.concat(m, "\n") },
    { id = "w3", cell_type = "code", source = table.concat(b, "\n"), outputs = {} },
  }
end

-- one R38 check in its own section, the warm-up on and the memo empty, both left as they were found
local function warm_section(name, fn)
  section(name, function()
    Render._rborder_warm_on = true
    Render._rborder_forget()
    local ok, err = pcall(fn)
    -- nothing left running for the next section: the passes end with their buffers
    vim.cmd("silent! only")
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if b ~= vim.api.nvim_get_current_buf() then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
    end
    pcall(warm_to_end)
    Render._rborder_warm_on = false
    Render._rborder_forget()
    vim.o.columns, vim.o.lines = 80, 60
    if not ok then error(err, 0) end
  end)
end

section("R38 hooks", function()
  chk("R38 the warm-up's hooks exist", type(Render._rborder_warm_step) == "function"
    and type(Render._rborder_warming) == "function" and type(Render._rborder_forget) == "function"
    and type(Render._rborder_passes) == "number" and Render._rborder_warm_on == false)
end)

warm_section("R38a", function()
  local buf, nb, win = open_warm(warm_cells())
  -- the open drew the window before its gutter had its width, so it may have started more than one;
  -- a redraw with nothing known starts one
  warm_to_end()
  Render._rborder_forget()
  local before = Render._rborder_passes
  vim.cmd("redraw!")
  chk("R38a a redraw starts one pass", Render._rborder_passes == before + 1 and Render._rborder_warming() == true,
    ("passes %d, warming %s"):format(Render._rborder_passes - before, tostring(Render._rborder_warming())))
  local rs = CellMode.ranges(buf)
  chk("R38a the notebook is the one planned: code, output, markdown, code", rs[1].stop == 300 and rs[1].out_sep == 300
    and rs[2].stop - rs[2].start == 20 and rs[3].stop - rs[3].start == 300,
    vim.inspect(rs))
  warm_to_end()
  chk("R38a the pass is done", Render._rborder_warming() == false)
  chk("R38a every line of the first code cell is known", known_in(win, buf, rs[1].start, rs[1].stop - 1) == 300,
    known_in(win, buf, rs[1].start, rs[1].stop - 1))
  chk("R38a every line of the second code cell is known", known_in(win, buf, rs[3].start, rs[3].stop - 1) == 300,
    known_in(win, buf, rs[3].start, rs[3].stop - 1))
  chk("R38a the output's line is not (the provider draws no border on it)", not known(win, buf, rs[1].out_sep + 1)
    and vim.api.nvim_buf_get_lines(buf, rs[1].out_sep, rs[1].out_sep + 2, false)[2]:find("ooooo", 1, true) ~= nil)
  chk("R38a no line of the markdown cell is (it is rendered, not boxed)", known_in(win, buf, rs[2].start, rs[2].stop - 1) == 0,
    known_in(win, buf, rs[2].start, rs[2].stop - 1))
  local ctx = Render._rborder_ctx(win, buf, 0, vim.api.nvim_buf_line_count(buf) - 1)
  local walks = Render._rborder_walks
  for row = 0, vim.api.nvim_buf_line_count(buf) - 1 do
    if row < rs[1].stop or (row >= rs[3].start and row < rs[3].stop) then Render._rborder_cols(win, buf, row, ctx) end
  end
  chk("R38a the code cells' rows after it walk nothing", Render._rborder_walks == walks, Render._rborder_walks - walks)
end)

warm_section("R38b", function()
  local buf, nb, win = open_warm(warm_cells())
  chk("R38b the pass ends: its slices run out", warm_to_end())
  chk("R38b it stops: nothing is warming and a step says so", Render._rborder_warming() == false
    and Render._rborder_warm_step() == false)
  local passes = Render._rborder_passes
  -- no line is walked but the first one of a view that a smooth scroll cut (it is walked
  -- as drawn, and never kept)
  local function quiet(what, keys)
    local walks = Render._rborder_walks
    if keys then vim.cmd("normal! " .. vim.api.nvim_replace_termcodes(keys, true, true, true)) end
    vim.cmd("redraw!")
    local cut = Render._rborder_ctx(win, buf, 0, 0).skip > 0 and 1 or 0
    chk("R38b " .. what .. " starts no pass and walks no line",
      Render._rborder_passes == passes and Render._rborder_walks - walks <= cut and Render._rborder_warming() == false,
      ("passes %d, walks %d (cut first row %d), warming %s"):format(Render._rborder_passes - passes,
        Render._rborder_walks - walks, cut, tostring(Render._rborder_warming())))
  end
  quiet("a redraw")
  quiet("<C-f>", "<C-f>")
  quiet("G", "G")
  quiet("gg", "gg")
  quiet("<C-d>", "<C-d>")
  quiet("<C-u>", "<C-u>")
  quiet("a jump to line 200", "200G")
end)

warm_section("R38c", function()
  -- 2,000 lines of Thai of 200 cells each: the pass takes many slices, none long
  local thai = { "\u{e01}\u{e32}\u{e23}\u{e1d}\u{e36}\u{e01}\u{e2d}\u{e1a}\u{e23}\u{e21}", "\u{e42}\u{e21}\u{e40}\u{e14}\u{e25}",
    "\u{e43}\u{e0a}\u{e49}\u{e40}\u{e27}\u{e25}\u{e32}", "\u{e14}\u{e31}\u{e07}\u{e19}\u{e31}\u{e49}\u{e19}\u{e40}\u{e23}\u{e32}\u{e08}\u{e36}\u{e07}",
    "\u{e1a}\u{e31}\u{e19}\u{e17}\u{e36}\u{e01}", "\u{e04}\u{e48}\u{e32}\u{e04}\u{e27}\u{e32}\u{e21}\u{e2a}\u{e39}\u{e0d}\u{e40}\u{e2a}\u{e35}\u{e22}",
    "\u{e17}\u{e38}\u{e01}\u{e23}\u{e2d}\u{e1a}", "\u{e41}\u{e25}\u{e30}\u{e40}\u{e01}\u{e47}\u{e1a}" }
  local lines, seed = {}, 3
  for i = 1, 2000 do
    local p, n = { ("# %d "):format(i) }, 0
    while n < 200 do
      seed = (seed * 75 + 74) % 65537
      local w = thai[seed % #thai + 1]
      p[#p + 1] = w
      n = n + vim.fn.strdisplaywidth(w)
    end
    lines[i] = table.concat(p)
  end
  local buf, nb, win = open_warm({ { id = "t1", cell_type = "code", source = table.concat(lines, "\n"), outputs = {} } })
  local best, steps_n = math.huge, 0
  for _ = 1, 3 do
    Render._rborder_forget()
    vim.cmd("redraw!")
    local times = {}
    while true do
      local t0 = vim.uv.hrtime()
      local more = Render._rborder_warm_step()
      times[#times + 1] = (vim.uv.hrtime() - t0) / 1e6
      if not more then break end
    end
    table.sort(times)
    steps_n = #times
    best = math.min(best, times[math.ceil(#times * 0.95)])
    if best <= 1 then break end
  end
  chk("R38c a pass takes more than one step", steps_n > 1, steps_n)
  tchk("R38c the steps' p95 is at most 1 ms (best of 3 passes)", best <= PC.limit(1), ("%.3f ms (limit %.3f ms)"):format(best, PC.limit(1)))
  io.write(("  R38c measured p95 %.3f ms over %d steps\n"):format(best, steps_n))
end)

warm_section("R38d", function()
  local buf, nb, win = open_warm_settled(warm_cells())
  vim.bo[buf].modifiable = true
  local passes, walks = Render._rborder_passes, Render._rborder_walks
  -- typing: a shown line is changed, the view stays
  local text = vim.api.nvim_buf_get_lines(buf, 3, 4, false)[1]
  vim.api.nvim_buf_set_text(buf, 3, #text, 3, #text, { " edited" })
  vim.cmd("redraw!")
  chk("R38d an edit of a shown line starts no pass", Render._rborder_passes == passes and Render._rborder_warming() == false,
    Render._rborder_passes - passes)
  chk("R38d the edited line is walked as it is drawn, and no other", Render._rborder_walks == walks + 1, Render._rborder_walks - walks)
  -- the look at the notebook after an edit waits for idle: it starts at the next
  -- redraw that moves the view, and no slice runs before RB_WARM_IDLE (300 ms)
  local steps, pass_walks = 0, 0
  local step = Render._rborder_warm_step
  Render._rborder_warm_step = function()
    steps = steps + 1
    local before = Render._rborder_walks
    local more = step()
    pass_walks = pass_walks + Render._rborder_walks - before
    return more
  end
  local fewest = math.huge
  local started, idle_ms
  for try = 1, 3 do
    vim.api.nvim_buf_set_text(buf, 4, #vim.api.nvim_buf_get_lines(buf, 4, 5, false)[1], 4, #vim.api.nvim_buf_get_lines(buf, 4, 5, false)[1], { "." })
    vim.cmd("redraw!")
    local p0 = Render._rborder_passes
    vim.cmd([[execute "normal! \<C-d>"]])
    vim.cmd("redraw!")
    started = Render._rborder_passes == p0 + 1
    if started then idle_ms = Render._rborder_warm_wait() end
    steps = 0
    vim.wait(100)
    fewest = math.min(fewest, steps)
    local ended = vim.wait(3000, function() return not Render._rborder_warming() end, 5)
    tchk("R38d try " .. try .. ": the pass after the edit ends by itself", ended)
    vim.cmd("normal! gg")
    vim.cmd("redraw!")
    if fewest == 0 then break end
  end
  Render._rborder_warm_step = step
  chk("R38d a scroll after an edit starts a pass", started)
  chk("R38d which waits the long time (RB_WARM_IDLE)", idle_ms == 300, idle_ms)
  chk("R38d and no slice ran in the first 100 ms (best of 3)", fewest == 0, fewest)
  -- what the pass walks is what no memo has: the lines it finds changed (drawn already: none), a first
  -- row a smooth scroll cut (kept by the draw of the edit when it was shown): an unchanged line is a lookup
  chk("R38d the pass walked no unchanged line of the 600 (at most 3 walks in all its steps)", pass_walks <= 3, pass_walks)
end)

warm_section("R38e", function()
  local buf, nb, win = open_warm(warm_cells())
  warm_to_end()
  local memo = Render._rborder_ctx(win, buf, 0, 0).memo
  local passes = Render._rborder_passes
  vim.o.columns = 100
  vim.cmd("redraw!")
  chk("R38e a width change starts a pass", Render._rborder_passes == passes + 1 and Render._rborder_warming() == true,
    Render._rborder_passes - passes)
  chk("R38e in another memo", Render._rborder_ctx(win, buf, 0, 0).memo ~= memo)
  warm_to_end()
  local rs = CellMode.ranges(buf)
  chk("R38e to its end every code line is known in the new memo",
    known_in(win, buf, rs[1].start, rs[1].stop - 1) == 300 and known_in(win, buf, rs[3].start, rs[3].stop - 1) == 300,
    known_in(win, buf, rs[1].start, rs[1].stop - 1) .. " " .. known_in(win, buf, rs[3].start, rs[3].stop - 1))
end)

warm_section("R38f", function()
  -- 10,000 lines of 300 characters, three megabytes of text: a pass adds half the memo at most
  local body = {}
  for i = 1, 10000 do body[i] = ("x%05d = '"):format(i) .. string.rep("word and more ", 21) .. "'" end
  local buf, nb, win = open_warm({ { id = "f1", cell_type = "code", source = table.concat(body, "\n"), execution_count = 1, outputs = {} } })
  warm_to_end()
  chk("R38f the pass ends by itself", Render._rborder_warming() == false)
  local n = memo_count(win, buf)
  chk("R38f with at most 2,500 lines known", n > 0 and n <= 2500, n)
  chk("R38f the lines nearest the view are known", known(win, buf, 0) and known(win, buf, 100) and known(win, buf, 500))
  chk("R38f the far ones are not", not known(win, buf, 9999) and not known(win, buf, 6000))
  local walks, passes = Render._rborder_walks, Render._rborder_passes
  vim.cmd("redraw!")
  chk("R38f a redraw of the view walks nothing and starts no pass", Render._rborder_walks == walks and Render._rborder_passes == passes,
    Render._rborder_walks - walks)
  vim.cmd("normal! G")
  vim.cmd("redraw!")
  chk("R38f G: the lines there are walked as they are drawn", Render._rborder_walks > walks, Render._rborder_walks - walks)
  -- (the gutter is a cell wider from line 10,000 on, so this redraw may start a second pass, in the layout that has it)
  chk("R38f and a new pass starts from them", Render._rborder_passes > passes and Render._rborder_warming() == true,
    Render._rborder_passes - passes)
  warm_to_end()
  chk("R38f it ends too", Render._rborder_warming() == false)
  local top = vim.fn.line("w0", win) - 1
  chk("R38f the rows above G are known", known(win, buf, top - 1) and known(win, buf, top - 100) and known(win, buf, top - 400),
    tostring(known(win, buf, top - 1)) .. " " .. tostring(known(win, buf, top - 100)))
end)

warm_section("R38l", function()
  -- a notebook a pass cannot finish (990 lines of 1,100 characters: more than the 1 MiB it may add, and
  -- under 1,000 lines so that the gutter keeps its width) and a view that goes past what it reached,
  -- the text as it was: the next pass starts after the short wait (RB_WARM_WAIT, 20 ms), not the one
  -- that follows an edit (RB_WARM_IDLE, 300 ms), so that scrolling on finds the page after the next
  -- key walked. A loaded machine can be late: three tries.
  local body = {}
  for i = 1, 990 do body[i] = ("x%04d = '"):format(i) .. string.rep("word and more ", 79) .. "'" end
  local cells = { { id = "l1", cell_type = "code", source = table.concat(body, "\n"), execution_count = 1, outputs = {} } }
  local best_steps, valid, wait_ms, step = 0, false, nil, Render._rborder_warm_step
  for try = 1, 3 do
    Render._rborder_forget()
    local buf, nb, win = open_warm_settled(cells)
    if try == 1 then
      chk("R38l the pass stopped at its size limit: the far end is not known", not known(win, buf, 989) and known(win, buf, 0))
    end
    local memo = Render._rborder_ctx(win, buf, 0, 0).memo
    local steps, passes = 0, Render._rborder_passes
    Render._rborder_warm_step = function() steps = steps + 1 return step() end
    vim.cmd("normal! G")
    vim.cmd("redraw!")
    -- one new pass, in the same layout: a pass for another layout (the gutter moved for a moment) starts
    -- after the short wait whatever the rule, and says nothing about it
    valid = Render._rborder_ctx(win, buf, 0, 0).memo == memo and Render._rborder_passes == passes + 1
      and Render._rborder_warming() == true
    wait_ms = Render._rborder_warm_wait()
    vim.wait(250, function() return steps > 0 end, 5)
    Render._rborder_warm_step = step
    best_steps = math.max(best_steps, steps)
    warm_to_end()
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    if valid and steps > 0 then break end
  end
  chk("R38l the view went past the reach in the same layout, a pass started", valid)
  chk("R38l a pass for a view past the reach, with no edit since, waits the short time (RB_WARM_WAIT)", wait_ms == 20, wait_ms)
  tchk("R38l and runs a slice within 250 ms", best_steps > 0, best_steps)
end)

warm_section("R38g", function()
  local buf, nb, win = open_warm(warm_cells())
  Render._rborder_forget()
  local rs = CellMode.ranges(buf)
  vim.api.nvim_win_set_cursor(win, { 150, 0 })
  vim.cmd("normal! zt")
  vim.cmd("redraw!")
  local top, bot = vim.fn.line("w0", win) - 1, vim.fn.line("w$", win) - 1
  chk("R38g the view is in the middle of the first code cell", top > 100 and bot < 250, top .. " " .. bot)
  chk("R38g before a step the rows beside the view are not known", not known(win, buf, bot + 1) and not known(win, buf, top - 1))
  -- nearest first: a step takes rows from the view outwards (below it first, then above it, a block
  -- of rows each way), so when the row over the view is known the rows under it are, and the
  -- cell's own ends are far behind
  local steps = 0
  while not known(win, buf, top - 1) and steps < 30 do
    Render._rborder_warm_step()
    steps = steps + 1
  end
  chk("R38g a few steps reach the row over the view", known(win, buf, top - 1) and steps >= 2 and steps < 30, steps)
  chk("R38g by then the row under the view is known too", known(win, buf, bot + 1), tostring(known(win, buf, bot + 1)))
  chk("R38g and not the first line of the cell nor its last", not known(win, buf, rs[1].start) and not known(win, buf, rs[1].stop - 1))
  warm_to_end()
  chk("R38g to its end every line of the cell is known, the one at the view's lower edge too",
    known_in(win, buf, rs[1].start, rs[1].stop - 1) == 300, known_in(win, buf, rs[1].start, rs[1].stop - 1))
end)

warm_section("R38g2", function()
  -- a view whose first line a smooth scroll cut: that line is walked as it is drawn and not kept, so
  -- the pass takes it
  local buf, nb, win = open_warm(warm_cells())
  vim.wo[win].smoothscroll = true
  Render._rborder_forget()
  vim.api.nvim_win_set_cursor(win, { 150, 0 })
  vim.cmd("normal! zt")
  vim.cmd([[execute "normal! \<C-e>"]])
  vim.cmd("redraw!")
  local ctx = Render._rborder_ctx(win, buf, 0, 0)
  local top = vim.fn.line("w0", win) - 1
  chk("R38g2 the view's first line is cut by a smooth scroll", ctx.skip > 0 and top == 149, ("skip %d, top %d"):format(ctx.skip, top))
  chk("R38g2 that line is not kept by the draw", not known(win, buf, top))
  warm_to_end()
  chk("R38g2 the pass keeps it", known(win, buf, top))
  -- what the view's cut says of its own first line says nothing of the rows a pass walks
  local rs = CellMode.ranges(buf)
  chk("R38g2 and every other line of the cell, with the view still cut",
    known_in(win, buf, rs[1].start, rs[1].stop - 1) == 300, known_in(win, buf, rs[1].start, rs[1].stop - 1))
end)

warm_section("R38h", function()
  -- a pass left half done under a notebook's window, then the window, the buffer or what the window shows goes
  local function half_done()
    local buf, nb, win = open_warm(warm_cells())
    chk("R38h a step runs and the pass has work left", Render._rborder_warm_step() == true and Render._rborder_warming() == true)
    return buf, win
  end
  local function ends(what)
    local ok, err = pcall(warm_to_end)
    chk("R38h " .. what .. ": the steps raise nothing and the warm-up is over", ok and Render._rborder_warming() == false, err)
  end
  local b1, w1 = half_done()
  vim.cmd("new")                                  -- another window, so that the notebook's can close
  vim.api.nvim_win_close(w1, true)
  chk("R38h the notebook's window is gone", not vim.api.nvim_win_is_valid(w1))
  ends("the window closed")
  local b2, w2 = half_done()
  vim.cmd("new")
  vim.api.nvim_set_current_win(w2)
  vim.api.nvim_buf_delete(b2, { force = true })
  chk("R38h the notebook's buffer is gone", not vim.api.nvim_buf_is_valid(b2))
  ends("the buffer deleted")
  local b3, w3 = half_done()
  local plain = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_win_set_buf(w3, plain)
  ends("another buffer shown")
  -- and a notebook shown in the window afterwards gets its pass
  local before = Render._rborder_passes
  local b4 = open_warm(warm_cells())
  chk("R38h the window takes a new pass for a new notebook", Render._rborder_passes > before and Render._rborder_warming() == true)
end)

warm_section("R38i", function()
  local buf, nb, win = open_warm(warm_cells())
  warm_to_end()
  local rs = CellMode.ranges(buf)
  local sig = nb._rborder_sig
  local passes = Render._rborder_passes
  -- a code cell's edit box adds no boxed cell: the set is the same
  vim.api.nvim_win_set_cursor(win, { 5, 0 })
  CellMode.enter_edit(buf)
  Render.refresh_sync(nb, win)
  vim.cmd("redraw!")
  chk("R38i a code cell's edit box leaves nb._rborder_sig as it was", nb._rborder_sig == sig, tostring(sig) .. " -> " .. tostring(nb._rborder_sig))
  chk("R38i and starts no pass", Render._rborder_passes == passes and Render._rborder_warming() == false, Render._rborder_passes - passes)
  CellMode.enter_command(buf)
  Render.refresh_sync(nb, win)
  vim.cmd("redraw!")
  -- a markdown cell's edit box boxes it: its lines get a border, so they are warmed
  rs = CellMode.ranges(buf)
  vim.api.nvim_win_set_cursor(win, { rs[2].start + 1, 0 })
  chk("R38i the markdown cell's lines are not known before its edit box", known_in(win, buf, rs[2].start, rs[2].stop - 1) == 0)
  passes = Render._rborder_passes
  CellMode.enter_edit(buf)
  Render.refresh_sync(nb, win)
  vim.cmd("redraw!")
  chk("R38i a markdown cell's edit box changes nb._rborder_sig", nb._rborder_sig ~= sig, tostring(sig) .. " -> " .. tostring(nb._rborder_sig))
  chk("R38i and starts a pass", Render._rborder_passes == passes + 1 and Render._rborder_warming() == true, Render._rborder_passes - passes)
  warm_to_end()
  rs = CellMode.ranges(buf)
  chk("R38i to its end the markdown cell's lines are known", known_in(win, buf, rs[2].start, rs[2].stop - 1) == rs[2].stop - rs[2].start,
    known_in(win, buf, rs[2].start, rs[2].stop - 1))
end)

warm_section("R38j", function()
  local buf, nb, win = open_warm(warm_cells())
  warm_to_end()
  local passes = Render._rborder_passes
  -- nothing is kept for nowrap, so nothing is warmed; a fresh memo would start a pass if it were
  Render._rborder_forget()
  vim.wo[win].wrap = false
  vim.cmd("redraw!")
  chk("R38j nowrap starts no pass", Render._rborder_passes == passes and Render._rborder_warming() == false, Render._rborder_passes - passes)
  vim.wo[win].wrap = true
  vim.cmd("redraw!")
  chk("R38j wrap again does", Render._rborder_passes == passes + 1 and Render._rborder_warming() == true)
end)

warm_section("R38k", function()
  local buf, nb, win = open_warm(warm_cells())
  Render._rborder_forget()
  -- a line far from the view has an inline mark: its marks are read where it is drawn, not walked ahead
  local ns = vim.api.nvim_create_namespace("cbx_warm_hint")
  local target = 250
  vim.api.nvim_buf_set_extmark(buf, ns, target, 20, { virt_text = { { "<hint>", "Comment" } }, virt_text_pos = "inline" })
  vim.cmd("redraw!")
  local n0, walks = memo_count(win, buf), Render._rborder_walks
  warm_to_end()
  local n1 = memo_count(win, buf)
  chk("R38k the pass knows lines beyond the view", n1 - n0 > 100, n1 - n0)
  chk("R38k it walked the lines it knows and no more: not the one with the mark", Render._rborder_walks - walks == n1 - n0,
    ("%d walks, %d lines known"):format(Render._rborder_walks - walks, n1 - n0))
  chk("R38k that line is not in the memo", not known(win, buf, target))
  vim.api.nvim_win_set_cursor(win, { target + 1, 0 })
  vim.cmd("normal! zt")
  vim.cmd("redraw!")
  local top = vim.fn.line("w0", win) - 1
  local ctx = Render._rborder_ctx(win, buf, top, vim.fn.line("w$", win) - 1)
  local marks = Render._rborder_cols(win, buf, target, ctx)
  chk("R38k with the view on it the line still has its marks", #marks > 0, vim.inspect(marks))
end)

-- an edit of a shown line (the first one), which a key makes
local function warm_edit(buf, win)
  local row = vim.fn.line("w0", win) - 1
  vim.api.nvim_buf_set_text(buf, row, 0, row, 0, { "x" })
end
-- the look over an edited notebook pending, with its long wait: an edit, then the view moved
-- (from the first line the first <C-e> only takes the filler row)
local function warm_look_pending(buf, win)
  warm_edit(buf, win)
  vim.cmd([[execute "normal! \<C-e>\<C-e>"]])
  vim.cmd("redraw")
end

-- B7: no slice between keys typed 100 ms apart. A look over an edited notebook is pending and
-- twelve keys come, each an edit of a shown line and a move of the view, as typing a new line at
-- the window's foot does. What keeps the slices out: every redraw puts the timer off, and a pass
-- that a moved view starts again keeps its long wait. Best of 3: a stall of over 300 ms between
-- two keys lets a slice through honestly.
warm_section("R38m", function()
  local buf, _, win = open_warm_settled(warm_cells())
  vim.wait(50)   -- stepping by hand leaves a timer armed: let it run out
  vim.bo[buf].modifiable = true
  local step, steps = Render._rborder_warm_step, 0
  Render._rborder_warm_step = function()
    steps = steps + 1
    return step()
  end
  local fewest, pending, ended, wait = math.huge, true, true, nil
  for _ = 1, 3 do
    warm_look_pending(buf, win)
    pending = pending and Render._rborder_warming()
    wait = Render._rborder_warm_wait()
    steps = 0
    for _ = 1, 12 do
      vim.wait(100)
      warm_edit(buf, win)
      vim.cmd([[execute "normal! \<C-e>"]])
      vim.cmd("redraw")
    end
    fewest = math.min(fewest, steps)
    ended = vim.wait(3000, function() return not Render._rborder_warming() end, 5) and ended
    if fewest == 0 then break end
    vim.cmd("normal! gg")
    vim.cmd("redraw")
    vim.wait(3000, function() return not Render._rborder_warming() end, 5)
  end
  Render._rborder_warm_step = step
  chk("R38m the look over the edited notebook is pending", pending)
  chk("R38m with the long wait", wait == 300, wait)
  chk("R38m no slice between twelve keys 100 ms apart (best of 3)", fewest == 0, fewest)
  tchk("R38m and the pass ends by itself once they stop", ended)
end)

-- A slice on its way when a key comes: the timer has fired and its tick waits behind the key in
-- the queue, so the key's redraw puts the timer off first. The tick then runs nothing and leaves the
-- timer where the redraw put it. Both timers come due while the loop is held up here, the key's
-- first, and that is the order they fire and their callbacks run in. Best of 3, as R38m.
warm_section("R38n", function()
  local buf, _, win = open_warm_settled(warm_cells())
  vim.wait(50)
  vim.bo[buf].modifiable = true
  local step, steps = Render._rborder_warm_step, 0
  local fewest, keyed, wait = math.huge, false, nil
  for _ = 1, 3 do
    warm_look_pending(buf, win)
    wait = Render._rborder_warm_wait()
    step()   -- as a running pass has it: the next slice due in RB_WARM_GAP
    local timer = vim.uv.new_timer()
    timer:start(0, 0, vim.schedule_wrap(function()
      warm_edit(buf, win)
      vim.cmd("redraw")
      keyed = true
    end))
    local t0 = vim.uv.hrtime()
    while vim.uv.hrtime() - t0 < 6e6 do end
    steps = 0
    Render._rborder_warm_step = function()
      steps = steps + 1
      return step()
    end
    vim.wait(100)
    Render._rborder_warm_step = step
    timer:close()
    fewest = math.min(fewest, steps)
    vim.wait(3000, function() return not Render._rborder_warming() end, 5)
    if fewest == 0 then break end
    vim.cmd("normal! gg")
    vim.cmd("redraw")
    vim.wait(3000, function() return not Render._rborder_warming() end, 5)
  end
  chk("R38n the key came, with the long wait pending", keyed and wait == 300, tostring(keyed) .. " " .. tostring(wait))
  chk("R38n a tick queued behind a key's redraw runs no slice (best of 3)", fewest == 0, fewest)
end)

-- The slices of a running pass leave the loop to everything else: the next comes RB_WARM_GAP
-- after the last, not straight after it. A timer that rounds to the millisecond can come up to
-- one early, a timer asked for 0 ms comes in microseconds.
warm_section("R38o", function()
  open_warm_settled(warm_cells())
  vim.wait(50)
  Render._rborder_forget()
  vim.cmd("redraw!")
  local step, stamps = Render._rborder_warm_step, {}
  Render._rborder_warm_step = function()
    local from = vim.uv.hrtime()
    local more = step()
    stamps[#stamps + 1] = { from, vim.uv.hrtime() }
    return more
  end
  local ended = vim.wait(3000, function() return not Render._rborder_warming() end, 1)
  Render._rborder_warm_step = step
  local gaps = {}
  for i = 2, #stamps do gaps[#gaps + 1] = (stamps[i][1] - stamps[i - 1][2]) / 1e6 end
  table.sort(gaps)
  chk("R38o the pass ran in slices", #gaps > 5, #gaps)
  tchk("R38o and ended within 3 s", ended)
  local median = gaps[math.ceil(#gaps / 2)] or 0
  chk("R38o the slices are apart: the median gap is at least 0.5 ms", median >= 0.5, ("%.3f ms"):format(median))
  io.write(("  R38o measured median gap %.3f ms over %d slices\n"):format(median, #gaps))
end)

-- A slice long enough for whole blocks goes below and above the view in turn, block by block.
-- The rows here are too many for one slice and the clock is the test's own, one microsecond a look,
-- so what a slice covers does not hang on the machine's load.
warm_section("R38p", function()
  local a = {}
  for i = 1, 1000 do a[i] = warm_line("p", i) end
  local buf, _, win = open_warm({ { id = "p1", cell_type = "code", source = table.concat(a, "\n"), execution_count = 1, outputs = {} } })
  Render._rborder_forget()
  vim.api.nvim_win_set_cursor(win, { 500, 0 })
  vim.cmd("normal! zt")
  vim.cmd("redraw!")
  local top, bot = vim.fn.line("w0", win) - 1, vim.fn.line("w$", win) - 1
  local real, now = vim.uv.hrtime, 0
  vim.uv.hrtime = function()
    now = now + 1000
    return now
  end
  local ok, err = pcall(Render._rborder_warm_step)
  vim.uv.hrtime = real
  chk("R38p the slice ran", ok, err)
  chk("R38p whole blocks were taken below the view", known(win, buf, bot + 100))
  chk("R38p and above it, in the same slice", known(win, buf, top - 100), top)
  chk("R38p no further than the slice's share of each way", not known(win, buf, bot + 350) and not known(win, buf, top - 350))
end)

-- A memo cleared since a pass ended: the view moved inside what the pass reached finds the rows
-- gone, so a new pass starts. The memo fills past its size with lines the first pass left, of a size
-- that reach the limit in a few rows.
warm_section("R38q", function()
  local a = {}
  for i = 1, 300 do a[i] = warm_line("q", i) end
  for i = 1, 20 do a[300 + i] = warm_line("big", i) .. string.rep("z ", 60000) end
  local buf, _, win = open_warm_settled({ { id = "q1", cell_type = "code", source = table.concat(a, "\n"), execution_count = 1, outputs = {} } })
  chk("R38q the pass left the end of the notebook", Render._rborder_warming() == false and known(win, buf, 200) and not known(win, buf, 319))
  for row = 300, 319 do
    Render._rborder_cols(win, buf, row, Render._rborder_ctx(win, buf, row, row))
  end
  chk("R38q the memo was cleared", not known(win, buf, 200))
  local passes = Render._rborder_passes
  vim.cmd([[execute "normal! \<C-e>\<C-e>"]])
  vim.cmd("redraw")
  chk("R38q a view moved inside what the pass reached starts a new one", Render._rborder_passes == passes + 1, Render._rborder_passes - passes)
  warm_to_end()
  chk("R38q and it knows those rows again", known(win, buf, 200))
end)

-- A pass names its memo and does not hold it: a memo let go is gone, whatever passes there are.
warm_section("R38r", function()
  local buf, _, win = open_warm_settled(warm_cells())
  local weak = setmetatable({}, { __mode = "v" })
  weak[1] = Render._rborder_ctx(win, buf, 0, 0).memo
  Render._rborder_forget()
  collectgarbage("collect")
  collectgarbage("collect")
  chk("R38r a memo that was let go is not kept by the window's pass", weak[1] == nil)
end)

-- ── concealed text at a row's end (R51) ─────────────────────────────────────
-- Conceal never moves a row's end, it only empties cells at it: a row the walk reads full is drawn short by the
-- cells its concealed text gives back, and its last cell is then blank, where the border goes. Four sources
-- (window matches, extmarks, syntax items, a treesitter query), at 60 and 80 columns, each read against the
-- screen itself: a screen row has a mark exactly when its last cell is blank.
section("R51", function()
  local ns = vim.api.nvim_create_namespace("cbx_conceal")
  local function lua_lines(W)
    local a = string.rep("a", W - 15)
    return {
      "local " .. a .. " = lambda",                                         -- 1: fills its row, lambda at its end
      "local " .. a .. " = lamb_a",                                         -- 2: fills its row, nothing to conceal
      "local p = lambda local " .. string.rep("q", 2 * W - 27) .. " = 1",    -- 3: two full rows, lambda in the first
      "local " .. string.rep("a", W - 12) .. " = lambda local zz = 1",      -- 4: lambda over the row end
      "lambda = " .. string.rep("b", W - 9),                                -- 5: fills its row, lambda at its start
      "x = lambda",                                                         -- 6: one short row
      "local m = lambda local " .. string.rep("n", W - 24) .. " = 1 lambda = " .. string.rep("c", 2 * W - 40), -- 7: three rows, two lambdas
      "local last = 1",                                                     -- 8: the cursor's line
    }
  end
  -- a window of `cols` columns with the notebook window's statuscolumn and the rows of `lines` (the layout of a
  -- plain wrapped line: no 'linebreak', no 'showbreak')
  local function open_win(cols, lines)
    vim.cmd("silent! only")
    vim.o.columns, vim.o.lines = cols, 40
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.cmd("setlocal nolist signcolumn=no wrap nolinebreak nobreakindent breakindentopt= showbreak= nofoldenable nonumber norelativenumber tabstop=8")
    vim.wo.statuscolumn = "%#LineNr#123456 "
    vim.wo.conceallevel = 2
    vim.wo.concealcursor = ""
    vim.cmd("redraw!")
    return buf, vim.api.nvim_get_current_win()
  end
  local sources = {
    match = function(buf, win, lines)
      vim.fn.clearmatches(win)
      vim.fn.matchadd("Conceal", "lambda", 10, -1, { conceal = "\u{3bb}", window = win })
    end,
    extmark = function(buf, win, lines)
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
      for r, t in ipairs(lines) do
        local from = 1
        while true do
          local c = t:find("lambda", from, true)
          if not c then break end
          vim.api.nvim_buf_set_extmark(buf, ns, r - 1, c - 1, { end_row = r - 1, end_col = c + 5, conceal = "\u{3bb}" })
          from = c + 6
        end
      end
    end,
    syntax = function(buf, win, lines)
      vim.cmd("syntax enable")
      -- setting 'syntax' clears the items (and fires Syntax, as a syntax file's load does): the items come after
      vim.bo[buf].syntax = "rb51"
      vim.cmd("syntax clear")
      vim.cmd("syntax match Rb51 /lambda/ conceal cchar=\u{3bb}")
    end,
    ts = function(buf, win, lines)
      vim.bo[buf].filetype = "lua"
      vim.treesitter.query.set("lua", "highlights", '((identifier) @x (#eq? @x "lambda") (#set! conceal "\u{3bb}")) (identifier) @variable')
      vim.treesitter.start(buf, "lua")
      vim.treesitter.get_parser(buf, "lua"):parse(true)
    end,
  }
  -- the screen rows of line `lnum` (1-based) and whether each one's last cell is blank
  local function screen_rows(win, lnum, textw)
    local info = vim.fn.getwininfo(win)[1]
    local first = vim.fn.screenpos(win, lnum, 1).row
    local h = vim.api.nvim_win_text_height(win, { start_row = lnum - 1, end_row = lnum - 1 }).all
    local last = info.wincol - 1 + info.textoff + textw
    local blank = {}
    for r = first, first + h - 1 do
      local ch = vim.fn.screenstring(r, last)
      blank[#blank + 1] = (ch == "" or ch == " ")
    end
    return first, blank
  end
  -- the rows of the marks the walk gives: with no conceal the layout is the rows' own
  local function mark_rows(win, buf, lnum, cols_of_line, first)
    local rows = {}
    for _, c in ipairs(cols_of_line) do rows[#rows + 1] = vim.fn.screenpos(win, lnum, c + 1).row - first + 1 end
    return rows
  end
  -- the lines whose marks differ from the screen's blank last cells: { lnum = "walk ..., screen ..." }
  local function disagreements(win, buf, W, nlines)
    local want, got = {}, {}
    local ctx = Render._rborder_ctx(win, buf, 0, nlines - 1)
    local marks = {}
    for l = 1, nlines do
      local first, blank = screen_rows(win, l, W)
      local w = {}
      for i, b in ipairs(blank) do if b then w[#w + 1] = i end end
      want[l] = w
      marks[l] = bare(Render._rborder_cols(win, buf, l - 1, ctx))
    end
    local saved = vim.wo[win].conceallevel
    vim.wo[win].conceallevel = 0
    vim.cmd("redraw!")
    for l = 1, nlines do
      local first = vim.fn.screenpos(win, l, 1).row
      got[l] = mark_rows(win, buf, l, marks[l], first)
    end
    vim.wo[win].conceallevel = saved
    vim.cmd("redraw!")
    local bad = {}
    for l = 1, nlines do
      if not vim.deep_equal(want[l], got[l]) then bad[l] = ("marks on rows %s, screen blanks on %s"):format(vim.inspect(got[l]), vim.inspect(want[l])) end
    end
    return bad, want
  end
  for _, cols in ipairs({ 60, 80 }) do
    local W = cols - 7
    for _, name in ipairs({ "match", "extmark", "syntax", "ts" }) do
      local lines = lua_lines(W)
      local buf, win = open_win(cols, lines)
      sources[name](buf, win, lines)
      vim.api.nvim_win_set_cursor(win, { #lines, 0 })
      vim.cmd("redraw!")
      local bad, want = disagreements(win, buf, W, #lines)
      local nbad = 0
      for _ in pairs(bad) do nbad = nbad + 1 end
      chk(("R51 %s conceal at %d columns: every row's border is where the screen's last cell is blank"):format(name, cols), nbad == 0, vim.inspect(bad))
      chk(("R51 %s at %d columns: the screen has blank last cells on the shortened rows (the check is not empty)"):format(name, cols),
        #want[1] == 1 and #want[3] >= 1 and #want[4] >= 1 and #want[5] == 1 and #want[2] == 0, vim.inspect(want))
      -- reading the concealed text while the window is drawn leaves what the redraw draws as it was: synconcealed()
      -- steps the window's syntax state down the line, and a state left at the line's end draws it with no conceal
      do
        local function drawn()
          local rows = {}
          for r = 1, #lines + 6 do
            local row = {}
            for c = 1, cols do row[#row + 1] = vim.fn.screenstring(r, c) end
            rows[#rows + 1] = table.concat(row)
          end
          return table.concat(rows, "|")
        end
        local BC = require("jupynvim.notebook.rborder_conceal")
        local before = drawn()
        local pns = vim.api.nvim_create_namespace("cbx_bcprobe")
        local cc
        vim.api.nvim_set_decoration_provider(pns, {
          on_win = function(_, w, b, top, bot) cc = BC.ctx(w, b, top, bot) end,
          on_line = function(_, w, b, row)
            if cc then BC.line(cc, row, vim.api.nvim_buf_get_lines(b, row, row + 1, false)[1]) end
          end,
        })
        vim.cmd("redraw!")
        local after = drawn()
        vim.api.nvim_set_decoration_provider(pns, {})
        vim.cmd("redraw!")
        chk(("R51 %s at %d columns: reading the concealed text during a redraw leaves the screen as it was"):format(name, cols),
          before == after, before:sub(1, 200) .. " / " .. after:sub(1, 200))
      end
      -- the cursor's own line: concealed only where 'concealcursor' has the mode's letter
      vim.api.nvim_win_set_cursor(win, { 1, 0 })
      vim.wo[win].concealcursor = ""
      vim.cmd("redraw!")
      local bad_n, want_n = disagreements(win, buf, W, #lines)
      chk(("R51 %s at %d columns: the cursor's line shows its text in normal mode with 'concealcursor' empty: no mark"):format(name, cols),
        next(bad_n) == nil and #want_n[1] == 0, vim.inspect({ bad_n, want_n[1] }))
      vim.wo[win].concealcursor = "nc"
      vim.cmd("redraw!")
      local bad_c, want_c = disagreements(win, buf, W, #lines)
      chk(("R51 %s at %d columns: with 'concealcursor' nc in normal mode it is concealed: a mark"):format(name, cols),
        next(bad_c) == nil and #want_c[1] == 1, vim.inspect({ bad_c, want_c[1] }))
      -- insert mode is not in "nc": the cursor's line is whole (the mode is read from nvim_get_mode)
      local real_mode = vim.api.nvim_get_mode
      vim.api.nvim_get_mode = function() return { mode = "i", blocking = false } end
      local ictx = Render._rborder_ctx(win, buf, 0, #lines - 1)
      local imarks = bare(Render._rborder_cols(win, buf, 0, ictx))
      vim.api.nvim_get_mode = real_mode
      chk(("R51 %s at %d columns: in insert mode with 'concealcursor' nc the cursor's line is whole: no mark on its full row"):format(name, cols),
        #imarks == 0, vim.inspect(imarks))
      local nctx = Render._rborder_ctx(win, buf, 0, #lines - 1)
      local nmarks = bare(Render._rborder_cols(win, buf, 0, nctx))
      chk(("R51 %s at %d columns: and the same line in normal mode has its mark (the memo does not hand back the insert mode's)"):format(name, cols),
        #nmarks == 1, vim.inspect(nmarks))
      vim.wo[win].concealcursor = ""
      -- level 3: nothing is shown, the cchar neither; level 1 a cell for each run
      for _, level in ipairs({ 1, 3 }) do
        vim.wo[win].conceallevel = level
        if level == 1 then vim.wo[win].listchars = "conceal:~" end
        vim.api.nvim_win_set_cursor(win, { #lines, 0 })
        vim.cmd("redraw!")
        local bad_l, want_l = disagreements(win, buf, W, #lines)
        chk(("R51 %s at %d columns, 'conceallevel' %d: every row's border is where the screen's last cell is blank"):format(name, cols, level),
          next(bad_l) == nil and #want_l[1] == 1, vim.inspect({ bad_l, want_l[1] }))
        vim.wo[win].listchars = vim.go.listchars
      end
      -- the treesitter captures are kept by row: a key typed in a line reads that line again and no other, and what an
      -- edit changed is seen (a token no longer `lambda` is not hidden, a line added moves the rows)
      if name == "ts" then
        vim.wo[win].conceallevel = 2
        vim.wo[win].concealcursor = ""
        vim.api.nvim_win_set_cursor(win, { #lines, 0 })
        vim.cmd("redraw!")
        local hlq = vim.treesitter.highlighter.active[buf]._queries.lua._query
        local reads, spans, counting = 0, {}, false
        local real_iter = hlq.iter_captures
        -- (the highlighter reads the query too, as it draws: only the border's reads are counted)
        hlq.iter_captures = function(self, root, b, a, z)
          if counting then
            reads = reads + 1
            spans[#spans + 1] = a .. "-" .. z
          end
          return real_iter(self, root, b, a, z)
        end
        local function all_rows()
          counting = true
          local c = Render._rborder_ctx(win, buf, 0, #lines + 1)
          for r = 0, #lines do Render._rborder_cols(win, buf, r, c) end
          counting = false
        end
        all_rows()
        reads, spans = 0, {}
        vim.api.nvim_buf_set_text(buf, 5, 1, 5, 1, { "x" })    -- a key typed in line 6
        vim.cmd("redraw!")
        all_rows()
        chk(("R51 ts at %d columns: a key typed in a line reads that line again and no other (%d read, %s)"):format(cols, reads, table.concat(spans, " ")),
          reads == 1 and spans[1] == "5-6", vim.inspect(spans))
        reads, spans = 0, {}
        all_rows()
        chk(("R51 ts at %d columns: and a redraw with nothing changed reads nothing"):format(cols), reads == 0, vim.inspect(spans))
        -- a row's runs are kept with it: the same row, text and rules give the same table
        do
          local BC = require("jupynvim.notebook.rborder_conceal")
          local text = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
          local a = BC.line(BC.ctx(win, buf, 0, #lines + 1), 0, text)
          local b = BC.line(BC.ctx(win, buf, 0, #lines + 1), 0, text)
          chk(("R51 ts at %d columns: a row that is as it was has the runs it had (not built again)"):format(cols), a ~= nil and rawequal(a, b), vim.inspect(a))
        end
        -- a token that stopped being `lambda` is not hidden any more: the row follows
        vim.api.nvim_buf_set_text(buf, 0, 6 + (W - 15) + 3, 0, 6 + (W - 15) + 9, { "lambdx" })
        vim.cmd("redraw!")
        local bad_e, want_e = disagreements(win, buf, W, #lines)
        chk(("R51 ts at %d columns: after an edit the row of the token that is not `lambda` any more has no mark of the hidden one"):format(cols),
          next(bad_e) == nil and #want_e[1] == 0, vim.inspect({ bad_e, want_e[1] }))
        -- a line added above: every row is another's
        vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "local top = lambda" })
        vim.cmd("redraw!")
        local bad_a, want_a = disagreements(win, buf, W, #lines + 1)
        chk(("R51 ts at %d columns: after a line is added above the marks are where the screen's blank last cells are"):format(cols),
          next(bad_a) == nil, vim.inspect(bad_a))
        -- the cursor's own line is not concealed in a mode whose letter 'concealcursor' does not have (insert mode, here), so a
        -- key typed in it reads no captures for nothing: the row is read when the cursor leaves it, from the tree as it is then
        do
          local BC = require("jupynvim.notebook.rborder_conceal")
          local n = vim.api.nvim_buf_line_count(buf)
          local row = 6
          -- every row read once, whichever the cursor was on (its own line is not read), the tree as it is
          vim.treesitter.get_parser(buf, "lua"):parse(true)
          for _, at in ipairs({ 0, n - 1 }) do
            vim.api.nvim_win_set_cursor(win, { at + 1, 0 })
            local warm = BC.ctx(win, buf, 0, n, "i")
            for r = 0, n - 1 do BC.line(warm, r, vim.api.nvim_buf_get_lines(buf, r, r + 1, false)[1]) end
          end
          local text = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
          vim.api.nvim_buf_set_text(buf, row, #text, row, #text, { "x" })    -- a key typed in the line: its row is read again
          local typed = text .. "x"
          vim.api.nvim_win_set_cursor(win, { row + 1, #typed })
          reads, spans, counting = 0, {}, true
          local cc = BC.ctx(win, buf, 0, n, "i")
          BC.line(cc, 0, vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1])
          local own = BC.line(cc, row, typed)
          counting = false
          chk(("R51 ts at %d columns: a key typed in the cursor's own line in insert mode reads no captures (%d read, %s)"):format(
            cols, reads, table.concat(spans, " ")), reads == 0 and own == nil, vim.inspect({ reads, spans, own }))
          vim.treesitter.get_parser(buf, "lua"):parse(true)
          vim.api.nvim_win_set_cursor(win, { n, 0 })
          reads, spans, counting = 0, {}, true
          local runs = BC.line(BC.ctx(win, buf, 0, n, "i"), row, typed)
          counting = false
          chk(("R51 ts at %d columns: the row is read, once, when the cursor leaves it, and what the key made of `lambda` is not hidden"):format(cols),
            reads == 1 and spans[1] == row .. "-" .. (row + 1) and runs == nil, vim.inspect({ reads, spans, runs }))
        end
        hlq.iter_captures = nil
      end
      if name == "ts" then pcall(vim.treesitter.stop, buf) end
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
      vim.fn.clearmatches()
    end
    -- a blank concealed into a character of its own, landing in the last cell, is text: no mark on that row
    for _, name in ipairs({ "match", "extmark" }) do
      local lines = { string.rep("a", W - 1) .. " tail", "b" }
      local buf, win = open_win(cols, lines)
      if name == "match" then
        vim.fn.matchadd("Conceal", "\\(a\\)\\@<= \\(tail\\)\\@=", 10, -1, { conceal = "\u{b7}", window = win })
      else
        vim.api.nvim_buf_set_extmark(buf, ns, 0, W - 1, { end_row = 0, end_col = W, conceal = "\u{b7}" })
      end
      vim.api.nvim_win_set_cursor(win, { 2, 0 })
      vim.cmd("redraw!")
      local bad, want = disagreements(win, buf, W, #lines)
      chk(("R51 %s at %d columns: a blank concealed into a character of its own in the last cell is text: no mark on its row"):format(name, cols),
        next(bad) == nil and want[1][1] ~= 1, vim.inspect({ bad, want[1] }))
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
      vim.fn.clearmatches()
    end
  end
  vim.o.columns, vim.o.lines = 80, 60
  vim.cmd("syntax off")
end)

-- ── a redraw's walk budget and the rows it leaves (B10, D12, D12b) ────────────────────────────────────
-- Past the budget a line the memo lacks is not walked: it gets the shared empty list `pending` (no border for now) and
-- the redraw ends by queueing exactly those rows. Idle slices of at most 1 ms walk the queue into the memo (none while
-- a key came within 50 ms), with no redraw between them, and then one redraw of the rows draws them, every line a
-- memo hit. A memo hit and a line that cannot reach the last column never wait.
section("B10", function()
  vim.cmd("silent! only")
  vim.o.columns, vim.o.lines = 80, 50
  local nbuf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(nbuf)
  local src = {}
  for i = 1, 10 do src[i] = string.rep("wrd" .. i .. " ", 40) end   -- three rows each, none alike
  src[#src + 1] = "x = 1"
  local nb = Notebook.create(nbuf, TMPD .. "/b10.ipynb", "sess", { cells = {
    { id = "b10", cell_type = "code", source = table.concat(src, "\n"), execution_count = 1, outputs = {} } } })
  J._populate_buffer(nb)
  CellMode.attach(nbuf, J)
  local win = vim.api.nvim_get_current_win()
  Render.refresh_sync(nb, win)
  vim.cmd("redraw!")
  local first = CellMode.ranges(nbuf)[1].start
  local PEND = Render._rborder_pending
  chk("B10 the pending list is shared, empty and says so", type(PEND) == "table" and #PEND == 0 and PEND.pending == true)
  -- what _rborder_cols answers a redraw, by row
  local real_cols = Render._rborder_cols
  local seen
  Render._rborder_cols = function(w, b, row, ctx)
    local c = real_cols(w, b, row, ctx)
    seen[row] = c
    return c
  end
  local asked, walks_at = {}, {}
  local real_redraw = vim.api.nvim__redraw
  -- the redraws of rows this window's walk asked for (others, of the buffer or the whole window, are the render's)
  local function mine()
    local out = {}
    for _, o in ipairs(asked) do
      if o.win == win and o.range then out[#out + 1] = o end
    end
    return out
  end
  vim.api.nvim__redraw = function(o)
    asked[#asked + 1] = o
    walks_at[#asked] = Render._rborder_walks
    return real_redraw(o)
  end
  local function restore()
    Render._rborder_cols = real_cols
    vim.api.nvim__redraw = real_redraw
    Render._rborder_budget_ns = nil
    Render._rborder_complete_slice_ns = 1000000
    Render._rborder_warm_on = false
  end
  local function drain()   -- whatever a test left queued is walked and drawn
    Render._rborder_budget_ns = nil
    Render._rborder_key_at(1e9)
    for _ = 1, 400 do
      if not Render._rborder_completing() then break end
      Render._rborder_complete_step()
    end
  end
  Render._rborder_complete_auto = false   -- the steps below walk the queue by hand
  local ok, err = pcall(function()
    -- 1: a cold page with the budget gone: every wrapped line is left, queued as one range, and nothing is drawn again yet
    Render._rborder_forget()
    seen = {}
    Render._rborder_key_at(1e9)
    Render._rborder_budget_ns = 0
    local redraws0, slices0 = Render._rborder_pending_redraws, Render._rborder_completion_slices
    vim.cmd("redraw!")
    local pend_rows = {}
    for row = first, first + 9 do
      if seen[row] == PEND then pend_rows[#pend_rows + 1] = row end
    end
    chk("B10 with the budget at 0 every cold wrapped line gets the pending list", #pend_rows == 10, vim.inspect(pend_rows) .. " " .. vim.inspect(vim.tbl_keys(seen)))
    chk("B10 and the line that fits its row does not wait", seen[first + 10] ~= nil and seen[first + 10] ~= PEND, vim.inspect(seen[first + 10]))
    local q = Render._rborder_queued()[win]
    chk("B10 the redraw queues exactly the rows it left, one range for the window", q and q.lo == first and q.hi == first + 9
      and Render._rborder_completing(), vim.inspect(Render._rborder_queued()))
    chk("B10 and asks for no redraw of them by itself", #mine() == 0 and Render._rborder_pending_redraws == redraws0, vim.inspect(asked))
    -- 2: one slice per row with a slice of 1 ns: the rows are walked with no redraw between them, one redraw ends it
    Render._rborder_complete_slice_ns = 1
    local walks0 = Render._rborder_walks
    local n = 0
    while Render._rborder_completing() and n < 100 do
      Render._rborder_complete_step()
      n = n + 1
      if Render._rborder_completing() then
        chk("B10 no redraw between two slices (slice " .. n .. ")", #mine() == 0, vim.inspect(asked))
      end
    end
    chk("B10 the slices walked the ten rows, one row a slice at 1 ns", Render._rborder_completion_slices - slices0 == 10 and n == 10
      and Render._rborder_walks - walks0 == 10, ("slices %d, steps %d, walks %d"):format(Render._rborder_completion_slices - slices0, n,
        Render._rborder_walks - walks0))
    chk("B10 then exactly one redraw of exactly those rows", #mine() == 1 and mine()[1].range[1] == first and mine()[1].range[2] == first + 10,
      vim.inspect(asked))
    chk("B10 the hook counts it", Render._rborder_pending_redraws == redraws0 + 1, Render._rborder_pending_redraws - redraws0)
    -- that redraw walks no line: every one is a memo hit (the budget is still 0, so a walk would have left it again)
    chk("B10 the completion redraw walks no line", Render._rborder_walks == walks0 + 10 and walks_at[1] == walks0 + 10,
      ("walks %d, at ask %s"):format(Render._rborder_walks - walks0, tostring(walks_at[1])))
    local done = 0
    for row = first, first + 9 do
      if seen[row] ~= nil and seen[row] ~= PEND and #seen[row] > 0 then done = done + 1 end
    end
    chk("B10 and every line it drew has its marks", done == 10, vim.inspect(seen))
    chk("B10 nothing is queued afterwards and no other redraw is asked", not Render._rborder_completing() and #mine() == 1, vim.inspect(Render._rborder_queued()))
    Render._rborder_complete_slice_ns = 1000000
    -- 3: what the memo has is never left, nor a line that fits one row, with the budget at 0
    seen = {}
    Render._rborder_budget_ns = 0
    vim.cmd("redraw!")
    local waiting = 0
    for row = first, first + 10 do
      if seen[row] == PEND then waiting = waiting + 1 end
    end
    chk("B10 with the budget at 0 a memo hit and a line of one row do not wait", waiting == 0 and seen[first] ~= nil
      and not Render._rborder_completing(), waiting)
    -- 4: one new line among them is the one that waits
    Render._rborder_budget_ns = nil
    CellMode.with_modifiable(nbuf, function()
      vim.api.nvim_buf_set_text(nbuf, first + 3, 0, first + 3, 0, { "NEW " })
    end)
    seen = {}
    Render._rborder_budget_ns = 0
    asked = {}
    vim.cmd("redraw!")
    local only = {}
    for row = first, first + 10 do
      if seen[row] == PEND then only[#only + 1] = row end
    end
    chk("B10 an edited line is the only one that waits", #only == 1 and only[1] == first + 3, vim.inspect(only))
    q = Render._rborder_queued()[win]
    chk("B10 and the queue is that row", q and q.lo == first + 3 and q.hi == first + 3, vim.inspect(Render._rborder_queued()))
    drain()
    chk("B10 and the redraw asked for is that row", #mine() == 1 and mine()[1].range[1] == first + 3 and mine()[1].range[2] == first + 4,
      vim.inspect(asked))
    -- 5: a key within 50 ms: no slice, the rows stay queued; when its window is over the slices run
    Render._rborder_forget()
    asked, seen = {}, {}
    Render._rborder_key_at(1e9)
    Render._rborder_budget_ns = 0
    vim.cmd("redraw!")
    Render._rborder_budget_ns = nil
    local before = Render._rborder_completion_slices
    local qb = vim.deepcopy(Render._rborder_queued())
    Render._rborder_key_at(0)
    local ran = Render._rborder_complete_step()
    chk("B10 a key just typed stops the slices: none runs and the queue is as it was", ran == false
      and Render._rborder_completion_slices == before and vim.deep_equal(Render._rborder_queued(), qb) and #mine() == 0,
      vim.inspect({ ran, Render._rborder_completion_slices - before, Render._rborder_queued() }))
    Render._rborder_key_at(49e6)
    ran = Render._rborder_complete_step()
    chk("B10 and so does one 49 ms ago", ran == false and Render._rborder_completion_slices == before)
    Render._rborder_key_at(51e6)
    ran = Render._rborder_complete_step()
    chk("B10 a key 51 ms ago does not: the slice runs", ran == true and Render._rborder_completion_slices == before + 1)
    drain()
    chk("B10 and the queue is walked and drawn once", #mine() == 1 and not Render._rborder_completing(), vim.inspect(asked))
    -- 6: two redraws that leave rows before a slice runs are one range: a 40 line page in a window of 20 rows, seen from its top
    -- and then from its bottom
    local long = {}
    for i = 1, 40 do long[i] = string.rep("lng" .. i .. " ", 40) end
    CellMode.with_modifiable(nbuf, function() vim.api.nvim_buf_set_lines(nbuf, first, first + 11, false, long) end)
    vim.o.lines = 24
    vim.cmd("redraw!")
    vim.api.nvim_win_set_cursor(win, { first + 1, 0 })
    vim.cmd("redraw!")
    drain()
    Render._rborder_forget()
    asked, seen = {}, {}
    Render._rborder_key_at(1e9)
    Render._rborder_budget_ns = 0
    vim.cmd("normal! gg")
    vim.cmd("redraw!")
    local top_q = vim.deepcopy(Render._rborder_queued()[win])
    vim.cmd("normal! G")
    vim.cmd("redraw!")
    local both = Render._rborder_queued()
    local n_q = 0
    for _ in pairs(both) do n_q = n_q + 1 end
    chk("B10 a second redraw before the slices widens the window's range, never a second one", n_q == 1 and top_q
      and both[win].lo == top_q.lo and both[win].hi > top_q.hi and both[win].at == both[win].lo, vim.inspect({ top_q, both }))
    local lo, hi = both[win].lo, both[win].hi
    drain()
    chk("B10 and one redraw draws the whole range", #mine() == 1 and mine()[1].range[1] == lo and mine()[1].range[2] == hi + 1, vim.inspect({ lo, hi, asked }))
    vim.o.lines = 50
    -- 7: the idle warm-up waits while rows are queued; and the event loop turns between two slices (the timers and the
    -- keys it holds are served: a chain of scheduled callbacks would be processed to its end first)
    Render._rborder_complete_auto = true
    Render._rborder_warm_on = false
    vim.cmd("normal! gg")
    vim.cmd("redraw!")   -- (the first draw after a resize has the bare number width: this one evaluates the statuscolumn)
    drain()
    Render._rborder_warm_on = true
    Render._rborder_forget()
    Render._rborder_key_at(1e9)
    Render._rborder_budget_ns = 0
    vim.cmd("redraw!")
    Render._rborder_budget_ns = nil
    local warm_while_queued, warm_steps = 0, 0
    local real_warm = Render._rborder_warm_step
    Render._rborder_warm_step = function(...)
      warm_steps = warm_steps + 1
      if Render._rborder_completing() then warm_while_queued = warm_while_queued + 1 end
      return real_warm(...)
    end
    -- every walk takes 10 ms and a slice walks one row, so the rows take longer than the warm-up's own wait (20 ms)
    Render._rborder_complete_slice_ns = 1
    local plain_cols = Render._rborder_cols
    Render._rborder_cols = function(...)
      local t0 = vim.uv.hrtime()
      while vim.uv.hrtime() - t0 < 10e6 do end
      return plain_cols(...)
    end
    Render._rborder_key_at(1e9)
    local ticks, ticks_queued = 0, 0
    local clock = vim.uv.new_timer()
    clock:start(1, 1, vim.schedule_wrap(function()
      ticks = ticks + 1
      if Render._rborder_completing() then ticks_queued = ticks_queued + 1 end
    end))
    vim.wait(2000, function() return not Render._rborder_completing() and not Render._rborder_warming() end, 5)
    clock:stop()
    clock:close()
    chk("B10 the event loop turns between two slices: a 1 ms timer ticks while rows are queued", ticks_queued >= 3, ("%d ticks while queued, %d in all"):format(ticks_queued, ticks))
    Render._rborder_cols = plain_cols
    Render._rborder_complete_slice_ns = 1000000
    Render._rborder_warm_step = real_warm
    chk("B10 the warm-up takes no step while a completion is queued (and takes its steps after)", warm_while_queued == 0 and warm_steps >= 1
      and not Render._rborder_completing(), ("%d steps while queued, %d in all"):format(warm_while_queued, warm_steps))
    Render._rborder_warm_on = false
    -- the line Neovim shows in part at the window's end ('display' lastline), the only line a redraw leaves: the redraw
    -- that completes it starts at the last line shown whole. Neovim draws a range of a window again only when it starts
    -- above the window's botline (the first line not shown whole), so a range of that line alone would be dropped and
    -- its rows would wait for any other redraw to get their border.
    drain()
    Render._rborder_complete_auto = false
    vim.cmd("normal! gg")
    local ch0 = vim.o.cmdheight
    local full, from, last
    for ch = 1, 30 do
      vim.o.cmdheight = ch
      vim.cmd("redraw!")
      full = vim.fn.line("w$", win)
      from = vim.fn.screenpos(win, full + 1, 1).row
      last = vim.fn.win_screenpos(win)[1] + vim.api.nvim_win_get_height(win) - 1
      if full >= first + 1 and full + 1 <= first + 10 and from > 0 and last - from >= 1 then break end
      full = nil
    end
    chk("B10 (setup) a 'cmdheight' at which a wrapped line shows two rows or more at the window's end", full ~= nil,
      ("last line shown whole %s, the next from row %s, the window's last row %s"):format(tostring(full), tostring(from), tostring(last)))
    if full then
      local L = full   -- 0-based: the line shown in part
      Render._rborder_key_at(1e9)
      vim.cmd("redraw!")
      drain()
      Render._rborder_complete_auto = false
      -- a redraw whose budget ran out at that line (as it does on a busy host): the walk answers every other line, and
      -- that one is left
      local cols_now = Render._rborder_cols
      Render._rborder_cols = function(w, b, row, ctx)
        if w == win and row == L then return PEND end
        return cols_now(w, b, row, ctx)
      end
      Render._rborder_key_at(1e9)
      asked = {}
      local okr, errr = pcall(vim.cmd, "redraw!")
      Render._rborder_cols = cols_now
      if not okr then error(errr, 0) end
      local q = Render._rborder_queued()[win]
      chk("B10 (setup) the line shown in part is the one line the redraw left", q and q.lo == L and q.hi == L
        and vim.fn.line("w$", win) == full, vim.inspect({ q = q, L = L, whole = vim.fn.line("w$", win) }))
      -- the lines a redraw draws from here on (a draw asks the border with the context of a redraw, which has its start
      -- time; a slice's walk has none)
      local drawn = {}
      local cols_walk = Render._rborder_cols
      Render._rborder_cols = function(w, b, row, ctx)
        local c = cols_walk(w, b, row, ctx)
        if w == win and ctx and ctx.t0 then drawn[row] = c end
        return c
      end
      Render._rborder_key_at(1e9)
      for _ = 1, 20 do
        if not Render._rborder_completing() then break end
        Render._rborder_complete_step()
      end
      vim.cmd("redraw")
      Render._rborder_cols = cols_walk
      local r = mine()[#mine()]
      chk("B10 the redraw that completes the line shown in part starts above the window's botline and takes that line",
        r ~= nil and r.range[1] < vim.fn.line("w$", win) and r.range[2] >= L + 1,
        vim.inspect({ asked = mine(), last_whole = vim.fn.line("w$", win), line = L }))
      -- and Neovim does draw it: a redraw asks the border for that line (else only a key or another redraw would)
      chk("B10 and a redraw draws the line shown in part with its marks", drawn[L] ~= nil and not drawn[L].pending
        and #drawn[L] > 0, vim.inspect({ drawn = vim.tbl_keys(drawn), at_L = drawn[L] }))
    end
    vim.o.cmdheight = ch0
    Render._rborder_complete_auto = true
    -- 8: every slice after the first is armed with no delay (the next turn of the event loop), and a key within the typing
    -- window puts the next look at that window's end: the starts of the uv timers, read through the handles' shared
    -- metatable while ten rows are queued and walked one a slice by the timer itself (auto mode, slices of 1 ns).
    -- No warm-up pass may be left from step 7 (a slow host ends its wait there with the pass still running): every
    -- redraw would arm the warm-up's timer again (20 ms) and its steps would arm it every 2 ms while rows are queued,
    -- and the starts read below would not be the completion's alone.
    vim.wait(10000, function() return not Render._rborder_warming() end, 5)
    chk("B10 (setup) no warm-up pass is left running before the timer starts are read", not Render._rborder_warming())
    drain()
    CellMode.with_modifiable(nbuf, function() vim.api.nvim_buf_set_lines(nbuf, first, first + 40, false, src) end)
    vim.cmd("normal! gg")
    vim.cmd("redraw!")
    drain()
    local probe_t = vim.uv.new_timer()
    local tidx = getmetatable(probe_t).__index
    probe_t:close()
    local real_start = tidx.start
    local starts, order = {}, {}
    tidx.start = function(h, timeout, rep, cb)
      local key = tostring(h)
      starts[key] = starts[key] or {}
      table.insert(starts[key], timeout)
      order[#order + 1] = { key, timeout }
      return real_start(h, timeout, rep, cb)
    end
    local okh, errh = pcall(function()
      Render._rborder_complete_auto = true
      Render._rborder_forget()
      Render._rborder_key_at(1e9)
      Render._rborder_budget_ns = 0
      Render._rborder_complete_slice_ns = 1
      local sl0 = Render._rborder_completion_slices
      vim.cmd("redraw!")
      Render._rborder_budget_ns = nil
      local q8 = Render._rborder_queued()[win]
      vim.wait(3000, function() return not Render._rborder_completing() end, 1)
      local most, mkey = 0, nil
      for key, l in pairs(starts) do
        if #l > most then most, mkey = #l, key end
      end
      local zero = mkey ~= nil
      for _, t in ipairs(mkey and starts[mkey] or {}) do
        if t ~= 0 then zero = false end
      end
      chk("B10 (setup) ten rows queued and walked by the timer, one a slice", q8 and q8.hi - q8.lo + 1 == 10
        and not Render._rborder_completing() and Render._rborder_completion_slices - sl0 == 10,
        vim.inspect({ q8, Render._rborder_queued(), Render._rborder_completion_slices - sl0 }))
      chk(("B10 every slice after the first is armed with no delay: the timer started most, %d times (at least 9), each with a timeout of 0"):format(most),
        most >= 9 and zero, vim.inspect(mkey and starts[mkey]))
      -- a key just typed: the next look is at the end of the typing window, 1 to 51 ms on
      Render._rborder_forget()
      Render._rborder_key_at(1e9)
      Render._rborder_budget_ns = 0
      vim.cmd("redraw!")
      Render._rborder_budget_ns = nil
      local mark = #order
      Render._rborder_key_at(0)
      local function next_start()
        for i = mark + 1, #order do
          if order[i][1] == mkey then return order[i][2] end
        end
      end
      vim.wait(1000, function() return next_start() ~= nil end, 1)
      local after = next_start()
      chk(("B10 and after a key the next start waits for the typing window's end: %s ms (1 to 51)"):format(tostring(after)),
        after ~= nil and after >= 1 and after <= 51, vim.inspect({ unpack(order, mark + 1) }))
      vim.wait(3000, function() return not Render._rborder_completing() end, 1)
    end)
    tidx.start = real_start
    Render._rborder_complete_slice_ns = 1000000
    Render._rborder_budget_ns = nil
    chk("B10 (the timer starts read without an error)", okh, errh)
  end)
  pcall(drain)
  restore()
  Render._rborder_complete_auto = true
  chk("B10 (ran without an error)", ok, err)
  -- a pending line has no float: its anchor goes
  do
    local BF = require("jupynvim.notebook.rborder_float")
    local ctx = Render._rborder_ctx(win, nbuf, 0, first + 10)
    BF.note(win, first + 5, { floats = { 1 }, float_hl = { "Comment" } }, ctx, "JupynvimBorder")
    local st = BF._state(win)
    local had = st and st.anchors and st.anchors[first + 5] ~= nil
    Render._rborder_forget()
    Render._rborder_budget_ns = 0
    local P = Render._rborder_provider
    P.on_start()
    P.on_win(nil, win, nbuf, first, first + 10)
    P.on_line(nil, win, nbuf, first + 5)    -- a cold line: no mark is set, so this may be called outside a redraw
    P.on_end()
    Render._rborder_budget_ns = nil
    st = BF._state(win)
    chk("B10 a pending line drops its floats", had and not (st and st.anchors and st.anchors[first + 5] ~= nil),
      vim.inspect({ had, st and st.anchors }))
    pcall(drain)
    vim.wait(100)
    vim.cmd("redraw")
  end
  pcall(vim.api.nvim_buf_delete, nbuf, { force = true })
end)

-- ── the lane and the exact walk on lines with inline text (R56, B10) ────────
-- A line with inline hints whose text joins characters (Thai, Hindi, Arabic) is taken by the row lane as far as
-- its hints, as any other: it gets the marks the character at a time walk gives, at a fifth of the cost it had
-- when the lane gave the line up at its first joining character.
section("R56", function()
  local pools = {
    hi = vim.split("\u{92a}\u{94d}\u{930}\u{936}\u{93f}\u{915}\u{94d}\u{937}\u{923} \u{92e}\u{947}\u{902} \u{938}\u{92e}\u{92f} \u{932}\u{917}\u{924}\u{93e} \u{939}\u{948} \u{907}\u{938}\u{932}\u{93f}\u{90f} \u{939}\u{92e}", " "),
    th = vim.split("\u{e01}\u{e32}\u{e23}\u{e1d}\u{e36}\u{e01}\u{e2d}\u{e1a}\u{e23}\u{e21} \u{e14}\u{e31}\u{e07}\u{e19}\u{e31}\u{e49}\u{e19}\u{e40}\u{e23}\u{e32}\u{e08}\u{e36}\u{e07} \u{e04}\u{e48}\u{e32}\u{e04}\u{e27}\u{e32}\u{e21}", " "),
    ar = vim.split("\u{627}\u{644}\u{62a}\u{62f}\u{631}\u{64a}\u{628} \u{64a}\u{633}\u{62a}\u{63a}\u{631}\u{642} \u{628}\u{639}\u{636} \u{627}\u{644}\u{648}\u{642}\u{62a} \u{644}\u{630}\u{644}\u{643}", " "),
    -- Arabic with harakat, a shadda, a dagger alef, a tatweel and every lam with alef (the ligature 'arabicshape' makes)
    ar2 = vim.split("\u{627}\u{64e}\u{644}\u{652}\u{643}\u{650}\u{62a}\u{64e}\u{627}\u{628}\u{64f} \u{644}\u{64e}\u{627} \u{644}\u{623} \u{644}\u{625} \u{644}\u{622} \u{627}\u{644}\u{644}\u{651}\u{670}\u{647} \u{645}\u{64f}\u{62d}\u{64e}\u{645}\u{651}\u{64e}\u{62f}\u{64c} \u{639}\u{64e}\u{644}\u{64e}\u{649} \u{628}\u{650}\u{633}\u{652}\u{645}\u{650} \u{644}\u{644}\u{627} \u{640}\u{64e}\u{640}", " "),
    -- Thai with every combining vowel and tone mark, alone and stacked
    th2 = vim.split("\u{e01}\u{e34} \u{e01}\u{e35} \u{e01}\u{e36} \u{e01}\u{e37} \u{e01}\u{e38} \u{e01}\u{e39} \u{e40}\u{e01}\u{e47}\u{e01} \u{e01}\u{e48} \u{e01}\u{e49} \u{e01}\u{e4a} \u{e01}\u{e4b} \u{e01}\u{e4c} \u{e01}\u{e34}\u{e48} \u{e19}\u{e49}\u{e33} \u{e1b}\u{e31}\u{e0d}\u{e0d}\u{e32} \u{e01}\u{e31}\u{e49}\u{e07} \u{e17}\u{e35}\u{e48}\u{e14}\u{e35}\u{e17}\u{e35}\u{e48}\u{e2a}\u{e38}\u{e14}", " "),
  }
  local seed = 5
  local function rnd(n) seed = (seed * 75 + 74) % 65537 return seed % n + 1 end
  local hns = vim.api.nvim_create_namespace("cbx_r56")
  local bad, total, first_bad = 0, 0, nil
  local buf, win
  local function setup(cols, lines)
    vim.o.columns, vim.o.lines = cols, 50
    buf, win = open_rb()
    vim.o.columns, vim.o.lines = cols, 50
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.cmd("redraw!")
  end
  local shape0 = vim.o.arabicshape
  for _, kind in ipairs({ "hi", "th", "th2", "ar", "ar2" }) do
   for _, shape in ipairs((kind == "ar" or kind == "ar2") and { true, false } or { true }) do
    vim.o.arabicshape = shape
    for _, cols in ipairs({ 47, 80, 101 }) do
      local lines = {}
      for i = 1, 8 do
        local p, n = {}, 0
        local target = (cols - 7) * (1 + rnd(3))
        while n < target do
          local w = pools[kind][rnd(#pools[kind])]
          n = n + #w / 2 + 1
          p[#p + 1] = w
        end
        lines[i] = table.concat(p, " ")
      end
      setup(cols, lines)
      for row, t in ipairs(lines) do
        local pos, at = {}, 0
        for _, ch in ipairs(vim.fn.split(t, "\\zs")) do pos[#pos + 1] = at at = at + #ch end
        for _ = 1, rnd(3) do
          local col = pos[rnd(#pos)]
          -- sometimes right behind the base of a step: between it and what joins it
          if rnd(5) == 1 and pos[#pos] > col + 3 then col = col + #vim.fn.strcharpart(t:sub(col + 1), 0, 1) end
          vim.api.nvim_buf_set_extmark(buf, hns, row - 1, col, { virt_text = { { rnd(2) == 1 and ": int" or " -> None", "Comment" } }, virt_text_pos = "inline" })
        end
      end
      vim.cmd("redraw!")
      for row = 0, #lines - 1 do
        local ctx = rb_ctx(win, buf, { memo = rb_fresh_memo() })
        local ex = rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() })
        local a, b = cols_rows(win, buf, row, ctx), cols_rows(win, buf, row, ex)
        total = total + 1
        if not vim.deep_equal(vim.deepcopy(a), vim.deepcopy(b)) then
          bad = bad + 1
          first_bad = first_bad or ("%s %s %d row %d lane %s exact %s"):format(kind, tostring(shape), cols, row, vim.inspect(a), vim.inspect(b))
        end
      end
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
   end
  end
  vim.o.arabicshape = shape0
  chk(("R56 %d lines of Thai (every vowel and tone mark), Hindi and Arabic (harakat, every lam with alef, 'arabicshape' on and off) with one to three inline hints each, 47 to 101 columns: the lane's marks are the exact walk's"):format(total),
    bad == 0, first_bad)
  -- a hint between a lam and the alef after it: the ligature does not form across it (the alef is a cell of its own), at
  -- every offset of the row, 'arabicshape' on and off, and a mark between them too
  do
    local lbad, ltotal, lfirst = 0, 0, nil
    local shape1 = vim.o.arabicshape
    for _, shape in ipairs({ true, false }) do
      vim.o.arabicshape = shape
      local cols = 47
      vim.o.columns, vim.o.lines = cols, 50
      buf, win = open_rb()
      vim.o.columns, vim.o.lines = cols, 50
      local lines = {}
      for k = 0, cols - 8 do
        lines[#lines + 1] = string.rep("x", k) .. string.rep(" \u{644}\u{627}\u{644}\u{64e}\u{627}\u{644}\u{623}", 12)
      end
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      for row, t in ipairs(lines) do
        -- before the alef of every second lam with alef
        local at, n = 0, 0
        for _, ch in ipairs(vim.fn.split(t, "\\zs")) do
          if ch == "\u{644}" then
            n = n + 1
            if n % 2 == 0 then
              vim.api.nvim_buf_set_extmark(buf, hns, row - 1, at + #ch, { virt_text = { { "~", "Comment" } }, virt_text_pos = "inline" })
            end
          end
          at = at + #ch
        end
      end
      vim.cmd("redraw!")
      for row = 0, #lines - 1 do
        local a = cols_rows(win, buf, row, rb_ctx(win, buf, { memo = rb_fresh_memo() }))
        local b = cols_rows(win, buf, row, rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() }))
        ltotal = ltotal + 1
        if not vim.deep_equal(vim.deepcopy(a), vim.deepcopy(b)) then
          lbad = lbad + 1
          lfirst = lfirst or ("shape %s row %d lane %s exact %s"):format(tostring(shape), row, vim.inspect(a), vim.inspect(b))
        end
      end
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    vim.o.arabicshape = shape1
    chk(("R56 %d lines of lam and alef with a hint between them, at every offset of the row: the lane's marks are the exact walk's"):format(ltotal),
      lbad == 0, lfirst)
    -- a mark after a soft hyphen (which Neovim does not join to it) and a hint, at every offset of the row: the class of
    -- marks that join their base does not take in a mark behind any other character
    local sbad, stotal, sfirst = 0, 0, nil
    for _, mark in ipairs({ "\u{64e}", "\u{e48}", "\u{300}" }) do
      local cols = 47
      vim.o.columns, vim.o.lines = cols, 50
      buf, win = open_rb()
      vim.o.columns, vim.o.lines = cols, 50
      local lines = {}
      for k = 0, cols - 8 do
        lines[#lines + 1] = string.rep("x", k) .. string.rep(" a\u{ad}" .. mark .. "b", 14)
      end
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      for row, t in ipairs(lines) do
        local at, n = 0, 0
        for _, ch in ipairs(vim.fn.split(t, "\\zs")) do
          if ch == "a" then
            n = n + 1
            if n % 3 == 0 then
              vim.api.nvim_buf_set_extmark(buf, hns, row - 1, at + 1, { virt_text = { { "~", "Comment" } }, virt_text_pos = "inline" })
            end
          end
          at = at + #ch
        end
      end
      vim.cmd("redraw!")
      for row = 0, #lines - 1 do
        local a = cols_rows(win, buf, row, rb_ctx(win, buf, { memo = rb_fresh_memo() }))
        local b = cols_rows(win, buf, row, rb_ctx(win, buf, { exact = true, memo = rb_fresh_memo() }))
        stotal = stotal + 1
        if not vim.deep_equal(vim.deepcopy(a), vim.deepcopy(b)) then
          sbad = sbad + 1
          sfirst = sfirst or ("mark %s row %d lane %s exact %s"):format(mark, row, vim.inspect(a), vim.inspect(b))
        end
      end
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    chk(("R56 %d lines with a mark after a soft hyphen and hints, at every offset of the row: the lane's marks are the exact walk's"):format(stotal),
      sbad == 0, sfirst)
  end
  -- the cost: a cold page of Hindi at 240x70 with two hints on every line
  vim.o.columns, vim.o.lines = 240, 70
  local W2 = 240 - 7
  local page = {}
  for i = 1, 40 do
    local p, n = {}, 0
    while n < W2 * 3 do
      local w = pools.hi[rnd(#pools.hi)]
      n = n + #w / 2 + 1
      p[#p + 1] = w
    end
    page[i] = "# " .. table.concat(p, " ")
  end
  buf, win = open_rb()
  vim.o.columns, vim.o.lines = 240, 70
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, page)
  for row, t in ipairs(page) do
    vim.api.nvim_buf_set_extmark(buf, hns, row - 1, 4, { virt_text = { { ": int", "Comment" } }, virt_text_pos = "inline" })
    vim.api.nvim_buf_set_extmark(buf, hns, row - 1, math.floor(#t / 2), { virt_text = { { " -> None", "Comment" } }, virt_text_pos = "inline" })
  end
  vim.cmd("redraw!")
  local bot = vim.fn.line("w$", win) - 1
  local v, line = budget_ms("R56 a cold page of Hindi at 240x70, two hints on every line", function()
    local c = Render._rborder_ctx(win, buf, 0, bot, true)
    c.memo = vim.tbl_extend("force", c.memo, { cols = {} })
    local tok = PC.begin()
    for row = 0, bot do Render._rborder_cols(win, buf, row, c) end
    return PC.finish(tok, 1)
  end, 8, 5.5)
  chk("R56 a cold page of Hindi at 240x70 with two hints on every line is walked in at most 5.5 ms (CPU; it was 10)", PC.ok(v), line)
  vim.o.columns, vim.o.lines = 80, 60
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  -- the same for Arabic (an alef after a blank or a letter is one cell: the lane no longer gives the line up there; a
  -- cold page took 27 ms with it, a few ms without) at the largest window
  for _, kind in ipairs({ "ar" }) do
    vim.o.columns, vim.o.lines = 380, 100
    local W3 = 380 - 7
    local pg = {}
    for i = 1, 50 do
      local p, n = {}, 0
      while n < W3 * 3 do
        local w = pools[kind][rnd(#pools[kind])]
        n = n + #w / 2 + 1
        p[#p + 1] = w
      end
      pg[i] = "# " .. table.concat(p, " ")
    end
    buf, win = open_rb()
    vim.o.columns, vim.o.lines = 380, 100
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, pg)
    for row, t in ipairs(pg) do
      vim.api.nvim_buf_set_extmark(buf, hns, row - 1, 4, { virt_text = { { ": int", "Comment" } }, virt_text_pos = "inline" })
      vim.api.nvim_buf_set_extmark(buf, hns, row - 1, math.floor(#t / 2), { virt_text = { { " -> None", "Comment" } }, virt_text_pos = "inline" })
    end
    vim.cmd("redraw!")
    local bot3 = vim.fn.line("w$", win) - 1
    local lim = 9
    local v3, line3 = budget_ms("R56 a cold page of " .. kind .. " at 380x100, two hints on every line", function()
      local c = Render._rborder_ctx(win, buf, 0, bot3, true)
      c.memo = vim.tbl_extend("force", c.memo, { cols = {} })
      local tok = PC.begin()
      for row = 0, bot3 do Render._rborder_cols(win, buf, row, c) end
      return PC.finish(tok, 1)
    end, 8, lim)
    chk(("R56 a cold page of %s at 380x100 with two hints on every line is walked in at most %d ms (CPU)"):format(kind, lim), PC.ok(v3), line3)
    vim.o.columns, vim.o.lines = 80, 60
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end)

-- ── what a key typed in a line with inline text splits and reads (R57, R58) ─────────────────────────────
-- vim.fn.split costs by the byte, so a key typed at the end of a long line with hints splits only the piece of text the
-- edit reached (R57); and a redraw of the few rows a key draws reads the marks of those rows, not those of the page (R58),
-- which is most of the garbage such a key makes.
section("R57", function()
  local buf, win = open_rb()
  local cjk = "\u{8fd9}\u{4e2a}\u{51fd}\u{6570}\u{8ba1}\u{7b97}\u{8bad}\u{7ec3}\u{6570}\u{636e}\u{7684}\u{5e73}\u{5747}\u{635f}\u{5931}\u{5e76}\u{628a}\u{7ed3}\u{679c}\u{5199}\u{5165}\u{65e5}\u{5fd7}\u{6587}\u{4ef6}"
  local line = "# " .. string.rep(cjk, 6)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line, "x = 1" })
  local ns = vim.api.nvim_create_namespace("cbx_r57")
  for _, col in ipairs({ 5, 65, 125, 185 }) do   -- at the starts of characters
    vim.api.nvim_buf_set_extmark(buf, ns, 0, col, { virt_text = { { ": int", "Comment" } }, virt_text_pos = "inline" })
  end
  vim.cmd("redraw!")
  local memo = rb_fresh_memo()
  local calls, longest = 0, 0
  local real_split = vim.fn.split
  vim.fn.split = function(text, ...)
    calls = calls + 1
    if type(text) == "string" then longest = math.max(longest, #text) end
    return real_split(text, ...)
  end
  local ok, err = pcall(function()
    cols_rows(win, buf, 0, rb_ctx(win, buf, { memo = memo }))
    local first = calls
    -- the walk of a line with inline text asks for few characters at a time, so it hands vim.fn.split short pieces (RB_CHUNK_SHORT,
    -- 32 bytes: the call costs by the byte)
    chk("R57 the first walk of a line with four inline marks hands vim.fn.split pieces of at most 32 bytes", first >= 1 and longest <= 32,
      ("%d calls, the longest piece %d bytes"):format(first, longest))
    calls = 0
    vim.api.nvim_buf_set_text(buf, 0, #line, 0, #line, { "x" })
    cols_rows(win, buf, 0, rb_ctx(win, buf, { memo = memo }))
    chk("R57 a key typed at the end of a line with a hint splits fewer pieces than the first walk of it", first >= 2 and calls < first,
      ("first walk %d splits, after the key %d"):format(first, calls))
    -- the same text and another layout ('arabicshape' changes how text splits): the pieces are not shared
    local before = vim.o.arabicshape
    vim.o.arabicshape = not before
    calls = 0
    local other = rb_fresh_memo()
    cols_rows(win, buf, 0, rb_ctx(win, buf, { memo = other }))
    vim.o.arabicshape = before
    chk("R57 a memo of its own holds its own pieces (a memo not given the first's splits them again)", calls >= first, ("%d, then %d"):format(first, calls))
  end)
  vim.fn.split = real_split
  chk("R57 (ran without an error)", ok, err)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

section("R58", function()
  local buf, win = open_rb()
  local lines = {}
  for i = 1, 30 do lines[i] = "line " .. i .. " = compute(" .. i .. ")" end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local ns = vim.api.nvim_create_namespace("cbx_r58")
  for row = 0, 29 do
    vim.api.nvim_buf_set_extmark(buf, ns, row, 4, { virt_text = { { ": int", "Comment" } }, virt_text_pos = "inline" })
  end
  vim.cmd("redraw!")
  local spans = {}
  local real = vim.api.nvim_buf_get_extmarks
  vim.api.nvim_buf_get_extmarks = function(b, n, s, e, o)
    if o and o.type == "virt_text" and type(s) == "table" and type(e) == "table" then spans[#spans + 1] = e[1] - s[1] end
    return real(b, n, s, e, o)
  end
  local ok, err = pcall(function()
    local function cycle(n)
      spans = {}
      local ctx = Render._rborder_ctx(win, buf, 0, 20, true)   -- as the provider's on_win makes it
      for row = 0, n - 1 do Render._rborder_cols(win, buf, row, ctx) end
      return spans
    end
    local few = cycle(3)
    local wide = 0
    for _, sp in ipairs(few) do wide = math.max(wide, sp) end
    chk("R58 a redraw of three rows reads the marks of those rows one at a time", #few >= 1 and wide == 0, vim.inspect(few))
    local many = cycle(12)
    local most = 0
    for _, sp in ipairs(many) do most = math.max(most, sp) end
    chk("R58 a redraw of twelve rows reads the page's marks once it has asked for four rows'", most >= 10, vim.inspect(many))
  end)
  vim.api.nvim_buf_get_extmarks = real
  chk("R58 (ran without an error)", ok, err)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- ── a line outside ASCII that fits its row (R55, D13) ──────────────────────
-- The width of a line outside ASCII is a question for Neovim (strdisplaywidth), and a page of them is drawn on
-- every key: a line that comes again is looked up in the memo, not measured again. (Found by the keystroke
-- profile of T8: a page of short Chinese comments spent more of a key on these questions than on the walk.)
section("R55", function()
  local buf, win = open_rb()
  local short = "# \u{8fd9}\u{4e2a}\u{51fd}\u{6570}\u{8ba1}\u{7b97}\u{635f}\u{5931}"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { short, short .. "x", "plain ascii line" })
  vim.cmd("redraw!")
  local ctx = rb_ctx(win, buf)
  local asked = 0
  local real = vim.fn.strdisplaywidth
  vim.fn.strdisplaywidth = function(...)
    asked = asked + 1
    return real(...)
  end
  local first = cols(win, buf, 0, ctx)
  local first_asked = asked
  asked = 0
  local again
  for _ = 1, 5 do again = cols(win, buf, 0, ctx) end
  local again_asked = asked
  asked = 0
  cols(win, buf, 2, ctx)
  cols(win, buf, 2, ctx)
  local ascii_asked = asked
  vim.fn.strdisplaywidth = nil
  chk("R55 a line outside ASCII that fits its row is one border at its start", vim.deep_equal(first, { 0 }) and vim.deep_equal(again, { 0 }), vim.inspect(first))
  chk("R55 the first ask measures it", first_asked == 1, first_asked)
  chk("R55 and the five that follow measure nothing: the memo has it", again_asked == 0, again_asked)
  chk("R55 a line of ASCII is never measured", ascii_asked == 0, ascii_asked)
  -- what the memo keeps is the line's own: another line is measured
  local ctx2 = rb_ctx(win, buf)
  asked = 0
  vim.fn.strdisplaywidth = function(...)
    asked = asked + 1
    return real(...)
  end
  cols(win, buf, 1, ctx2)
  vim.fn.strdisplaywidth = nil
  chk("R55 another line is its own question", asked == 1, asked)
  -- and on a layout that is not this one the answer is not carried over
  local old_cols = vim.o.columns
  vim.o.columns = 20
  vim.cmd("redraw!")
  local narrow = rb_ctx(win, buf)
  local rows = cols(win, buf, 0, narrow)
  vim.o.columns = old_cols
  chk("R55 a window too narrow for the line has its own layout (a line that wraps is not the one row line)", #rows >= 1 and narrow.memo ~= ctx.memo, vim.inspect(rows))
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- ── the cell ranges a redraw reads (R54) ────────────────────────────────────
-- CellMode.ranges reads every line after each edit; a key typed in a line must not cost a scan of the notebook
-- (a notebook of 5,000 lines would pay it on every key). The border keeps the ranges while the edits since the
-- last scan left the line count and the separator lines as they were, and scans again after any other.
section("R54", function()
  local buf, nb, win = open_three("r54")
  local calls = 0
  local real = CellMode.ranges
  CellMode.ranges = function(...)
    calls = calls + 1
    return real(...)
  end
  local function same_as_fresh()
    CellMode.ranges = real
    local ctx = Render._rborder_ctx(win, buf, 0, 3)
    local fresh = vim.deepcopy(real(buf))
    CellMode.ranges = function(...)
      calls = calls + 1
      return real(...)
    end
    return vim.deep_equal(ctx.ranges, fresh), vim.inspect({ ctx.ranges, fresh })
  end
  local function edit(fn) CellMode.with_modifiable(buf, fn) end
  local rs = real(buf)
  Render._rborder_ctx(win, buf, 0, 3)
  calls = 0
  local row = rs[1].start
  -- a key typed in a source line
  for i = 1, 5 do
    edit(function() vim.api.nvim_buf_set_text(buf, row, 0, row, 0, { "x" }) end)
    Render._rborder_ctx(win, buf, 0, 3)
  end
  chk("R54 five keys typed in a source line scan nothing", calls == 0, calls)
  local ok1, d1 = same_as_fresh()
  chk("R54 and the ranges are the notebook's", ok1, d1)
  -- a line added: the ranges after it move
  edit(function() vim.api.nvim_buf_set_lines(buf, row, row, false, { "new line" }) end)
  Render._rborder_ctx(win, buf, 0, 3)
  chk("R54 a line added is a scan", calls == 1, calls)
  local ok2, d2 = same_as_fresh()
  chk("R54 and the ranges moved with it", ok2, d2)
  -- a separator typed over a source line: a new cell starts there
  calls = 0
  edit(function() vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { Notebook.CELL_SEP }) end)
  Render._rborder_ctx(win, buf, 0, 3)
  chk("R54 a source line made a separator is a scan", calls == 1, calls)
  local ok3, d3 = same_as_fresh()
  chk("R54 and it is a cell boundary now", ok3, d3)
  -- a separator replaced by text: the cells join
  calls = 0
  edit(function() vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { "text again" }) end)
  Render._rborder_ctx(win, buf, 0, 3)
  chk("R54 a separator made a source line is a scan", calls == 1, calls)
  local ok4, d4 = same_as_fresh()
  chk("R54 and the cells are joined again", ok4, d4)
  -- an undo is a scan only when it changes the line count or a separator
  calls = 0
  edit(function() vim.api.nvim_buf_set_text(buf, row, 0, row, 0, { "y" }) end)
  Render._rborder_ctx(win, buf, 0, 3)
  chk("R54 and typing goes on without one", calls == 0, calls)
  CellMode.ranges = real
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- ── the floats' timer (rborder_float.lua, D22): a float shown is in use, and the timer runs only while floats wait ────
-- A window's floats are closed two seconds after the last of them was hidden (or after they were made, if none was ever
-- shown), by a timer that ticks once a second only while some window keeps floats of which none is shown. A float on the
-- screen is in use for as long as it is shown, whether or not anything redraws its window. BF._tick(now) is one pass of
-- the timer at the time `now` (hrtime), which returns whether a window keeps floats waiting; BF._timer_on() whether the
-- timer exists.
section("R59", function()
  local BF = require("jupynvim.notebook.rborder_float")
  -- a plain page: the cell a float goes over is a blank (a notebook's own right border is not), and the module's own state
  -- is all there is
  vim.cmd("silent! only")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b", "c", "d", "e", "f", "" })
  local win = vim.api.nvim_get_current_win()
  vim.cmd("redraw!")
  local hr = vim.uv.hrtime
  local ctx = { top = 0, bot = 6, skip = 0, topfill = 0, H = 20, width = 80, W = 73 }
  local function need(w, row)
    BF.begin(w or win, ctx)
    BF.note(w or win, row or 1, { floats = { 1 }, float_hl = { "Comment" } }, ctx, "FloatBorder")
    BF.finish()
  end
  local function shown(w)
    local st, n = BF._state(w or win), 0
    for _, f in ipairs(st and st.pool or {}) do if f.shown then n = n + 1 end end
    return n
  end
  -- a window with a float shown
  BF._close_all()
  need()
  vim.wait(5000, function() return BF._windows() > 0 end, 5)
  need()
  chk("R59 a line that needs a float makes one, shown", BF._windows() >= 1 and shown() == 1, ("%d windows, %d shown"):format(BF._windows(), shown()))
  chk("R59 the timer exists while the floats are new", BF._timer_on() == true)
  -- a float shown is in use, however long ago a redraw placed it
  local waiting = BF._tick(hr() + 600e9)
  chk("R59 a pass of the timer ten minutes on closes nothing while a float is shown, and nothing waits",
    waiting == false and BF._windows() >= 1 and BF._state(win) ~= nil and shown() == 1, ("waiting %s, %d windows, %d shown"):format(tostring(waiting), BF._windows(), shown()))
  -- its first tick is due a second after the floats were made; the wait ends as soon as the timer is gone
  vim.wait(20000, function() return not BF._timer_on() end, 20)
  chk("R59 and the timer stops itself: none runs while a float is shown", BF._timer_on() == false)
  -- the last float hidden (the window shows another buffer): the window waits to be closed
  local t0 = hr()
  BF.idle(win)
  local st = BF._state(win)
  chk("R59 a window whose float is hidden by idle is stamped and the timer runs again", st ~= nil and st.last ~= nil and st.last >= t0 and BF._timer_on() == true
    and shown() == 0, ("last %s, timer %s"):format(tostring(st and st.last), tostring(BF._timer_on())))
  -- a second idle of the window (it is drawn again while it shows another buffer) hides no float shown: the stamp stays
  local stamp0 = st and st.last
  vim.wait(20)
  BF.idle(win)
  chk("R59 an idle that hides no float shown does not stamp the window again", BF._state(win) ~= nil and stamp0 ~= nil and BF._state(win).last == stamp0,
    ("stamp %s, now %s"):format(tostring(stamp0), tostring(BF._state(win) and BF._state(win).last)))
  waiting = BF._tick(hr())
  chk("R59 a pass at once leaves its hidden floats and says they wait", waiting == true and BF._windows() >= 1 and BF._state(win) ~= nil, tostring(waiting))
  -- one pass inside a redraw of the window leaves them too
  BF.begin(win, ctx)
  local in_redraw = BF._tick(hr() + 600e9)
  chk("R59 a window being drawn is in use: a pass ten minutes on closes nothing", in_redraw == false and BF._windows() >= 1 and BF._state(win) ~= nil, tostring(in_redraw))
  BF.finish()
  waiting = BF._tick(hr() + 3e9)
  chk("R59 a pass three seconds after the last was hidden closes the window's floats", waiting == false and BF._windows() == 0 and BF._state(win) == nil,
    ("waiting %s, %d windows"):format(tostring(waiting), BF._windows()))
  -- the redraw that hides the last float stamps it too, and starts the timer
  BF._close_all()
  need()
  vim.wait(5000, function() return BF._windows() > 0 end, 5)
  need()
  -- the timer the making started is gone before the redraw (else the check below could read that one)
  vim.wait(20000, function() return not BF._timer_on() end, 20)
  t0 = hr()
  BF.begin(win, ctx)
  BF.note(win, 1, {}, ctx, "FloatBorder")
  BF.finish()
  st = BF._state(win)
  chk("R59 a redraw that needs no float any more hides the shown one, stamps the window and starts the timer",
    st ~= nil and shown() == 0 and st.last ~= nil and st.last >= t0 and BF._timer_on() == true, ("shown %d, last %s, timer %s"):format(shown(), tostring(st and st.last), tostring(BF._timer_on())))
  -- and a redraw after it that is placed with no float to show and none to hide (the line's float row is far below the view:
  -- the line is in the redraw, its row is not) leaves the stamp where it is: a window that is drawn again and again (typing
  -- in it) still has its hidden floats closed two seconds after the last was hidden
  local stamp = st and st.last
  vim.wait(20)
  BF.begin(win, ctx)
  BF.note(win, 1, { floats = { 5000 }, float_hl = { "Comment" } }, ctx, "FloatBorder")
  BF.finish()
  chk("R59 a redraw placed with no float to show and none to hide does not stamp the window again", BF._state(win) ~= nil and stamp ~= nil and BF._state(win).last == stamp,
    ("stamp %s, now %s"):format(tostring(stamp), tostring(BF._state(win) and BF._state(win).last)))
  -- a window that has no float to close: nothing waits (a float could not be made), and a window that is gone is closed
  BF._close_all()
  need()
  local made = BF._state(win)
  waiting = BF._tick(hr() + 600e9)
  chk("R59 a window with no float made yet has nothing to close, nothing waits and its state stays", waiting == false and BF._state(win) == made and made ~= nil and #made.pool == 0,
    tostring(waiting))
  vim.wait(5000, function() return BF._windows() > 0 end, 5)
  BF._close_all()
  vim.cmd("new")
  local w2 = vim.api.nvim_get_current_win()
  need(w2, 0)
  vim.api.nvim_win_close(w2, true)
  BF._tick(hr())
  chk("R59 a window that is gone is closed by the pass, with its state", BF._state(w2) == nil)
  vim.wait(200)
  -- a notebook window that goes while its float is shown, however it goes: no timer runs then and no pass comes. With
  -- WinClosed (:close!, :tabclose from another tab page left under :noautocmd, so that no TabLeave closed them first) its
  -- autocommand closes the floats, before any redraw (a headless Neovim redraws only when asked); with none (:noautocmd, an 'eventignore' that holds it, a close inside another
  -- autocommand's callback that is not nested, its tab closed under :noautocmd) the next redraw's finish, which does not
  -- draw that window, drops the state and closes the floats
  local members = {
    { ":close!", "new", true, function() vim.cmd("close!") end },
    { ":tabclose from another tab", "tabnew", true, function() vim.cmd("noautocmd tabprevious") vim.cmd("tabclose " .. vim.fn.tabpagenr("$")) end },
    { ":noautocmd close!", "new", false, function() vim.cmd("noautocmd close!") end },
    { "'eventignore' holding WinClosed", "new", false, function(w)
      local save = vim.o.eventignore
      vim.o.eventignore = "WinClosed"
      vim.api.nvim_win_close(w, true)
      vim.o.eventignore = save
    end },
    { "nvim_win_close in an autocommand callback that is not nested", "new", false, function(w, g)
      vim.api.nvim_create_autocmd("User", { group = g, pattern = "CbxR59Gone", callback = function() vim.api.nvim_win_close(w, true) end })
      vim.api.nvim_exec_autocmds("User", { pattern = "CbxR59Gone" })
    end },
    { ":noautocmd tabclose", "tabnew", false, function() vim.cmd("noautocmd tabclose") end },
  }
  for _, m in ipairs(members) do
    local how, event = m[1], m[3]
    BF._close_all()
    vim.cmd(m[2])
    local w = vim.api.nvim_get_current_win()
    need(w, 0)
    vim.wait(5000, function() return BF._windows() > 0 end, 5)
    need(w, 0)
    vim.wait(20000, function() return not BF._timer_on() end, 20)
    local floats = {}
    for _, f in ipairs(BF._state(w) and BF._state(w).pool or {}) do floats[#floats + 1] = f.win end
    local shown0, timer0 = shown(w), BF._timer_on()
    local fired = 0
    local g = vim.api.nvim_create_augroup("cbx_r59_gone", { clear = true })
    vim.api.nvim_create_autocmd("WinClosed", { group = g, pattern = tostring(w), callback = function() fired = fired + 1 end })
    m[4](w, g)
    vim.api.nvim_del_augroup_by_id(g)
    local gone = not vim.api.nvim_win_is_valid(w)
    if not event then BF.finish() end
    vim.wait(5000, function() return BF._state(w) == nil end, 5)
    local left = 0
    for _, fw in ipairs(floats) do if vim.api.nvim_win_is_valid(fw) then left = left + 1 end end
    chk(("R59 a window closed by %s while its float is shown: %s drops its state and its floats, with no timer"):format(how,
        event and "WinClosed (no redraw)" or "no WinClosed comes, the next redraw's finish"),
      gone and fired == (event and 1 or 0) and shown0 == 1 and #floats >= 1 and timer0 == false and BF._state(w) == nil and left == 0
        and BF._timer_on() == false,
      ("closed %s, WinClosed %d, shown %d, floats %d, timer before %s, state %s, floats left %d, timer %s"):format(tostring(gone), fired, shown0, #floats,
        tostring(timer0), tostring(BF._state(w) ~= nil), left, tostring(BF._timer_on())))
  end
  -- a notebook window in a tab page that is not the current one: nothing of it is on the screen, and Neovim 0.11.5 crashes
  -- when nvim_win_close closes the last window of another tab page that holds a float (any float). TabLeave closes the floats
  -- of the windows of the tab page left, at once, keeping how many each showed; a change of tab page under :noautocmd leaves
  -- them to the redraw that follows (finish, which closes them after it if the window is still away); TabEnter makes as
  -- many again before the redraw that places them. The notebook's own provider is out of the way here: a change of tab page
  -- leaves a redraw pending that a float's nvim__redraw can run at once, and that provider would then hide the floats of this
  -- plain buffer (idle), which a notebook's window never is
  vim.api.nvim_set_decoration_provider(Render._rborder_ns, {})
  local tab_ok, tab_err = pcall(function()
    local function tab_window()
      BF._close_all()
      vim.cmd("tabnew")
      local w = vim.api.nvim_get_current_win()
      need(w, 0)
      vim.wait(5000, function() return BF._windows() > 0 end, 5)
      need(w, 0)
      local fl = {}
      for _, f in ipairs(BF._state(w) and BF._state(w).pool or {}) do fl[#fl + 1] = f.win end
      return w, fl, shown(w)
    end
    local function valid_of(list)
      local n = 0
      for _, fw in ipairs(list) do if vim.api.nvim_win_is_valid(fw) then n = n + 1 end end
      return n
    end
    local wt, tfl, tsh = tab_window()
    vim.cmd("tabprevious")
    local st_left, fl_left, parked_left = BF._state(wt), valid_of(tfl), BF._parked(wt)
    vim.api.nvim_win_close(wt, true)
    chk("R59 its tab page left: TabLeave closes the window's floats at once and keeps how many it showed; its last window closed with nvim_win_close from here, Neovim goes on",
      tsh == 1 and #tfl >= 1 and st_left == nil and fl_left == 0 and parked_left == 1 and not vim.api.nvim_win_is_valid(wt) and #vim.api.nvim_list_tabpages() == 1,
      ("shown %d, floats %d, state %s, floats left %d, parked %s, tab pages %d"):format(tsh, #tfl, tostring(st_left ~= nil), fl_left, tostring(parked_left),
        #vim.api.nvim_list_tabpages()))
    wt, tfl, tsh = tab_window()
    vim.cmd("noautocmd tabprevious")
    local st_noau = BF._state(wt) ~= nil
    BF.finish()
    vim.wait(5000, function() return BF._state(wt) == nil end, 5)
    local st_after, fl_after, parked_after = BF._state(wt), valid_of(tfl), BF._parked(wt)
    vim.cmd("noautocmd call nvim_win_close(" .. wt .. ", v:true)")
    chk("R59 its tab page left under :noautocmd: the next redraw's finish closes the floats and keeps how many it showed; its last window closed from here, Neovim goes on",
      tsh == 1 and st_noau and st_after == nil and fl_after == 0 and parked_after == 1 and not vim.api.nvim_win_is_valid(wt) and #vim.api.nvim_list_tabpages() == 1,
      ("shown %d, state before the redraw %s, after %s, floats left %d, parked %s"):format(tsh, tostring(st_noau), tostring(st_after ~= nil), fl_after, tostring(parked_after)))
    wt, tfl, tsh = tab_window()
    vim.cmd("noautocmd tabprevious")
    BF.finish()
    vim.cmd("noautocmd tabnext " .. vim.fn.tabpagenr("$"))
    vim.wait(100)
    chk("R59 its tab page entered again before the closing the redraw asked for runs: the window keeps its floats",
      tsh == 1 and BF._state(wt) ~= nil and valid_of(tfl) == #tfl and #tfl >= 1 and shown(wt) == 1, ("state %s, floats %d of %d, shown %d"):format(tostring(BF._state(wt) ~= nil),
        valid_of(tfl), #tfl, shown(wt)))
    vim.cmd("tabprevious")
    vim.cmd("tabnext " .. vim.fn.tabpagenr("$"))
    local st_back = BF._state(wt)
    local made_back, parked_back = st_back and #st_back.pool or 0, BF._parked(wt)
    need(wt, 0)
    chk("R59 its tab page left and entered again: TabEnter makes the float it showed before the redraw, which shows it",
      made_back == 1 and parked_back == nil and shown(wt) == 1, ("made %d, parked %s, shown %d"):format(made_back, tostring(parked_back), shown(wt)))
    vim.cmd("tabclose")
    vim.wait(200)
  end)
  vim.api.nvim_set_decoration_provider(Render._rborder_ns, Render._rborder_provider)
  if not tab_ok then error(tab_err, 0) end
  BF._close_all()
  vim.api.nvim_set_current_win(win)
end)

-- ── the clock every timed check reads (PC; tests/lib/cells/perfclock.lua) ──────
-- A budget is judged on the CPU time of the thread, and only on the samples the host left alone when
-- the figures are over the limit: PASS on any reading within it, FAIL when the clean ones are over,
-- UNDECIDED (a pass with a note) when the host left too few clean ones.
section("PC", function() with_load(0, function()
  local ok, PC = pcall(dofile, vim.fn.fnamemodify(here, ":p:h") .. "/../../lib/cells/perfclock.lua")
  chk("PC the clock loads", ok and type(PC) == "table", ok and "" or PC)
  if not (ok and type(PC) == "table") then return end
  -- the thread's CPU time: a busy loop moves it by about its length, a sleep does not
  local c0, h0 = PC.cpu(), vim.uv.hrtime()
  local x = 0
  while vim.uv.hrtime() - h0 < 30e6 do x = x + 1 end
  local busy = (PC.cpu() - c0) / 1e6
  chk(("PC cpu() moves by the CPU of a 30 ms busy loop (%.1f ms)"):format(busy), busy > 10 and busy < 35, busy)
  local c1 = PC.cpu()
  vim.uv.sleep(20)
  local slept = (PC.cpu() - c1) / 1e6
  chk(("PC cpu() does not move across a 20 ms sleep (%.2f ms)"):format(slept), slept < 2, slept)
  local off = PC.offcore()
  if vim.uv.os_uname().sysname == "Darwin" then
    chk("PC offcore() is a number of ns, 0 or more, on macOS", type(off) == "number" and off >= 0, tostring(off))
    local o0 = PC.offcore()
    local h1 = vim.uv.hrtime()
    while vim.uv.hrtime() - h1 < 20e6 do x = x + 1 end
    chk("PC offcore() never goes back", PC.offcore() >= o0)
  else
    chk("PC offcore() is unknown (nil) where the system does not say", off == nil, tostring(off))
  end
  -- the verdict on made-up samples (cpu in ns; limit 1.5 ms)
  local function made(n, cpu, clean, over)
    local t = {}
    for i = 1, n do t[i] = { cpu = cpu, wall = cpu * (over or 1), clean = clean } end
    return t
  end
  local function join(...)
    local out = {}
    for _, t in ipairs({ ... }) do for _, s in ipairs(t) do out[#out + 1] = s end end
    return out
  end
  local ms = 1e6
  -- the redraw cycles of a try (D14b): { cpu, wall } of each, from the provider's on_start to its on_end; clean when the wall time
  -- less the CPU time, summed, is within 5 % of the summed wall time plus 0.2 ms
  local function cycles(n, cpu, lost)
    local t = {}
    for i = 1, n do t[i] = { cpu = cpu, wall = cpu + (i == 1 and lost or 0) } end
    return t
  end
  chk("PC cycles_clean() is a function", type(PC.cycles_clean) == "function", type(PC.cycles_clean))
  if type(PC.cycles_clean) == "function" then
    chk("PC cycles_clean(): cycles whose wall time equals their CPU time are clean", PC.cycles_clean(cycles(5, 2 * ms, 0)) == true)
    chk("PC cycles_clean(): one cycle of five with 5 ms more wall time than CPU time is not clean", PC.cycles_clean(cycles(5, 2 * ms, 5 * ms)) == false)
    chk("PC cycles_clean(): an empty list is clean", PC.cycles_clean({}) == true)
    chk("PC cycles_clean(): the share is of the summed wall time (0.9 ms lost in 20 ms is clean, 1.5 ms is not)",
      PC.cycles_clean(cycles(5, 4 * ms, 0.9 * ms)) == true and PC.cycles_clean(cycles(5, 4 * ms, 1.5 * ms)) == false)
    chk("PC cycles_clean(): a short wait inside one long cycle is within the share (0.4 ms in 20 ms)",
      PC.cycles_clean(cycles(2, 10 * ms, 0.4 * ms)) == true)
  end
  local v = PC.verdict(made(20, 1 * ms, true), 1.5 * ms, 0.95)
  chk("PC samples all within the limit: PASS on all of them", v.state == "PASS" and v.basis == "all", vim.inspect(v))
  v = PC.verdict(join(made(10, 2 * ms, true), made(10, 9 * ms, false)), 1.5 * ms, 0.95)
  chk("PC clean samples beyond the limit: FAIL", v.state == "FAIL" and v.basis == "clean", vim.inspect(v))
  v = PC.verdict(join(made(10, 1 * ms, true), made(10, 9 * ms, false)), 1.5 * ms, 0.95)
  chk("PC the others beyond the limit, the clean ones within: PASS on the clean ones", v.state == "PASS" and v.basis == "clean"
    and v.share == 0.5, vim.inspect(v))
  v = PC.verdict(join(made(3, 1 * ms, true), made(17, 9 * ms, false)), 1.5 * ms, 0.95)
  chk("PC too few clean samples, the rest beyond: UNDECIDED", v.state == "UNDECIDED" and v.basis == "busy", vim.inspect(v))
  v = PC.verdict(join(made(9, 2 * ms, true), made(41, 9 * ms, false)), 1.5 * ms, 0.95)
  chk("PC clean samples under a fifth of them: UNDECIDED however many", v.state == "UNDECIDED", vim.inspect(v))
  v = PC.verdict(join(made(8, 2 * ms, true), made(24, 9 * ms, false)), 1.5 * ms, 0.5)
  chk("PC 8 clean samples making a quarter of them are enough to decide", v.state == "FAIL" and v.basis == "clean", vim.inspect(v))
  -- the median and the 95th percentile are the sorted samples' ceil(q * n)th
  local ramp = {}
  for i = 1, 20 do ramp[i] = { cpu = i * ms, wall = i * ms, clean = true } end
  chk("PC the median of 20 is the 10th, the 95th percentile the 19th", PC.verdict(ramp, 99 * ms, 0.5).value == 10 * ms
    and PC.verdict(ramp, 99 * ms, 0.95).value == 19 * ms)
  -- a wall reading is clean only when the thread also ran for most of it
  local waited = {}
  for i = 1, 20 do waited[i] = { cpu = 0.2 * ms, wall = 4 * ms, clean = true } end
  chk("PC a wall reading of samples that waited is not clean", PC.verdict(waited, 1 * ms, 0.5, "wall").state == "UNDECIDED"
    and PC.verdict(waited, 1 * ms, 0.5, "cpu").state == "PASS")
  -- the figures a sample is made of: a made sample's wall less cpu and the offcore time decide whether it is clean
  local s = PC.run(function() end, 1000)
  chk("PC run(): a sample has cpu, wall, a clean flag and the calls it covered", type(s.cpu) == "number" and type(s.wall) == "number"
    and type(s.clean) == "boolean" and s.n == 1000, vim.inspect(s))
  -- collect() takes more samples while the verdict is undecided, up to the cap, and none once it is decided
  local taken = 0
  local sc, vc = PC.collect(function() taken = taken + 1 return { cpu = 9 * ms, wall = 9 * ms, clean = false } end, 12, 100, 1.5 * ms, 0.5)
  chk("PC collect(): undecided samples are added up to the cap", vc.state == "UNDECIDED" and #sc > 12 and #sc == taken, #sc)
  taken = 0
  sc, vc = PC.collect(function() taken = taken + 1 return { cpu = 1 * ms, wall = 1 * ms, clean = true } end, 12, 100, 1.5 * ms, 0.5)
  chk("PC collect(): a decided verdict takes exactly the samples asked for", vc.state == "PASS" and #sc == 12 and taken == 12, #sc)
  -- whole measurements: any try within the limit passes, a clean try beyond it fails, none clean is undecided
  chk("PC tries(): one try within the limit passes", PC.tries({ { 40 * ms, false }, { 20 * ms, false } }, 30 * ms).state == "PASS")
  chk("PC tries(): every try beyond it and one clean fails", PC.tries({ { 40 * ms, false }, { 35 * ms, true } }, 30 * ms).state == "FAIL")
  chk("PC tries(): every try beyond it and none clean is undecided", PC.tries({ { 40 * ms, false }, { 35 * ms, false } }, 30 * ms).state == "UNDECIDED")
  -- the line a budget prints, and what passes: UNDECIDED passes with its note, FAIL does not
  chk("PC ok(): PASS and UNDECIDED pass, FAIL does not", PC.ok({ state = "PASS" }) and PC.ok({ state = "UNDECIDED" })
    and not PC.ok({ state = "FAIL" }))
  local line = PC.report("probe", PC.verdict(made(20, 1 * ms, true), 1.5 * ms, 0.5), made(20, 1 * ms, true), 1.5 * ms, "ms")
  chk("PC report(): the budget's name, cpu, wall, basis and clean share", line:find("probe", 1, true) and line:find("cpu", 1, true)
    and line:find("wall", 1, true) and line:find("all", 1, true) and line:find("100%%"), line)
  local busy_line = PC.report("probe", PC.verdict(made(20, 9 * ms, false), 1.5 * ms, 0.5), made(20, 9 * ms, false), 1.5 * ms, "ms")
  chk("PC report(): an undecided budget says UNDECIDED busy", busy_line:find("UNDECIDED busy", 1, true) ~= nil, busy_line)
  -- the machine factor (tests/lib/suite/machine_factor.lua): a limit is held at this machine's speed, the limit times the
  -- factor, in verdict() and tries(); at 1 it is the limit as written; report() gives the limit used and the factor
  with_factor(2, function()
    local within = PC.verdict(made(20, 2.8 * ms, true), 1.5 * ms, 0.5)
    local over = PC.verdict(made(20, 3.2 * ms, true), 1.5 * ms, 0.5)
    chk("PC machine factor 2: clean samples at 1.87 times a limit of 1.5 ms PASS, at 2.13 times it FAIL",
      within.state == "PASS" and over.state == "FAIL", vim.inspect({ within.state, over.state }))
    chk("PC machine factor 2: tries() holds its limit at twice it too (a clean 50 ms try within 30 ms x 2 passes, 70 ms fails)",
      PC.tries({ { 50 * ms, true } }, 30 * ms).state == "PASS" and PC.tries({ { 70 * ms, true } }, 30 * ms).state == "FAIL")
    local fline = PC.report("probe", over, made(20, 3.2 * ms, true), 1.5 * ms, "ms")
    chk("PC machine factor 2: report() prints the limit used and the factor", fline:find("limit 3.000 ms (1.500 x2.00 for this machine)", 1, true) ~= nil, fline)
  end)
  with_factor(1, function()
    chk("PC machine factor 1: the same samples at 1.87 times the limit FAIL (the limit as written)",
      PC.verdict(made(20, 2.8 * ms, true), 1.5 * ms, 0.5).state == "FAIL")
    local line1 = PC.report("probe", PC.verdict(made(20, 1 * ms, true), 1.5 * ms, 0.5), made(20, 1 * ms, true), 1.5 * ms, "ms")
    chk("PC machine factor 1: report() names no factor", line1:find("for this machine", 1, true) == nil, line1)
  end)
  -- the runner rule (machine_factor.lua M.report): on a GitHub runner a time the clean samples decide over its limit,
  -- within 3 times it, is REPORTED (it passes, and report() says so); beyond 3 times it fails; off a runner it fails
  with_factor(1, function()
    local near, far = made(20, 2.8 * ms, true), made(20, 4.6 * ms, true)
    local vn, vf = PC.verdict(near, 1.5 * ms, 0.5), PC.verdict(far, 1.5 * ms, 0.5)
    chk("PC runner rule: clean samples at 1.87 times the limit are REPORTED on a runner, and pass",
      vn.state == "REPORTED" and vn.basis == "clean" and PC.ok(vn), vim.inspect(vn))
    chk("PC runner rule: at 3.07 times it they FAIL", vf.state == "FAIL" and not PC.ok(vf), vim.inspect(vf))
    local tn, tf = PC.tries({ { 80 * ms, true } }, 30 * ms), PC.tries({ { 95 * ms, true } }, 30 * ms)
    chk("PC runner rule: tries() of a clean 80 ms try against 30 ms is REPORTED, of 95 ms FAIL",
      tn.state == "REPORTED" and PC.ok(tn) and tf.state == "FAIL", vim.inspect({ tn.state, tf.state }))
    local line = PC.report("probe", vn, near, 1.5 * ms, "ms")
    chk("PC runner rule: report() says REPORTED", line:find("REPORTED: over its limit, within 3 times it on a GitHub runner",
      1, true) ~= nil and not line:find("FAIL", 1, true), line)
  end, true)
  with_factor(1, function()
    chk("PC runner rule: off a runner the same samples FAIL", PC.verdict(made(20, 2.8 * ms, true), 1.5 * ms, 0.5).state == "FAIL")
  end, false)
end) end)

-- ── the load rule of a time verdict (PC, D24) ─────────────────────────────────────────────────────────
-- A time over its limit is a measurement only at a 1-minute load of at most the host's cores: above that it reads
-- UNDECIDED with basis load, which passes and says so; a time within its limit is decided at any load; work (PC.work) does
-- not read the load. The load is PC.load(): JNV_PC_LOAD, else PC._load, else the host's.
section("PC D24", function() with_factor(1, function()
  local ms = 1e6
  local function made(n, cpu, clean)
    local t = {}
    for i = 1, n do t[i] = { cpu = cpu, wall = cpu, clean = clean } end
    return t
  end
  chk("PC D24 the load and its limit are there: the limit is the host's cores", type(PC.load) == "function" and type(PC.time_ok) == "function"
    and PC.load_limit == vim.uv.available_parallelism() and PC.load_limit >= 1, tostring(PC.load_limit))
  -- where the load comes from: JNV_PC_LOAD first, then a test's PC._load, then the host's
  local env, was, envf = vim.env.JNV_PC_LOAD, PC._load, vim.env.JNV_PC_LOAD_FILE
  vim.env.JNV_PC_LOAD, PC._load, vim.env.JNV_PC_LOAD_FILE = nil, nil, nil
  local host, host_lim = PC.load()
  PC._load = function() return 41 end
  local via_hook = PC.load()
  vim.env.JNV_PC_LOAD = "7"
  local via_env = PC.load()
  PC._load, vim.env.JNV_PC_LOAD = was, env
  chk("PC D24 load(): the host's 1-minute load, a test's PC._load before it, JNV_PC_LOAD before both",
    type(host) == "number" and host >= 0 and math.abs(host - (vim.uv.loadavg())) < 20 and host_lim == PC.load_limit, ("%s %s"):format(host, host_lim))
  chk("PC D24 load(): PC._load answers when set, JNV_PC_LOAD over it", via_hook == 41 and via_env == 7, ("%s %s"):format(via_hook, via_env))
  -- a container in a virtual machine reads the virtual machine's load, not the load of the host its cores run on: the driver
  -- keeps the host's figures ("<1-minute load> <cores>") in the file JNV_PC_LOAD_FILE names, and the machine nearer its
  -- limit decides; a file not written for a minute, or one that holds no figure, is not read
  local lf = vim.fn.tempname()
  local function put(text, age)
    local f = assert(io.open(lf, "w"))
    f:write(text)
    f:close()
    if age then
      local t = os.time() - age
      vim.uv.fs_utime(lf, t, t)
    end
  end
  local own0 = PC._loadavg
  local got = {}
  vim.env.JNV_PC_LOAD, PC._load, vim.env.JNV_PC_LOAD_FILE = nil, nil, lf
  -- this machine at a quarter of its cores
  local own = PC.load_limit / 4
  PC._loadavg = function() return own end
  local rows = {
    { "host above its cores", "40 32\n", nil, 40, 32 },
    { "host nearer its limit than this machine, within it", "20 32\n", nil, 20, 32 },
    { "this machine nearer its limit", "4 32\n", nil, own, PC.load_limit },
    { "a figure with no cores (this machine's cores)", "99.5\n", nil, 99.5, PC.load_limit },
    { "a figure with 0 cores (this machine's cores)", "40 0\n", nil, 40, PC.load_limit },
    { "a file not written for ten minutes", "40 32\n", 600, own, PC.load_limit },
    { "a file stamped ten minutes ahead", "40 32\n", -600, own, PC.load_limit },
    { "a file with no figure", "load: high\n", nil, own, PC.load_limit },
    { "an empty file", "", nil, own, PC.load_limit },
  }
  for _, r in ipairs(rows) do
    put(r[2], r[3])
    local l, lim = PC.load()
    got[#got + 1] = ("%s: %s %s"):format(r[1], tostring(l), tostring(lim))
    r.ok = l == r[4] and lim == r[5]
  end
  vim.fn.delete(lf)
  local l_none, lim_none = PC.load()
  put("40 32\n")
  local v_file = PC.verdict(made(10, 9 * ms, true), 1.5 * ms, 0.5)
  local line_file = PC.report("probe", v_file, made(10, 9 * ms, true), 1.5 * ms, "ms")
  local tok_file, tnote_file = PC.time_ok(false)
  local tries_file = PC.tries({ { 40 * ms, true } }, 30 * ms)
  put("20 32\n")
  local v_in = PC.verdict(made(10, 9 * ms, true), 1.5 * ms, 0.5)
  local tok_in, tnote_in = PC.time_ok(false)
  local tries_in = PC.tries({ { 40 * ms, true } }, 30 * ms)
  put("4 32\n")
  local v_own = PC.verdict(made(10, 9 * ms, true), 1.5 * ms, 0.5)
  vim.fn.delete(lf)
  PC._loadavg, PC._load, vim.env.JNV_PC_LOAD, vim.env.JNV_PC_LOAD_FILE = own0, was, env, envf
  local all_rows = true
  for _, r in ipairs(rows) do all_rows = all_rows and r.ok end
  chk("PC D24 load(): JNV_PC_LOAD_FILE's figures decide when the host is nearer its limit; a stale, empty or unreadable file is not read",
    all_rows, table.concat(got, "; "))
  chk("PC D24 load(): a file that is gone is not read (this machine's load)", l_none == own and lim_none == PC.load_limit, ("%s %s"):format(l_none, lim_none))
  chk("PC D24 verdict(), report(), time_ok(), tries(): over the limit with the host at 40 of its 32 cores: UNDECIDED load 40 (limit 32)",
    v_file.state == "UNDECIDED" and v_file.basis == "load" and v_file.load == 40 and line_file:find("UNDECIDED load 40 (limit 32)", 1, true) ~= nil
      and tok_file == true and tnote_file == "UNDECIDED load 40 (limit 32)" and tries_file.state == "UNDECIDED" and tries_file.basis == "load",
    vim.inspect({ v_file, line_file, tok_file, tnote_file, tries_file }))
  chk("PC D24 verdict(), time_ok(), tries(): over the limit with the host at 20 of its 32 cores (within them): FAIL, basis clean, judged against the host's cores",
    v_in.state == "FAIL" and v_in.basis == "clean" and tok_in == false and tnote_in == nil and tries_in.state == "FAIL" and tries_in.basis == "clean",
    vim.inspect({ v_in, tok_in, tnote_in, tries_in }))
  chk("PC D24 verdict(): over the limit with the host at 4 of its 32 cores and this machine at a quarter of its own: FAIL, basis clean",
    v_own.state == "FAIL" and v_own.basis == "clean", vim.inspect(v_own))
  -- a verdict at a load above the cores: UNDECIDED, basis load, passes, prints the load
  local over = made(10, 9 * ms, true)
  local v99, line99, v1, within99, tries99, tries1, tries_in99, tries_busy99, ok99, note99, ok1, note1, okt99, taken99, taken1, st99
  with_load(99, function()
    v99 = PC.verdict(over, 1.5 * ms, 0.5)
    line99 = PC.report("probe", v99, over, 1.5 * ms, "ms")
    within99 = PC.verdict(made(10, 1 * ms, true), 1.5 * ms, 0.5)
    tries99 = PC.tries({ { 40 * ms, false }, { 35 * ms, true } }, 30 * ms)
    tries_in99 = PC.tries({ { 40 * ms, false }, { 20 * ms, true } }, 30 * ms)
    tries_busy99 = PC.tries({ { 40 * ms, false }, { 35 * ms, false } }, 30 * ms)
    ok99, note99 = PC.time_ok(false)
    okt99 = PC.time_ok(true)
    taken99 = 0
    PC.collect(function() taken99 = taken99 + 1 return { cpu = 9 * ms, wall = 9 * ms, clean = true } end, 8, 3000, 1.5 * ms, 0.5)
    local limits = PC.limits
    PC.limits = { ["t load kb"] = { mean = 4 } }
    local t = {}
    for i = 1, 30 do t[i] = { instr = 11000, kb = 11, cpu = 1e5, wall = 1e5, clean = true } end
    st99 = PC.work("t load kb", t, "mean", "kb").state
    PC.limits = limits
  end)
  with_load(1, function()
    v1 = PC.verdict(over, 1.5 * ms, 0.5)
    tries1 = PC.tries({ { 40 * ms, false }, { 35 * ms, true } }, 30 * ms)
    ok1, note1 = PC.time_ok(false)
    taken1 = 0
    PC.collect(function() taken1 = taken1 + 1 return { cpu = 9 * ms, wall = 9 * ms, clean = true } end, 8, 3000, 1.5 * ms, 0.5)
  end)
  chk("PC D24 verdict(): clean samples over the limit at a load of 99 are UNDECIDED, basis load, and pass",
    v99.state == "UNDECIDED" and v99.basis == "load" and v99.load == 99 and PC.ok(v99), vim.inspect(v99))
  chk("PC D24 report(): says UNDECIDED load 99 and the cores", line99:find("UNDECIDED load 99 (limit " .. PC.load_limit .. ")", 1, true) ~= nil
    and line99:find("UNDECIDED busy", 1, true) == nil, line99)
  chk("PC D24 verdict(): the same samples at a load of 1 FAIL, basis clean", v1.state == "FAIL" and v1.basis == "clean" and not PC.ok(v1), vim.inspect(v1))
  chk("PC D24 verdict(): samples within the limit PASS at a load of 99 (a busy host only makes a reading slower)",
    within99.state == "PASS" and within99.basis == "all", vim.inspect(within99))
  chk("PC D24 tries(): a clean try over the limit at a load of 99 is UNDECIDED, basis load; at 1 FAIL",
    tries99.state == "UNDECIDED" and tries99.basis == "load" and tries99.load == 99 and PC.ok(tries99) and tries1.state == "FAIL" and tries1.basis == "clean",
    vim.inspect({ tries99, tries1 }))
  chk("PC D24 tries(): a try within the limit PASSes at a load of 99, and with no clean try the basis stays busy",
    tries_in99.state == "PASS" and tries_busy99.state == "UNDECIDED" and tries_busy99.basis == "busy", vim.inspect({ tries_in99, tries_busy99 }))
  chk("PC D24 time_ok(): false is true with the note at a load of 99 and false at 1, true is true at both",
    ok99 == true and note99 == "UNDECIDED load 99 (limit " .. PC.load_limit .. ")" and ok1 == false and note1 == nil and okt99 == true,
    vim.inspect({ ok99, note99, ok1, note1, okt99 }))
  chk("PC D24 collect(): samples over the limit at a load of 99 are taken as asked (8 calls), not until the cap; at 1 too (it FAILs)",
    taken99 == 8 and taken1 == 8, ("%s %s"):format(taken99, taken1))
  chk("PC D24 work(): a figure over its limit FAILs at a load of 99 (work does not read the load)", st99 == "FAIL", tostring(st99))
end) end)

-- ── the work rule (PC, D20): a budget the plan added is judged on work, which the host cannot move ──────
-- The thread's instructions (thread_selfcounts, else the process's through proc_pid_rusage; arm64 macOS only, checked
-- live at load), the Lua garbage made inside a meter's wrapped calls, and PC.work, which compares a statistic of them
-- with the table tests/lib/cells/budget_ki.lua: PASS or FAIL, never undecided; CAL while the limits are read
-- (JNV_PC_CAL), NOCOUNTER (a pass that says "not judged") for instructions on a host with no counter.
section("PC D20", function()
  local need = { "instr", "_instr_source", "stat", "work", "work_value", "work_report" }
  local missing = {}
  for _, n in ipairs(need) do
    if type(PC[n]) ~= "function" then missing[#missing + 1] = n end
  end
  chk("PC D20 the work functions are there (instr, _instr_source, stat, work, work_value, work_report) and the table of limits",
    #missing == 0 and type(PC.limits) == "table", "missing: " .. table.concat(missing, ", ") .. " limits " .. type(PC.limits))
  if #missing > 0 then return end
  local kind0 = PC.instr_kind
  local okf, ffi = pcall(require, "ffi")
  local mac_arm = okf and ffi.os == "OSX" and ffi.arch == "arm64"
  local vm = mac_arm and vim.trim(vim.fn.system({ "sysctl", "-n", "kern.hv_vmm_present" })) or "n/a"
  local function loop(n)
    local x = 0
    for i = 1, n do x = x + i % 7 end
    return x
  end
  if jit then jit.off(loop) end
  local function read(n)
    local i0 = PC.instr()
    loop(n)
    return PC.instr() - i0
  end
  -- The least of k readings. The counter also counts what the kernel does on the thread's behalf while it runs (an
  -- interrupt, a page brought back, the switch to another thread), which a busy host adds to any span, never takes
  -- from it: a single reading of the same work moves by 140,000 instructions about once in a thousand short spans
  -- at a load of 50 (and the full suite failed on one at a load of 224); the least of five does not move.
  local function least(k, fn)
    local best = math.huge
    for _ = 1, k do
      local v = fn()
      if v == nil then return nil end
      if v < best then best = v end
    end
    return best
  end
  -- 1. the counter is live where the machine has one: the source found at load reads a number that a loop moves
  local a0 = PC.instr()
  loop(100000)
  local a1 = PC.instr()
  local counted = kind0 ~= nil and type(a0) == "number" and type(a1) == "number" and a1 - a0 >= 100000
  if mac_arm and vm == "0" then
    chk("PC D20 on arm64 macOS (no virtual machine) the thread's instruction counter is live (else the work budgets are not judged)",
      kind0 == "thread" and counted, ("kind %s, a loop of 100,000 steps read %s"):format(tostring(kind0), (a0 and a1) and (a1 - a0) or "nothing"))
  else
    chk(("PC D20 no instruction counter is asked of this host (%s %s, virtual machine %s): the kind is %s, the instruction checks below pass as not judged")
      :format(okf and ffi.os or "?", okf and ffi.arch or "?", vm, tostring(kind0)), true)
  end
  local env_cal, env_scale, sink = vim.env.JNV_PC_CAL, vim.env.JNV_KI_SCALE, PC.cal_sink
  vim.env.JNV_PC_CAL, vim.env.JNV_KI_SCALE = nil, nil
  local okr, errr = pcall(function()
    if counted then
      -- 2. the same work reads the same instructions, and twice the work twice as many
      read(200000)
      local r200 = function() return read(200000) end
      local a, b = least(5, r200), least(5, r200)
      local d = least(5, function() return read(400000) end)
      chk(("PC D20 a loop of 200,000 steps reads the same instructions twice within 1 %% (%d and %d)"):format(a, b),
        a > 100000 and math.abs(a - b) <= 0.01 * math.min(a, b), ("%d %d"):format(a, b))
      chk(("PC D20 and one of 400,000 steps 1.9 to 2.1 times as many (%.3f)"):format(d / a), d >= 1.9 * a and d <= 2.1 * a, d / a)
      -- what the checks read is the least of five: a counter that jumps inside the first reading (as the kernel adds to a
      -- span on a busy host; here by 1,000,000, far beyond any tolerance below) leaves the figure as it was
      local real_instr, nread = PC.instr, 0
      PC.instr = function()
        nread = nread + 1
        local v = real_instr()
        return (v and nread >= 2) and v + 1000000 or v
      end
      local okj, jumped = pcall(least, 5, r200)
      PC.instr = real_instr
      chk(("PC D20 the checks read the least of five readings: a jump of 1,000,000 inside the first leaves the loop's figure (%s against %d)"):format(tostring(jumped), a),
        okj and type(jumped) == "number" and math.abs(jumped - a) <= 0.01 * a, tostring(jumped))
      -- 3. the process's source reads the same loop as the thread's; none reads nil; nil puts the first back
      PC.overhead()   -- the meter's cost measured under the first source, so the switch below must measure it again
      local plive = PC._instr_source("process")
      local p = plive and least(5, r200)
      chk(("PC D20 the process's source is live and reads the loop within 2 %% of the thread's (%s and %d)"):format(tostring(p), a),
        plive == true and PC.instr_kind == "process" and p and math.abs(p - a) <= 0.02 * a, ("%s %s"):format(tostring(plive), tostring(p)))
      if plive then
        -- a meter under it takes off its own cost as that source reads it (a read of the process's costs more)
        local mp = PC.meter()
        local wp = mp.wrap(function() return loop(1000) end)
        for _ = 1, 50 do wp() end
        mp.take()
        local rawp = least(5, function() return read(1000) end) - least(5, function() return read(0) end)
        local sp = { instr = least(5, function() wp() return mp.take().instr end) }
        chk(("PC D20 and a meter under it reads a wrapped loop of 1000 steps as the loop's alone within 3 %% (%.0f against %d)"):format(sp.instr or -1, rawp),
          sp.instr and math.abs(sp.instr - rawp) <= 0.03 * rawp, vim.inspect(sp))
      end
      PC._instr_source(false)
      chk("PC D20 with no source instr() is nil, the kind nil, and a sample's instr nil", PC.instr() == nil and PC.instr_kind == nil
        and PC.run(function() end, 1).instr == nil, tostring(PC.instr_kind))
      PC._instr_source(nil)
      chk("PC D20 _instr_source(nil) puts back the source found at load", PC.instr_kind == kind0 and type(PC.instr()) == "number",
        tostring(PC.instr_kind))
      -- 4. a sample carries the instructions per call
      local one = least(5, r200)
      local s = { instr = least(3, function() return PC.run(function() loop(200000) end, 10).instr end) }
      chk(("PC D20 run(fn, 10).instr is the instructions of one call (%.0f against %d alone, within 2 %%)"):format(s.instr or -1, one),
        s.instr and math.abs(s.instr - one) <= 0.02 * one, vim.inspect(s))
    else
      chk("PC D20 (no instruction counter on this host) instr() is nil and a sample's instr nil",
        PC.instr() == nil and PC.run(function() end, 1).instr == nil, tostring(PC.instr()))
    end
    chk("PC D20 made() carries the instructions it is given", PC.made(1, 1, 0, 1, 5).instr == 5, vim.inspect(PC.made(1, 1, 0, 1, 5)))
    -- 5. the meter: the instructions of its wrapped calls with its own taken off, and the garbage made inside them
    -- (a loop of 500 steps: the cost of a wrapped call, about 1,870 instructions, is more than 3 % of it; the
    -- unwrapped reading has the cost of a read taken off, read(0))
    local m = PC.meter()
    local small = 500
    local wl = m.wrap(function() return loop(small) end)
    local empty = function() end
    if jit then jit.off(empty) end
    local we = m.wrap(empty)
    for _ = 1, 1000 do we() end   -- what the JIT does once, before the readings
    wl()
    m.take()
    if counted then
      local raw = least(5, function() return read(small) end) - least(5, function() return read(0) end)
      local s = { instr = least(5, function() wl() return m.take().instr end) }
      chk(("PC D20 the meter's instr of a wrapped loop of %d steps is the loop's alone within 3 %% (%.0f against %d)"):format(small, s.instr or -1, raw),
        s.instr and math.abs(s.instr - raw) <= 0.03 * raw, vim.inspect(s))
      s = { instr = least(3, function() for _ = 1, 1000 do we() end return m.take().instr end) }
      chk(("PC D20 and of 1000 wrapped calls of an empty function nothing but its own cost (%.1f a call, the cost taken off %.0f)")
        :format((s.instr or -1) / 1000, PC.overhead().instr or -1), s.instr and s.instr / 1000 <= 0.05 * PC.overhead().instr, vim.inspect(s))
      -- the instructions are read around the call alone: no read of a clock (a call into the kernel, whose work moves
      -- with the host) is inside the span, so a wrapped call costs about two reads of the counter back to back
      local function b2b() local i0 = PC.instr() local i1 = PC.instr() return i1 - i0 end
      if jit then jit.off(b2b) end
      local two = least(5, b2b)
      chk(("PC D20 the meter reads the instructions around the call alone: a wrapped call's own cost is at most 1.25 times two reads back to back (%.0f against %d)")
        :format(PC.overhead().instr or -1, two), PC.overhead().instr and PC.overhead().instr <= 1.25 * two, vim.inspect(PC.overhead()))
    end
    local function tables() local t = {} for i = 1, 100 do t[i] = {} end return t end
    if jit then jit.off(tables) end
    local wt = m.wrap(tables)
    collectgarbage("collect")
    collectgarbage("stop")
    m.take()
    wt()
    local st = m.take()
    for _ = 1, 1000 do we() end
    local se = m.take()
    local s0 = m.take()
    collectgarbage("restart")
    chk(("PC D20 the meter's kb of a wrapped function that makes 100 empty tables, the collector stopped, is 6 to 9 KB (%.2f)"):format(st.kb or -1),
      st.kb and st.kb >= 6 and st.kb <= 9, vim.inspect(st))
    chk(("PC D20 the meter's own reads make no garbage (1000 wrapped calls of an empty function: %.3f KB)"):format(se.kb or -1),
      se.kb == 0, vim.inspect(se))
    chk("PC D20 after take() the instructions and the garbage start again from 0", s0.kb == 0 and (s0.instr == 0 or (not counted and s0.instr == nil)),
      vim.inspect(s0))
    if jit then
      -- and none with the JIT off and its traces flushed (a flush leaves every read to the interpreter until it is hot
      -- again, where a 64-bit field read is a boxed number): the clocks and the counter are read through 32-bit words
      collectgarbage("collect")
      collectgarbage("stop")
      m.take()
      jit.off()
      jit.flush()
      for _ = 1, 1000 do we() end
      local sj = m.take()
      jit.on()
      collectgarbage("restart")
      chk(("PC D20 and none with the JIT off and its traces flushed (1000 wrapped calls of an empty function: %.3f KB)"):format(sj.kb or -1),
        sj.kb == 0, vim.inspect(sj))
    end
    -- 6. the statistics
    local list = {}
    for i = 1, 20 do list[i] = { instr = (21 - i) * 1000, kb = 21 - i } end   -- largest first: the quantiles sort
    list[21] = { kb = 21 }
    chk("PC D20 stat(): p50 and p95 are the sorted values' ceil(q * n)th, mean the mean, of the samples that have the field",
      PC.stat(list, "instr", "p50") == 10000 and PC.stat(list, "instr", "p95") == 19000 and PC.stat(list, "instr", "mean") == 10500
        and PC.stat(list, "kb", "mean") == 11, vim.inspect({ PC.stat(list, "instr", "p50"), PC.stat(list, "instr", "p95"), PC.stat(list, "instr", "mean") }))
    chk("PC D20 stat(): nil for a field no sample has", PC.stat(list, "nothing", "mean") == nil and PC.stat({}, "instr", "p50") == nil)
    -- 7. the verdicts, with limits put in by the test (instructions in thousands, garbage in KB)
    local limits = PC.limits
    PC.limits = { ["t id"] = { mean = 10, p50 = 10 }, ["t id kb"] = { mean = 4 } }
    local function ks(n, k, clean) local t = {} for i = 1, n do t[i] = { instr = k * 1000, kb = k, cpu = 1e5, wall = 1e5, clean = clean } end return t end
    local w = PC.work("t id", ks(30, 9, true), "mean")
    chk("PC D20 work(): within the limit PASS", w.state == "PASS" and w.value == 9 and w.limit == 10 and w.field == "instr", vim.inspect(w))
    w = PC.work("t id", ks(30, 11, true), "mean")
    chk("PC D20 work(): beyond it FAIL", w.state == "FAIL" and w.note == nil, vim.inspect(w))
    w = PC.work("t id", ks(30, 11, false), "p50")
    chk("PC D20 work(): beyond it FAIL also when every sample is marked not clean (work has no clean rule)", w.state == "FAIL", vim.inspect(w))
    vim.env.JNV_KI_SCALE = "0.5"
    local wh = PC.work("t id", ks(30, 8, true), "mean")
    vim.env.JNV_KI_SCALE = nil
    chk("PC D20 work(): JNV_KI_SCALE=0.5 turns a PASS at 0.8 of the limit into FAIL", PC.work("t id", ks(30, 8, true), "mean").state == "PASS"
      and wh.state == "FAIL", vim.inspect(wh))
    w = PC.work("t none", ks(30, 1, true), "mean")
    chk("PC D20 work(): an id with no entry FAILs and says so", w.state == "FAIL" and w.note == "no limit for t none mean in budget_ki.lua", vim.inspect(w))
    w = PC.work("t id", ks(30, 1, true), "p95")
    chk("PC D20 work(): and so does a statistic its entry lacks", w.state == "FAIL" and w.note == "no limit for t id p95 in budget_ki.lua", vim.inspect(w))
    if counted then
      w = PC.work("t id", {}, "mean")
      chk("PC D20 work(): no sample at all on a host with a counter FAILs (nothing was measured)", w.state == "FAIL" and w.note ~= nil, vim.inspect(w))
    end
    PC._instr_source(false)
    local nc = { PC.run(function() end, 1), PC.run(function() end, 1) }
    local wn = PC.work("t id", nc, "mean")
    local wk = PC.work("t id kb", ks(30, 3, true), "mean", "kb")
    local wk2 = PC.work("t id kb", ks(30, 5, true), "mean", "kb")
    local wk0 = PC.work("t id kb", {}, "mean", "kb")
    PC._instr_source(nil)
    chk("PC D20 work(): no counter reads NOCOUNTER, which passes", wn.state == "NOCOUNTER" and PC.ok(wn) and wn.value == nil, vim.inspect(wn))
    chk("PC D20 work(): the field kb is judged with no counter (3 KB PASS, 5 KB FAIL against 4)", wk.state == "PASS" and wk2.state == "FAIL"
      and wk.field == "kb" and wk.value == 3, vim.inspect({ wk, wk2 }))
    chk("PC D20 work(): garbage with no sample FAILs, with or without a counter", wk0.state == "FAIL", vim.inspect(wk0))
    local cal = {}
    PC.cal_sink = function(l) cal[#cal + 1] = l end
    vim.env.JNV_PC_CAL = "1"
    local wc = PC.work("t id", ks(30, 9.5, true), "mean")
    local wc2 = PC.work("t none", ks(30, 99, true), "p50")
    vim.env.JNV_PC_CAL = nil
    PC.cal_sink = sink
    chk("PC D20 work(): JNV_PC_CAL=1 reads CAL and gives one cal line a reading through PC.cal_sink, also for an id with no entry",
      wc.state == "CAL" and wc2.state == "CAL" and PC.ok(wc) and #cal == 2 and cal[1] == "cal\tt id\tmean\t9.500" and cal[2] == "cal\tt none\tp50\t99.000",
      vim.inspect({ wc, cal }))
    -- 8. the line a work verdict prints
    local rf = PC.work_report(PC.work("t none", ks(30, 1, true), "mean"), ks(30, 1, true), "mean")
    local rp = PC.work_report(PC.work("t id", ks(30, 9, true), "mean"), ks(30, 9, true), "mean", "0.5 ms")
    local rk = PC.work_report(PC.work("t id kb", ks(30, 3, true), "mean", "kb"), ks(30, 3, true), "p95")
    vim.env.JNV_PC_CAL = "1"
    PC.cal_sink = function() end
    local rc = PC.work_report(PC.work("t id", ks(30, 9, true), "mean"), ks(30, 9, true), "mean")
    vim.env.JNV_PC_CAL = nil
    PC.cal_sink = sink
    PC._instr_source(false)
    local rn = PC.work_report(PC.work("t id", nc, "mean"), nc, "mean")
    PC._instr_source(nil)
    PC.limits = limits
    chk("PC D20 work_report(): id, field, value, unit, statistic, limit, the time, the old limit", rp:find("t id: instr 9.0 k (mean), limit 10.0 k; cpu 0.100 ms (mean), was limited to 0.5 ms", 1, true) == 1
      and not rp:find("FAIL", 1, true) and rk:find("t id kb: kb 3.00 KB (mean), limit 4.00 KB; cpu 0.100 ms (p95)", 1, true) == 1, rp .. "\n" .. rk)
    chk("PC D20 work_report(): FAIL with its note", rf:find("  FAIL no limit for t none mean in budget_ki.lua", 1, true) ~= nil, rf)
    chk("PC D20 work_report(): not judged with no counter", rn:find("  not judged: no instruction counter on this host", 1, true) ~= nil, rn)
    chk("PC D20 work_report(): CAL while the limits are read", rc:sub(-5) == "  CAL", rc)
    -- the table the budgets read: every entry an id with a statistic and a positive limit
    local bad = {}
    for id, e in pairs(PC.limits) do
      for st, lim in pairs(type(e) == "table" and e or { [""] = e }) do
        if not (({ p50 = true, p95 = true, mean = true })[st] and type(lim) == "number" and lim > 0) then bad[#bad + 1] = id .. " " .. tostring(st) end
      end
    end
    chk("PC D20 the table of limits (budget_ki.lua beside perfclock.lua) holds an id, a statistic and a positive limit in every entry",
      next(PC.limits) ~= nil and #bad == 0, vim.inspect(bad))
  end)
  PC._instr_source(nil)
  PC.cal_sink = sink
  if jit then jit.on() end
  collectgarbage("restart")
  vim.env.JNV_PC_CAL, vim.env.JNV_KI_SCALE = env_cal, env_scale
  chk("PC D20 (ran without an error)", okr, errr)
end)

-- ── marks kept when unchanged (MD, D16: lua/jupynvim/notebook/markdiff.lua) ─────────────────────────────
-- Every write to a notebook's border namespace goes through the module: a pass (begin, puts, finish) writes only what
-- differs from the pass before (the same owner and ordinal slot holds the same mark), reads where a mark is by its id
-- (typing moves marks), deletes what the pass did not put, and a writer outside a pass asks for a full rebuild.
section("MD", function()
  local okm, MD = pcall(require, "jupynvim.notebook.markdiff")
  chk("MD the module loads", okm, MD)
  if not okm then return end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "aaaa", "bbbb", "cccc", "dddd", "eeee" })
  local ns = vim.api.nvim_create_namespace("cbx_md")
  local nb = { buf = buf, border_ns = ns }
  local function marks() -- id -> { row, col, end_row, end_col }
    local out = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      out[m[1]] = { m[2], m[3], m[4].end_row, m[4].end_col }
    end
    return out
  end
  local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end
  local function writes() return MD._calls.set + MD._calls.del + MD._calls.clear end
  local function spec_a() -- the specs of one pass: owner A three marks, owner B one
    return {
      { "A", 0, 0, { virt_lines = { { { "hdr", "Comment" } } }, virt_lines_above = true } },
      { "A", 2, 0, { virt_lines = { { { " ", "Normal" }, { "│", "Comment" } } }, right_gravity = false } },
      { "A", 2, 0, { virt_lines = { { { "foot" } } }, virt_lines_leftcol = true } },
      { "B", 4, 0, { end_col = 4, conceal = "", priority = 200 } },
    }
  end
  local function pass(specs)
    MD.begin(nb)
    local ids = {}
    for i, sp in ipairs(specs) do
      local ok, id = MD.put(nb, sp[1], sp[2], sp[3], vim.deepcopy(sp[4]))
      ids[i] = ok and id or false
    end
    MD.finish(nb)
    return ids
  end
  -- (a) the same specs twice: the second pass writes nothing and every mark keeps its id
  local ids1 = pass(spec_a())
  chk("MD a: the first pass makes the four marks", count(marks()) == 4 and ids1[1] and ids1[4], vim.inspect(marks()))
  local w0 = writes()
  local ids2 = pass(spec_a())
  chk("MD a: the same specs again write nothing (no set, del or clear call)", writes() == w0, vim.inspect(MD._calls))
  chk("MD a: and every mark keeps its id", vim.deep_equal(ids1, ids2) and count(marks()) == 4, vim.inspect({ ids1, ids2 }))
  -- (b) one chunk changed: one write, the same id
  local sp = spec_a()
  sp[1][4].virt_lines[1][1][1] = "hdr2"
  w0 = writes()
  local ids3 = pass(sp)
  chk("MD b: one chunk changed is one write", writes() == w0 + 1, vim.inspect(MD._calls))
  chk("MD b: the mark keeps its id and holds the new text", ids3[1] == ids1[1]
    and vim.api.nvim_buf_get_extmark_by_id(buf, ns, ids3[1], { details = true })[3].virt_lines[1][1][1] == "hdr2",
    vim.inspect(vim.api.nvim_buf_get_extmark_by_id(buf, ns, ids3[1], { details = true })))
  -- (c) a line inserted above: Neovim moves the marks, the pass at the moved rows keeps them with no write
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "new" })
  local sp_c = spec_a()
  for _, s in ipairs(sp_c) do s[2] = s[2] + 1 end
  sp_c[1][4].virt_lines[1][1][1] = "hdr2"
  w0 = writes()
  local ids4 = pass(sp_c)
  chk("MD c: a line inserted above moves the marks and the next pass writes nothing", writes() == w0
    and vim.deep_equal(ids4, ids3), vim.inspect({ MD._calls, ids3, ids4 }))
  -- (d) a spec on a new last line: moved in place, the same id, one write
  local sp_d = vim.deepcopy(sp_c)
  sp_d[3][2] = 4   -- the footer's line is now the one below
  sp_d[2][2] = 4
  w0 = writes()
  local ids5 = pass(sp_d)
  local m5 = marks()
  chk("MD d: a spec on a new row is written in place (same ids)", ids5[2] == ids4[2] and ids5[3] == ids4[3]
    and m5[ids5[2]][1] == 4 and m5[ids5[3]][1] == 4 and writes() == w0 + 2, vim.inspect({ MD._calls, m5 }))
  -- (e) an owner gone: its marks are deleted
  local sp_e = { sp_d[1], sp_d[2], sp_d[3] }
  w0 = writes()
  local ids6 = pass(sp_e)
  chk("MD e: an owner that put nothing loses its marks", count(marks()) == 3 and MD._calls.set + MD._calls.del + MD._calls.clear == w0 + 1
    and ids6[1] == ids5[1], vim.inspect({ MD._calls, marks() }))
  -- (f) an owner's ordinals shifted (its first spec gone): the slots are written under their ids, the last is deleted;
  -- the second slot goes from left to right gravity where it stands, which is a delete and a mark made again (k)
  local sp_f = { sp_e[2], sp_e[3] }
  local before_f = marks()
  w0 = writes()
  local ids7 = pass(sp_f)
  chk("MD f: the first of three specs gone: two slots written under their ids (one made again), one deleted", count(marks()) == 2
    and ids7[1] == ids6[1] and ids7[2] == ids6[2] and writes() == w0 + 4, vim.inspect({ MD._calls, before_f, marks() }))
  -- (g) mark_full: the pass clears and rebuilds
  MD.mark_full(nb)
  local c0 = MD._calls.clear
  local ids8 = pass(sp_f)
  chk("MD g: after mark_full the pass clears the namespace once and makes the marks again", MD._calls.clear == c0 + 1
    and count(marks()) == 2 and ids8[1] and ids8[2], vim.inspect({ MD._calls, ids7, ids8 }))
  local c1 = MD._calls.clear
  pass(sp_f)
  chk("MD g: and the pass after it does not", MD._calls.clear == c1)
  -- a mark another writer put in the namespace is gone after the rebuild
  vim.api.nvim_buf_set_extmark(buf, ns, 1, 0, { end_col = 2, conceal = "" })
  chk("MD g: an outside writer's mark stays until the rebuild", count(marks()) == 3)
  MD.mark_full(nb)
  pass(sp_f)
  chk("MD g: and the rebuild removes it", count(marks()) == 2, vim.inspect(marks()))
  -- (h) a ranged spec after typing inside its range: the end moved, so it is written
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "aaaa", "bbbb", "cccc", "dddd", "eeee" })
  pass({})
  local rng = { { "R", 1, 1, { end_row = 1, end_col = 3, hl_group = "Comment" } } }
  local idr = pass(rng)[1]
  vim.api.nvim_buf_set_text(buf, 1, 2, 1, 2, { "XY" })   -- typed inside the range: its end moves to column 5
  local moved = vim.api.nvim_buf_get_extmark_by_id(buf, ns, idr, { details = true })
  chk("MD h: (setup) typing inside the range moves the mark's end", moved[3].end_col == 5, vim.inspect(moved))
  w0 = writes()
  local idr2 = pass(rng)[1]
  local back = vim.api.nvim_buf_get_extmark_by_id(buf, ns, idr2, { details = true })
  chk("MD h: the ranged spec is written back (one write, same id, end at 3)", writes() == w0 + 1 and idr2 == idr
    and back[3].end_col == 3 and back[1] == 1 and back[2] == 1, vim.inspect({ MD._calls, back }))
  w0 = writes()
  pass(rng)
  chk("MD h: and kept the pass after", writes() == w0)
  -- a ranged spec whose end_row is missing in opts is read as the row's own
  local rng2 = { { "R2", 3, 0, { end_col = 2, conceal = "", priority = 200 } } }
  pass(rng2)
  w0 = writes()
  pass(rng2)
  chk("MD h: a range with no end_row is kept as it is", writes() == w0)
  -- (i) a right-gravity mark at column 0 pushed by typing: written back to column 0
  pass({})
  local rg = { { "G", 2, 0, { virt_lines = { { { "x" } } } } } }
  local idg = pass(rg)[1]
  vim.api.nvim_buf_set_text(buf, 2, 0, 2, 0, { "Z" })
  local pushed = vim.api.nvim_buf_get_extmark_by_id(buf, ns, idg, {})
  chk("MD i: (setup) typing at column 0 pushes a right-gravity mark", pushed[2] == 1, vim.inspect(pushed))
  w0 = writes()
  local idg2 = pass(rg)[1]
  local backg = vim.api.nvim_buf_get_extmark_by_id(buf, ns, idg2, {})
  chk("MD i: the pass writes it back to column 0 with the same id", writes() == w0 + 1 and idg2 == idg and backg[2] == 0, vim.inspect(backg))
  local lg = { { "L", 2, 0, { virt_lines = { { { "x" } } }, right_gravity = false } } }
  local idl = pass(lg)[1]
  vim.api.nvim_buf_set_text(buf, 2, 0, 2, 0, { "Q" })
  w0 = writes()
  pass(lg)
  chk("MD i: a left-gravity mark stays at column 0 under the same typing and is kept", writes() == w0)
  -- a mark deleted by someone else is made again; a spec that cannot be placed returns false and raises nothing
  pass({})
  local idd = pass({ { "D", 1, 0, { virt_lines = { { { "d" } } } } } })[1]
  vim.api.nvim_buf_del_extmark(buf, ns, idd)
  local idd2 = pass({ { "D", 1, 0, { virt_lines = { { { "d" } } } } } })[1]
  chk("MD: a mark taken away by another writer is made again", idd2 and count(marks()) == 1, vim.inspect(marks()))
  -- the whole namespace cleared by another writer: every mark is made again, each with an id of its own
  pass(spec_a())
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local idc = pass(spec_a())
  local seen_ids, uniq = {}, 0
  for _, id in ipairs(idc) do if id and not seen_ids[id] then seen_ids[id] = true uniq = uniq + 1 end end
  chk("MD: a namespace cleared by another writer is made again, four marks with four ids", count(marks()) == 4 and uniq == 4
    and idc[1] and idc[4], vim.inspect({ idc, marks() }))
  pass({})
  MD.begin(nb)
  local okp, err = MD.put(nb, "E", 99, 0, { virt_lines = { { { "x" } } } })
  MD.finish(nb)
  chk("MD: a spec outside the buffer returns false and an error, never raises", okp == false and type(err) == "string", vim.inspect({ okp, err }))
  MD.begin(nb)
  local okq = pcall(MD.put_strict, nb, "E", 99, 0, { virt_lines = { { { "x" } } } })
  MD.finish(nb)
  chk("MD: put_strict raises it", okq == false)
  -- a slot that failed after it had a mark loses the stale mark
  pass({ { "F", 1, 0, { virt_lines = { { { "f" } } } } } })
  local nf = count(marks())
  MD.begin(nb)
  MD.put(nb, "F", 99, 0, { virt_lines = { { { "f" } } } })
  MD.finish(nb)
  chk("MD: a put that fails where one stood takes the old mark away", count(marks()) == nf - 1, vim.inspect(marks()))
  pass({})
  chk("MD: a pass that puts nothing leaves no mark", count(marks()) == 0)
  -- (j) MD.equal: nested chunks, highlight lists, booleans, missing keys
  chk("MD j: equal nested virt_lines", MD.equal({ virt_lines = { { { "a", "H" }, { "b", { "G1", "G2" } } } }, right_gravity = false },
    { virt_lines = { { { "a", "H" }, { "b", { "G1", "G2" } } } }, right_gravity = false }))
  chk("MD j: a different chunk text", not MD.equal({ virt_lines = { { { "a", "H" } } } }, { virt_lines = { { { "b", "H" } } } }))
  chk("MD j: a different highlight list", not MD.equal({ virt_text = { { "a", { "G1", "G2" } } } }, { virt_text = { { "a", { "G1", "G3" } } } }))
  chk("MD j: false is not missing", not MD.equal({ right_gravity = false }, {}) and not MD.equal({}, { right_gravity = false }))
  chk("MD j: a missing key on either side", not MD.equal({ a = 1 }, { a = 1, b = 2 }) and not MD.equal({ a = 1, b = 2 }, { a = 1 }))
  chk("MD j: booleans, numbers and strings keep their types", not MD.equal({ a = 1 }, { a = "1" }) and not MD.equal({ a = true }, { a = 1 })
    and MD.equal({ a = true, n = 0 }, { n = 0, a = true }))
  chk("MD j: a list longer on one side", not MD.equal({ 1, 2 }, { 1, 2, 3 }) and not MD.equal({ 1, 2, 3 }, { 1, 2 }))
  chk("MD j: the same table is equal and nil equals nil", MD.equal(nil, nil) and MD.equal({}, {}) and not MD.equal({}, nil))
  local big = { virt_lines = {} }
  for i = 1, 40 do big.virt_lines[i] = { { string.rep("x", i), "H" } } end
  local big2 = vim.deepcopy(big)
  for _ = 1, 3000 do MD.equal(big, big2) end   -- (the JIT compiles its traces on the way, which the count would show)
  collectgarbage("collect")
  collectgarbage("stop")   -- with the collector stopped, the count only rises by what the loop allocates
  local g0 = collectgarbage("count")
  for _ = 1, 2000 do MD.equal(big, big2) end
  local g1 = collectgarbage("count")
  collectgarbage("restart")
  chk("MD j: the comparison allocates nothing (2000 compares of 40 chunks)", g1 - g0 < 2, g1 - g0)
  -- stats: a pass counts what it kept, set, moved and deleted
  pass(spec_a())
  pass(spec_a())
  local st = nb._md.stats
  chk("MD: the stats of the last pass count kept marks and no write", st.kept == 4 and st.set == 0 and st.moved == 0 and st.del == 0, vim.inspect(st))
  -- the module's index of its marks by id holds exactly the marks of the namespace, after marks another writer took
  -- away, a namespace cleared by another writer, a put that failed and owners gone (all of them above, with no clear since)
  local index = nb._md.byid or {}
  chk("MD: the index by id holds the marks of the namespace and no other", count(index) == count(marks()),
    ("%d in the index, %d marks"):format(count(index), count(marks())))
  -- (k) to (n): after a pass every mark is what the same puts after a clear make, in its gravity and in its place among
  -- the marks of its position (Neovim draws the marks of a row in that order). The marks in Neovim's order, each as
  -- "row:col gravity text", against the same pass made after mark_full (a clear), in the same buffer.
  local function dump()
    local out = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      local d = m[4]
      local text = d.virt_lines and d.virt_lines[1][1][1] or d.virt_text and d.virt_text[1][1] or (d.conceal and "conceal") or "?"
      out[#out + 1] = ("%d:%d %s %s"):format(m[2], m[3], d.right_gravity and "R" or "L", text)
    end
    return table.concat(out, " | ")
  end
  local function as_cleared(specs)
    local now = dump()
    MD.mark_full(nb)
    pass(specs)
    return now, dump()
  end
  local GAP = { virt_lines = { { { "gap" } } }, virt_lines_leftcol = true }
  local SPACER = { virt_lines = { { { "spacer" } } }, right_gravity = false }
  local FOOTER = { virt_lines = { { { "footer" } } }, virt_lines_leftcol = true }
  -- (k) a code cell with an output region (header, gap, spacer, footer) whose output goes, from marks made after a
  -- clear: the footer takes the spacer's slot where it stands (left to right gravity), the spacer the gap's
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "head", "last", "sep", "out", "next" })
  pass({})
  MD.mark_full(nb)
  local cell_out = { { "C", 0, 0, { virt_lines = { { { "hdr" } } }, virt_lines_above = true } },
    { "C", 3, 0, GAP }, { "C", 1, 0, SPACER }, { "C", 1, 0, FOOTER } }
  pass(cell_out)
  vim.api.nvim_buf_set_lines(buf, 2, 4, false, {})   -- the output lines go
  local cell_bare = { { "C", 0, 0, { virt_lines = { { { "hdr" } } }, virt_lines_above = true } },
    { "C", 1, 0, SPACER }, { "C", 1, 0, FOOTER } }
  pass(cell_bare)
  local now_k, clear_k = as_cleared(cell_bare)
  chk("MD k: an output region gone: the footer written where the left gravity spacer stood has right gravity and is"
    .. " drawn after the spacer, as after a clear", now_k == clear_k and now_k:find("1:0 L spacer | 1:0 R footer", 1, true),
    ("pass  %s\nclear %s"):format(now_k, clear_k))
  -- (k) the reverse: an output region comes (the spacer takes the footer's slot where it stands: right to left)
  local cell_out2 = { { "C", 0, 0, { virt_lines = { { { "hdr" } } }, virt_lines_above = true } },
    { "C", 2, 0, GAP }, { "C", 1, 0, SPACER }, { "C", 1, 0, FOOTER } }
  vim.api.nvim_buf_set_lines(buf, 2, 2, false, { "out" })
  pass(cell_out2)
  local now_k2, clear_k2 = as_cleared(cell_out2)
  chk("MD k: an output region come: the spacer written where the footer stood has left gravity and is drawn first,"
    .. " as after a clear", now_k2 == clear_k2 and now_k2:find("1:0 L spacer | 1:0 R footer", 1, true),
    ("pass  %s\nclear %s"):format(now_k2, clear_k2))
  -- (l) three marks of one gravity at one position, each of its own owner: Neovim's order for them is not the order
  -- of the puts; a mark made there again (its options changed, ranged), and one made after the others, land where a
  -- clear puts them
  pass({})
  local three = { { "Q1", 2, 0, { virt_lines = { { { "q1" } } } } }, { "Q2", 2, 0, { virt_lines = { { { "q2" } } } } },
    { "Q3", 2, 0, { virt_lines = { { { "q3" } } } } } }
  pass(three)
  local now_l0, clear_l0 = as_cleared(three)
  chk("MD l: three new marks of one gravity at one position are in the order a clear gives them", now_l0 == clear_l0,
    ("pass  %s\nclear %s"):format(now_l0, clear_l0))
  local three_b = vim.deepcopy(three)
  three_b[1][4].virt_lines[1][1][1] = "q1b"
  pass(three_b)
  local now_l1, clear_l1 = as_cleared(three_b)
  chk("MD l: the first of them written with a new text keeps the place a clear gives it", now_l1 == clear_l1,
    ("pass  %s\nclear %s"):format(now_l1, clear_l1))
  local three_c = vim.deepcopy(three_b)
  three_c[1][4].end_col = 1   -- ranged now: Neovim makes such a mark again where it is
  pass(three_c)
  local now_l2, clear_l2 = as_cleared(three_c)
  chk("MD l: the first of them made again (it became ranged) lands where a clear puts it", now_l2 == clear_l2,
    ("pass  %s\nclear %s"):format(now_l2, clear_l2))
  -- (m) a mark moved by the pass to a position that holds a kept mark of the same gravity, put before it
  pass({})
  local mv1 = { { "M1", 1, 0, { virt_lines = { { { "m1" } } } } }, { "M2", 3, 0, { virt_lines = { { { "m2" } } } } } }
  pass(mv1)
  local mv2 = { { "M1", 3, 0, { virt_lines = { { { "m1" } } } } }, { "M2", 3, 0, { virt_lines = { { { "m2" } } } } } }
  pass(mv2)
  local now_m, clear_m = as_cleared(mv2)
  chk("MD m: a mark moved before a kept one of the same gravity at its new position is drawn first, as after a clear",
    now_m == clear_m and now_m:find("3:0 R m1 | 3:0 R m2", 1, true), ("pass  %s\nclear %s"):format(now_m, clear_m))
  -- (n) the first of three marks of one gravity at one position gone (its owner put nothing)
  pass({})
  pass(three)
  pass({ three[2], three[3] })
  local now_n, clear_n = as_cleared({ three[2], three[3] })
  chk("MD n: the first of three marks of one gravity at one position gone: the two left are in the order a clear gives",
    now_n == clear_n, ("pass  %s\nclear %s"):format(now_n, clear_n))
  -- (o) a new mark (a new owner) put before a kept mark of the same gravity at one position
  pass({})
  local nw1 = { { "N2", 2, 0, { virt_lines = { { { "n2" } } } } } }
  pass(nw1)
  local nw2 = { { "N1", 2, 0, { virt_lines = { { { "n1" } } } } }, nw1[1] }
  pass(nw2)
  local now_o, clear_o = as_cleared(nw2)
  chk("MD o: a new mark put before a kept one of the same gravity at its position is drawn first, as after a clear",
    now_o == clear_o and now_o:find("2:0 R n1 | 2:0 R n2", 1, true), ("pass  %s\nclear %s"):format(now_o, clear_o))
  pass({})
  pass(three)
  pass({ three[2], three[3] })
  -- a pass with nothing changed after all this writes nothing
  w0 = writes()
  pass({ three[2], three[3] })
  chk("MD n: and the pass after it writes nothing", writes() == w0, vim.inspect(MD._calls))
  -- (p) a pass after a clear makes each mark once, in the order of the puts, and writes nothing more (no mark of it
  -- is made again: the clear and the puts are the order the other passes are held to)
  MD.mark_full(nb)
  local set0, del0, clear0 = MD._calls.set, MD._calls.del, MD._calls.clear
  pass(three)
  chk("MD p: a pass after a clear makes three marks of one gravity at one position with three sets and no delete",
    MD._calls.set - set0 == 3 and MD._calls.del == del0 and MD._calls.clear == clear0 + 1, vim.inspect(MD._calls))
  vim.api.nvim_buf_delete(buf, { force = true })
end)

-- ── every write to a notebook's border namespace goes through the module (SR, D16) ────────────────────────
section("SR", function()
  local root = vim.fn.fnamemodify(here, ":p:h:h:h:h") .. "/lua"
  local files = vim.fn.globpath(root, "**/*.lua", false, true)
  local api = { "set_extmark", "del_extmark", "clear_namespace" }
  local bad, init_writes, total = {}, {}, 0
  for _, f in ipairs(files) do
    local rel = f:sub(#root + 2)
    local lines = vim.fn.readfile(f)
    for i, l in ipairs(lines) do
      if l:find("%f[%w_]border_ns%f[^%w_]") then   -- the notebook's border_ns, not the right border provider's _rborder_ns
        for _, a in ipairs(api) do
          if l:find(a, 1, true) then
            total = total + 1
            if rel == "jupynvim/notebook/markdiff.lua" then
              -- the module's own writes
            elseif rel == "jupynvim/init.lua" then
              local after = table.concat(lines, "\n", i, math.min(i + 12, #lines))
              init_writes[#init_writes + 1] = { i, after:find("mark_full", 1, true) ~= nil }
            else
              bad[#bad + 1] = ("%s:%d: %s"):format(rel, i, vim.trim(l))
            end
          end
        end
      end
    end
  end
  chk("SR no file but markdiff.lua and init.lua writes to a border namespace", #bad == 0, table.concat(bad, "\n"))
  chk("SR the module itself writes (the scan finds its calls)", total >= 3, total)
  chk("SR init.lua's two writers (the restored separators and the setup's pre-conceal) each call mark_full after the write",
    #init_writes == 2 and init_writes[1][2] and init_writes[2][2], vim.inspect(init_writes))
  -- markdown.lua: its one API write is in set_mark
  local ml = vim.fn.readfile(root .. "/jupynvim/notebook/markdown.lua")
  local sets, in_set, in_set_n = 0, false, 0
  for _, l in ipairs(ml) do
    if l:find("^local function set_mark") then in_set = true end
    if l:find("nvim_buf_set_extmark", 1, true) and not l:find("^%s*%-%-") and not l:find("^%-%- Reference") then
      sets = sets + 1
      if in_set then in_set_n = in_set_n + 1 end
    end
    if in_set and l:find("^end") then in_set = false end
  end
  chk("SR markdown.lua writes marks in set_mark only", sets == 1 and in_set_n == 1, ("%d writes, %d in set_mark"):format(sets, in_set_n))
  chk("SR set_mark gives the pass's put first (Markdown._put)", table.concat(ml, "\n"):find("M._put", 1, true) ~= nil)
  -- render.lua: no mark is set on a notebook's border namespace but through the module
  local rl = table.concat(vim.fn.readfile(root .. "/jupynvim/notebook/render.lua"), "\n")
  chk("SR render.lua clears no border namespace itself", not rl:find("clear_namespace%(buf, nb%.border_ns"))
end)

-- ── a render draws again only the cells whose draw-time state changed (GUT, D16b) ───────────────────────
-- A render with nothing changed makes no mark write and no redraw. A moved selection redraws the two cells it
-- touches (the bar is the statuscolumn's), a busy cell its own rows, a new notebook its lines in one call, and a
-- notebook repopulated (the pre-conceal writes marks outside a render) holds no more marks than the render puts.
section("GUT", function()
  vim.cmd("silent! only")
  vim.o.columns, vim.o.lines = 80, 60
  local gbuf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(gbuf)
  local gnb = Notebook.create(gbuf, TMPD .. "/gut.ipynb", "sess", { cells = {
    { id = "g1", cell_type = "code", source = "a = 1\nb = 2", execution_count = 1, outputs = {} },
    { id = "g2", cell_type = "code", source = "c = 3", execution_count = 1, outputs = {} },
    { id = "g3", cell_type = "markdown", source = "# head\n\ntext" },
    { id = "g4", cell_type = "code", source = "d = 4\ne = 5", execution_count = 1, outputs = {} },
    { id = "g5", cell_type = "code", source = "f = 6", execution_count = 1, outputs = {} },
  } })
  J._populate_buffer(gnb)
  CellMode.attach(gbuf, J)
  local win = vim.api.nvim_get_current_win()
  local MDm = require("jupynvim.notebook.markdiff")
  local asked = {}
  local real_redraw = vim.api.nvim__redraw
  vim.api.nvim__redraw = function(o)
    if o.buf == gbuf and o.range then asked[#asked + 1] = { o.range[1], o.range[2] } end
    return real_redraw(o)
  end
  local function writes() return MDm._calls.set + MDm._calls.del + MDm._calls.clear end
  local function render()
    asked = {}
    local w0 = writes()
    Render.refresh_sync(gnb, win)
    return writes() - w0
  end
  local ok, err = pcall(function()
    local ranges = CellMode.ranges(gbuf)
    local lc = vim.api.nvim_buf_line_count(gbuf)
    -- the first render of the notebook: its cells are new, so one call draws the lines of all of them
    gnb._gut, gnb._md = nil, nil
    render()
    chk("GUT the first render of a notebook draws its lines again in one call", #asked == 1 and asked[1][1] == 0 and asked[1][2] == lc, vim.inspect(asked))
    local w = render()
    chk("GUT a render with nothing changed writes no mark and asks for no redraw", w == 0 and #asked == 0,
      ("%d writes, %s"):format(w, vim.inspect(asked)))
    -- the selection moves from cell 1 to cell 3: the two cells are drawn again, and no mark is written
    vim.api.nvim_win_set_cursor(win, { ranges[3].start + 1, 0 })
    w = render()
    chk("GUT a moved selection redraws the two cells it touches and writes no mark", w == 0 and #asked == 2
      and asked[1][1] == ranges[1].start and asked[2][1] == ranges[3].start, ("%d writes, %s"):format(w, vim.inspect(asked)))
    -- to the cell below: the two changed cells are neighbours, so one call draws both
    vim.api.nvim_win_set_cursor(win, { ranges[4].start + 1, 0 })
    w = render()
    chk("GUT a selection moved to the next cell is one redraw of both cells", w == 0 and #asked == 1 and asked[1][1] == ranges[3].start
      and asked[1][2] > ranges[4].stop, ("%d writes, %s"):format(w, vim.inspect(asked)))
    -- the cell edited: its rows are drawn again (the box, the live numbers), by the one cell
    CellMode.enter_edit(gbuf)
    w = render()
    chk("GUT a cell entered for editing is drawn again (the edit state is in its record)", #asked >= 1 and asked[#asked][1] <= ranges[4].start
      and asked[#asked][2] > ranges[4].stop, vim.inspect(asked))
    w = render()
    chk("GUT and then nothing", w == 0 and #asked == 0, vim.inspect(asked))
    CellMode.enter_command(gbuf)
    render()
    -- the markdown cell edited gets a box: the set of boxed cells changed, so the whole buffer is drawn again, in one call
    CellMode.goto_cell(gbuf, 3)
    render()
    CellMode.enter_edit(gbuf)
    w = render()
    chk("GUT a markdown cell edited (the boxed cells changed) is one redraw of the whole buffer", #asked == 1 and asked[1][1] == 0
      and asked[1][2] == vim.api.nvim_buf_line_count(gbuf), vim.inspect(asked))
    CellMode.enter_command(gbuf)
    render()
    CellMode.goto_cell(gbuf, 4)
    render()
    -- the saved position of a cell not being edited (the line its numbers count from) moved
    CellMode.set_position(gbuf, 4, ranges[4].start + 2, 0)
    w = render()
    chk("GUT the saved position of a cell moved: the cell is drawn again and no mark is written", w == 0 and #asked == 1
      and asked[1][1] == ranges[4].start, ("%d writes, %s"):format(w, vim.inspect(asked)))
    -- a busy cell: its own rows (the busy color of its border and its header)
    gnb.cell_state.g2 = { exec_state = "busy" }
    w = render()
    local only2 = #asked == 1 and asked[1][1] <= ranges[2].start and asked[1][2] > ranges[2].stop and asked[1][1] >= ranges[1].stop - 1
    chk("GUT a busy cell is the one cell drawn again, and its header is written", w >= 1 and only2, ("%d writes, %s"):format(w, vim.inspect(asked)))
    gnb.cell_state.g2 = { exec_state = "idle" }
    render()
    w = render()
    chk("GUT and the same when it is idle again: then nothing", w == 0 and #asked == 0, vim.inspect(asked))
    -- a line added to a cell: the cell's length changed
    vim.bo[gbuf].modifiable = true
    vim.api.nvim_buf_set_lines(gbuf, ranges[4].start + 1, ranges[4].start + 1, false, { "d2 = 0" })
    gnb.cells[4].source = "d = 4\nd2 = 0\ne = 5"
    w = render()
    local r4 = CellMode.ranges(gbuf)[4]
    chk("GUT a cell with a line more is drawn again, and what hangs on its last line moved in place", w >= 1 and #asked >= 1
      and asked[#asked][1] <= r4.start and asked[#asked][2] > r4.stop, ("%d writes, %s"):format(w, vim.inspect(asked)))
    w = render()
    chk("GUT and nothing more after it", w == 0 and #asked == 0, vim.inspect(asked))
    -- an output appears under a cell: the end of its rows moved (the rows of the output are the cell's)
    gnb.cells[5].outputs = { { output_type = "stream", name = "stdout", text = "o1\no2\n" } }
    J._populate_buffer(gnb)
    render()
    render()
    local r5 = CellMode.ranges(gbuf)[5]
    gnb.cells[5].outputs = { { output_type = "stream", name = "stdout", text = "o1\no2\no3\n" } }
    J._populate_buffer(gnb)
    w = render()
    chk("GUT an output with a line more is drawn again with its cell", #asked >= 1 and asked[#asked][2] > r5.out_stop
      and asked[#asked][1] <= r5.start, ("%s, out_stop was %s"):format(vim.inspect(asked), tostring(r5.out_stop)))
    -- the marks of the border namespace: repopulating the buffer (its pre-conceal writes marks outside a render) and
    -- rendering again leaves as many marks as the render puts, however many times
    local function count() return #vim.api.nvim_buf_get_extmarks(gbuf, gnb.border_ns, 0, -1, {}) end
    J._populate_buffer(gnb)
    Render.refresh_sync(gnb, win)
    local n1 = count()
    for _ = 1, 3 do
      J._populate_buffer(gnb)
      Render.refresh_sync(gnb, win)
    end
    chk("GUT a notebook repopulated and rendered again holds no more marks than the render puts (the pre-conceal's are not left)",
      count() == n1 and n1 > 0, ("%d, then %d"):format(n1, count()))
  end)
  vim.api.nvim__redraw = real_redraw
  chk("GUT (ran without an error)", ok, err)
  pcall(vim.api.nvim_buf_delete, gbuf, { force = true })
end)

-- ── D17: the statuscolumn row of the topline ───────────────────────────────
-- With the filler rows under the line above the window's topline hidden in whole or part (a view that starts at a cell
-- separator), Neovim hands the statuscolumn the line above the topline, with a virtual number that counts on from 0, for
-- the first rows of the topline. The border provider records the topline of each window it is asked to draw, for the
-- redraw it is drawing (cleared in on_end), and CellMode.statuscol gives a row with v:virtnum >= 0 and v:lnum below that
-- topline the topline's own gutter. Outside a redraw cycle the table is empty and nothing is remapped.
section("D17", function()
  local buf, nb, win, last1 = open_three("d17")
  local sep = last1 + 1     -- the cell separator under the first cell's last line
  local expr = ("%%!v:lua.require'jupynvim.notebook.cellmode'.statuscol(%d)"):format(buf)
  -- the statuscolumn of Neovim for line `lnum` (virtnum 0) of window `w`, evaluated as a redraw does
  local function eval(lnum, w)
    local ok, r = pcall(vim.api.nvim_eval_statusline, expr, { use_statuscol_lnum = lnum, winid = w or win, maxwidth = 0 })
    return ok and r.str or ("ERR " .. tostring(r))
  end
  local want = function(l, v) return strip(CellMode._statuscol_for(buf, l, v)) end
  chk("D17 outside a redraw cycle no window has a recorded topline",
    type(CellMode._stc_top) == "table" and next(CellMode._stc_top) == nil, vim.inspect(CellMode._stc_top))
  local plain, first_bad = true, nil
  for l = 1, vim.api.nvim_buf_line_count(buf) do
    if eval(l) ~= want(l, 0) then plain, first_bad = false, first_bad or l end
  end
  chk("D17 outside a redraw cycle statuscol gives _statuscol_for(buf, v:lnum, v:virtnum), line by line", plain, first_bad)
  chk("D17 the line above the separator and the separator have different gutters (the check below tells them apart)",
    want(last1, 0) ~= want(sep, 0), vim.inspect({ want(last1, 0), want(sep, 0) }))
  -- a second window that shows no notebook, made before the cycle: a window split or a buffer set may redraw, and a
  -- redraw cycle that ends clears the table
  local pbuf = vim.api.nvim_create_buf(false, true)
  vim.cmd("split")
  local pwin = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(pwin, pbuf)
  vim.cmd("redraw")
  local P = Render._rborder_provider
  P.on_start()
  P.on_win(nil, win, buf, sep - 1, sep + 3)         -- Neovim's topline is 0-based
  chk("D17 on_win records the drawn window's topline, 1-based", CellMode._stc_top[win] == sep, vim.inspect(CellMode._stc_top))
  P.on_win(nil, pwin, pbuf, 0, 5)
  chk("D17 on_win records it for a window that shows no notebook too (before its early return)",
    CellMode._stc_top[pwin] == 1, vim.inspect(CellMode._stc_top))
  chk("D17 a row of virtnum 0 whose line is above the recorded topline has the topline's own gutter",
    eval(last1) == want(sep, 0), vim.inspect({ eval(last1), want(sep, 0) }))
  chk("D17 the topline and the lines below it are unchanged",
    eval(sep) == want(sep, 0) and eval(sep + 1) == want(sep + 1, 0) and eval(sep + 3) == want(sep + 3, 0),
    vim.inspect({ eval(sep), eval(sep + 1), eval(sep + 3) }))
  chk("D17 the table is per window: the other window's topline 1 changes no line of this one",
    eval(1, pwin) == want(1, 0) and eval(last1, win) == want(sep, 0))
  local saved = CellMode._stc_top[win]
  CellMode._stc_top[win] = nil
  chk("D17 a window with no recorded topline is unchanged", eval(last1) == want(last1, 0), eval(last1))
  CellMode._stc_top[win] = saved
  P.on_end()
  chk("D17 on_end clears the table", next(CellMode._stc_top) == nil, vim.inspect(CellMode._stc_top))
  chk("D17 after the redraw cycle a row is no more remapped", eval(last1) == want(last1, 0), eval(last1))
  pcall(vim.api.nvim_win_close, pwin, true)
  pcall(vim.api.nvim_buf_delete, pbuf, { force = true })
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

if #fails == 0 then
  print("ALL CELLBOX CHECKS PASSED")
  vim.cmd("qa!")
else
  print(#fails .. " CELLBOX CHECK(S) FAILED")
  vim.cmd("cquit 1")
end
