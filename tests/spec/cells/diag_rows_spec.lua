-- Diagnostics shown as rows (vim.diagnostic.config({ virtual_lines = true })) in a notebook: each message is a row of
-- its cell, inside the frame, and FileType handlers of plugins that load after the notebook opened have their turn.
--
--   D1  a message under a line in the middle of a cell: Neovim's own mark is left empty, the row the cell draws ends in
--       the right border in the last column of the text area, and the gutter beside it has the left border
--   D2  a message under a cell's last line comes before the blank row and the bottom border, with both borders; the rows
--       below the bottom border have none
--   D3  two servers on one line: a row each, in the same order after each of them has published again
--   D4  a message wider than the cell is cut with an ellipsis; double-width characters, tabs and a message of several
--       lines keep the border in the last column
--   D5  a cell that runs has its message rows in the busy color; a window of another width has them at its width
--   D6  hide, show, virtual_lines off and an empty set: the rows go and come back
--   D7  lines typed or put above a message move it, and its line replaced leaves no second copy of it
--   D8  current_line: the rows are those of the cursor's line, on every move, and Neovim's marks stay empty
--   D9  a diagnostic that ends beyond its cell hangs in its own cell, not in the one it ends in
--   D10 the same diagnostics published again write no mark and ask for no render
--   D11 a buffer that is no notebook keeps Neovim's own rows
--   D12 an image is placed below the messages of its cell's last line: the recorded offsets count them
--   D13 another plugin's rows inside a cell have the left border, those it hangs below the frame have none
--   D14 a blank message (a `format` that returns "") shows nothing, whatever the mark of the same number held before
--   D15 the gutter of every row is the same however it was drawn: a redraw of one line after one of any other line, a
--       cursor that moved (Neovim draws only the gutter then), a view that starts in the middle of filler rows, the rows
--       under the last line. Neovim leaves v:lnum at another line for a filler row after one that covers the gutter, so
--       a table's last border had the left border of a cell drawn before it
--   D16 another plugin's rows above a cell's first line: the ones over the top border have no left border, the ones under
--       it have it, in a cell of one line too
--   D17 the same after a popup, a split or a resize (Neovim measures the gutter first, with a line of its own choice), when
--       one redraw takes a line out of a cell and puts one in another, without 'relativenumber', and below a closed fold
--   L1  a FileType handler made after the notebook opened runs once for its buffer, with the notebook current whatever
--       buffer is, and one that had its turn does not
--   L2  the regex syntax goes off and the parser is scoped to the code cells when such a handler starts treesitter
--   L3  an open in a running Neovim watches for no handler; one while it starts does, until lazy.nvim's VeryLazy (a
--       Neovim of its own: this spec runs before VimEnter)
--   L4  the window options a late handler sets are the notebook's again
--
--   nvim --headless -u NONE -c "luafile tests/spec/cells/diag_rows_spec.lua" -c "cquit 3"
local here = debug.getinfo(1, "S").source:sub(2)
vim.opt.runtimepath:prepend(vim.fn.fnamemodify(here, ":p:h:h:h:h"))
local TMPD = vim.fn.tempname(); vim.fn.mkdir(TMPD, "p")

local J = require("jupynvim")
J.setup({})
local Notebook = require("jupynvim.notebook")
local Render = require("jupynvim.notebook.render")
local CellMode = require("jupynvim.notebook.cellmode")
local api = vim.api
local BAR, EDGE = "\u{258C}", "\u{2502}"

local fails = {}
local function chk(name, cond, detail)
  if cond then
    io.write("  ok " .. name .. "\n")
  else
    io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n")
    fails[#fails + 1] = name
  end
end
local function section(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name .. " (ran without an error)", false, err) end
  vim.diagnostic.reset()
  vim.diagnostic.config({ virtual_lines = true, virtual_text = false, signs = false, underline = false })
end

vim.diagnostic.config({ virtual_lines = true, virtual_text = false, signs = false, underline = false })
local NS1, NS2 = api.nvim_create_namespace("spec server one"), api.nvim_create_namespace("spec server two")

-- A notebook of a code cell `a1`/`a2`/`a3`, markdown `# m` and a code cell `z1`/`z2`; rows are 0-based.
local n_open = 0
local function open(cells)
  n_open = n_open + 1
  vim.cmd("silent! only")
  local buf = api.nvim_create_buf(true, false)
  api.nvim_set_current_buf(buf)
  local nb = Notebook.create(buf, TMPD .. "/n" .. n_open .. ".ipynb", "sess", { cells = cells or {
    { id = "c1", cell_type = "code", source = "a1\na2\na3", outputs = {} },
    { id = "c2", cell_type = "markdown", source = "# m" },
    { id = "c3", cell_type = "code", source = "z1\nz2", outputs = {} },
  } })
  J._populate_buffer(nb)
  CellMode.attach(buf, J)
  local win = api.nvim_get_current_win()
  vim.fn.line("w$", win)
  Render.refresh_sync(nb, win)
  return buf, nb, win, CellMode.ranges(buf)
end
local function diag(row, message, extra)
  return vim.tbl_extend("force", { lnum = row, col = 0, message = message, severity = vim.diagnostic.severity.WARN }, extra or {})
end
-- what is on the way to be drawn is drawn now
local function settle(nb) Render.refresh_sync(nb, vim.fn.bufwinid(nb.buf)) end
local function text(row)
  local s = ""
  for _, c in ipairs(row) do s = s .. c[1] end
  return s
end
-- the rows hanging under buffer row `row`, in the order the screen draws them: { text, leftcol, mine (the notebook's own) }
local function under(buf, nb, row)
  local out = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, -1, { row, 0 }, { row, -1 }, { details = true, type = "virt_lines" })) do
    local d = m[4]
    if d.virt_lines and not d.virt_lines_above then
      for _, l in ipairs(d.virt_lines) do
        out[#out + 1] = { text = text(l), leftcol = d.virt_lines_leftcol, mine = d.ns_id == nb.border_ns, chunks = l }
      end
    end
  end
  return out
end
local function texts(rows) return vim.tbl_map(function(r) return vim.trim((r.text:gsub(EDGE .. "$", ""))) end, rows) end
-- rows Neovim's own marks still hold
local function raw_rows(buf)
  local n = 0
  for _, ns in pairs(vim.diagnostic.get_namespaces()) do
    local v = ns.user_data.virt_lines_ns
    for _, m in ipairs(v and api.nvim_buf_get_extmarks(buf, v, 0, -1, { details = true }) or {}) do
      n = n + #(m[4].virt_lines or {})
    end
  end
  return n
end
local function text_w(win) local i = vim.fn.getwininfo(win)[1]; return i.width - math.max(i.textoff, CellMode.GUTTER) end
-- a row of the cell: exactly as wide as the text area, the right border its last cell
local function in_frame(r, win) return r and not r.leftcol and api.nvim_strwidth(r.text) == text_w(win) and r.text:sub(-#EDGE) == EDGE end
-- the gutter of each filler row under `row`, from the first, without its highlights
local function gutters(buf, row)
  local out, n = {}, CellMode._rows_after(buf, row + 1)
  for v = -n, -1 do
    out[#out + 1] = (CellMode._statuscol_for(buf, row + 1, v):gsub("%%#[^#]*#", ""):gsub("%%%*", ""))
  end
  return out
end
local LEFT, SEL_LEFT = "     " .. EDGE .. " ", BAR .. "    " .. EDGE .. " "
local NONE, SEL_NONE = string.rep(" ", 7), BAR .. string.rep(" ", 6)

-- the screen: { { gutter, text }, ... } of the window's rows, as Neovim holds them now
local function screen(win)
  local pos, out = api.nvim_win_get_position(win), {}
  for r = pos[1] + 1, pos[1] + api.nvim_win_get_height(win) do
    local g, t = {}, {}
    for c = 1, 30 do table.insert(c <= CellMode.GUTTER and g or t, vim.fn.screenstring(r, pos[2] + c)) end
    out[#out + 1] = { table.concat(g), vim.trim(table.concat(t)) }
  end
  return out
end
-- the first row whose gutter differs, or nil
local function differs(a, b)
  for i = 1, #a do
    if a[i][1] ~= b[i][1] then return ("row %d (%s): %q, after redraw! %q"):format(i, b[i][2], a[i][1], b[i][1]) end
  end
end
local function row_of(rows, what)
  for i, r in ipairs(rows) do if r[2]:find(what, 1, true) then return i, r[1] end end
end
local TABLE = "| a | b |\n|---|---|\n| c | d |"

-- (first: what the other sections leave behind makes a popup draw the notebook twice, which would hide a wrong row)
section("D17", function()
  local old, split = vim.o.lines, vim.o.splitkeep
  vim.o.splitkeep = "screen"
  local buf, nb, win, r, n
  local function start(lines, cells)
    vim.o.lines = lines
    buf, nb, win, r = open(cells or {
      { id = "v1", cell_type = "code", source = "a1\na2", outputs = {} },
      { id = "v2", cell_type = "markdown", source = "# m\n" .. TABLE },
      { id = "v3", cell_type = "code", source = "one", outputs = {} },
      { id = "v4", cell_type = "code", source = "z1\nz2", outputs = {} },
      { id = "v5", cell_type = "markdown", source = TABLE },
    })
    n = api.nvim_buf_line_count(buf)
  end
  local function full() vim.cmd("redraw!") return screen(win) end
  local function edge(rows) return vim.tbl_map(function(x) return { vim.fn.strcharpart(x[1], 5, 1), x[2] } end, rows) end

  local bad, tried = nil, 0
  for _, h in ipairs({ 60, 20 }) do
    start(h)
    for top = 1, n do
      local above = CellMode._rows_after(buf, top - 1)
      if top == 1 then above = api.nvim_win_text_height(win, { start_row = 0, end_row = 0 }).fill end
      for tf = 1, above do
        vim.fn.winrestview({ topline = top, topfill = tf, lnum = top, col = 0 })
        local ref = full()
        api.nvim__redraw({ win = win, valid = false, statuscolumn = true })
        vim.cmd("redraw")
        local d = differs(screen(win), ref)
        tried = tried + 1
        bad = bad or d and ("%d lines, top %d, filler rows %d: %s"):format(h, top, tf, d)
      end
    end
  end
  chk("D17 a redraw that measures the gutter first leaves every gutter as redraw! has it (" .. tried .. " views)", not bad and tried > 25, bad)

  -- a view that starts at the blank row under a cell's last line
  local cells = {}
  for i = 1, 8 do cells[i] = { id = "w" .. i, cell_type = "code", source = ("a%d\nb%d"):format(i, i), outputs = {} } end
  cells[9] = { id = "w9", cell_type = "markdown", source = "the end" }   -- under the last line there is no border
  start(30, cells)
  local function view() vim.fn.winrestview({ topline = r[3].stop + 1, topfill = 3, lnum = r[4].start + 1, col = 0 }) end
  view()
  chk("D17 (setup) the view starts at a cell's blank row", full()[1][1] == LEFT and full()[1][2] == "", vim.inspect(full()[1]))
  local pop, worst
  local function step(what, fn)
    fn()
    vim.wait(300); vim.cmd("redraw")   -- the notebook draws its gutter again a moment after a window comes or goes
    local d = differs(screen(win), full())
    worst = worst or d and (what .. ": " .. d)
  end
  local function popup(enter)
    pop = api.nvim_open_win(api.nvim_create_buf(false, true), enter, { relative = "editor", row = 20, col = 50, width = 10, height = 2 })
  end
  step("a popup opens", function() popup(false) end)
  step("it closes", function() api.nvim_win_close(pop, true) end)
  step("a popup takes the focus", function() popup(true) end)
  step("it closes", function() api.nvim_win_close(pop, true) end)
  step("a split below", function() vim.cmd("botright 6new") end)
  step("it closes", function() vim.cmd("close") end)
  chk("D17 a popup and a split leave the border on the first rows of the view", not worst, worst)

  start(60)
  api.nvim_win_set_cursor(win, { 1, 0 })
  full()
  vim.bo[buf].modifiable = true
  -- (the cell below both, whose text Neovim does not draw again, is the one to look at)
  api.nvim_buf_set_lines(buf, r[2].stop, r[2].stop, false, { "x" })
  api.nvim_buf_set_lines(buf, r[1].stop - 1, r[1].stop, false, {})
  vim.cmd("redraw")
  local put = screen(win)
  local d = differs(put, full())
  chk("D17 a line out and a line in, in one redraw", api.nvim_buf_line_count(buf) == n and not d, d)

  start(60)
  vim.wo[win].relativenumber = false
  worst = nil
  for l = 1, n do
    api.nvim_win_set_cursor(win, { l, 0 })
    vim.cmd("redraw")
    local e = differs(edge(screen(win)), edge(full()))
    worst = worst or e and ("cursor to line %d: %s"):format(l, e)
  end
  chk("D17 without 'relativenumber' a cursor that moves leaves every border", not worst, worst)

  start(60, {
    { id = "x1", cell_type = "code", source = "a1", outputs = {} },
    { id = "x2", cell_type = "code", source = "b1\nb2", outputs = {} },
    { id = "x3", cell_type = "markdown", source = TABLE },
    { id = "x4", cell_type = "code", source = "c1", outputs = {} },
  })
  vim.cmd(("%d,%dfold"):format(r[2].start + 1, r[2].stop + 1))
  vim.wo[win].foldenable = true
  vim.cmd(("%dfoldclose"):format(r[2].start + 1))
  worst = nil
  for _, l in ipairs({ 1, r[4].start + 1, 1 }) do
    api.nvim_win_set_cursor(win, { l, 0 })
    vim.cmd("redraw")
    local e = differs(screen(win), full())
    worst = worst or e and ("cursor to line %d: %s"):format(l, e)
  end
  chk("D17 a table below a closed fold", vim.fn.foldclosed(r[2].start + 1) > 0 and not worst, worst)
  vim.o.lines, vim.o.splitkeep = old, split
end)

section("D1", function()
  local buf, nb, win, r = open()
  local mid = r[1].start + 1
  vim.diagnostic.set(NS1, buf, { diag(mid, "about a2") })
  chk("D1 Neovim's own mark holds no rows as soon as they are published", raw_rows(buf) == 0, raw_rows(buf))
  settle(nb)
  local rows = under(buf, nb, mid)
  chk("D1 one row under the line, the notebook's own", #rows == 1 and rows[1].mine, vim.inspect(rows))
  chk("D1 it holds the message", rows[1] and rows[1].text:find("about a2", 1, true) ~= nil, rows[1] and rows[1].text)
  chk("D1 the right border is its last cell, in the last column", in_frame(rows[1], win), rows[1] and api.nvim_strwidth(rows[1].text) .. " of " .. text_w(win))
  local g = gutters(buf, mid)
  chk("D1 the gutter beside it has the bar of the selected cell and the left border", #g == 1 and g[1] == SEL_LEFT, vim.inspect(g))
  local mid3 = r[3].start
  vim.diagnostic.set(NS1, buf, { diag(mid3, "about z1") })
  settle(nb)
  chk("D1 beside a cell that is not selected: the left border, no bar", vim.deep_equal(gutters(buf, mid3), { LEFT }), vim.inspect(gutters(buf, mid3)))
  chk("D1 the row of a diagnostic that is gone is gone", #under(buf, nb, mid) == 0, vim.inspect(under(buf, nb, mid)))
end)

section("D2", function()
  local buf, nb, win, r = open()
  local last = r[1].stop - 1
  local before = under(buf, nb, last)
  chk("D2 without one: the blank row, then the bottom border", #before >= 2 and in_frame(before[1], win) and before[2].leftcol, vim.inspect(texts(before)))
  vim.diagnostic.set(NS1, buf, { diag(last, "first"), diag(last, "second", { col = 1 }) })
  settle(nb)
  local rows = under(buf, nb, last)
  local t = texts(rows)
  chk("D2 the two messages come first, then the blank row, then the bottom border",
    #rows == #before + 2 and (t[1] .. t[2]):find("first") and (t[1] .. t[2]):find("second") and t[3] == ""
      and rows[4].leftcol and rows[4].text == before[2].text, vim.inspect(t))
  chk("D2 the messages and the blank row end in the right border", in_frame(rows[1], win) and in_frame(rows[2], win) and in_frame(rows[3], win))
  local g = gutters(buf, last)
  local want = { SEL_LEFT, SEL_LEFT, SEL_LEFT }
  for _ = 4, #g do want[#want + 1] = SEL_NONE end
  chk("D2 the gutter has the left border beside the messages and the blank row, none from the bottom border on", vim.deep_equal(g, want), vim.inspect(g))
  local last3 = r[3].stop - 1
  vim.diagnostic.set(NS1, buf, { diag(last3, "at the end") })
  settle(nb)
  local g3 = gutters(buf, last3)
  chk("D2 the same under the buffer's last line", g3[1] == LEFT and g3[2] == LEFT and g3[3] == NONE and in_frame(under(buf, nb, last3)[1], win), vim.inspect(g3))
end)

section("D3", function()
  local buf, nb, win, r = open()
  local mid, last = r[1].start, r[1].stop - 1
  local one, two = { diag(mid, "one mid"), diag(last, "one last") }, { diag(mid, "two mid"), diag(last, "two last") }
  vim.diagnostic.set(NS1, buf, one); vim.diagnostic.set(NS2, buf, two); settle(nb)
  local a, b = texts(under(buf, nb, mid)), texts(under(buf, nb, last))
  chk("D3 a row for each server under a line in the middle", #a == 2 and (a[1] .. a[2]):find("one mid") and (a[1] .. a[2]):find("two mid"), vim.inspect(a))
  chk("D3 and under the last line, above the blank row", (b[1] .. b[2]):find("one last") and (b[1] .. b[2]):find("two last") and b[3] == "", vim.inspect(b))
  local g = gutters(buf, mid)
  chk("D3 each has the left border", g[1] == SEL_LEFT and g[2] == SEL_LEFT, vim.inspect(g))
  vim.diagnostic.set(NS1, buf, one); settle(nb)
  chk("D3 the first server publishing again keeps the order", vim.deep_equal(texts(under(buf, nb, mid)), a) and vim.deep_equal(texts(under(buf, nb, last)), b))
  vim.diagnostic.set(NS2, buf, two); settle(nb)
  chk("D3 and the second", vim.deep_equal(texts(under(buf, nb, mid)), a) and vim.deep_equal(texts(under(buf, nb, last)), b))
end)

section("D4", function()
  local buf, nb, win, r = open()
  local mid, last = r[1].start, r[1].stop - 1
  local long = string.rep("word ", 60)
  for name, msg in pairs({ long = long, wide = string.rep("\u{4F60}\u{597D}", 60), wide_odd = "x" .. string.rep("\u{4F60}\u{597D}", 60) }) do
    vim.diagnostic.set(NS1, buf, { diag(mid, msg), diag(last, msg) }); settle(nb)
    local a, b = under(buf, nb, mid)[1], under(buf, nb, last)[1]
    chk("D4 " .. name .. ": a message wider than the cell keeps the border in the last column", in_frame(a, win) and in_frame(b, win), a and a.text)
    chk("D4 " .. name .. ": it ends in an ellipsis", a and a.text:find("\u{2026} *" .. EDGE .. "$") ~= nil, a and a.text)
  end
  for name, msg in pairs({ short_wide = "\u{4F60}\u{597D} ok", tab = "a\tb", emoji = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} family", combining = "e\u{301}a" }) do
    vim.diagnostic.set(NS1, buf, { diag(mid, msg) }); settle(nb)
    local a = under(buf, nb, mid)[1]
    chk("D4 " .. name .. ": the border is in the last column, nothing is cut", in_frame(a, win) and not a.text:find("\u{2026}", 1, true) and not a.text:find("\t", 1, true), a and a.text)
  end
  vim.diagnostic.set(NS1, buf, { diag(mid, "line one\nline two\nline three") }); settle(nb)
  local rows = under(buf, nb, mid)
  chk("D4 a message of three lines is three rows with the border", #rows == 3 and in_frame(rows[1], win) and in_frame(rows[2], win) and in_frame(rows[3], win), vim.inspect(texts(rows)))
end)

section("D5", function()
  local buf, nb, win, r = open()
  local mid, last = r[1].start, r[1].stop - 1
  vim.diagnostic.set(NS1, buf, { diag(mid, "mid"), diag(last, "last") }); settle(nb)
  local function edge_hl(row) local c = under(buf, nb, row)[1].chunks; return c[#c][2] end
  chk("D5 the border has the frame's color", edge_hl(mid) == "JupynvimBorder" and edge_hl(last) == "JupynvimBorder", edge_hl(mid))
  nb.cell_state["c1"] = nb.cell_state["c1"] or {}
  nb.cell_state["c1"].exec_state = "busy"
  settle(nb)
  chk("D5 the busy color while the cell runs", edge_hl(mid) == "JupynvimBusy" and edge_hl(last) == "JupynvimBusy", edge_hl(mid))
  chk("D5 in the gutter too", CellMode._statuscol_for(buf, mid + 1, -1):find("%#JupynvimBusy#", 1, true) ~= nil)
  nb.cell_state["c1"].exec_state = nil
  settle(nb)
  chk("D5 and the frame's color after it", edge_hl(mid) == "JupynvimBorder" and edge_hl(last) == "JupynvimBorder")
  local was = text_w(win)
  vim.cmd("rightbelow vnew"); api.nvim_set_current_win(win); api.nvim_win_set_width(win, 50)
  settle(nb)
  chk("D5 a narrower window: the rows are as wide as its text area", text_w(win) < was and in_frame(under(buf, nb, mid)[1], win) and in_frame(under(buf, nb, last)[1], win), text_w(win))
  vim.cmd("only")
end)

section("D6", function()
  local buf, nb, win, r = open()
  local mid, last = r[1].start, r[1].stop - 1
  local set = { diag(mid, "mid"), diag(last, "last") }
  local bare = #under(buf, nb, last)
  local function state() settle(nb); return #under(buf, nb, mid) .. "/" .. (#under(buf, nb, last) - bare) .. "/" .. raw_rows(buf) end
  vim.diagnostic.set(NS1, buf, set)
  chk("D6 shown", state() == "1/1/0", state())
  vim.diagnostic.hide(NS1, buf)
  chk("D6 hide takes them away", state() == "0/0/0", state())
  chk("D6 the blank row's gutter is the first again", gutters(buf, last)[1] == SEL_LEFT and gutters(buf, last)[2] == SEL_NONE, vim.inspect(gutters(buf, last)))
  vim.diagnostic.show(NS1, buf)
  chk("D6 show brings them back", state() == "1/1/0", state())
  vim.diagnostic.config({ virtual_lines = false })
  chk("D6 virtual_lines off", state() == "0/0/0", state())
  vim.diagnostic.config({ virtual_lines = true })
  chk("D6 virtual_lines on", state() == "1/1/0", state())
  vim.diagnostic.set(NS1, buf, {})
  chk("D6 an empty set", state() == "0/0/0", state())
end)

section("D7", function()
  local buf, nb, win, r = open()
  local mid, last = r[1].start + 1, r[1].stop - 1
  vim.diagnostic.set(NS1, buf, { diag(mid, "about a2"), diag(last, "about a3") }); settle(nb)
  CellMode.with_modifiable(buf, function() api.nvim_buf_set_lines(buf, r[1].start, r[1].start, false, { "new", "new too" }) end)
  settle(nb)
  local a, b = texts(under(buf, nb, mid + 2)), texts(under(buf, nb, last + 2))
  chk("D7 two lines above it: the messages moved down with their lines", #a == 1 and a[1]:find("about a2") and b[1]:find("about a3") and b[2] == "", vim.inspect({ a, b }))
  chk("D7 none is left where they were", #under(buf, nb, mid) == 0, vim.inspect(texts(under(buf, nb, mid))))
  -- the line replaced, as a formatter does
  CellMode.with_modifiable(buf, function() api.nvim_buf_set_lines(buf, mid + 2, mid + 3, false, { "a2 = again" }) end)
  settle(nb)
  chk("D7 after its line is replaced no row is Neovim's own", raw_rows(buf) == 0, raw_rows(buf))
  local n = 0
  for row = 0, api.nvim_buf_line_count(buf) - 1 do
    for _, t in ipairs(texts(under(buf, nb, row))) do if t:find("about a2") then n = n + 1 end end
  end
  chk("D7 and the message shows once at most", n <= 1, n)
end)

section("D8", function()
  vim.diagnostic.config({ virtual_lines = { current_line = true } })
  local buf, nb, win, r = open()
  local s = r[1].start
  vim.diagnostic.set(NS1, buf, { diag(s, "about a1"), diag(s + 1, "about a2"), diag(s + 2, "about a3") })
  local function at(row)
    api.nvim_win_set_cursor(win, { row + 1, 0 })
    api.nvim_exec_autocmds("CursorMoved", { buffer = buf, modeline = false })
    local raw = raw_rows(buf)
    settle(nb)
    local seen = {}
    for i = s, s + 2 do for _, t in ipairs(texts(under(buf, nb, i))) do seen[#seen + 1] = t:match("about a%d") end end
    return raw .. " " .. table.concat(seen, ",")
  end
  chk("D8 the cursor's line has its message, taken in the same event", at(s + 1) == "0 about a2", at(s + 1))
  chk("D8 the last line's follows the cursor", at(s + 2) == "0 about a3", at(s + 2))
  chk("D8 and the first", at(s) == "0 about a1", at(s))
  vim.diagnostic.hide(NS1, buf)
  chk("D8 hidden, a move brings none back", at(s + 1) == "0 ", at(s + 1))
end)

section("D9", function()
  local buf, nb, win, r = open()
  vim.diagnostic.set(NS1, buf, { diag(r[1].start + 1, "never closed", { end_lnum = r[3].start + 1, end_col = 0 }) }); settle(nb)
  -- (Neovim 0.11 hangs it under the line it starts on, whatever its end)
  local at = vim.fn.has("nvim-0.12") == 1 and r[1].stop - 1 or r[1].start + 1
  local t = texts(under(buf, nb, at))
  chk("D9 it hangs in its own cell, inside the frame", t[1] and t[1]:find("never closed") and in_frame(under(buf, nb, at)[1], win), vim.inspect(t))
  chk("D9 and not in the cell it ends in", #under(buf, nb, r[3].start + 1) == #under(buf, nb, r[3].stop - 1) and not table.concat(texts(under(buf, nb, r[3].stop - 1))):find("never"))
  local got = vim.diagnostic.get(buf)[1]
  chk("D9 the diagnostic itself keeps its end", got.end_lnum == r[3].start + 1, got.end_lnum)
end)

section("D10", function()
  local buf, nb, win, r = open()
  local set = { diag(r[1].start, "mid"), diag(r[1].stop - 1, "last") }
  vim.diagnostic.set(NS1, buf, set); settle(nb)
  local asked, refresh = 0, Render.refresh
  Render.refresh = function(...) asked = asked + 1; return refresh(...) end
  vim.diagnostic.set(NS1, buf, vim.deepcopy(set))
  vim.wait(50)
  chk("D10 the same set again asks for no render", asked == 0, asked)
  vim.diagnostic.set(NS1, buf, { set[1], diag(r[1].stop - 1, "changed") })
  vim.wait(20, function() return asked > 1 end)
  chk("D10 another message asks for one", asked == 1, asked)
  asked = 0
  vim.diagnostic.hide(NS1, buf)
  vim.wait(500, function() return asked > 0 end)
  chk("D10 so does hiding them", asked == 1, asked)
  vim.diagnostic.show(NS1, buf)
  Render.refresh = refresh
  settle(nb); settle(nb)
  local st = Render._md_stats(nb)
  chk("D10 a render with nothing changed writes no mark", st.set == 0 and st.moved == 0 and st.del == 0 and st.regrouped == 0, vim.inspect(st))
end)

section("D11", function()
  local buf = api.nvim_create_buf(true, false)
  api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two" })
  vim.diagnostic.set(NS1, buf, { diag(0, "plain") })
  chk("D11 a plain buffer keeps Neovim's own rows", raw_rows(buf) == 1, raw_rows(buf))
end)

section("D12", function()
  local png = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGP4z8AARwzEcQCukw/x0F8jngAAAABJRU5ErkJggg=="
  local Image = require("jupynvim.notebook.image")
  local supported, place, renderer, rows = Image.supported, Image.place_at_screen_row, J.config.image_renderer, J.config.image_rows
  Image.supported = function() return true end
  Image.place_at_screen_row = function() end
  J.config.image_renderer, J.config.image_rows = "kitty", 6
  local ok, err = pcall(function()
    local buf, nb, win, r = open({ { id = "c1", cell_type = "code", source = "p1\np2", execution_count = 1,
      outputs = { { output_type = "display_data", metadata = vim.empty_dict(), data = { ["image/png"] = png } } } } })
    vim.wait(3000, function() settle(nb); return nb.image_spans and nb.image_spans["c1"] ~= nil end, 20)
    local a = vim.deepcopy(nb.image_spans["c1"])
    vim.diagnostic.set(NS1, buf, { diag(r[1].stop - 1, "one\ntwo") }); settle(nb)
    local b = nb.image_spans["c1"]
    chk("D12 two message rows move the image down by two", b.off == a.off + 2 and b.n == a.n + 2 and b.rows == a.rows, vim.inspect({ a, b }))
    vim.diagnostic.set(NS1, buf, {}); settle(nb)
    chk("D12 and back", nb.image_spans["c1"].off == a.off, nb.image_spans["c1"].off)
  end)
  Image.supported, Image.place_at_screen_row, J.config.image_renderer, J.config.image_rows = supported, place, renderer, rows
  io.write("\n")   -- the image's bytes for the terminal end here
  if not ok then error(err, 0) end
end)

section("D13", function()
  local buf, nb, win, r = open()
  local other = api.nvim_create_namespace("spec another plugin")
  local mid, last = r[1].start, r[1].stop - 1
  local lead = #gutters(buf, last)
  api.nvim_buf_set_extmark(buf, other, mid, 0, { virt_lines = { { { "ghost" } }, { { "ghost" } } } })
  api.nvim_buf_set_extmark(buf, other, last, 0, { virt_lines = { { { "below" } } } })
  settle(nb)
  chk("D13 rows of another plugin inside the cell have the left border", vim.deep_equal(gutters(buf, mid), { SEL_LEFT, SEL_LEFT }), vim.inspect(gutters(buf, mid)))
  local g = gutters(buf, last)
  local n = 0
  for _, v in ipairs(g) do if v == SEL_LEFT then n = n + 1 end end
  chk("D13 under the last line only the blank row has it", #g == lead + 1 and n == 1 and g[1] == SEL_LEFT, vim.inspect(g))
end)

section("D14", function()
  local E, W = vim.diagnostic.severity.ERROR, vim.diagnostic.severity.WARN
  local only_errors = function(d) return d.severity == E and d.message or "" end
  local buf, nb, win, r = open()
  local s = r[1].start
  local function all()
    local t = {}
    for row = s, r[1].stop - 1 do
      for _, x in ipairs(texts(under(buf, nb, row))) do if x ~= "" and not x:find("Python", 1, true) then t[#t + 1] = (row - s) .. ":" .. x:gsub("^%W+", "") end end
    end
    return table.concat(t, " ")
  end
  vim.diagnostic.config({ virtual_lines = { format = only_errors } })
  vim.diagnostic.set(NS1, buf, { diag(s, "error here", { severity = E }) }); settle(nb)
  chk("D14 the error shows", all() == "0:error here", all())
  vim.diagnostic.set(NS1, buf, { diag(s + 1, "a warning", { severity = W }) }); settle(nb)
  chk("D14 then only a warning, formatted to nothing: no message shows", all() == "", all())
  vim.diagnostic.config({ virtual_lines = { format = only_errors, current_line = true } })
  vim.diagnostic.set(NS1, buf, { diag(s, "error here", { severity = E }), diag(s + 1, "a warning", { severity = W }) })
  local function at(row)
    api.nvim_win_set_cursor(win, { row + 1, 0 })
    api.nvim_exec_autocmds("CursorMoved", { buffer = buf, modeline = false })
    settle(nb)
    return all()
  end
  chk("D14 current_line on the error", at(s) == "0:error here", at(s))
  chk("D14 current_line on the warning: the error does not follow the cursor", at(s + 1) == "", at(s + 1))
end)

section("D15", function()
  local lines = vim.o.lines
  vim.o.lines = 60
  local buf, nb, win, r = open({
    { id = "t1", cell_type = "code", source = "a1\na2", outputs = {} },
    { id = "t2", cell_type = "markdown", source = "# m\n" .. TABLE },
    { id = "t3", cell_type = "code", source = "one", outputs = {} },
    { id = "t4", cell_type = "code", source = "z1\nz2", outputs = {} },
    { id = "t5", cell_type = "markdown", source = TABLE },
  })
  local other = api.nvim_create_namespace("spec another plugin")
  -- rows of another plugin whose first one covers the gutter, in the middle of a cell
  api.nvim_buf_set_extmark(buf, other, r[4].start, 0, { virt_lines = { { { "wide" } } }, virt_lines_leftcol = true })
  api.nvim_buf_set_extmark(buf, other, r[4].start, 0, { virt_lines = { { { "ghost" } } } })
  settle(nb)
  local n = api.nvim_buf_line_count(buf)
  local function full() vim.cmd("redraw!") return screen(win) end
  local want = full()
  local _, bottom = row_of(want, "\u{2514}")
  chk("D15 (setup) the page shows both tables' last borders, with no left border",
    bottom == NONE and row_of(want, "ghost") and #vim.tbl_filter(function(x) return x[2]:find("\u{2514}", 1, true) end, want) == 2, vim.inspect(want))
  chk("D15 a row after one that covers the gutter, in the middle of a cell, has the left border", select(2, row_of(want, "ghost")) == LEFT, vim.inspect({ row_of(want, "ghost") }))
  -- one line after any other (n + 1: the rows under the last line)
  local function range(l) api.nvim__redraw({ win = win, range = { l - 1, l }, valid = true, flush = true }) end
  local bad, tried = nil, 0
  for before = 1, n do
    for l = 1, n + 1 do
      range(before); range(l)
      tried = tried + 1
      bad = bad or differs(screen(win), want) and ("line %d after line %d: %s"):format(l, before, differs(screen(win), want))
    end
  end
  chk("D15 a line drawn after any other line leaves every gutter as redraw! has it (" .. tried .. " pairs)", not bad and tried > 200, bad)
  -- every view that starts in the filler rows above a line, and each cursor line in it, then a move along the line
  local worst, moves = nil, 0
  for top = 1, n do
    local above = CellMode._rows_after(buf, top - 1)
    if top == 1 then above = api.nvim_win_text_height(win, { start_row = 0, end_row = 0 }).fill end
    for tf = 0, above do
      for _, l in ipairs({ top, math.min(top + 2, n), n }) do
        vim.fn.winrestview({ topline = top, topfill = tf, lnum = top, col = 0 })
        vim.cmd("redraw!")
        range(1 + (l + 5) % n)
        api.nvim_win_set_cursor(win, { l, 0 })
        vim.cmd("redraw")
        local moved = screen(win)
        pcall(api.nvim_win_set_cursor, win, { l, 1 })
        vim.cmd("redraw")
        local along = screen(win)
        local v = vim.fn.winsaveview()
        local ref = full()
        local v2 = vim.fn.winsaveview()
        if v.topline == v2.topline and v.topfill == v2.topfill then
          moves = moves + 1
          local d = differs(moved, ref) or differs(along, ref)
          worst = worst or d and ("top %d, filler rows %d, cursor to line %d: %s"):format(top, tf, l, d)
        end
      end
    end
  end
  chk("D15 a cursor that moved leaves every gutter as redraw! has it (" .. moves .. " moves)", not worst and moves > 60, worst)
  -- lines that come and go: Neovim draws the changed ones, and only the gutter of those below them (the cursor above
  -- the change, where it stays on its line, and below it)
  local odd, edits = nil, 0
  for i = 1, #r do
    for _, on in ipairs({ 1, 5 }) do
      for _, tf in ipairs({ 0, 1 }) do
        vim.fn.winrestview({ topline = on == 1 and 1 or r[2].start, topfill = tf, lnum = r[on].start + 1, col = 0 })
        full(); range(1)
        local at = CellMode.ranges(buf)[i].stop
        vim.bo[buf].modifiable = true
        api.nvim_buf_set_lines(buf, at, at, false, { "x" })
        vim.cmd("redraw")
        local put = screen(win)
        local d = differs(put, full())
        api.nvim_buf_set_lines(buf, at, at + 1, false, {})
        vim.cmd("redraw")
        put = screen(win)
        d = d or differs(put, full())
        edits = edits + 1
        odd = odd or d and ("a line in cell %d, the cursor in cell %d, filler rows %d: %s"):format(i, on, tf, d)
      end
    end
  end
  chk("D15 a line put in and taken out leaves every gutter as redraw! has it (" .. edits .. " edits)", not odd and edits == 20, odd)
  vim.o.lines = lines
end)

section("D16", function()
  local lines = vim.o.lines
  vim.o.lines = 40
  local buf, nb, win, r = open({
    { id = "u1", cell_type = "markdown", source = "# m" },
    { id = "u2", cell_type = "code", source = "b1\nb2", outputs = {} },
    { id = "u3", cell_type = "code", source = "one", outputs = {} },
  })
  local other = api.nvim_create_namespace("spec another plugin")
  -- (Neovim draws the marks of one position left gravity first, and the borders have the other)
  local function above(row, what, left)
    api.nvim_buf_set_extmark(buf, other, row, 0, { virt_lines = { { { what } } }, virt_lines_above = true, right_gravity = not left })
  end
  for i, k in ipairs({ "2", "3" }) do above(r[i + 1].start, "under" .. k); above(r[i + 1].start, "over" .. k, true) end
  above(r[2].start + 1, "mid2")
  vim.cmd("redraw!")
  local rows = screen(win)
  local at = {}
  for _, k in ipairs({ "over2", "under2", "mid2", "b1", "b2", "over3", "under3", "one" }) do at[k] = { row_of(rows, k) } end
  chk("D16 (setup) one row is over each top border and one under it",
    at.over2[1] == at.under2[1] - 2 and at.over3[1] == at.under3[1] - 2 and at.b1[1] == at.under2[1] + 1 and at.one[1] == at.under3[1] + 1, vim.inspect(rows))
  chk("D16 the rows over a top border have no left border", at.over2[2] == NONE and at.over3[2] == NONE, vim.inspect({ at.over2, at.over3 }))
  chk("D16 the rows under it have it", at.under2[2] == LEFT and at.under3[2] == LEFT, vim.inspect({ at.under2, at.under3 }))
  chk("D16 so has one above a line in the middle of the cell", at.mid2[2] == LEFT, vim.inspect(at.mid2))
  local spacer = rows[at.one[1] + 1]
  chk("D16 the blank row of the cell of one line has it", spacer and spacer[1] == LEFT, vim.inspect(spacer))
  vim.o.lines = lines
end)

section("L1", function()
  local buf = open()
  vim.bo[buf].filetype = "python"
  local seen, ran = {}, {}
  local g1 = api.nvim_create_augroup("spec_early", { clear = true })
  api.nvim_create_autocmd("FileType", { group = g1, callback = function() ran[#ran + 1] = "early" end })
  for _, au in ipairs(api.nvim_get_autocmds({ event = "FileType" })) do if au.id then seen[au.id] = true end end
  chk("L1 with no new handler nothing runs", J._late_filetype(buf, seen) == false and #ran == 0, vim.inspect(ran))
  local g2 = api.nvim_create_augroup("spec_late", { clear = true })
  api.nvim_create_autocmd("FileType", { group = g2, callback = function(ev) ran[#ran + 1] = "late " .. ev.match .. " " .. tostring(ev.buf == buf) end })
  api.nvim_create_autocmd("FileType", { group = g2, pattern = "julia", callback = function() ran[#ran + 1] = "other language" end })
  chk("L1 a handler made later runs for the notebook, with its filetype", J._late_filetype(buf, seen) == true and vim.deep_equal(ran, { "late python true" }), vim.inspect(ran))
  chk("L1 once", J._late_filetype(buf, seen) == false and #ran == 1, vim.inspect(ran))
  -- a file tree with the focus: the handler acts on the current buffer and window
  local nbwin = api.nvim_get_current_win()
  vim.cmd("topleft 20vnew")
  local tree = api.nvim_get_current_buf()
  local cur, g3 = nil, api.nvim_create_augroup("spec_late_current", { clear = true })
  api.nvim_create_autocmd("FileType", { group = g3, callback = function()
    cur = { api.nvim_get_current_buf(), api.nvim_get_current_win() }
    vim.bo.shiftwidth = 3
  end })
  J._late_filetype(buf, seen)
  chk("L1 with another window current, the handler has the notebook and its window current", vim.deep_equal(cur, { buf, nbwin }), vim.inspect({ cur, buf, nbwin }))
  chk("L1 what it sets lands on the notebook, not on the other buffer", vim.bo[buf].shiftwidth == 3 and vim.bo[tree].shiftwidth ~= 3, vim.bo[tree].shiftwidth)
  chk("L1 the focus stays where it was", api.nvim_get_current_buf() == tree)
  vim.cmd("close")
  for _, g in ipairs({ g1, g2, g3 }) do api.nvim_del_augroup_by_id(g) end
end)

section("L2", function()
  if not pcall(vim.treesitter.language.add, "python") then
    io.write("  SKIP L2: no python parser here\n")
    return
  end
  local buf, nb, win, r = open({
    { id = "c1", cell_type = "markdown", source = "it's text" },
    { id = "c2", cell_type = "code", source = "x = 1", outputs = {} },
  })
  vim.cmd("syntax on")
  vim.bo[buf].filetype = "python"
  vim.bo[buf].syntax = "python"
  vim.b[buf].jupynvim_filetype = "python"   -- as an open sets it
  J._attach_autocmds(buf)
  J._watch_late_filetype(nb)
  local g = api.nvim_create_augroup("spec_ts", { clear = true })
  api.nvim_create_autocmd("FileType", { group = g, callback = function()
    vim.treesitter.start()
    vim.cmd("setlocal foldmethod=expr nowrap signcolumn=yes foldenable")
  end })
  api.nvim_exec_autocmds("User", { pattern = "VeryLazy", modeline = false })
  vim.wait(1000, function() return vim.treesitter.highlighter.active[buf] ~= nil end, 10)
  chk("L2 treesitter's highlighting runs", vim.treesitter.highlighter.active[buf] ~= nil)
  chk("L2 the regex syntax is off", vim.bo[buf].syntax == "", vim.bo[buf].syntax)
  local regions = vim.treesitter.get_parser(buf, "python"):included_regions()
  local rows = {}
  for _, reg in pairs(regions) do for _, x in ipairs(reg) do rows[#rows + 1] = x[1] end end
  chk("L2 the parser reads the code cell only", vim.deep_equal(rows, { r[2].start }), vim.inspect(rows))
  chk("L2 the notebook's own indent stays", vim.bo[buf].indentexpr == "python#GetIndent(v:lnum)", vim.bo[buf].indentexpr)
  vim.wait(500, function() return vim.wo[win].wrap end, 10)
  local o = vim.wo[win]
  chk("L4 the window options it set are the notebook's again", o.wrap and o.foldmethod == "manual" and o.signcolumn == "no" and not o.foldenable,
    vim.inspect({ o.wrap, o.foldmethod, o.signcolumn, o.foldenable }))
  api.nvim_del_augroup_by_id(g)
end)

section("L3", function()
  local out = TMPD .. "/l3"
  local child = TMPD .. "/l3.lua"
  local f = assert(io.open(child, "w"))
  f:write(([[
    vim.opt.runtimepath:prepend(%q)
    local J = require("jupynvim"); J.setup({})
    local got = { before = J._starting_up() }
    vim.api.nvim_create_autocmd("VimEnter", { callback = function() vim.schedule(function()
      got.entered = vim.v.vim_did_enter
      got.just_after = J._starting_up()
      J._entered_at = vim.uv.hrtime() - 5e9
      got.long_after = J._starting_up()
      vim.g.lazy_did_setup = true
      got.lazy_before = J._starting_up()
      vim.g.did_very_lazy = true
      got.lazy_after = J._starting_up()
      vim.fn.writefile({ vim.json.encode(got) }, %q)
      vim.cmd("qa!")
    end) end })
  ]]):format(vim.fn.fnamemodify(here, ":p:h:h:h:h"), out))
  f:close()
  vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "--cmd", "luafile " .. child }, { timeout = 20000 }):wait()
  local ok, got = pcall(function() return vim.json.decode(vim.fn.readfile(out)[1]) end)
  got = ok and got or {}
  chk("L3 before VimEnter: starting", got.before == true, vim.inspect(got))
  chk("L3 just after it: starting", got.entered == 1 and got.just_after == true, vim.inspect(got))
  chk("L3 long after it: not", got.long_after == false, vim.inspect(got))
  chk("L3 with lazy.nvim before VeryLazy: starting", got.lazy_before == true, vim.inspect(got))
  chk("L3 with lazy.nvim after it: not", got.lazy_after == false, vim.inspect(got))
end)

io.write("\n")
if #fails == 0 then
  io.write("ALL DIAGNOSTIC ROW CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(#fails .. " CHECKS FAILED\n")
  vim.cmd("cquit 1")
end
