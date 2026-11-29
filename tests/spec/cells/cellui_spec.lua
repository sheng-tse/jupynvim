-- Headless verification of the VSCode-style cell UI.
local here = debug.getinfo(1, "S").source:sub(2)
vim.opt.runtimepath:prepend(vim.fn.fnamemodify(here, ":p:h:h:h:h"))
-- Notebook paths go in a fresh dir of this nvim, never a fixed temp path.
local TMPD = vim.fn.tempname(); vim.fn.mkdir(TMPD, "p")

local J = require("jupynvim")
J.setup({})
local Notebook = require("jupynvim.notebook")
local Render = require("jupynvim.notebook.render")
local CellMode = require("jupynvim.notebook.cellmode")

local buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_set_current_buf(buf)
local snapshot = { cells = {
  { id = "c1", cell_type = "markdown", source = "# Title\nSome **bold** text" },
  { id = "c2", cell_type = "code", source = "print(1)\nprint(2)", execution_count = 1,
    outputs = { { output_type = "stream", name = "stdout", text = string.rep("x\n", 40) } } },
  { id = "c3", cell_type = "code", source = "1+1", outputs = {} },
} }
local nb = Notebook.create(buf, TMPD .. "/t.ipynb", "sess", snapshot)
J._populate_buffer(nb)
CellMode.attach(buf, J)
local win = vim.api.nvim_get_current_win()

local function feed(keys, m)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), m or "mx", false)
end

-- Buffer layout: 1:# Title 2:Some.. 3:SEP 4:print(1) 5:print(2) 6:SEP 7:1+1

-- A. command mode by default, buffer locked, gutter installed with the
--    buffer number BAKED IN (the expression can evaluate while another
--    window is current, e.g. the file explorer has focus)
assert(CellMode.is_command(buf), "not in command mode after attach")
assert(vim.bo[buf].modifiable == false, "buffer modifiable in command mode")
assert(vim.wo[win].statuscolumn:find("statuscol(" .. buf .. ")", 1, true),
  "statuscolumn must bake in the bufnr: " .. vim.wo[win].statuscolumn)
print("A. command mode + lock + statuscolumn(buf) ok")

-- B. gutter semantics
vim.api.nvim_win_set_cursor(win, { 1, 0 })  -- select markdown cell 1
local function sc(lnum, virtnum)
  return CellMode._statuscol_for(buf, lnum, virtnum or 0)
end
-- code cells are numbered even when not selected. Each cell's "current line"
-- is highlighted orange: by default its FIRST line (a cell never entered), so
-- cell 2's first line reads "1" in CursorLineNr; line 2 reads its distance "1".
assert(sc(4):find("CursorLineNr", 1, true) and sc(4):find("  1", 1, true)
  and sc(4):find("│", 1, true),
  "unvisited cell's first line is the orange current line: " .. sc(4))
assert(sc(5):find("%d"), "code lines are numbered: " .. sc(5))
assert(not sc(3):find("%d"), "separator must have blank gutter")
assert(not sc(1):find("%d"), "markdown lines must have NO numbers: " .. sc(1))
assert(sc(1):find("▌", 1, true), "selected markdown cell must show the bar")
assert(sc(4, -1) == string.rep(" ", 7),
  "virt rows of UNselected cells: blank gutter: [" .. sc(4, -1) .. "]")
assert(sc(1, -1):find("▌", 1, true),
  "virt rows of the SELECTED cell carry the bar (continuous bar)")
assert(not sc(4, 2):find("%d"), "wrap rows carry no number")
assert(sc(4, 2):find("│", 1, true), "wrap rows keep the left border")
print("B. gutter: per-cell numbers, md/sep blanks, bar continuity ok")

-- C. j/k moves cell selection (cell3 sits after cell2's output region)
local R = CellMode.ranges(buf)
feed("j")
assert(vim.api.nvim_win_get_cursor(win)[1] == R[2].start + 1, "j did not select cell2")
feed("j")
assert(vim.api.nvim_win_get_cursor(win)[1] == R[3].start + 1, "j did not select cell3")
feed("j")
assert(vim.api.nvim_win_get_cursor(win)[1] == R[3].start + 1, "selection should clamp at last cell")
feed("k")
assert(vim.api.nvim_win_get_cursor(win)[1] == R[2].start + 1, "k did not select cell2")
-- output-region rows have a blank gutter
assert(not sc(R[2].out_sep + 2):find("%d"), "output rows must not be numbered")
print("C. j/k cell selection ok")

-- D. Enter -> edit; motions confined to the cell; Esc -> command;
--    cursor position remembered per cell
feed("<CR>")
assert(not CellMode.is_command(buf), "Enter did not enter edit mode")
assert(vim.bo[buf].modifiable == true, "edit mode should be modifiable")
feed("G")
assert(vim.api.nvim_win_get_cursor(win)[1] == 5, "G must go to the CELL's last line")
feed("gg")
assert(vim.api.nvim_win_get_cursor(win)[1] == 4, "gg must go to the CELL's first line")
feed("j"); feed("j")  -- would leave the cell; clamp must hold it
assert(vim.api.nvim_win_get_cursor(win)[1] == 5, "motion escaped the cell: line "
  .. vim.api.nvim_win_get_cursor(win)[1])
-- hybrid numbers: cursor on line 5 (cell line 2): the anchor shows its
-- in-cell ABSOLUTE number highlighted, neighbours show DISTANCES
assert(sc(5):find("CursorLineNr", 1, true) and sc(5):find("  2", 1, true),
  "anchor line must show highlighted in-cell absolute: " .. sc(5))
assert(sc(4):find("  1", 1, true) and not sc(4):find("CursorLineNr"),
  "neighbour must show distance: " .. sc(4))
feed("k")  -- cursor to line 4: line 5 must now read 1 (distance), not 2
assert(sc(4):find("CursorLineNr", 1, true), "anchor must follow the cursor: " .. sc(4))
assert(sc(5):find("  1", 1, true) and not sc(5):find("  2", 1, true),
  "numbers must be RELATIVE to the cursor line: " .. sc(5))
feed("j")  -- back to line 5
feed("<Esc>")
assert(CellMode.is_command(buf), "Esc did not return to command mode")
assert(vim.bo[buf].modifiable == false, "command mode should re-lock")
-- after Esc the numbers KEEP the last cursor line as their anchor
assert(sc(5):find("CursorLineNr", 1, true) and sc(5):find("  2", 1, true),
  "after Esc the anchor must stay on the last cursor line: " .. sc(5))
assert(sc(4):find("  1", 1, true), "after Esc distances stay relative: " .. sc(4))
-- inactive cells also show their current line (first line by default) in orange
local R3 = CellMode.ranges(buf)[3]
assert(sc(R3.start + 1):find("CursorLineNr", 1, true) and sc(R3.start + 1):find("  1", 1, true),
  "inactive cell's first line is the orange current line: " .. sc(R3.start + 1))
feed("<CR>")  -- re-enter: cursor restored to line 5
assert(vim.api.nvim_win_get_cursor(win)[1] == 5, "cursor position not remembered")
feed("<Esc>")
print("D. edit confinement + hybrid numbers + cursor memory ok")

-- E. render: leftcol frames, heavy selected border, exec bar, clamp,
--    frameless markdown
vim.api.nvim_win_set_cursor(win, { 4, 0 })  -- select code cell 2
Render.refresh(nb, win)
vim.wait(300)
local marks = vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, -1, { details = true })
local all_text = {}
for _, m in ipairs(marks) do
  local d = m[4]
  for _, vl in ipairs(d.virt_lines or {}) do
    local row = ""
    for _, chunk in ipairs(vl) do row = row .. chunk[1] end
    table.insert(all_text, row)
  end
end
local blob = table.concat(all_text, "\n")
assert(blob:find("╭", 1, true), "cell header missing")
assert(blob:find("─ Python ─", 1, true), "language label must sit in the footer (VSCode bottom-right)")
assert(not blob:find("╭─ Python", 1, true), "label must NOT be in the header anymore")
assert(not blob:find("┏", 1, true), "frames must stay uniform (no heavy variant)")
assert(blob:find("#2", 1, true), "cell number badge missing")
assert(blob:find("✓", 1, true), "exec check missing")
local xcount = 0
for _, row in ipairs(all_text) do if row:find("x%s*$") then xcount = xcount + 1 end end
assert(xcount == 0, "text outputs must be REAL lines, not virtual rows")
assert(not blob:find("Markdown", 1, true), "markdown cell should be frameless when not edited")
-- code cells no longer get a background fill: the VSCode-style dark fill read
-- as gray bands on a transparent theme (and smeared onto output rows on
-- scroll). Borders mark the cell instead.
local has_bg = false
for _, m in ipairs(marks) do
  if m[4].line_hl_group == "JupynvimCellBg" then has_bg = true end
end
assert(not has_bg, "code cells must NOT get a background fill")
-- the right border is drawn per screen row by the decoration provider, which
-- reads the color each boxed cell was rendered with: none for the markdown
-- cell while it is not edited, the border color for a code cell
assert(Render.right_border_hl(nb, 1) == nil, "markdown cell has a right border while not edited")
assert(Render.right_border_hl(nb, 2) == "JupynvimBorder", "a code cell must have the border color for its right border: "
  .. tostring(Render.right_border_hl(nb, 2)))
-- output regions are masked to plain text (no treesitter code colors)
local plain = false
for _, m in ipairs(marks) do
  if m[4].hl_group == "JupynvimOutputText" then plain = true end
end
assert(plain, "output regions must be masked to plain text")
print("E. render: frames, exec, frameless md, plain outputs ok")

-- E2. editing a markdown cell draws the source editor box
vim.api.nvim_win_set_cursor(win, { 1, 0 })
feed("<CR>")  -- edit markdown cell
Render.refresh(nb, win)
vim.wait(300)
marks = vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, -1, { details = true })
local md_blob = ""
for _, m in ipairs(marks) do
  for _, vl in ipairs((m[4]).virt_lines or {}) do
    for _, chunk in ipairs(vl) do md_blob = md_blob .. chunk[1] end
    md_blob = md_blob .. "\n"
  end
end
assert(md_blob:find("Markdown", 1, true), "edited markdown cell must show its editor box")
assert(Render.right_border_hl(nb, 1) ~= nil, "an edited markdown cell must have a right border")
feed("<Esc>")
print("E2. markdown edit box ok")

-- F. execution timing
nb:apply_cell_event("c3", { kind = "execute_input", execution_count = 2 })
local st = nb.cell_state["c3"]
assert(st.exec_state == "busy" and st.started_ns, "busy stopwatch not started")
vim.wait(30)
nb:apply_cell_event("c3", { kind = "status", state = "idle" })
st = nb.cell_state["c3"]
assert(st.duration_ns and st.duration_ns > 0, "duration not stamped")
local chunks = Render._exec_status_chunks(nb.cells[3], st)
local s = ""
for _, c in ipairs(chunks) do s = s .. c[1] end
assert(s:find("✓ "), "done bar should show check + duration: " .. s)
nb:apply_cell_event("c2", { kind = "execute_input", execution_count = 3 })
nb:apply_cell_event("c2", { kind = "error", ename = "E", evalue = "boom", traceback = {} })
nb:apply_cell_event("c2", { kind = "status", state = "idle" })
chunks = Render._exec_status_chunks(nb.cells[2], nb.cell_state["c2"])
s = ""
for _, c in ipairs(chunks) do s = s .. c[1] end
assert(s:find("✗"), "error bar should show cross: " .. s)
print("F. execution timing ok: " .. s)

-- F3. a RUNNING cell paints the WHOLE frame in the busy color, not only the
-- top: footer dashes thread border_hl and the statuscolumn left edge flips to
-- JupynvimBusy. Previously only the top border reacted.
nb:apply_cell_event("c3", { kind = "execute_input", execution_count = 4 })
assert(nb.cell_state["c3"].exec_state == "busy", "c3 should be busy")
local bc3 = { bl = "╰", h = "─", br = "╯" }
local fbusy = Render._footer_chunks(80, 7, bc3, "Python", nb.cells[3], nb.cell_state["c3"], "JupynvimBusy")
-- check the corner + tail (pure border; the exec badge is busy-colored anyway,
-- so "find any JupynvimBusy" would pass even without the fix).
assert(fbusy[1][2] == "JupynvimBusy" and fbusy[#fbusy][2] == "JupynvimBusy",
  "footer corner/tail dashes must use the busy border color while running")
local r3 = CellMode.ranges(buf)[3]
local sc3 = CellMode._statuscol_for(buf, r3.start + 1, 0)
assert(sc3:find("JupynvimBusy", 1, true), "left edge must be JupynvimBusy while running: " .. sc3)
nb:apply_cell_event("c3", { kind = "status", state = "idle" })
local sc3i = CellMode._statuscol_for(buf, r3.start + 1, 0)
assert(sc3i:find("JupynvimBorder", 1, true), "left edge returns to JupynvimBorder when idle: " .. sc3i)
print("F3. running cell paints the whole frame busy ok")

-- F4. a cell WAITING behind another (Run all, run below) is queued the
-- JupyterLab way: "[*]" like a running cell, but with the dot grayed out and
-- the frame left calm, so the one busy-colored cell is the one running.
nb:mark_queued("c3")
assert(nb.cell_state["c3"].exec_state == "queued", "c3 should be queued")
local qs, qhl = "", {}
for _, c in ipairs(Render._exec_status_chunks(nb.cells[3], nb.cell_state["c3"])) do
  qs = qs .. c[1]; qhl[#qhl + 1] = c[2]
end
assert(qs:find("[*]", 1, true) and qs:find("●", 1, true), "queued bar should show [*] + dot: " .. qs)
assert(vim.tbl_contains(qhl, "JupynvimQueued") and not vim.tbl_contains(qhl, "JupynvimBusy"),
  "queued dot must be gray, not the busy color: " .. vim.inspect(qhl))
assert(not qs:find("%d", 1), "queued bar must not show an elapsed time: " .. qs)
local scq = CellMode._statuscol_for(buf, r3.start + 1, 0)
assert(scq:find("JupynvimBorder", 1, true), "frame stays calm while only queued: " .. scq)
-- the kernel reaches it: queued -> busy -> done, as before
nb:apply_cell_event("c3", { kind = "execute_input", execution_count = 5 })
assert(nb.cell_state["c3"].exec_state == "busy", "execute_input must take a queued cell to busy")
nb:apply_cell_event("c3", { kind = "status", state = "idle" })
assert(nb.cell_state["c3"].exec_state == "idle" and nb.cell_state["c3"].duration_ns, "queued cell must finish normally")
-- the previous run's execute_reply rides the shell channel and can land
-- AFTER the cell is queued again (seen live: Run all right after a run);
-- it must not release the freshly queued cell
local before = ""
for _, c in ipairs(Render._exec_status_chunks(nb.cells[3], nb.cell_state["c3"])) do before = before .. c[1] end
nb:mark_queued("c3")
nb:apply_cell_event("c3", { kind = "execute_reply", status = "ok", execution_count = 5 })
assert(nb.cell_state["c3"].exec_state == "queued", "a late execute_reply must not release a queued cell")
-- a queued cell the kernel aborts gets busy/idle statuses but never an
-- execute_input; the cell's previous badge comes back untouched
nb:apply_cell_event("c3", { kind = "status", state = "busy" })
nb:apply_cell_event("c3", { kind = "status", state = "idle" })
nb:apply_cell_event("c3", { kind = "execute_reply", status = "aborted" })
local after = ""
for _, c in ipairs(Render._exec_status_chunks(nb.cells[3], nb.cell_state["c3"])) do after = after .. c[1] end
assert(nb.cell_state["c3"].exec_state == "idle" and after == before,
  "aborted queued cell must get its old badge back: " .. before .. " vs " .. after)
-- a running cell is not demoted to queued by a second run request
nb:apply_cell_event("c3", { kind = "execute_input", execution_count = 6 })
nb:mark_queued("c3")
assert(nb.cell_state["c3"].exec_state == "busy", "mark_queued must leave a running cell running")
nb:apply_cell_event("c3", { kind = "status", state = "idle" })
-- a kernel stop/restart releases everything still queued and finishes the
-- running cell as failed, since its idle will never come
nb:apply_cell_event("c2", { kind = "execute_input", execution_count = 7 })
nb:mark_queued("c3")
assert(nb:release_pending() and nb.cell_state["c3"].exec_state == "idle", "release_pending must release every queued cell")
assert(nb.cell_state["c2"].exec_state == "idle" and nb.cell_state["c2"].failed and nb.cell_state["c2"].duration_ns,
  "release_pending must finish the running cell as failed with its stopwatch stopped")
assert(not nb:release_pending(), "release_pending reports nothing to release")
print("F4. queued cell: gray [*], calm frame, released on abort/restart ok")

-- F4b. A cell submitted again before an earlier run of it ended (Shift-Enter
-- on a running cell, Run all twice while a slow cell runs) counts the runs
-- still waiting: the end of one leaves it queued, not done, until the last.
local function badge_of(id, i)
  local s = ""
  for _, c in ipairs(Render._exec_status_chunks(nb.cells[i], nb.cell_state[id])) do s = s .. c[1] end
  return s
end
local function run_events(id, n, opts)
  opts = opts or {}
  if not opts.no_busy then nb:apply_cell_event(id, { kind = "status", state = "busy" }) end
  if not opts.no_input then nb:apply_cell_event(id, { kind = "execute_input", execution_count = n }) end
  if not opts.no_idle then nb:apply_cell_event(id, { kind = "status", state = "idle" }) end
end
nb.cell_state["c3"] = nil
-- run again while it runs
nb:mark_queued("c3")
run_events("c3", 11, { no_idle = true })
nb:mark_queued("c3")
assert(nb.cell_state["c3"].exec_state == "busy", "a running cell stays running when it is run again")
nb:apply_cell_event("c3", { kind = "status", state = "idle" })
assert(nb.cell_state["c3"].exec_state == "queued" and badge_of("c3", 3):find("[*]", 1, true)
  and not badge_of("c3", 3):find("✓", 1, true),
  "a run that ends while the next one waits leaves the cell queued, not done: " .. badge_of("c3", 3))
run_events("c3", 12)
assert(nb.cell_state["c3"].exec_state == "idle" and nb.cell_state["c3"].duration_ns
  and badge_of("c3", 3):find("✓", 1, true), "the last run finishes the cell: " .. badge_of("c3", 3))
-- queued twice before the kernel reached it
nb:mark_queued("c3"); nb:mark_queued("c3")
run_events("c3", 13)
assert(nb.cell_state["c3"].exec_state == "queued", "the first of two waiting runs ends with the second still waiting")
run_events("c3", 14)
assert(nb.cell_state["c3"].exec_state == "idle", "the second run finishes the cell")
-- a status busy that never arrived: the execute_input takes the run, once
nb:mark_queued("c3"); nb:mark_queued("c3")
run_events("c3", 15, { no_busy = true })
assert(nb.cell_state["c3"].exec_state == "queued", "a run whose busy was missed still counts once")
run_events("c3", 16, { no_busy = true })
assert(nb.cell_state["c3"].exec_state == "idle", "and the next one too: " .. vim.inspect(nb.cell_state["c3"]))
-- an idle that never arrived: the next run's busy is a new run
nb:mark_queued("c3"); nb:mark_queued("c3")
run_events("c3", 17, { no_idle = true })
run_events("c3", 18)
assert(nb.cell_state["c3"].exec_state == "idle", "a missed idle does not leave the cell waiting for a run already taken")
-- an aborted submission gets a busy and an idle, no execute_input
nb:mark_queued("c3"); nb:mark_queued("c3")
run_events("c3", nil, { no_input = true })
assert(nb.cell_state["c3"].exec_state == "queued", "an aborted run comes off the count, the other still waits")
run_events("c3", 19)
assert(nb.cell_state["c3"].exec_state == "idle", "then the cell finishes")
-- a second submission refused (run_cell unqueues it)
nb:mark_queued("c3"); run_events("c3", 20, { no_idle = true })
nb:mark_queued("c3"); nb:unqueue("c3")
nb:apply_cell_event("c3", { kind = "status", state = "idle" })
assert(nb.cell_state["c3"].exec_state == "idle", "a refused submission is not waited for")
-- a release forgets the count: a late idle after it does not queue the cell again
nb:mark_queued("c3"); nb:mark_queued("c3"); run_events("c3", 21, { no_idle = true })
assert(nb:release_pending() and nb.cell_state["c3"].exec_state == "idle" and nb.cell_state["c3"].failed)
nb:apply_cell_event("c3", { kind = "status", state = "idle" })
assert(nb.cell_state["c3"].exec_state == "idle", "a released cell stays released")
nb.cell_state["c3"] = nil
print("F4b. a cell run again before its earlier run ended stays queued until its last run ok")

-- F4c. Stop and restart release the cells at once, and the stopped kernel's
-- state events still on their way (read by the backend before it got the
-- request) do not take a released cell back to busy. A run sent after the
-- request is the new kernel's and is applied; once the backend answered,
-- every event is.
local real_nb_client, real_notify4 = J._nb_client, vim.notify
local kcalls = {}
J._nb_client = function()
  return { call = function(_, method, params, cb) kcalls[#kcalls + 1] = { method = method, cb = cb } end }
end
vim.notify = function() end
for _, what in ipairs({ "restart_kernel", "stop_kernel" }) do
  kcalls = {}
  nb.cell_state["c2"], nb.cell_state["c3"] = nil, nil
  nb:mark_queued("c2"); nb:mark_queued("c3")
  run_events("c2", 30, { no_idle = true })
  J[what](buf)
  assert(#kcalls == 1 and kcalls[1].method == what, what .. " is sent: " .. vim.inspect(kcalls))
  assert(nb.cell_state["c2"].exec_state == "idle" and nb.cell_state["c2"].failed, what .. " finishes the running cell")
  assert(nb.cell_state["c3"].exec_state == "idle", what .. " releases the waiting cell")
  -- the stopped kernel had just started c3
  nb:apply_cell_event("c3", { kind = "status", state = "busy" })
  nb:apply_cell_event("c3", { kind = "execute_input", execution_count = 31 })
  assert(nb.cell_state["c3"].exec_state == "idle",
    what .. ": a stopped kernel's late execute_input must not take a released cell back to busy")
  nb:apply_cell_event("c3", { kind = "stream", name = "stdout", text = "late\n" })
  assert(#nb.cells[3].outputs == 1, what .. ": its outputs still apply, as the backend's model has them")
  nb:apply_cell_event("c2", { kind = "status", state = "idle" })
  assert(nb.cell_state["c2"].exec_state == "idle" and nb.cell_state["c2"].failed, what .. ": the released running cell stays failed")
  -- a run sent while the backend restarts goes to the new kernel
  nb:mark_queued("c2")
  nb:apply_cell_event("c2", { kind = "status", state = "busy" })
  assert(nb.cell_state["c2"].exec_state == "busy", what .. ": a run sent after the request is applied")
  kcalls[1].cb(nil, {})
  assert(nb.retiring == nil, what .. ": the answer ends the wait")
  nb:apply_cell_event("c3", { kind = "status", state = "busy" })
  assert(nb.cell_state["c3"].exec_state == "busy", what .. ": after the answer every event applies")
  nb:release_pending()
end
-- an answer that is an error ends the wait too
kcalls = {}
J.stop_kernel(buf)
kcalls[1].cb("no session")
assert(nb.retiring == nil, "a failed stop ends the wait")
J._nb_client, vim.notify = real_nb_client, real_notify4
nb.cell_state["c2"], nb.cell_state["c3"] = nil, nil
nb.cells[3].outputs = {}
print("F4c. stop and restart release at once, and the stopped kernel's late events stay out ok")

-- F4d. Clearing outputs while cells run: the running cell keeps its
-- stopwatch and the cells still waiting keep [*]; a done cell's badge goes.
local real_nb_client5 = J._nb_client
J._nb_client = function() return { call = function() end } end
-- the later cases read cell 2's output lines and the cells as they are now:
-- both are put back afterwards
local keep_out = {}
for i, c in ipairs(nb.cells) do
  keep_out[i] = { outputs = c.outputs, ec = c.execution_count, meta = vim.deepcopy(c.metadata) }
end
nb:mark_queued("c2"); nb:mark_queued("c3")
run_events("c2", 40, { no_idle = true })
local started2 = nb.cell_state["c2"].started_ns
J.clear_outputs(buf)
assert(nb.cell_state["c2"] and nb.cell_state["c2"].exec_state == "busy" and nb.cell_state["c2"].started_ns == started2,
  "a clear keeps the running cell running with its stopwatch: " .. vim.inspect(nb.cell_state["c2"]))
assert(nb.cell_state["c3"] and nb.cell_state["c3"].exec_state == "queued" and badge_of("c3", 3):find("[*]", 1, true),
  "a clear keeps a waiting cell queued: " .. vim.inspect(nb.cell_state["c3"]))
nb:apply_cell_event("c2", { kind = "status", state = "idle" })
assert(nb.cell_state["c2"].duration_ns and nb.cell_state["c2"].exec_state == "idle", "the cleared running cell still finishes with its time")
assert(nb.cells[2].execution_count == nil, "the clear dropped the count")
nb:apply_cell_event("c2", { kind = "execute_reply", status = "ok", execution_count = 40 })
assert(nb.cells[2].execution_count == 40 and badge_of("c2", 2):find("[40] ✓", 1, true),
  "the run's reply gives the cleared cell its count, as JupyterLab: " .. badge_of("c2", 2))
nb:apply_cell_event("c2", { kind = "execute_reply", status = "ok", execution_count = 41 })
assert(nb.cells[2].execution_count == 40, "a cell that has a count keeps it")
vim.api.nvim_win_set_cursor(win, { CellMode.ranges(buf)[3].start + 1, 0 })
J.clear_cell_output(buf)
assert(nb.cell_state["c3"] and nb.cell_state["c3"].exec_state == "queued", "a cell clear keeps the cell's queued mark")
run_events("c3", 41)
J.clear_cell_output(buf)
assert(nb.cell_state["c3"] == nil, "a clear drops a finished cell's badge, as before")
J._nb_client = real_nb_client5
nb.cell_state["c2"] = nil
for i, c in ipairs(nb.cells) do
  c.outputs, c.execution_count = snapshot.cells[i].outputs or {}, snapshot.cells[i].execution_count
end
J._populate_buffer(nb)
vim.bo[buf].modified = false
for i, c in ipairs(nb.cells) do
  c.outputs, c.execution_count, c.metadata = keep_out[i].outputs, keep_out[i].ec, keep_out[i].meta
end
print("F4d. a clear keeps the runs that are still on ok")

-- F5. Run all queues EVERY code cell at once, before the first one has even
-- been submitted, then feeds them to the kernel in order; a failed
-- submission stops the run and releases the cells that never made it.
local calls = {}
local fake = { call = function(_, method, params, cb) calls[#calls + 1] = { method = method, params = params, cb = cb } end }
local real_client, real_notify = J._nb_client, vim.notify
local notes = {}
J._nb_client = function() return fake end
vim.notify = function(msg) notes[#notes + 1] = msg end
-- B48-1: marking the cells queued is one refresh for the whole run, not one
-- per cell, and a failure is one more
local real_refresh, refreshes = Render.refresh, 0
Render.refresh = function(...) refreshes = refreshes + 1; return real_refresh(...) end
J.run_all(buf)
assert(refreshes == 1, "B48-1: run_all refreshes once when it marks its cells queued, got " .. refreshes)
assert(nb.cell_state["c2"].exec_state == "queued" and nb.cell_state["c3"].exec_state == "queued",
  "run_all must queue every code cell up front")
assert(not nb.cell_state["c1"], "run_all must not queue a markdown cell")
assert(#calls == 1 and calls[1].method == "update_cell_source" and calls[1].params.cell_id == "c2",
  "cells go to the kernel one at a time, first one first: " .. vim.inspect(calls))
calls[1].cb(nil)
assert(#calls == 2 and calls[2].method == "execute" and calls[2].params.cell_id == "c2", "execute follows the source push")
calls[2].cb("kernel not started")
assert(refreshes == 2, "B48-1: a failed run refreshes once more, got " .. refreshes)
assert(#calls == 2, "a failed submission must stop the run: c3 must not be submitted")
assert(nb.cell_state["c2"].exec_state == "idle" and nb.cell_state["c3"].exec_state == "idle",
  "the failed cell and every cell after it are released")
assert(#notes == 1 and notes[1]:find("kernel not started", 1, true), "the failure is reported once: " .. vim.inspect(notes))
-- a run that is accepted keeps every cell queued until the kernel's execute_input
calls, notes, refreshes = {}, {}, 0
J.run_all(buf)
calls[1].cb(nil); calls[2].cb(nil)   -- c2 accepted (the backend answers on submission, not completion)
assert(#calls == 3 and calls[3].params.cell_id == "c3", "the next cell is submitted once the previous is accepted")
calls[3].cb(nil); calls[4].cb(nil)
assert(#calls == 4 and nb.cell_state["c2"].exec_state == "queued" and nb.cell_state["c3"].exec_state == "queued",
  "cells stay queued until the kernel's execute_input arrives")
assert(#notes == 0, "an accepted run reports nothing")
assert(refreshes == 1, "B48-1: an accepted run of two cells refreshed " .. refreshes .. " times, not once")
nb:release_pending()
-- run_below from cell 2 queues c2 and c3; run_above from cell 3 queues c2 only
calls, refreshes = {}, 0
vim.api.nvim_win_set_cursor(win, { CellMode.ranges(buf)[2].start + 1, 0 })
J.run_below(buf)
assert(refreshes == 1, "B48-1: run_below refreshes once, got " .. refreshes)
assert(#calls == 1 and calls[1].params.cell_id == "c2" and nb.cell_state["c3"].exec_state == "queued", "run_below queues the rest")
nb:release_pending()
calls, refreshes = {}, 0
vim.api.nvim_win_set_cursor(win, { CellMode.ranges(buf)[3].start + 1, 0 })
J.run_above(buf)
assert(refreshes == 1, "B48-1: run_above refreshes once, got " .. refreshes)
assert(#calls == 1 and calls[1].params.cell_id == "c2" and nb.cell_state["c2"].exec_state == "queued"
  and nb.cell_state["c3"].exec_state == "idle", "run_above queues only the cells above")
nb:release_pending()
-- a run over a cell that is running counts it: the running cell stays
-- running, and its run ends with the new one still waiting
calls = {}
nb:mark_queued("c2"); run_events("c2", 50, { no_idle = true })
J.run_all(buf)
assert(nb.cell_state["c2"].exec_state == "busy", "run_all leaves the running cell running")
nb:apply_cell_event("c2", { kind = "status", state = "idle" })
assert(nb.cell_state["c2"].exec_state == "queued",
  "the running cell's run ends while run_all's run of it waits: queued, not done")
nb:release_pending()
Render.refresh = real_refresh
J._nb_client, vim.notify = real_client, real_notify
print("F5. run all/below/above queue up front, stop + release on failure ok")

-- F6. A backend that exits takes its executions with it: the cells of the
-- runs it took are released (the queued ones drop the waiting badge, the
-- running one finishes as failed with its stopwatch stopped), and nothing
-- else is touched. Backend and notebooks are stubs here; the real backend
-- is killed in tests/screen/cells/queued_screen.sh.
local RPC = require("jupynvim.rpc")
local Image = require("jupynvim.notebook.image")
local real_spawn, real_attach, real_attach_remote = RPC.spawn, Image.attach, Image.attach_remote
local real_cfg = { core_path = J.config.core_path, auto_install = J.config.auto_install }
local real_all, real_clients_local, real_client_field = Notebook.all, J.clients["local"], J.client
J.config.core_path, J.config.auto_install = "jupynvim-core", false
local spawned = {}
RPC.spawn = function(opts)
  local c = { job = 100 + #spawned, pid = 100 + #spawned, opts = opts, calls = {},
    on = function() end, stop = function() end,
    call = function(self, method, params, cb) self.calls[#self.calls + 1] = { method = method, params = params, cb = cb } end }
  spawned[#spawned + 1] = c
  return c
end
Image.attach, Image.attach_remote = function() end, function() end
local function fresh_backend()
  J.client, J.clients["local"] = nil, nil
  return J._ensure_client()
end
-- a second notebook, to prove one backend's exit leaves the others alone
local buf2 = vim.api.nvim_create_buf(true, false)
local nb2 = Notebook.create(buf2, TMPD .. "/t2.ipynb", "sess2", { cells = {
  { id = "e1", cell_type = "code", source = "1+1", outputs = {} } } })
J._populate_buffer(nb2)
-- run a notebook through a given backend: the run goes where _nb_client says
local function run_through(client, fn, arg)
  local keep = J._nb_client
  J._nb_client = function() return client end
  fn(arg)
  J._nb_client = keep
end
-- feed the backend's answers: every call accepted, as it answers on submission
local function accept_all(client)
  local n = 1
  while client.calls[n] do
    local call = client.calls[n]; client.calls[n] = { done = true, method = call.method, params = call.params }
    if call.cb then call.cb(nil) end
    n = n + 1
  end
end
local old_notify = vim.notify
local exit_notes = {}
vim.notify = function(msg) exit_notes[#exit_notes + 1] = msg end

nb.cell_state["c2"], nb.cell_state["c3"] = nil, nil   -- F4 left c2 failed
local be1 = fresh_backend()
assert(be1 == spawned[1] and J.client == be1 and J.clients["local"] == be1, "the stub backend is the local one")
J.run_all(buf)                               -- local notebook: goes to be1
accept_all(be1)
nb:apply_cell_event("c2", { kind = "execute_input", execution_count = 9 })   -- c2 runs, c3 waits
assert(nb.cell_state["c2"].exec_state == "busy" and nb.cell_state["c3"].exec_state == "queued")
local other = { calls = {}, call = function(self, method, params, cb) self.calls[#self.calls + 1] = { method = method, cb = cb } end }
run_through(other, J.run_all, buf2)          -- the second notebook went through another backend
accept_all(other)
assert(nb2.cell_state["e1"].exec_state == "queued")
-- B48-2: the exit walks the open notebooks once and refreshes only the changed one
local walks, refreshed = 0, {}
Notebook.all = function() walks = walks + 1; return real_all() end
Render.refresh = function(n, ...) refreshed[n] = (refreshed[n] or 0) + 1; return real_refresh(n, ...) end
-- Each pairs() over the open notebooks is a walk, however many times the table
-- was asked for: one table handed from one loop to the next is still two walks.
local real_pairs, open_table, iterated = pairs, real_all(), 0
_G.pairs = function(t)
  if t == open_table then iterated = iterated + 1 end
  return real_pairs(t)
end
local exited_ok, exited_err = pcall(be1.opts.on_exit, 137)
_G.pairs = real_pairs
assert(exited_ok, exited_err)
Notebook.all, Render.refresh = real_all, real_refresh
local st2 = nb.cell_state["c2"]
assert(st2.exec_state == "idle" and st2.failed, "the running cell finishes as failed when its backend exits")
assert(st2.duration_ns and st2.duration_ns > 0, "its stopwatch stops at the exit")
local stopped = st2.duration_ns
vim.wait(30)
assert(st2.duration_ns == stopped, "the stopped time does not move on")
assert(nb.cell_state["c3"].exec_state == "idle", "the cell waiting behind it is released")
assert(not nb.cell_state["c3"].failed, "a released waiting cell keeps its old badge, it is not marked failed")
assert(nb2.cell_state["e1"].exec_state == "queued", "a notebook that ran through another backend is untouched")
assert(walks == 1 and iterated == 1, ("B48-2: a backend exit walks the open notebooks once: asked for them %d times, walked them %d times"):format(walks, iterated))
assert(refreshed[nb] == 1 and refreshed[nb2] == nil and next(refreshed, next(refreshed)) == nil,
  "B48-2: only the notebook whose cells changed is refreshed: " .. vim.inspect(refreshed))
assert(not nb.exec_clients[be1], "the exited backend is forgotten")
assert(nb2.exec_clients[other], "the other notebook still names the backend it ran through")
assert(J.clients["local"] == nil and J.client == nil, "the exited backend is unregistered")
vim.wait(100, function() return #exit_notes > 0 end)
assert(#exit_notes == 1 and exit_notes[1]:find("exited", 1, true), "the exit is still announced: " .. vim.inspect(exit_notes))
nb2:release_pending(); nb2.exec_clients = nil
print("F6. a backend exit releases the cells of the runs it took, only those ok")

-- F6b. :JupynvimUseJob stops the backend and spawns the next at once; the old
-- one's exit lands after the new one is registered. It must still release
-- the cells it took, and must not take the new one out of routing nor touch
-- a run the new one took.
exit_notes = {}
local old = fresh_backend()
nb.cell_state["c2"], nb.cell_state["c3"] = nil, nil
J.run_all(buf)
accept_all(old)
nb:apply_cell_event("c2", { kind = "execute_input", execution_count = 10 })
J.client, J.clients["local"] = nil, nil      -- UseJob: the old one is stopped and dropped
local new = J._ensure_client()
assert(new ~= old and J.client == new and J.clients["local"] == new)
run_through(new, J.run_all, buf2)            -- the second notebook runs on the new backend
accept_all(new)
assert(nb2.cell_state["e1"].exec_state == "queued")
old.opts.on_exit(143)                        -- the old backend's exit arrives
assert(nb.cell_state["c2"].exec_state == "idle" and nb.cell_state["c2"].failed,
  "the old backend's exit still releases the run it took")
assert(nb.cell_state["c3"].exec_state == "idle", "and the cell waiting behind it")
assert(J.client == new and J.clients["local"] == new, "the new backend stays in routing")
assert(nb2.cell_state["e1"].exec_state == "queued" and nb2.exec_clients[new],
  "a run the new backend took is not released by the old one's exit")
-- and its own exit releases it
new.opts.on_exit(1)
assert(nb2.cell_state["e1"].exec_state == "idle", "the new backend's exit releases its run")
vim.wait(100, function() return #exit_notes > 1 end)
print("F6b. the old backend's late exit (UseJob order) releases only its own runs ok")

-- F6c. Running one cell queues it the same way, names the backend that took
-- it, and a refusal releases it and is reported once.
exit_notes = {}
local cell_be = { calls = {}, call = function(self, method, params, cb) self.calls[#self.calls + 1] = { method = method, params = params, cb = cb } end }
nb.cell_state["c3"] = nil
vim.api.nvim_win_set_cursor(win, { CellMode.ranges(buf)[3].start + 1, 0 })
local before_refresh = 0
Render.refresh = function(...) before_refresh = before_refresh + 1; return real_refresh(...) end
run_through(cell_be, J.run_cell, buf)
cell_be.calls[1].cb(nil)                                      -- the source is taken
assert(cell_be.calls[2] and cell_be.calls[2].method == "execute" and cell_be.calls[2].params.cell_id == "c3")
assert(nb.cell_state["c3"].exec_state == "queued", "run_cell queues the cell before the kernel answers")
assert(before_refresh == 1, "run_cell refreshes once to show the queued cell, got " .. before_refresh)
cell_be.calls[2].cb("kernel not started")
assert(nb.cell_state["c3"].exec_state == "idle", "a refused run releases the cell")
assert(before_refresh == 2, "and refreshes once more, got " .. before_refresh)
assert(#exit_notes == 1 and exit_notes[1]:find("kernel not started", 1, true), "the refusal is reported once: " .. vim.inspect(exit_notes))
cell_be.calls = {}
run_through(cell_be, J.run_cell, buf)
cell_be.calls[1].cb(nil); cell_be.calls[2].cb(nil)           -- taken
assert(nb.cell_state["c3"].exec_state == "queued")
J._release_client_cells(cell_be)                              -- the backend that took the run exits
assert(nb.cell_state["c3"].exec_state == "idle", "run_cell's backend exit releases the cell")
Render.refresh = real_refresh
print("F6c. run_cell queues the cell, a refusal or the backend's exit releases it ok")

-- F6d. A kernel that dies by itself (its backend lives): the backend's
-- kernel_event of kind "exited" releases the notebook's runs, says so once,
-- and lets the next start through. Only the notebook's own backend counts.
exit_notes = {}
local kbe = fresh_backend()
nb.cell_state["c2"], nb.cell_state["c3"] = nil, nil
nb.kernel_started = true
J.run_all(buf)
accept_all(kbe)
nb:apply_cell_event("c2", { kind = "execute_input", execution_count = 60 })
J._handle_kernel_event({ session_id = "sess", event = { kind = "exited" } }, other)
assert(nb.cell_state["c2"].exec_state == "busy", "another backend's word about this session is not taken")
J._handle_kernel_event({ session_id = "sess", event = { kind = "global", raw = "x" } }, kbe)
assert(nb.cell_state["c2"].exec_state == "busy" and nb.kernel_started, "a global kernel_event changes nothing")
J._handle_kernel_event({ session_id = "sess", event = { kind = "exited" } }, kbe)
assert(nb.cell_state["c2"].exec_state == "idle" and nb.cell_state["c2"].failed and nb.cell_state["c2"].duration_ns,
  "the running cell finishes as failed with its time stopped when its kernel dies")
assert(nb.cell_state["c3"].exec_state == "idle", "the cell waiting behind it is released")
assert(nb.kernel_started == false, "the notebook has no kernel any more, so the next start goes through")
assert(#exit_notes == 1 and exit_notes[1]:find("kernel died", 1, true), "the death is said once: " .. vim.inspect(exit_notes))
print("F6d. a kernel that dies by itself releases the notebook's runs ok")

-- F6e. A run sent in the moments between :JupynvimUseJob and the old
-- backend's exit goes through the new backend; the old one's exit still
-- releases the run it took, rather than leave it running for good.
local o2 = fresh_backend()
nb.cell_state["c2"], nb.cell_state["c3"] = nil, nil
nb.exec_clients = nil
J.run_all(buf)
accept_all(o2)
nb:apply_cell_event("c2", { kind = "execute_input", execution_count = 70 })   -- c2 runs on the old backend
J.client, J.clients["local"] = nil, nil
local n2 = J._ensure_client()
vim.api.nvim_win_set_cursor(win, { CellMode.ranges(buf)[3].start + 1, 0 })
J.run_cell(buf)                                                                -- c3 goes through the new one
accept_all(n2)
assert(n2 ~= o2 and nb.exec_clients[n2] and nb.exec_clients[o2], "the notebook ran through both backends")
o2.opts.on_exit(137)
assert(nb.cell_state["c2"].exec_state == "idle" and nb.cell_state["c2"].failed,
  "the old backend's exit releases the run it took, though a later run went through the new one")
assert(not nb.exec_clients[o2] and nb.exec_clients[n2], "only the exited backend is forgotten")
n2.opts.on_exit(1)
assert(next(nb.exec_clients) == nil, "and the new one at its own exit")
print("F6e. a backend's exit releases its runs after a later run went elsewhere ok")

vim.notify = old_notify
RPC.spawn, Image.attach, Image.attach_remote = real_spawn, real_attach, real_attach_remote
J.config.core_path, J.config.auto_install = real_cfg.core_path, real_cfg.auto_install
J.client, J.clients["local"] = real_client_field, real_clients_local

-- F2. duration survives save + reopen: restored from jupyter-standard
--     timing metadata (metadata.execution stamps)
local ns2 = Notebook.saved_duration_ns({ execution = {
  ["iopub.execute_input"] = "2026-06-12T21:38:05.100Z",
  ["shell.execute_reply"] = "2026-06-12T21:38:05.400Z",
} })
assert(ns2 and math.abs(ns2 - 0.3e9) < 0.05e9,
  "saved duration parse wrong: " .. tostring(ns2))
local buf2 = vim.api.nvim_create_buf(true, false)
local nb2 = Notebook.create(buf2, TMPD .. "/t2.ipynb", "s2", { cells = {
  { id = "z1", cell_type = "code", source = "1", execution_count = 4,
    outputs = {},
    metadata = { execution = {
      ["iopub.execute_input"] = "2026-06-12T21:38:05.100Z",
      ["shell.execute_reply"] = "2026-06-12T21:38:06.600Z",
    } } },
} })
local zst = nb2.cell_state["z1"]
assert(zst and zst.duration_ns and zst.exec_state == "idle",
  "duration not restored from metadata on open")
local zs = ""
for _, c in ipairs(Render._exec_status_chunks(nb2.cells[1], zst)) do zs = zs .. c[1] end
assert(zs:find("✓ 1.5s", 1, true), "restored bar must show check + duration: " .. zs)
print("F2. saved timing restored on open ok")

-- G. outputs are REAL buffer lines: C-j enters them, motions/yank work
local CMr = CellMode.ranges(buf)
assert(CMr[2].out_sep, "cell2 must have an output region")
local sep_text = vim.api.nvim_buf_get_lines(buf, CMr[2].out_sep, CMr[2].out_sep + 1, false)[1]
assert(sep_text == Notebook.OUT_SEP, "OUT_SEP marker missing")
local first_out = vim.api.nvim_buf_get_lines(buf, CMr[2].out_sep + 1, CMr[2].out_sep + 2, false)[1]
assert(first_out == "  x", "output text not in buffer: " .. tostring(first_out))
-- sync_from_buffer must NOT absorb output lines into the source
nb:sync_from_buffer()
assert(nb.cells[2].source == "print(1)\nprint(2)", "outputs leaked into source: " .. nb.cells[2].source)
-- command mode: C-j is window navigation (no-op in a single window)
assert(CellMode.is_command(buf), "expected command mode")
J.enter_output(buf, "down")
assert(vim.api.nvim_get_current_buf() == buf, "command-mode C-j must stay put")
-- edit mode: C-j focuses the output region, C-k returns to the source
vim.api.nvim_win_set_cursor(win, { 4, 0 })
feed("<CR>")
J.enter_output(buf, "down")
local l = vim.api.nvim_win_get_cursor(win)[1]
assert(l - 1 > CMr[2].out_sep and l - 1 < CMr[2].out_stop, "C-j did not land in the output region: " .. l)
feed("yy")
assert(vim.fn.getreg('"'):find("x"), "yank in output region failed")
feed("j")  -- moves within the region
assert(vim.api.nvim_win_get_cursor(win)[1] == l + 1, "j inside output should move")
-- region-aware G/gg: inside the output they go to the OUTPUT's bounds,
-- not back to the source editor
feed("G")
assert(vim.api.nvim_win_get_cursor(win)[1] == CMr[2].out_stop,
  "G inside the output must land on the output's LAST line, got "
  .. vim.api.nvim_win_get_cursor(win)[1])
feed("gg")
assert(vim.api.nvim_win_get_cursor(win)[1] == CMr[2].out_sep + 2,
  "gg inside the output must land on the output's FIRST line, got "
  .. vim.api.nvim_win_get_cursor(win)[1])
J.enter_output(buf, "up")
assert(vim.api.nvim_win_get_cursor(win)[1] == 5, "C-k did not return to the source")
feed("G")
assert(vim.api.nvim_win_get_cursor(win)[1] == 5,
  "G back in the source must clamp to the SOURCE's last line")
feed("<Esc>")
-- kernel events rewrite the region in place
nb:apply_cell_event("c3", { kind = "execute_input", execution_count = 9 })
nb:apply_cell_event("c3", { kind = "stream", name = "stdout", text = "fresh\n" })
nb:apply_cell_event("c3", { kind = "status", state = "idle" })
J._queue_output_sync(buf, nb, "c3")
vim.wait(400)
local found = false
for _, bl in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
  if bl == "  fresh" then found = true end
end
assert(found, "output sync did not write the new region")
assert(vim.bo[buf].modifiable == false, "command mode lock lost after sync")
print("G. real output regions ok")

-- H. the gutter renders no matter which window/buffer is CURRENT: a
--    focused file explorer must not blank the notebook's numbers/borders
local scratch = vim.api.nvim_create_buf(false, true)
vim.cmd("vsplit")
vim.api.nvim_set_current_buf(scratch)
assert(vim.api.nvim_get_current_buf() ~= buf, "setup: scratch not current")
local g = CellMode._statuscol_for(buf, 4, 0)
assert(g:find("│", 1, true) and g:find("%d"),
  "gutter must render with another buffer current: [" .. g .. "]")
vim.cmd("close")
print("H. gutter independent of focused window ok")

-- I. selection bars live ONLY in the statuscolumn. Extmark rows must
--    never carry one (extmark bars wait on a re-render, so they lag j/k
--    and linger over gif/image rows), and the gutter bar must follow the
--    selection immediately, with no extmark re-render involved. The
--    selected cell's FRAME (bar + all four borders) is the bright one.
vim.api.nvim_win_set_cursor(win, { 1, 0 })       -- select md cell 1
CellMode.move_selection(buf, 1)                  -- -> cell 2
vim.wait(200)
local Rng = CellMode.ranges(buf)
for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, nb.border_ns, 0, -1, { details = true })) do
  for _, vl in ipairs(m[4].virt_lines or {}) do
    assert(vl[1][1] ~= "▌", "extmark rows must never carry the selection bar")
  end
end
assert(sc(Rng[2].start + 1):find("▌", 1, true), "gutter bar must be on the new selection")
assert(not sc(1):find("▌", 1, true), "gutter bar must leave the previous cell")
-- the SELECTED cell's whole frame is bright (JupynvimBorderSel): the
-- statuscolumn's left border and the extmark top/bottom/right borders. The
-- other cells keep the calm JupynvimBorder. On by default, no config.
assert(sc(Rng[2].start + 1):find("JupynvimBorderSel", 1, true),
  "selected cell's gutter border must be bright: " .. sc(Rng[2].start + 1))
assert(sc(Rng[3].start + 1):find("#JupynvimBorder#", 1, true)
  and not sc(Rng[3].start + 1):find("JupynvimBorderSel", 1, true),
  "unselected cell's gutter border must stay calm: " .. sc(Rng[3].start + 1))
Render.refresh_sync(nb, win, { no_image = true })
local function right_hl(ln)
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, nb.border_ns,
    { ln, 0 }, { ln, -1 }, { details = true })) do
    if m[4].virt_text_pos == "right_align" and m[4].virt_text then
      return m[4].virt_text[1][2]
    end
  end
end
assert(right_hl(Rng[2].start) == "JupynvimBorderSel",
  "selected cell's right border must be bright, got " .. tostring(right_hl(Rng[2].start)))
assert(right_hl(Rng[3].start) == "JupynvimBorder",
  "unselected cell's right border must stay calm, got " .. tostring(right_hl(Rng[3].start)))
print("I. statuscolumn-only selection bar ok")

-- J. a source ending in "\n" must NOT create a phantom trailing empty
--    line (it showed a stray gutter number above the next cell)
local pbuf = vim.api.nvim_create_buf(true, false)
local pnb = Notebook.create(pbuf, TMPD .. "/p.ipynb", "ps", { cells = {
  { id = "p1", cell_type = "code", source = "a = 1\nb = 2\n", outputs = {} },
} })
local plines = (pnb:to_lines())
assert(#plines == 2 and plines[2] == "b = 2",
  "trailing newline must not add a phantom empty line: " .. vim.inspect(plines))
print("J. no phantom trailing line ok")

-- K. output text is derived LIVE from Normal (never a stale captured color),
--    and lifted toward white on dark themes so a block of plain output doesn't
--    read as gray next to syntax-highlighted code.
Render.setup_highlights()
local ot = vim.api.nvim_get_hl(0, { name = "JupynvimOutputText" })
local nm = vim.api.nvim_get_hl(0, { name = "Normal" })
local function ch(x, s) return math.floor(x / s) % 256 end
if vim.o.background ~= "light" and type(nm.fg) == "number" then
  assert(type(ot.fg) == "number" and ot.fg ~= nm.fg,
    "output should be brightened above Normal on dark themes")
  assert(ch(ot.fg, 65536) >= ch(nm.fg, 65536)
    and ch(ot.fg, 256) >= ch(nm.fg, 256)
    and ch(ot.fg, 1) >= ch(nm.fg, 1),
    "each channel must be lifted toward white, not darkened/captured")
else
  assert(ot.link == "Normal" or ot.fg == nm.fg, "output must track Normal on light themes")
end
-- explicit override wins
require("jupynvim").config.output_color = "#abcdef"
Render.setup_highlights()
assert(vim.api.nvim_get_hl(0, { name = "JupynvimOutputText" }).fg == tonumber("abcdef", 16),
  "output_color config must override")
require("jupynvim").config.output_color = nil
Render.setup_highlights()
print("K. output text derives from Normal (brightened on dark) ok")

-- L. an INACTIVE cell keeps its last cursor line highlighted (orange) even
--    after Esc and after moving to another cell, so you can see where you left
--    off in each cell (VSCode-style anchor).
local lbuf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_set_current_buf(lbuf)
local lnb = Notebook.create(lbuf, TMPD .. "/l.ipynb", "ls", { cells = {
  { id = "x1", cell_type = "code", source = "a = 1\nb = 2\nc = 3", outputs = {} },
  { id = "x2", cell_type = "code", source = "d = 4\ne = 5", outputs = {} },
} })
J._populate_buffer(lnb)
CellMode.attach(lbuf, J)
local lwin = vim.api.nvim_get_current_win()
local function lsc(n) return CellMode._statuscol_for(lbuf, n, 0) end
-- enter cell 1, put the cursor on its 2nd line (buffer line 2), leave
vim.api.nvim_win_set_cursor(lwin, { 1, 0 })
feed("<CR>")           -- edit cell 1
vim.api.nvim_win_set_cursor(lwin, { 2, 0 })
feed("<Esc>")          -- back to command mode, cell 1 still selected
-- now select cell 2, so cell 1 is INACTIVE
local LR = CellMode.ranges(lbuf)
vim.api.nvim_win_set_cursor(lwin, { LR[2].start + 1, 0 })
assert(CellMode.selected_idx(lbuf) == 2, "setup: cell 2 should be selected")
-- cell 1 (inactive) must still highlight its remembered line (buffer line 2)
assert(lsc(2):find("CursorLineNr", 1, true),
  "inactive cell must keep its last cursor line highlighted: " .. lsc(2))
assert(not lsc(1):find("CursorLineNr", 1, true),
  "inactive cell's other lines stay plain: " .. lsc(1))
-- and inactive cells use ABSOLUTE numbers (not relative)
assert(lsc(1):find("  1", 1, true) and lsc(2):find("  2", 1, true),
  "inactive cell numbers must be absolute")
print("L. inactive cell remembers highlighted line ok")

-- M. cell frames track the window WIDTH across layout changes (explorer /
--    terminal open+close). The frame is a full-width string; it must
--    equal the window width after open AND after close, with no leftover.
local mbuf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_set_current_buf(mbuf)
local mnb = Notebook.create(mbuf, TMPD .. "/m.ipynb", "ms", { cells = {
  { id = "m1", cell_type = "code", source = "x = 1", execution_count = 1, outputs = {} },
} })
J._populate_buffer(mnb)
CellMode.attach(mbuf, J)
Render.refresh(mnb, vim.api.nvim_get_current_win())
vim.wait(120)
local function frame_w()
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(mbuf, mnb.border_ns, 0, -1, { details = true })) do
    for _, vl in ipairs(m[4].virt_lines or {}) do
      local s = ""
      for _, c in ipairs(vl) do s = s .. c[1] end
      if s:find("#1", 1, true) then return vim.fn.strwidth(s) end
    end
  end
end
local function nb_w() return vim.api.nvim_win_get_width(vim.fn.bufwinid(mbuf)) end
assert(frame_w() == nb_w(), "initial frame must match window width: " .. tostring(frame_w()) .. " vs " .. nb_w())
-- open a left split (explorer-like): notebook narrows; rely on autocmds
local mscratch = vim.api.nvim_create_buf(false, true)
vim.cmd("topleft 30vsplit")
vim.api.nvim_set_current_buf(mscratch)
vim.wait(200)
assert(frame_w() == nb_w(), "after split-open, frame must match the narrowed window: "
  .. tostring(frame_w()) .. " vs " .. nb_w())
-- close it: notebook widens; frame must follow
vim.cmd("close")
vim.wait(200)
assert(frame_w() == nb_w(), "after split-close, frame must match the widened window: "
  .. tostring(frame_w()) .. " vs " .. nb_w())
print("M. frames track window width across open/close ok")

-- N. treesitter scoping self-heals after an external region reset. Something
-- (an LSP attaching, the kernel starting, nvim-treesitter re-init on FileType)
-- resets the parser's included_regions to the whole buffer; the re-sync must
-- restore the code-cell scoping instead of no-opping on a stale cache (that
-- was the "leader-nB too fast renders plain" bug).
if pcall(vim.treesitter.get_string_parser, "x=1", "python") then
  local tbuf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(tbuf)
  local tnb = Notebook.create(tbuf, TMPD .. "/ts_heal_spec.ipynb", "ts", { cells = {
    { id = "m1", cell_type = "markdown", source = "# Heading\ntext" },
    { id = "c1", cell_type = "code", source = "import numpy as np\nx = np.arange(5)", execution_count = 1, outputs = {} },
    { id = "c2", cell_type = "code", source = "print(x)", outputs = {} },
  } })
  J._populate_buffer(tnb)
  vim.bo[tbuf].filetype = "python"
  local function rcount()
    local ok, p = pcall(vim.treesitter.get_parser, tbuf, "python")
    if not ok or not p then return -1 end
    return #p:included_regions()
  end
  J._sync_treesitter_ranges(tnb)
  assert(rcount() == 2, "expected 2 code-cell regions after sync, got " .. rcount())
  -- external reset (what an LSP attach / kernel start does)
  vim.treesitter.get_parser(tbuf, "python"):set_included_regions({})
  J._sync_treesitter_ranges(tnb)
  assert(rcount() == 2, "treesitter scoping did not self-heal after reset, got " .. rcount())
  print("N. treesitter scoping self-heals after external reset ok")
else
  print("N. (skipped: no python treesitter parser in this env)")
end

-- O. the execution timer rides INLINE in the bottom border, not on a separate
--    line below the box.
do
  local bc = { tl = "╭", tr = "╮", bl = "╰", br = "╯", h = "─", v = "│" }
  local cell = { cell_type = "code", execution_count = 4 }
  local st = { duration_ns = 50000000 }
  local chunks = Render._footer_chunks(120, CellMode.GUTTER, bc, "Python", cell, st)
  local s = ""
  for _, c in ipairs(chunks) do s = s .. c[1] end
  assert(s:find("╰", 1, true) and s:find("╯", 1, true), "footer must have box corners")
  assert(s:find("%[4%]"), "footer must embed the exec badge [4]: " .. s)
  assert(s:find("Python", 1, true), "footer must keep the language label")
  assert(vim.fn.strwidth(s) == 120, "footer must fill the full width, got " .. vim.fn.strwidth(s))
  print("O. exec timer rides inline in the bottom border ok")
end

-- P. frame corners sit at the fixed GUTTER column (aligned with the source │
--    edge), NOT at getwininfo().textoff (which reports a stale value right
--    after a layout change and shifted the header/footer left).
do
  local pbuf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(pbuf)
  local pnb = Notebook.create(pbuf, TMPD .. "/p.ipynb", "ps", { cells = {
    { id = "p1", cell_type = "code", source = "x = 1", execution_count = 1, outputs = {} },
  } })
  J._populate_buffer(pnb)
  CellMode.attach(pbuf, J)
  Render.refresh(pnb, vim.api.nvim_get_current_win())
  vim.wait(120)
  local hdr
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(pbuf, pnb.border_ns, 0, -1, { details = true })) do
    for _, vl in ipairs(m[4].virt_lines or {}) do
      local s = ""
      for _, c in ipairs(vl) do s = s .. c[1] end
      if s:find("#1", 1, true) and s:find("╭", 1, true) then hdr = s end
    end
  end
  assert(hdr, "header virt_line not found")
  local lead = hdr:match("^( *)╭")
  assert(lead and #lead == CellMode.GUTTER - 2,
    "header ╭ must sit at GUTTER (" .. (CellMode.GUTTER - 2) .. " leading spaces), got " .. tostring(lead and #lead))
  print("P. frame corners align to the fixed GUTTER ok")
end

-- R. cursorline follows the mode: OFF in command mode (the hidden cursor must
--    not paint a line and steal the per-cell orange anchor), ON in edit mode
--    (active-line highlight). Regression for the cursorline-steals-the-orange
--    bug: with the user's cursorline on, Neovim lit the parked cursor's first
--    line so a visited cell's orange jumped from its remembered line to "1".
do
  local rbuf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(rbuf)
  local rwin = vim.api.nvim_get_current_win()
  vim.wo[rwin].cursorline = true  -- the user's setting
  local rnb = Notebook.create(rbuf, TMPD .. "/r.ipynb", "rs", { cells = {
    { id = "r1", cell_type = "code", source = "x=1\ny=2\nz=3", outputs = {} },
  } })
  J._populate_buffer(rnb)
  CellMode.attach(rbuf, J)  -- attaches in command mode -> cursorline off
  assert(CellMode.is_command(rbuf), "starts in command mode")
  assert(vim.wo[rwin].cursorline == false,
    "command mode must force cursorline OFF, got " .. tostring(vim.wo[rwin].cursorline))
  CellMode.enter_edit(rbuf)
  assert(vim.wo[rwin].cursorline == true,
    "edit mode must turn cursorline ON, got " .. tostring(vim.wo[rwin].cursorline))
  CellMode.enter_command(rbuf)
  assert(vim.wo[rwin].cursorline == false,
    "back to command must force cursorline OFF, got " .. tostring(vim.wo[rwin].cursorline))
  print("R. cursorline follows mode (off in command, on in edit) ok")
end

-- Q. cursor-position persistence: per-cell remembered lines + the active
--    position round-trip through the sidecar, so reopening lands where you left
--    off. Cell ids aren't stable across reopen (they're regenerated, not written
--    to disk), so this keys by cell index validated by a first-line fingerprint.
do
  vim.env.JUPYNVIM_CURSOR_STORE = TMPD .. "/cursor_store.json"
  local qbuf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(qbuf, TMPD .. "/jup_persist_spec.ipynb")
  vim.api.nvim_set_current_buf(qbuf)
  local qnb = Notebook.create(qbuf, vim.api.nvim_buf_get_name(qbuf), "qs", { cells = {
    { id = "q1", cell_type = "markdown", source = "# Q" },
    { id = "q2", cell_type = "code", source = "a=1\nb=2\nc=3", outputs = {} },
    { id = "q3", cell_type = "code", source = "x=9\ny=8", outputs = {} },
  } })
  J._populate_buffer(qnb)
  CellMode.attach(qbuf, J)
  local qwin = vim.api.nvim_get_current_win()
  local QR = CellMode.ranges(qbuf)
  local want = QR[2].start + 3  -- cell 2, 3rd source line (c=3)
  CellMode.set_position(qbuf, 2, want, 0)
  vim.api.nvim_win_set_cursor(qwin, { want, 0 })
  J._persist_cursor_positions(qnb, qbuf)
  -- lose the live state, then restore it from the sidecar
  CellMode.set_position(qbuf, 2, QR[2].start + 1, 0)
  vim.api.nvim_win_set_cursor(qwin, { 1, 0 })
  J._restore_cursor_positions(qnb, qbuf, qwin)
  assert(CellMode.get_positions(qbuf)[2] and CellMode.get_positions(qbuf)[2][1] == want,
    "cell 2 remembered line restored: want " .. want .. " got " ..
    tostring(CellMode.get_positions(qbuf)[2] and CellMode.get_positions(qbuf)[2][1]))
  assert(vim.api.nvim_win_get_cursor(qwin)[1] == want, "active cursor restored to last position")
  -- fingerprint guard: a cell whose first source line changed must NOT be
  -- restored (don't drop a stale position into a now-different cell).
  vim.bo[qbuf].modifiable = true
  vim.api.nvim_buf_set_lines(qbuf, QR[2].start, QR[2].start + 1, false, { "DIFFERENT=0" })
  vim.bo[qbuf].modifiable = false
  CellMode.set_position(qbuf, 2, QR[2].start + 1, 0)
  J._restore_cursor_positions(qnb, qbuf, qwin)
  assert(CellMode.get_positions(qbuf)[2][1] == QR[2].start + 1,
    "fingerprint mismatch must skip restore, leaving the position untouched")
  os.remove(vim.env.JUPYNVIM_CURSOR_STORE)
  print("Q. cursor persistence round-trips + fingerprint guard ok")
end

print("ALL CELL-UI CHECKS PASSED")
vim.cmd("qa!")
