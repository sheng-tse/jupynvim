-- Backend restart recovery when the backend cannot come back: the crash-loop
-- guard, a backend that does not start, :JupynvimDisconnect and the calls made
-- or in flight then, a restore the backend refuses, :JupynvimRecover (also one
-- that fails again, and a run made in its turn), and :w written from the
-- editor's copy (a remote notebook's as a local recovery copy with a name no
-- other notebook shares).
--
-- The first half of the guard specs (G1 to G23); the second half is
-- tests/spec/restart/restart_guard2_spec.lua, and tests/lib/restart/restart_guard.lua holds what both use.
--
--   G1  three crashes inside a minute: the third is not restarted, one warning
--       names :JupynvimRecover and the log, calls fail at once and start
--       nothing, :w writes the file from the editor's copy, :JupynvimRecover
--       restores the notebook and :w agrees with the editor's writer
--   G1b the line the guard notifies, by the room of the message area and the
--       widths of the windows that show the notebook, and its log path
--   G1c a guard trip while an earlier message waits for Enter keeps it
--   G2  crashes older than the window are forgotten
--   G3  a backend that does not start is tried once and then blocked
--   G4  a remote alias: restored through its own client, then blocked, :w
--       writes a local recovery copy and leaves the remote file alone,
--       :JupynvimRecover brings it back and :w writes the real file
--   G5  :JupynvimDisconnect: the notebook is blocked, nothing is restarted,
--       its calls, a call in flight and the kernel picker name
--       :JupynvimConnect and start nothing
--   G5b a call in flight when the connection is closed fails with the
--       disconnected text
--   G6  a restore the backend refuses blocks that notebook only
--   G7  wiping a blocked notebook starts no backend
--   G7b clearing outputs on a blocked notebook shows its line, with no rebuild
--       hint; a backend that does not know the method gets the hint
--   G7c a clear the backend refuses keeps the backend's words, at WARN: a
--       session it lost, a method it does not know (the rebuild hint, for
--       that error only); a disconnected remote notebook's clear shows the
--       editor's own line, as it is
--   G8  :JupynvimRecover with nothing to recover, with only a stub left, and
--       :JupynvimReset after a guard trip
--   G9  :w while the restore is slow writes the file after 5 s, and the late
--       restore still completes (placeholder ids included)
--   G10 a write that fails says so and keeps the buffer modified
--   G11 :w in the turn of a crash that trips the guard still saves
--   G12 a notebook reached through a symbolic link stays a link
--   G13 the backend is lost during :w and its restore is slow: the write
--       waits and saves again through the restored session
--   G14 a :JupynvimRecover that fails again keeps the same stub, :w still
--       writes the model, and a later recover restores through that stub
--   G15 a run made in the same turn as :JupynvimRecover runs on the restored
--       session
--   G16 recovery copy names: no two notebooks share one, "." and ".." are
--       never a name (aliases that differ only in case included), and two
--       blocked notebooks keep two copies
--   G17 a remote alias whose connection is gone: the texts name
--       :JupynvimConnect, a successful connect lifts the stub, and
--       :JupynvimRecover then restores the notebook
--   G18 a notice that cannot be drawn does not stop the recovery
--   G19 :w from the editor's copy keeps the file's own form for every value
--       that did not change (the same bytes a backend that never crashed
--       writes)
--   G20 the same over a notebook whose cells have no ids (nbformat 4.0 to
--       4.4): the cells pair with the file's and :w writes
--   G21 the same after cells were deleted, added and moved: each cell keeps
--       the place it had in the file, so the cells nobody touched keep the
--       file's form
--   G22 the same after a cell's type was changed: the id names the cell
--       whatever its type is now, so it keeps the file's form of what it kept
--   G23 a notebook whose cells repeat an id: the open gives every cell an id
--       of its own, so it opens, a cell moved and saved live keeps its own
--       outputs, and :w from the editor's copy writes what the live backend
--       writes
--
-- Requires a built backend (JUPYNVIM_TEST_CORE overrides its path) and a
-- python with ipykernel. JNV_RESTART_CASES (space-separated first words of
-- case names, for example "G33 G35") runs only those cases. JNV_RESTART_FROM
-- and JNV_RESTART_BEFORE (first words of case names) run one part of the
-- spec: the cases from the first one named FROM up to, not including, the
-- first one after it named BEFORE; JNV_RESTART_LIST=1 prints the cases it
-- would run and runs none (H.part() in tests/lib/restart/restart_helpers.lua;
-- tests/run_all.sh runs this spec in the parts tests/lib/restart/
-- restart_parts.sh names). With a part, JNV_RESTART_CASES picks among that
-- part's cases. Exits 0 when every check passes. Every process it starts is
-- stopped by its own pid; the kernels an old backend leaves behind are
-- stopped by pid and start time.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path

local G = require("lib.restart.restart_guard")
local H, J, NB, CM, Ipynb, dir, chk, info, need, case = G.H, G.J, G.NB, G.CM, G.Ipynb, G.dir, G.chk, G.info, G.need, G.case
local WARN, ERROR, INFO, notes, counter, CORE_CFG = G.WARN, G.ERROR, G.INFO, G.notes, G.counter, G.CORE_CFG
local CORE, idx_of, alive, level_since, bad_since = G.CORE, G.idx_of, G.alive, G.level_since, G.bad_since
local all_since, T, done, blocked, notice_of, winbar = G.all_since, G.T, G.done, G.blocked, G.notice_of, G.winbar
local ex, reset_world, open_nb, open_fake = G.ex, G.reset_world, G.open_nb, G.open_fake
local expected_copy, wait_kernel, kernels_of = G.expected_copy, G.wait_kernel, G.kernels_of
local strike_client, strike, ms_since, set_source = G.strike_client, G.strike, G.ms_since, G.set_source
local out_text, decode_file, file_cell, src_of, ftext = G.out_text, G.decode_file, G.file_cell, G.src_of, G.ftext
local model_bytes, first_diff, without_ssh = G.model_bytes, G.first_diff, G.without_ssh
local warns_settled, errors_settled, with_fake_ssh, finish = G.warns_settled, G.errors_settled, G.with_fake_ssh, G.finish

-- ── G1: three crashes in a minute ───────────────────────────────────────────
case("G1 guard", function()
  reset_world()
  -- the message area is 68 cells wide (G1b covers the other widths)
  vim.o.columns, vim.o.cmdheight = 80, 1
  local o = open_nb("g1")
  local nb = o.nb
  need("G1 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  need("G1 c1 runs", H.run(J, o.buf, idx_of(nb, "c1"), 20000))
  need("G1 probe runs", H.run(J, o.buf, idx_of(nb, "probe"), 20000))
  chk("G1 probe printed True", out_text(nb:get_cell("probe")) == "True\n", out_text(nb:get_cell("probe")))

  -- two crashes the editor survives
  for i = 1, 2 do
    -- a restored notice from the crash before is still up when the next kill
    -- is sent, so the wait is for a new session, not for the notice alone
    local sid0 = nb.session_id
    local rec = strike()
    need("G1 crash " .. i .. " is recovered",
      H.wait(20000, function() return nb.session_id ~= sid0 and done(nb) end), notice_of(nb))
    H.stop_orphans(rec.kernels)
  end

  -- the third is not restarted
  local dead = J.client
  local log = dead.info and dead.info.log
  local n0 = #notes
  local spawns = counter.n
  strike()
  need("G1 the third crash blocks the notebook", H.wait(8000, function() return blocked(nb) end), notice_of(nb))
  H.wait(1500)
  -- the path as the user reads it: the home directory is ~
  local shown = (type(log) == "string" and log ~= "") and vim.fn.fnamemodify(log, ":~") or ""
  chk("G1 the backend named its log file", shown ~= "", vim.inspect(dead.info))
  local where = shown ~= "" and ("; log: " .. shown) or ""
  local want = T("guard", 3, 60, where)
  chk("G1 the notice is the guard text", want ~= "" and notice_of(nb) == want, notice_of(nb))
  chk("G1 the notice says 3 times in 60 s", notice_of(nb):find("3 times in 60 s", 1, true) ~= nil, notice_of(nb))
  chk("G1 the notice names :JupynvimRecover", notice_of(nb):find(":JupynvimRecover", 1, true) ~= nil, notice_of(nb))
  local at_log = notice_of(nb):find("; log: " .. shown, 1, true)
  local at_hint = notice_of(nb):find(":JupynvimRecover", 1, true)
  chk("G1 the notice names the log path, before the hint (a cut at the end keeps the path)",
    shown ~= "" and at_log ~= nil and at_hint ~= nil and at_log < at_hint, notice_of(nb))
  chk("G1 the winbar shows the notice",
    winbar(o.win) == require("jupynvim.notebook.notice").winbar(want), winbar(o.win))
  chk("G1 the notice starts at the third cell of the winbar",
    winbar(o.win) == "%#JupynvimRestartNotice#  " .. want:gsub("%%", "%%%%") .. "%<%*", winbar(o.win))
  local warns = level_since(n0, WARN)
  -- this run is 80 columns wide: the message area has room for neither the
  -- line with the log nor the one without, so the whole line is notified
  -- (the sizes in between are G1b's)
  chk("G1 exactly one warning, the guard line with the log path",
    #warns == 1 and warns[1] == want, table.concat(warns, " | "))
  chk("G1 no error since the crash", #level_since(n0, ERROR) == 0, bad_since(n0))
  chk("G1 a stub stands in for the backend", J.client ~= nil and J.client.blocked ~= nil, tostring(J.client))
  chk("G1 no backend was started after the third exit", counter.n == spawns, ("%d -> %d"):format(spawns, counter.n))

  -- a run fails at once with the hint and starts nothing
  local n1 = #notes
  vim.api.nvim_set_current_win(o.win)
  local r = CM.ranges(o.buf)[idx_of(nb, "probe")]
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
  J.run_cell(o.buf)
  local run_warns = warns_settled(n1)
  chk("G1 a run gives exactly one WARN, the blocked line that names :JupynvimRecover, and no ERROR",
    #run_warns == 1 and run_warns[1] == T("blocked_call") and run_warns[1]:find(":JupynvimRecover", 1, true) ~= nil
      and #level_since(n1, ERROR) == 0,
    table.concat(run_warns, " | ") .. " / " .. bad_since(n1))
  chk("G1 a run starts no backend", counter.n == spawns, ("%d -> %d"):format(spawns, counter.n))

  -- the buffer still edits, and :w writes the file from the editor's copy
  set_source(nb, "c2", "y = 2  # while blocked")
  J._sync_model(nb)
  chk("G1 an edit lands in c2", nb:get_cell("c2").source == "y = 2  # while blocked", nb:get_cell("c2").source)
  chk("G1 the buffer is modified", vim.bo[o.buf].modified)
  local n2 = #notes
  vim.cmd("write")
  local doc, raw = decode_file(o.path)
  chk("G1 the file has the edit", doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # while blocked",
    tostring(doc and src_of(file_cell(doc, "c2"))) .. " / " .. all_since(n2))
  chk("G1 the buffer is not modified after :w", not vim.bo[o.buf].modified)
  chk("G1 the file keeps probe's output", doc ~= nil and ftext(file_cell(doc, "probe")) == "True\n",
    tostring(doc and ftext(file_cell(doc, "probe"))))
  local expect = model_bytes(nb)
  chk("G1 the file is what the editor's writer makes of the notebook", expect ~= nil and raw == expect,
    first_diff(raw, expect))
  chk("G1 :w says nothing at warning level or above", bad_since(n2) == "", bad_since(n2))
  local model_write = raw

  -- :JupynvimRecover restores it, and a backend save gives the same bytes
  chk("G1 :JupynvimRecover exists", vim.fn.exists(":JupynvimRecover") == 2)
  local old_sid = nb.session_id
  ex("JupynvimRecover")
  need("G1 :JupynvimRecover restores the notebook", H.wait(20000, function() return done(nb) end),
    notice_of(nb) .. " / " .. all_since(n2))
  chk("G1 the notice has the kernel", notice_of(nb) == T("restored_kernel"), notice_of(nb))
  chk("G1 a new backend runs", J.client ~= nil and J.client.blocked == nil and J.client.pid ~= dead.pid
    and alive(J.client.pid), tostring(J.client and J.client.pid))
  chk("G1 exactly one backend was started", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
  chk("G1 the notebook uses it", nb.client == J.client)
  -- a reference kept to the dead backend (and the session id it knew) reaches the restored session
  local serr, snap = dead:call_sync("snapshot", { session_id = old_sid }, 5000)
  chk("G1 a stale reference to the dead backend reaches the restored session",
    serr == nil and type(snap) == "table" and snap.id == nb.session_id, tostring(serr))
  chk("G1 the crash history was cleared", #(J._crash_log["local"] or {}) == 0, vim.inspect(J._crash_log))
  chk("G1 the guard is lifted", not (J._blocked and J._blocked["local"]), vim.inspect(J._blocked))
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  local raw2 = H.read(o.path)
  chk("G1 a save through the backend gives the same bytes", raw2 == model_write, first_diff(raw2, model_write))
  chk("G1 the kernel works again", H.run(J, o.buf, idx_of(nb, "probe"), 20000)
    and out_text(nb:get_cell("probe")) == "False\n", out_text(nb:get_cell("probe")))
  reset_world()
end)


-- ── G1b: what the guard notifies, by the room the message area and the windows have ──
-- The winbar always holds the whole guard line. The notify is the line with
-- the log path when it fits the message area (so `:messages` hold the path).
-- Else the line without it, when that fits and every window that shows the
-- notebook is wide enough to show the whole path on its winbar (the path's
-- end column and one more, for the cut marker). Else the whole line again: a
-- hit-enter prompt then shows the path.
case("G1b guard notify and log path", function()
  local cols0, ch0, home0 = vim.o.columns, vim.o.cmdheight, vim.env.HOME
  local sw = vim.api.nvim_strwidth

  -- the choice, with the room, the cells the path needs and the windows given
  local f = J._guard_notify_text
  local full, short = ("F"):rep(120), ("S"):rep(80)
  chk("G1b room for the full line: the full line, whatever the windows",
    f(full, short, 100, { 100 }, 120) == full and f(full, short, 100, { 10 }, 120) == full and
    f(full, short, 100, {}, 120) == full)
  chk("G1b one cell short of it, every window wide enough for the path: the short line",
    f(full, short, 100, { 100, 150 }, 119) == short)
  chk("G1b one window one cell too narrow for the path: the full line",
    f(full, short, 100, { 150, 99 }, 119) == full and f(full, short, 100, { 99 }, 119) == full)
  chk("G1b no window shows the notebook: the full line", f(full, short, 100, {}, 119) == full)
  chk("G1b room for the short line only, windows wide enough: the short line",
    f(full, short, 100, { 100 }, 80) == short)
  chk("G1b room for neither: the full line", f(full, short, 100, { 200 }, 79) == full)
  chk("G1b no room at all: the full line", f(full, short, 100, { 200 }, 0) == full)
  chk("G1b wide characters count by their cells",
    f(("\u{4e2d}"):rep(40), short, 1, { 200 }, 80) == ("\u{4e2d}"):rep(40) and
    f(("\u{4e2d}"):rep(41), short, 1, { 200 }, 80) == short)

  -- the cells are counted without a window: an 80 column window with the
  -- notebook's wrap options (showbreak adds a cell on each row a long
  -- string wraps to) changes nothing
  local real = T("guard", 3, 60, "; log: ~/Library/Caches/jupynvim/core.log")
  local real_short = T("guard", 3, 60, "")
  vim.o.columns = 200
  vim.cmd("botright vnew")
  vim.cmd("vertical resize 80")
  vim.cmd([[setlocal wrap linebreak breakindent breakindentopt=min:2 showbreak=\ ]])
  local skew = vim.fn.strdisplaywidth(real)
  chk("G1b the line just fits the message area given, counted in cells, from a narrow wrapped window",
    real ~= "" and skew > sw(real) and f(real, real_short, 1, { 200 }, sw(real)) == real,
    ("strwidth %d, strdisplaywidth here %d"):format(sw(real), skew))
  vim.cmd("close")

  -- the pointer to the log
  vim.env.HOME = "/fake/home/u"
  local under = "/fake/home/u/Library/Caches/jupynvim/core.log"
  chk("G1b a local log under the home directory is shown with ~",
    J._guard_where("local", under) == "; log: ~/Library/Caches/jupynvim/core.log", J._guard_where("local", under))
  chk("G1b a local log elsewhere is shown whole",
    J._guard_where("local", "/var/x/core.log") == "; log: /var/x/core.log")
  chk("G1b a remote log is the alias and the path, never made relative to the local home",
    J._guard_where("psc", under) == "; log: psc:" .. under, J._guard_where("psc", under))
  chk("G1b no log, no pointer", J._guard_where("local", nil) == "" and J._guard_where("local", "") == "" and
    J._guard_where("psc", nil) == "")
  vim.env.HOME = home0

  -- the guard line's path: what follows it can never be taken for part of it
  -- by a terminal's word selection (Ghostty, kitty and WezTerm all stop at a
  -- closing parenthesis; none of them stops at a period, and WezTerm not at
  -- a semicolon either)
  local probe = T("guard", 3, 60, "; log: ~/x/core.log")
  chk("G1b the log path is followed by a closing parenthesis",
    probe:find("; log: ~/x/core.log)", 1, true) ~= nil, probe)

  -- the line, the line without the path, and the cells a window needs to show
  -- the whole path on its winbar: the two blanks before the text, the path's
  -- end column, and one more (this spec's own copy of the rule)
  local INDENT = 2
  local function widths(shown)
    local fl = T("guard", 1, 60, "; log: " .. shown)
    local sl = T("guard", 1, 60, "")
    local at = fl:find(shown, 1, true)
    return fl, sl, sw(fl), sw(sl), at and (INDENT + sw(fl:sub(1, at + #shown - 1)) + 1) or 0
  end
  -- v:echospace is 12 cells less than the columns here (the ruler and the
  -- pending command); a 'cmdheight' of 0 adds no line above the last one
  local function room_of(cols, ch)
    ch = ch or 1
    vim.o.columns, vim.o.cmdheight = cols, ch
    return vim.v.echospace + math.max(ch - 1, 0) * cols
  end
  -- The guard trips (one crash). `arrange(o, fl, sl, wf, ws, need, shown)`
  -- sets the screen up after the notebook opened and before the crash, and
  -- returns what the trip's checks print; `pre`, when given, runs before the
  -- notebook opens (before its backend starts).
  local function trip(name, arrange, pre)
    reset_world()
    J._crash_limit = 1
    vim.o.columns, vim.o.cmdheight = 200, 1
    if pre then pre() end
    local o = open_nb(name)
    need(name .. " the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    local log = J.client.info and J.client.info.log
    need(name .. " the backend named its log file", type(log) == "string" and log ~= "", vim.inspect(J.client.info))
    local shown = vim.fn.fnamemodify(log, ":~")
    local fl, sl, wf, ws, need_w = widths(shown)
    need(name .. " the path's end is found in the guard line", need_w > 0, fl)
    local detail = arrange(o, fl, sl, wf, ws, need_w, shown) or ""
    local n0 = #notes
    strike()
    need(name .. " the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end), notice_of(o.nb))
    H.wait(300)
    chk(name .. " the notice is the whole guard line", notice_of(o.nb) == fl, notice_of(o.nb))
    return level_since(n0, WARN), fl, sl, detail, shown
  end
  local function one_full(warns, fl, shown)
    return #warns == 1 and warns[1] == fl and warns[1]:find(shown, 1, true) ~= nil
  end
  local function one_short(warns, sl)
    return #warns == 1 and warns[1] == sl and not warns[1]:find("log:", 1, true)
  end
  -- the notebook's window `w` columns wide, an empty window to its right
  local function split_to(o, w)
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("rightbelow vnew")
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("vertical resize " .. w)
    return vim.api.nvim_win_get_width(o.win)
  end

  -- room for the whole line
  local warns, fl, sl, detail, shown = trip("g17a", function(o, fl, sl, wf)
    vim.o.columns = 400
    return ("line %d, room %d"):format(wf, room_of(400))
  end)
  chk("G1b room for the whole line: it is notified, with the path", one_full(warns, fl, shown),
    detail .. ": " .. table.concat(warns, " | "))

  -- the whole line between v:echospace and the columns, one window as wide as
  -- the screen: the window shows the path, the message area has room for the
  -- short line only
  warns, fl, sl, detail, shown = trip("g17e", function(o, fl, sl, wf, ws, need_w)
    local cols = wf + 6
    vim.o.columns = cols
    chk("g17e the whole line is wider than v:echospace and narrower than the columns, the window shows the path",
      room_of(cols) < wf and wf <= cols and ws <= room_of(cols) and vim.api.nvim_win_get_width(o.win) >= need_w,
      ("line %d, short %d, room %d, columns %d, window %d, path needs %d"):format(
        wf, ws, room_of(cols), cols, vim.api.nvim_win_get_width(o.win), need_w))
  end)
  chk("G1b the message area (not the columns) is too narrow for the whole line: the short line",
    one_short(warns, sl), table.concat(warns, " | "))

  -- one window as wide as the screen, with room for the short line only and
  -- too narrow for the path
  warns, fl, sl, detail, shown = trip("g17b", function(o, fl, sl, wf, ws, need_w)
    local cols = ws + 12 + 2
    vim.o.columns = cols
    chk("g17b room for the short line only, the window too narrow for the path",
      ws <= room_of(cols) and room_of(cols) < wf and cols < need_w,
      ("short %d, room %d, line %d, columns %d, path needs %d"):format(ws, room_of(cols), wf, cols, need_w))
  end)
  chk("G1b a window too narrow for the path: the whole line is notified, with the path",
    one_full(warns, fl, shown), table.concat(warns, " | "))

  -- the notebook's window beside another, one cell too narrow for the path
  warns, fl, sl, detail, shown = trip("g17f", function(o, fl, sl, wf, ws, need_w)
    vim.o.columns = wf + 6
    local w = split_to(o, need_w - 1)
    chk("g17f the notebook's window is one cell too narrow for the path, the message area has room for the short line",
      w == need_w - 1 and ws <= room_of(wf + 6) and room_of(wf + 6) < wf, ("window %d, path needs %d"):format(w, need_w))
  end)
  chk("G1b a split one cell too narrow for the path: the whole line is notified, with the path",
    one_full(warns, fl, shown), table.concat(warns, " | "))

  -- just wide enough
  warns, fl, sl, detail, shown = trip("g17g", function(o, fl, sl, wf, ws, need_w)
    vim.o.columns = wf + 6
    local w = split_to(o, need_w)
    chk("g17g the notebook's window is just wide enough for the path", w == need_w,
      ("window %d, path needs %d"):format(w, need_w))
  end)
  chk("G1b a split just wide enough for the path: the short line", one_short(warns, sl),
    table.concat(warns, " | "))

  -- two notebooks of the backend side by side (the editor closes a second
  -- window on one notebook), one window wide enough for the path and one not;
  -- the guard blocks both
  local o2
  warns, fl, sl, detail, shown = trip("g17h", function(o, fl, sl, wf, ws, need_w)
    vim.o.columns = wf + 6
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("rightbelow vnew")
    o2 = open_nb("g17h2")
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("vertical resize " .. need_w)
    H.wait(300)
    local a, b = vim.api.nvim_win_get_width(o.win), vim.api.nvim_win_get_width(o2.win)
    chk("g17h two notebooks of the backend in two windows, one wide enough for the path and one not",
      o2.nb.client == J.client and vim.api.nvim_win_get_buf(o2.win) == o2.buf and
      #vim.fn.win_findbuf(o.buf) == 1 and #vim.fn.win_findbuf(o2.buf) == 1 and a >= need_w and b < need_w,
      ("%d and %d, path needs %d"):format(a, b, need_w))
  end)
  chk("g17h the guard blocks the second notebook too", o2 ~= nil and blocked(o2.nb) and notice_of(o2.nb) == fl,
    o2 and notice_of(o2.nb))
  chk("G1b one of two notebook windows too narrow for the path: the whole line is notified, with the path",
    one_full(warns, fl, shown), table.concat(warns, " | "))

  -- the notebook is in no window
  warns, fl, sl, detail, shown = trip("g17i", function(o, fl, sl, wf, ws, need_w)
    vim.o.columns = wf + 6
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("enew")
    chk("g17i no window shows the notebook", #vim.fn.win_findbuf(o.buf) == 0 and vim.api.nvim_buf_is_loaded(o.buf))
  end)
  chk("G1b a notebook in no window: the whole line is notified, with the path",
    one_full(warns, fl, shown), table.concat(warns, " | "))

  -- room for neither: a hit-enter prompt cannot be avoided, so the whole line
  warns, fl, sl, detail, shown = trip("g17c", function() vim.o.columns = 40 end)
  chk("G1b room for neither: the whole line is notified, with the path", one_full(warns, fl, shown),
    table.concat(warns, " | "))

  -- a taller command line has room for more: the lines above the last one
  warns, fl, sl, detail, shown = trip("g17d", function(o, fl, sl, wf, ws)
    local cols = ws + 12 + 2
    local ch = 1 + math.ceil((wf - (cols - 12)) / cols)
    local room = room_of(cols, ch)
    chk("g17d only the lines above the last one make room", ch >= 2 and room >= wf and cols - 12 < wf,
      ("%d lines, room %d, line %d"):format(ch, room, wf))
  end)
  chk("G1b with a taller command line the whole line fits: it is notified, with the path",
    one_full(warns, fl, shown), table.concat(warns, " | "))

  -- the same, with one window wide enough for the path: only the extra line
  -- of a 'cmdheight' of 2 makes room for the whole line (v:echospace alone is
  -- narrower than it, and the short line would fit)
  warns, fl, sl, detail, shown = trip("g17j", function(o, fl, sl, wf, ws, need_w)
    local cols = wf - 6
    local room = room_of(cols, 2)
    chk("g17j the extra line gives room for the whole line, v:echospace alone does not, the window shows the path",
      room >= wf and vim.v.echospace < wf and ws <= vim.v.echospace and vim.api.nvim_win_get_width(o.win) >= need_w,
      ("room %d, echospace %d, line %d, short %d, window %d, path needs %d"):format(
        room, vim.v.echospace, wf, ws, vim.api.nvim_win_get_width(o.win), need_w))
  end)
  chk("G1b a 'cmdheight' of 2 with a window wide enough: the whole line is notified, with the path",
    one_full(warns, fl, shown), table.concat(warns, " | "))

  -- two notebooks of the backend, the first one's window too narrow for the
  -- path and the second one's wide enough (g17h has the other order)
  warns, fl, sl, detail, shown = trip("g17k", function(o, fl, sl, wf, ws, need_w)
    vim.o.columns = need_w + 21
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("rightbelow vnew")
    o2 = open_nb("g17k2")
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("vertical resize 20")
    H.wait(300)
    local a, b = vim.api.nvim_win_get_width(o.win), vim.api.nvim_win_get_width(o2.win)
    chk("g17k the first notebook's window is too narrow for the path, the second's wide enough, the short line fits",
      o2.nb.client == J.client and a < need_w and b >= need_w and ws <= room_of(need_w + 21),
      ("%d and %d, path needs %d, short %d, room %d"):format(a, b, need_w, ws, room_of(need_w + 21)))
  end)
  chk("g17k the guard blocks the second notebook too", o2 ~= nil and blocked(o2.nb) and notice_of(o2.nb) == fl,
    o2 and notice_of(o2.nb))
  chk("G1b the first of two notebook windows too narrow for the path: the whole line is notified, with the path",
    one_full(warns, fl, shown), table.concat(warns, " | "))

  -- a 'cmdheight' of 0 has no line above the last one: v:echospace is all the
  -- room, so the short line is chosen where the message area is too narrow
  -- for the whole one and the window shows the path
  warns, fl, sl, detail, shown = trip("g17l", function(o, fl, sl, wf, ws, need_w)
    local cols = wf + 6
    local room = room_of(cols, 0)
    chk("g17l v:echospace is narrower than the whole line and wider than the short one, the window shows the path",
      room < wf and ws <= room and vim.api.nvim_win_get_width(o.win) >= need_w,
      ("room %d, line %d, short %d, window %d, path needs %d"):format(
        room, wf, ws, vim.api.nvim_win_get_width(o.win), need_w))
  end)
  chk("G1b a 'cmdheight' of 0: the short line is notified, with no prompt for the whole one",
    one_short(warns, sl), table.concat(warns, " | "))

  -- the notebook is shown in another tab page only: its winbar is not on the
  -- screen the user looks at, so the path has to come with the message
  warns, fl, sl, detail, shown = trip("g17m", function(o, fl, sl, wf, ws, need_w)
    vim.o.columns = wf + 6
    local w = vim.api.nvim_win_get_width(o.win)
    vim.cmd("tabnew")
    chk("g17m the notebook's window is in another tab page, wide enough for the path, the short line fits",
      #vim.fn.win_findbuf(o.buf) == 1 and vim.fn.win_findbuf(o.buf)[1] == o.win and
      vim.api.nvim_win_get_tabpage(o.win) ~= vim.api.nvim_get_current_tabpage() and w >= need_w and
      ws <= room_of(wf + 6),
      ("window %d, path needs %d"):format(w, need_w))
  end)
  chk("G1b a notebook in another tab page only: the whole line is notified, with the path",
    one_full(warns, fl, shown), table.concat(warns, " | "))
  vim.cmd("silent! tabonly")

  -- the path holds wide characters (two cells, three bytes): the window that
  -- is just wide enough, counted in cells, shows it whole
  local wide_dir = dir .. "/" .. ("\u{65e5}\u{672c}\u{8a9e}"):rep(4)
  local log_dir0 = vim.env.JUPYNVIM_LOG_DIR
  warns, fl, sl, detail, shown = trip("g17n", function(o, fl, sl, wf, ws, need_w, shown)
    vim.o.columns = wf + 6
    local w = split_to(o, need_w)
    chk("g17n the log path holds wide characters, the window is just wide enough for it in cells",
      shown:find(wide_dir:sub(-9), 1, true) ~= nil and sw(shown) < #shown and w == need_w and
      ws <= room_of(wf + 6) and room_of(wf + 6) < wf,
      ("window %d, path needs %d, path %d cells and %d bytes: %s"):format(w, need_w, sw(shown), #shown, shown))
  end, function() vim.env.JUPYNVIM_LOG_DIR = wide_dir end)
  vim.env.JUPYNVIM_LOG_DIR = log_dir0
  chk("G1b a path with wide characters is counted in cells: the short line", one_short(warns, sl),
    table.concat(warns, " | "))

  vim.o.columns, vim.o.cmdheight = cols0, ch0
  reset_world()
end)

-- ── G1c: a guard trip while an earlier message waits for Enter ────────────
-- The winbar is drawn before the guard line is notified, but never by a
-- redraw while a message waits: the redraw would wipe it before it was read.
case("G1c a message waiting for Enter", function()
  local cols0, ch0 = vim.o.columns, vim.o.cmdheight
  reset_world()
  J._crash_limit = 1
  vim.o.columns, vim.o.cmdheight = 80, 1
  local o = open_nb("g1c")
  need("G1c the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  -- a two-line message scrolls the screen and waits for Enter
  vim.cmd([[echo "an earlier message\nthat waits for Enter"]])
  need("G1c the earlier message is waiting", vim.fn.state("s") == "s", vim.fn.state("s"))
  local n0 = #notes
  strike()
  need("G1c the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end), notice_of(o.nb))
  H.wait(300)
  chk("G1c the earlier message is still waiting (no redraw wiped it)", vim.fn.state("s") == "s", vim.fn.state("s"))
  chk("G1c the guard line was notified once", #level_since(n0, WARN) == 1, table.concat(level_since(n0, WARN), " | "))
  chk("G1c the winbar has the guard line", winbar(o.win):find("keeps crashing", 1, true) ~= nil, winbar(o.win))
  -- (a redraw does clear it: the check above is not vacuous)
  vim.cmd("redraw")
  chk("G1c a redraw clears the wait", vim.fn.state("s") == "", vim.fn.state("s"))
  reset_world()
  vim.o.columns, vim.o.cmdheight = cols0, ch0
end)

-- ── G2: old crashes are forgotten ───────────────────────────────────────────
case("G2 old crashes", function()
  reset_world()
  local o = open_nb("g2")
  need("G2 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local t = vim.uv.hrtime() / 1e6
  J._crash_log = { ["local"] = { t - 61000, t - 61000 } }
  local n0 = #notes
  strike()
  need("G2 the notebook is restored", H.wait(20000, function() return done(o.nb) end), notice_of(o.nb))
  chk("G2 no guard", not blocked(o.nb) and J.client ~= nil and J.client.blocked == nil)
  chk("G2 no warning or error", bad_since(n0) == "", bad_since(n0))
  chk("G2 only the new crash is on record", #(J._crash_log["local"] or {}) == 1, vim.inspect(J._crash_log))
  reset_world()
end)

-- ── G3: a backend that does not start ──────────────────────────────────────
case("G3 start failure", function()
  reset_world()
  local o = open_nb("g3")
  local nb = o.nb
  need("G3 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local n0 = #notes
  local spawns = counter.n
  J.config.core_path = "/usr/bin/false"
  strike()
  need("G3 the notebook is blocked", H.wait(15000, function() return blocked(nb) end), notice_of(nb))
  H.wait(2000)
  local want = T("respawn_failed", "code=1")
  chk("G3 the notice is respawn_failed and names code=1", want ~= "" and notice_of(nb) == want, notice_of(nb))
  chk("G3 one start was tried, and no second one", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
  local warns = level_since(n0, WARN)
  chk("G3 exactly one warning, the same text", #warns == 1 and warns[1] == want, table.concat(warns, " | "))
  chk("G3 no error", #level_since(n0, ERROR) == 0, bad_since(n0))
  chk("G3 a stub stands in for the backend", J.client ~= nil and J.client.blocked ~= nil)
  chk("G3 the crash is on record once", #(J._crash_log["local"] or {}) == 1, vim.inspect(J._crash_log))
  -- the stub answers a call that is not about a notebook (opening another
  -- one, the explorer, the language server) with the line a notebook's own
  -- calls fail with: it names no notebook
  local stub_want = "jupynvim: the backend is not running; :JupynvimRecover restarts it"
  chk("G3 the stub's line names no notebook",
    J.client ~= nil and J.client.blocked == stub_want and T("blocked_call") == stub_want,
    tostring(J.client and J.client.blocked) .. " / " .. T("blocked_call"))
  local other = dir .. "/g3b.ipynb"
  H.fixture(other)
  local n1 = #notes
  local other_buf = J.open(other)
  local warns = warns_settled(n1)
  local errs = level_since(n1, ERROR)
  chk("G3 opening another notebook says the backend is not running, as a line of the editor's own",
    other_buf == nil and #warns == 1 and warns[1] == stub_want and #errs == 0,
    tostring(other_buf) .. " / " .. table.concat(warns, " | ") .. " / " .. table.concat(errs, " | "))

  J.config.core_path = CORE_CFG
  ex("JupynvimRecover")
  need("G3 :JupynvimRecover restores the notebook", H.wait(20000, function() return done(nb) end), notice_of(nb))
  chk("G3 the notice has the kernel", notice_of(nb) == T("restored_kernel"), notice_of(nb))
  chk("G3 one more backend was started", counter.n == spawns + 2, ("%d -> %d"):format(spawns, counter.n))
  chk("G3 the new backend runs", J.client ~= nil and J.client.blocked == nil and alive(J.client.pid))
  reset_world()
end)

-- ── G4: a remote alias ──────────────────────────────────────────────────────
case("G4 remote alias", function()
  reset_world()
  local o = open_fake("g4")
  local nb = o.nb
  need("G4 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local c1 = J.clients.fake
  chk("G4 the notebook belongs to the fake backend", c1 ~= nil and nb.client == c1)
  local spawns = counter.n
  strike_client(c1)
  need("G4 the notebook is restored", H.wait(20000, function() return done(nb) end), notice_of(nb))
  local c2 = J.clients.fake
  chk("G4 restored through the alias's own client", c2 ~= nil and c2 ~= c1 and c2.blocked == nil and alive(c2.pid)
    and nb.client == c2)
  chk("G4 exactly one backend was started and none for the local alias",
    counter.n == spawns + 1 and J.clients["local"] == nil, ("%d -> %d"):format(spawns, counter.n))

  set_source(nb, "c2", "y = 2  # remote edit")
  J._sync_model(nb)
  chk("G4 the buffer is modified", vim.bo[o.buf].modified)
  local before = H.read(o.path)
  local n0 = #notes
  J.config.remote.fake.transport_cmd = { "/usr/bin/false" }
  strike_client(c2)
  need("G4 the notebook is blocked", H.wait(15000, function() return blocked(nb) end), notice_of(nb))
  H.wait(1000)
  local want_failed = T("respawn_failed_remote", "fake", "code=1", "fake")
  chk("G4 the notice is the remote respawn_failed: it names the reconnect first",
    want_failed ~= "" and notice_of(nb) == want_failed and want_failed:find(":JupynvimConnect fake", 1, true) ~= nil,
    notice_of(nb))
  chk("G4 the fake alias holds a stub", J.clients.fake ~= nil and J.clients.fake.blocked ~= nil)
  -- the stub answers the explorer, the language server and the rest, which
  -- are not about a notebook, with the same line a call on the notebook gets
  local stub_text = T("blocked_call_remote", "fake", "fake")
  chk("G4 the stub's line names the reconnect and no notebook",
    stub_text ~= "" and J.clients.fake ~= nil and J.clients.fake.blocked == stub_text and
    stub_text:find(":JupynvimConnect fake", 1, true) ~= nil and not stub_text:find("notebook", 1, true),
    tostring(J.clients.fake and J.clients.fake.blocked))
  local nb_text = T("blocked_call_remote", "fake", "fake")
  chk("G4 a call on the blocked notebook names the reconnect",
    nb_text ~= "" and J._nb_client(nb):call_sync("snapshot", { session_id = nb.session_id }, 2000) == nb_text,
    tostring(J._nb_client(nb):call_sync("snapshot", { session_id = nb.session_id }, 2000)))
  chk("G4 the local backend was not touched", J.clients["local"] == nil and
    not (J.client and J.client.blocked))

  local n1 = #notes
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  chk("G4 the remote file is unchanged", H.read(o.path) == before)
  local copy = expected_copy(nb.path)
  local want_bytes = model_bytes(nb)
  local got_copy = H.read(copy)
  chk("G4 the recovery copy is what the editor's writer makes", want_bytes ~= nil and got_copy == want_bytes,
    got_copy and first_diff(got_copy, want_bytes) or ("no file at " .. copy))
  -- the error is said on the loop's next turn, fitted to the message area (G40 of
  -- restart_guard2_spec has the exact lines), whole in the Lua log
  local errs = errors_settled(n1)
  chk("G4 one error that names the copy and the way back",
    #errs == 1 and errs[1] == J._fit_own(T("remote_copy", "fake", copy, "fake", "fake")) and
    errs[1]:find(":JupynvimRecover", 1, true) ~= nil, table.concat(errs, " | "))
  -- outputs copied from a shared machine are for this user only
  local cst = vim.uv.fs_stat(copy)
  local dst = vim.uv.fs_stat(vim.fs.dirname(copy))
  chk("G4 the recovery copy is readable by its owner only (0600)",
    cst ~= nil and cst.mode % 4096 == tonumber("600", 8), cst and ("%o"):format(cst.mode % 4096) or "no file")
  chk("G4 its folder is for its owner only (0700)",
    dst ~= nil and dst.mode % 4096 == tonumber("700", 8), dst and ("%o"):format(dst.mode % 4096) or "no folder")
  chk("G4 the buffer stays modified", vim.bo[o.buf].modified)
  chk("G4 the copy has the edit", got_copy ~= nil and got_copy:find("y = 2  # remote edit", 1, true) ~= nil)

  J.config.remote.fake.transport_cmd = { CORE }
  local n2 = #notes
  ex("JupynvimRecover")
  need("G4 :JupynvimRecover restores the notebook", H.wait(20000, function() return done(nb) end),
    notice_of(nb) .. " / " .. all_since(n2))
  chk("G4 the notebook is on a live client of the alias",
    J.clients.fake ~= nil and J.clients.fake.blocked == nil and nb.client == J.clients.fake and
    alive(J.clients.fake.pid))
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  local doc = decode_file(o.path)
  chk("G4 :w now writes the real file", doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # remote edit",
    tostring(doc and src_of(file_cell(doc, "c2"))) .. " / " .. all_since(n2))
  chk("G4 the buffer is not modified", not vim.bo[o.buf].modified)
  chk("G4 no error since the recover", #level_since(n2, ERROR) == 0, bad_since(n2))
  reset_world()
end)

-- ── G5: :JupynvimDisconnect ─────────────────────────────────────────────────
case("G5 disconnect", function()
  reset_world()
  local o = open_fake("g5")
  local nb = o.nb
  need("G5 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local n0 = #notes
  local spawns = counter.n
  local c1 = J.clients.fake
  without_ssh(function() J.disconnect("fake") end)
  need("G5 the notebook is blocked", H.wait(10000, function() return blocked(nb) end), notice_of(nb))
  H.wait(1200)
  chk("G5 the notice is the disconnected text", notice_of(nb) == T("disconnected", "fake", "fake"), notice_of(nb))
  chk("G5 no backend was started", counter.n == spawns, ("%d -> %d"):format(spawns, counter.n))
  chk("G5 no stub is left behind", J.clients.fake == nil, tostring(J.clients.fake))
  chk("G5 no warning or error", bad_since(n0) == "", bad_since(n0))
  chk("G5 no crash on record", #(J._crash_log["fake"] or {}) == 0, vim.inspect(J._crash_log))
  chk("G5 the old backend is gone", H.wait(5000, function() return c1.dead == true end))

  -- a run on the disconnected notebook says how to connect, and starts nothing
  local n2, s2 = #notes, counter.n
  vim.api.nvim_set_current_win(o.win)
  vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(nb, "probe")].start + 1, 0 })
  J.run_cell(o.buf)
  local run_warns = warns_settled(n2)
  chk("G5 a run gives exactly one WARN, the disconnected line that names :JupynvimConnect, and no ERROR",
    #run_warns == 1 and run_warns[1] == T("disconnected", "fake", "fake") and #level_since(n2, ERROR) == 0,
    table.concat(run_warns, " | ") .. " / " .. bad_since(n2))
  chk("G5 a run starts no backend", counter.n == s2 and J.clients.fake == nil, ("%d -> %d"):format(s2, counter.n))

  -- the kernel picker goes through the same gate: no backend, one warning, no
  -- picker (vim.ui.select is a recorder while the picker runs, and put back
  -- through pcall)
  local n3, s3 = #notes, counter.n
  local opened = false
  local orig_select = vim.ui.select
  vim.ui.select = function() opened = true end
  local pick_warns = {}
  local pok, perr = pcall(function()
    J.kernel_picker(o.buf)
    pick_warns = warns_settled(n3)
  end)
  vim.ui.select = orig_select
  chk("G5 the kernel picker ran", pok, tostring(perr))
  chk("G5 the kernel picker starts no backend", counter.n == s3 and J.clients.fake == nil,
    ("%d -> %d"):format(s3, counter.n))
  chk("G5 the kernel picker gives exactly one WARN, the disconnected line that names :JupynvimConnect, and no ERROR",
    #pick_warns == 1 and pick_warns[1] == T("disconnected", "fake", "fake") and #level_since(n3, ERROR) == 0,
    table.concat(pick_warns, " | ") .. " / " .. bad_since(n3))
  chk("G5 no picker opens", not opened)

  ex("JupynvimRecover")
  need("G5 :JupynvimRecover restores the notebook", H.wait(20000, function() return done(nb) end),
    notice_of(nb) .. " / " .. all_since(n0))
  chk("G5 the notice says restarted, not crashed", notice_of(nb) == T("restored_stop_kernel"), notice_of(nb))
  chk("G5 a backend of the alias runs again", J.clients.fake ~= nil and J.clients.fake ~= c1 and
    alive(J.clients.fake.pid) and nb.client == J.clients.fake)
  chk("G5 exactly one backend was started", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
  reset_world()
end)

-- ── G5b: a call in flight at a disconnect ──────────────────────────────────
case("G5b a call in flight at a disconnect", function()
  reset_world()
  local o = open_fake("g5b")
  local nb = o.nb
  need("G5b the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local n0 = #notes
  local spawns = counter.n
  local c1 = J.clients.fake
  kernels_of({ kernels = H.kernel_pids(c1.pid) })
  -- a stopped backend cannot answer, so the call stays in flight (stopped whole first: on Linux the thread a request
  -- wakes runs on until the kill's thread stops the others)
  need("G5b the backend is stopped", H.sigstop(c1.pid), "still running after 5 s")
  local got
  c1:call("snapshot", { session_id = nb.session_id }, function(err) got = err or false end)
  chk("G5b the call is in flight", got == nil)
  without_ssh(function() J.disconnect("fake") end)
  vim.uv.kill(c1.pid, "sigkill")
  need("G5b the notebook is blocked", H.wait(10000, function() return blocked(nb) end), notice_of(nb))
  H.wait(5000, function() return got ~= nil end)
  chk("G5b the call in flight fails with the disconnected text", got == T("disconnected", "fake", "fake"),
    tostring(got))
  chk("G5b the notice is the disconnected text", notice_of(nb) == T("disconnected", "fake", "fake"), notice_of(nb))
  chk("G5b no backend was started", counter.n == spawns, ("%d -> %d"):format(spawns, counter.n))
  chk("G5b no crash on record", #(J._crash_log["fake"] or {}) == 0, vim.inspect(J._crash_log))
  chk("G5b no warning or error", bad_since(n0) == "", bad_since(n0))
  ex("JupynvimRecover")
  chk("G5b :JupynvimRecover restores the notebook", H.wait(20000, function() return done(nb) end), notice_of(nb))
  reset_world()
end)

-- ── G6: a refused restore ───────────────────────────────────────────────────
case("G6 refused restore", function()
  reset_world()
  local o1 = open_nb("g6a")
  vim.cmd("vsplit | enew")
  local o2 = open_nb("g6b")
  local nb1, nb2 = o1.nb, o2.nb
  need("G6 both kernels start", wait_kernel(nb1) and wait_kernel(nb2),
    tostring(nb1.kernel_error) .. " / " .. tostring(nb2.kernel_error))
  local n0 = #notes
  local spawns = counter.n
  local armed = counter.n + 1
  local refused = 0
  local refusing = true
  counter.intercept = function(client, n)
    if n ~= armed then return end
    local real = client.call
    client.call = function(self, method, params, cb)
      if refusing and method == "restore_session" and params.path == nb1.path then
        refused = refused + 1
        vim.schedule(function() cb("refused by the spec", nil) end)
        return
      end
      return real(self, method, params, cb)
    end
  end
  strike()
  need("G6 the other notebook is restored", H.wait(20000, function() return done(nb2) end), notice_of(nb2))
  need("G6 the refused notebook is blocked", H.wait(5000, function() return blocked(nb1) end), notice_of(nb1))
  counter.intercept = nil
  chk("G6 the restore was refused once", refused == 1, tostring(refused))
  local want = T("restore_failed", "refused by the spec")
  chk("G6 the notice is restore_failed", want ~= "" and notice_of(nb1) == want, notice_of(nb1))
  local warns = level_since(n0, WARN)
  chk("G6 exactly one warning, the same text", #warns == 1 and warns[1] == want, table.concat(warns, " | "))
  chk("G6 no error", #level_since(n0, ERROR) == 0, bad_since(n0))
  chk("G6 the working notebook is attached", nb2.client == J.client and nb2.detached == nil)
  chk("G6 the backend is a real one, not a stub", J.client ~= nil and J.client.blocked == nil)

  -- a run on the blocked notebook fails at once and starts nothing
  local n1 = #notes
  vim.api.nvim_set_current_win(o1.win)
  local r = CM.ranges(o1.buf)[idx_of(nb1, "probe")]
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
  J.run_cell(o1.buf)
  local run_warns = warns_settled(n1)
  chk("G6 a run gives exactly one WARN, the blocked line that names :JupynvimRecover, and no ERROR",
    #run_warns == 1 and run_warns[1]:find(":JupynvimRecover", 1, true) ~= nil and #level_since(n1, ERROR) == 0,
    table.concat(run_warns, " | ") .. " / " .. bad_since(n1))
  chk("G6 a run starts no backend", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))

  set_source(nb1, "c2", "y = 2  # kept by the model write")
  J._sync_model(nb1)
  local n2 = #notes
  vim.cmd("write")
  local doc, raw = decode_file(o1.path)
  chk("G6 :w writes the blocked notebook from the editor's copy",
    doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # kept by the model write" and
    raw == model_bytes(nb1), first_diff(raw, model_bytes(nb1)) .. " / " .. all_since(n2))
  chk("G6 the buffer is not modified", not vim.bo[o1.buf].modified)

  refusing = false
  ex("JupynvimRecover")
  need("G6 :JupynvimRecover restores it", H.wait(20000, function() return done(nb1) end), notice_of(nb1))
  chk("G6 no backend was started for it", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
  chk("G6 it is on the live backend", nb1.client == J.client)
  chk("G6 the other notebook kept its notice", notice_of(nb2) == T("restored_kernel"), notice_of(nb2))
  vim.api.nvim_set_current_win(o1.win)
  chk("G6 the kernel of the restored notebook works (a new kernel, no variables)",
    H.run(J, o1.buf, idx_of(nb1, "probe"), 20000) and out_text(nb1:get_cell("probe")) == "False\n",
    out_text(nb1:get_cell("probe")))
  reset_world()
end)

-- ── G7: wiping a blocked notebook ──────────────────────────────────────────
case("G7 wipe a blocked notebook", function()
  reset_world()
  J._crash_limit = 1
  local o = open_nb("g7")
  need("G7 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  strike()
  need("G7 the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end), notice_of(o.nb))
  local spawns = counter.n
  local n0 = #notes
  vim.cmd("bwipeout! " .. o.buf)
  H.wait(500)
  chk("G7 the notebook is gone from the model", NB.get(o.buf) == nil and next(NB.all()) == nil)
  chk("G7 no backend was started", counter.n == spawns, ("%d -> %d"):format(spawns, counter.n))
  chk("G7 nothing was said", all_since(n0) == "", all_since(n0))
  reset_world()

  -- a notebook whose backend was disconnected
  local f = open_fake("g7b")
  need("G7 the fake kernel starts", wait_kernel(f.nb), tostring(f.nb.kernel_error))
  without_ssh(function() J.disconnect("fake") end)
  need("G7 the disconnected notebook is blocked", H.wait(10000, function() return blocked(f.nb) end),
    notice_of(f.nb))
  H.wait(800)
  local sp2 = counter.n
  local n1 = #notes
  vim.cmd("bwipeout! " .. f.buf)
  H.wait(500)
  chk("G7 the disconnected notebook is gone", NB.get(f.buf) == nil and next(NB.all()) == nil)
  chk("G7 wiping it starts no backend", counter.n == sp2, ("%d -> %d"):format(sp2, counter.n))
  chk("G7 nothing was said about it", all_since(n1) == "", all_since(n1))
  reset_world()
end)

-- ── G7b: clearing outputs on a blocked notebook ────────────────────────────
-- The rebuild hint is for a backend that does not know the method; a blocked
-- notebook's line (or any other error) is shown as it is.
case("G7b clear outputs on a blocked notebook", function()
  reset_world()
  J._crash_limit = 1
  local o = open_nb("g7c")
  need("G7b the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  strike()
  need("G7b the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end), notice_of(o.nb))
  vim.api.nvim_set_current_win(o.win)
  local function warns_after(n0)
    H.wait(10000, function() return #level_since(n0, WARN) >= 1 end)
    H.wait(300)
    return level_since(n0, WARN)
  end
  local n0 = #notes
  J.clear_outputs(o.buf)
  local warns = warns_after(n0)
  chk("G7b clear outputs: one warning, the blocked notebook's line",
    #warns == 1 and warns[1] == T("blocked_call"), table.concat(warns, " | "))
  chk("G7b clear outputs: no rebuild hint", not table.concat(warns, " "):find("rebuild", 1, true))
  local n1 = #notes
  vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
  J.clear_cell_output(o.buf)
  warns = warns_after(n1)
  chk("G7b clear cell output: one warning, the blocked notebook's line",
    #warns == 1 and warns[1] == T("blocked_call"), table.concat(warns, " | "))
  chk("G7b clear cell output: no rebuild hint", not table.concat(warns, " "):find("rebuild", 1, true))

  -- a backend that does not know the method still gets the hint (the client
  -- is replaced where clear_outputs asks for it: the notebook's own client,
  -- J._nb_client)
  local orig = J._nb_client
  J._nb_client = function()
    return { call = function(_, method, _, cb) cb("unknown method '" .. method .. "'") end }
  end
  local n2 = #notes
  local pok, perr = pcall(function()
    J.clear_outputs(o.buf)
    warns = warns_after(n2)
    chk("G7b an old backend: clear outputs gives the rebuild hint",
      #warns == 1 and warns[1]:find("clear_outputs yet; rebuild with `cargo build --release`", 1, true) ~= nil,
      table.concat(warns, " | "))
    local n3 = #notes
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
    J.clear_cell_output(o.buf)
    warns = warns_after(n3)
    chk("G7b an old backend: clear cell output gives the rebuild hint",
      #warns == 1 and warns[1]:find("clear_cell_output yet; rebuild with `cargo build --release`", 1, true) ~= nil,
      table.concat(warns, " | "))
  end)
  J._nb_client = orig
  chk("G7b the old-backend checks ran", pok, tostring(perr))
  reset_world()
end)

-- ── G7c: a clear the backend refuses ───────────────────────────────────────
-- The words are the backend's own behind the action's name, at WARN (a line of
-- the editor's own, such as a disconnected notebook's, as it is). The rebuild
-- hint is for a backend that does not know the method, and for no other error:
-- a user whose backend lost the session must not be told to build the plugin.
case("G7c a clear the backend refuses keeps its words", function()
  reset_world()
  local o = open_nb("g7c-live")
  need("G7c the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  vim.api.nvim_set_current_win(o.win)
  local function warns_after(n0)
    H.wait(10000, function() return #level_since(n0, WARN) >= 1 end)
    H.wait(300)
    return level_since(n0, WARN)
  end
  local real = J._nb_client
  local function with_client(answer, fn)
    J._nb_client = function() return { call = function(_, _, _, cb) cb(answer, nil) end } end
    local pok, perr = pcall(fn)
    J._nb_client = real
    return pok, perr
  end

  -- round 1: a session the backend lost
  local n0 = #notes
  local pok, perr = with_client("no such session", function() J.clear_outputs(o.buf) end)
  chk("G7c lost session: clear_outputs ran", pok, tostring(perr))
  local warns = warns_after(n0)
  chk("G7c lost session: one WARN with the backend's words behind the action's name, and no ERROR",
    #warns == 1 and warns[1] == "jupynvim: clear_outputs: no such session" and bad_since(n0) == warns[1],
    bad_since(n0))
  n0 = #notes
  vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
  pok, perr = with_client("no such session", function() J.clear_cell_output(o.buf) end)
  warns = warns_after(n0)
  chk("G7c lost session: clear_cell_output says the same", pok and #warns == 1 and
    warns[1] == "jupynvim: clear_cell_output: no such session" and bad_since(n0) == warns[1],
    tostring(perr) .. " / " .. bad_since(n0))

  -- round 2: a backend that does not know the method gets the hint, once
  n0 = #notes
  pok, perr = with_client("unknown method 'clear_outputs'", function() J.clear_outputs(o.buf) end)
  warns = warns_after(n0)
  chk("G7c unknown method: one WARN, the rebuild hint for clear_outputs", pok and #warns == 1 and
    warns[1] == "jupynvim: backend doesn't support clear_outputs yet; rebuild with `cargo build --release`" and
    bad_since(n0) == warns[1], tostring(perr) .. " / " .. bad_since(n0))
  reset_world()

  -- round 3: the row's own shape, the backend of a remote notebook that was
  -- disconnected: the editor's own line, as it is, at WARN, and no hint
  local f = open_fake("g7c-fake")
  need("G7c the fake kernel starts", wait_kernel(f.nb), tostring(f.nb.kernel_error))
  vim.api.nvim_set_current_win(f.win)
  without_ssh(function() J.disconnect("fake") end)
  need("G7c the disconnected notebook is blocked", H.wait(10000, function() return blocked(f.nb) end),
    notice_of(f.nb))
  H.wait(500)
  local n1 = #notes
  local jok, jerr = pcall(J.clear_outputs, f.buf)
  warns = warns_after(n1)
  chk("G7c disconnected: clear_outputs raised nothing", jok, tostring(jerr))
  chk("G7c disconnected: one WARN, the editor's own line, as it is, and no ERROR", #warns == 1 and
    warns[1] == T("disconnected", "fake", "fake") and bad_since(n1) == warns[1], bad_since(n1))
  chk("G7c disconnected: no rebuild hint", not table.concat(warns, " "):find("cargo build", 1, true) and
    not table.concat(warns, " "):find("rebuild", 1, true), table.concat(warns, " | "))
  reset_world()
end)

-- ── G8: :JupynvimRecover with little to do, and :JupynvimReset ──────────────
case("G8 recover with nothing", function()
  reset_world()
  local n0 = #notes
  local spawns = counter.n
  ex("JupynvimRecover")
  H.wait(300)
  chk("G8 one info notify: nothing to recover",
    #notes == n0 + 1 and notes[n0 + 1].msg == "jupynvim: nothing to recover" and notes[n0 + 1].level == INFO,
    all_since(n0))
  chk("G8 no backend was started", counter.n == spawns)
end)

case("G8b recover with only a stub left", function()
  reset_world()
  J._crash_limit = 1
  local o = open_nb("g8b")
  need("G8b the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  strike()
  need("G8b the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end), notice_of(o.nb))
  vim.cmd("bwipeout! " .. o.buf)
  H.wait(300)
  chk("G8b the stub still stands", J.client ~= nil and J.client.blocked ~= nil)
  local n0 = #notes
  local spawns = counter.n
  ex("JupynvimRecover")
  H.wait(300)
  chk("G8b one info notify, not 'nothing to recover'",
    #notes == n0 + 1 and notes[n0 + 1].level == INFO and notes[n0 + 1].msg == T("recover_cleared", "local"),
    all_since(n0))
  chk("G8b the stub is gone", J.client == nil or J.client.blocked == nil)
  chk("G8b the guard flag is gone", not (J._blocked and J._blocked["local"]))
  local ok, cl = pcall(J._ensure_client)
  chk("G8b the next action starts a real backend", ok and cl.blocked == nil and counter.n == spawns + 1 and
    alive(cl.pid), tostring(cl))
  reset_world()
end)

case("G8c reset after a guard trip", function()
  reset_world()
  J._crash_limit = 1
  local o = open_nb("g8c")
  need("G8c the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  strike()
  need("G8c the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end), notice_of(o.nb))
  set_source(o.nb, "c2", "y = 2  # dropped by the reset")
  J._sync_model(o.nb)
  local spawns = counter.n
  local old = o.nb
  ex("JupynvimReset")
  local reopened = H.wait(15000, function()
    local b = vim.fn.bufnr(o.path)
    local nb = b > 0 and NB.get(b) or nil
    return nb ~= nil and nb ~= old and nb.session_id ~= nil
  end)
  need("G8c the notebook is reopened from disk", reopened)
  local nb = NB.get(vim.fn.bufnr(o.path))
  chk("G8c a new backend serves it", counter.n == spawns + 1 and J.client ~= nil and J.client.blocked == nil and
    nb.client == J.client and alive(J.client.pid), ("%d -> %d"):format(spawns, counter.n))
  chk("G8c the crash history is empty", next(J._crash_log) == nil, vim.inspect(J._crash_log))
  chk("G8c no guard flag is left", next(J._blocked or {}) == nil, vim.inspect(J._blocked))
  chk("G8c the edit that was never saved is gone (Reset reloads from disk)",
    nb:get_cell("c2").source == "y = 2", nb:get_cell("c2").source)
  chk("G8c the reopened notebook is not blocked", nb.detached == nil and nb.notice == nil, notice_of(nb))
  chk("G8c no notice line on the window",
    not winbar(vim.api.nvim_get_current_win()):find("JupynvimRestartNotice", 1, true),
    winbar(vim.api.nvim_get_current_win()))
  wait_kernel(nb)
  H.wait(300)
  reset_world()
end)

-- ── G9: :w while the restore is slow ───────────────────────────────────────
case("G9 slow restore", function()
  reset_world()
  local o = open_nb("g9")
  local nb = o.nb
  need("G9 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  -- a cell with a placeholder id: the backend gives it a real one at the restore
  local k = idx_of(nb, "c2")
  nb.cells[k].id = "new_g9_1"
  local spawns = counter.n
  local armed = counter.n + 1
  local held = false
  counter.intercept = function(client, n)
    if n ~= armed then return end
    local real = client.call
    client.call = function(self, method, params, cb)
      if method == "restore_session" and not held then
        held = true
        vim.defer_fn(function() real(self, method, params, cb) end, 7000)
        return
      end
      return real(self, method, params, cb)
    end
  end
  strike()
  need("G9 the restore is on its way", H.wait(10000, function() return nb._recover_client ~= nil and held end),
    notice_of(nb))
  counter.intercept = nil
  set_source(nb, "new_g9_1", "y = 2  # written after 5 s")
  J._sync_model(nb)
  local n0 = #notes
  vim.api.nvim_set_current_win(o.win)
  local t0 = vim.uv.hrtime()
  vim.cmd("write")
  local ms = ms_since(t0)
  info(("P6 :w with a restore that answers after 7 s returned after %.0f ms"):format(ms))
  -- the restore answers after 7 s, a little less from here: a :w that waited
  -- for it would return after more than 6.5 s, and a loaded machine may
  -- overshoot the 5 s wait by a good part of a second
  chk("G9 :w waited for the restore for 5 s and then wrote", ms >= 4800 and ms < 6500, ("%.0f ms"):format(ms))
  local doc = decode_file(o.path)
  local cell_now = nb.cells[k]
  chk("G9 the file has the edit", doc ~= nil and src_of(file_cell(doc, cell_now.id)) == "y = 2  # written after 5 s",
    tostring(doc and src_of(file_cell(doc, cell_now.id))))
  chk("G9 the placeholder id was replaced in the file", cell_now.id ~= "new_g9_1" and
    file_cell(doc, "new_g9_1") == nil, cell_now.id)
  chk("G9 the buffer is not modified", not vim.bo[o.buf].modified)
  chk("G9 the restore is still pending when :w returns", nb.detached ~= nil, notice_of(nb))
  chk("G9 no warning or error", bad_since(n0) == "", bad_since(n0))

  need("G9 the late restore completes", H.wait(25000, function() return done(nb) end), notice_of(nb))
  chk("G9 one backend was started", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
  local err, snap = J.client:call_sync("snapshot", { session_id = nb.session_id }, 5000)
  local same = err == nil and type(snap) == "table" and #snap.cells == #nb.cells
  if same then
    for i, c in ipairs(snap.cells) do
      if c.id ~= nb.cells[i].id then same = false end
    end
  end
  chk("G9 the cell ids of the editor and the backend agree after the late restore", same,
    tostring(err) .. " / " .. vim.inspect(snap and snap.cells and vim.tbl_map(function(c) return c.id end, snap.cells))
      .. " vs " .. vim.inspect(vim.tbl_map(function(c) return c.id end, nb.cells)))
  -- the restore carried the notebook as it was when it was sent; a save through
  -- the backend pushes every cell, so the edit made meanwhile reaches the file
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  local doc2 = decode_file(o.path)
  chk("G9 :w through the restored session writes the edit under the backend's id",
    doc2 ~= nil and src_of(file_cell(doc2, nb.cells[k].id)) == "y = 2  # written after 5 s",
    tostring(doc2 and src_of(file_cell(doc2, nb.cells[k].id))))
  chk("G9 the buffer is not modified", not vim.bo[o.buf].modified)
  reset_world()
end)

-- ── G10: a write that fails ────────────────────────────────────────────────
case("G10 failing write", function()
  reset_world()
  if vim.uv.os_get_passwd().uid == 0 then
    info("G10 skipped: a superuser can write to a directory without permission")
    return
  end
  J._crash_limit = 1
  local rodir = dir .. "/ro"
  vim.fn.mkdir(rodir, "p")
  local o = open_nb("g10", { dir = rodir })
  need("G10 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  strike()
  need("G10 the notebook is blocked", H.wait(8000, function() return blocked(o.nb) end), notice_of(o.nb))
  set_source(o.nb, "c2", "y = 2  # cannot be written")
  J._sync_model(o.nb)
  local before = H.read(o.path)
  -- a folder that cannot be written to is written in place (G28), as the
  -- backend writes it, so the file cannot be written to either (:write!,
  -- since :write refuses a read-only file before the notebook's handler runs)
  vim.uv.fs_chmod(o.path, tonumber("444", 8))
  vim.uv.fs_chmod(rodir, tonumber("555", 8))
  local n0 = #notes
  vim.api.nvim_set_current_win(o.win)
  ex("write!")
  vim.uv.fs_chmod(rodir, tonumber("755", 8))
  vim.uv.fs_chmod(o.path, tonumber("644", 8))
  local errs = errors_settled(n0)
  chk("G10 one error: save failed", #errs == 1 and errs[1]:find("^jupynvim: save failed: ") ~= nil,
    table.concat(errs, " | "))
  chk("G10 the file is unchanged", H.read(o.path) == before)
  chk("G10 the buffer stays modified", vim.bo[o.buf].modified)
  local leftovers = {}
  for name in vim.fs.dir(rodir) do
    if name:find("%.tmp$") then leftovers[#leftovers + 1] = name end
  end
  chk("G10 no temporary file is left", #leftovers == 0, table.concat(leftovers, ","))
  local n1 = #notes
  vim.cmd("write")
  local doc = decode_file(o.path)
  chk("G10 the next :w, with the directory writable again, writes the file",
    doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # cannot be written" and not vim.bo[o.buf].modified,
    all_since(n1))
  reset_world()
end)

-- ── G11: :w in the turn of a crash that trips the guard ────────────────────
case("G11 write in the turn of the crash", function()
  reset_world()
  J._crash_limit = 1
  local o = open_nb("g11")
  need("G11 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  set_source(o.nb, "c2", "y = 2  # saved in the turn of the crash")
  local n0 = #notes
  local rec = { pid = J.client.pid, kernels = H.kernel_pids(J.client.pid) }
  kernels_of(rec)
  vim.api.nvim_set_current_win(o.win)
  vim.uv.kill(rec.pid, "sigkill")
  vim.cmd("write")
  local doc, raw = decode_file(o.path)
  chk("G11 the file has the latest edit",
    doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # saved in the turn of the crash",
    tostring(doc and src_of(file_cell(doc, "c2"))) .. " / " .. all_since(n0))
  chk("G11 the file is what the editor's writer makes", raw ~= nil and raw == model_bytes(o.nb),
    first_diff(raw, model_bytes(o.nb)))
  chk("G11 the buffer is not modified", not vim.bo[o.buf].modified)
  chk("G11 no error", #level_since(n0, ERROR) == 0, bad_since(n0))
  chk("G11 the notebook is blocked", blocked(o.nb), notice_of(o.nb))
  reset_world()
end)

-- ── G12: a notebook reached through a symbolic link ────────────────────────
case("G12 symbolic link", function()
  reset_world()
  J._crash_limit = 1
  local realdir = dir .. "/real"
  vim.fn.mkdir(realdir, "p")
  local real = realdir .. "/g12.ipynb"
  H.fixture(real)
  local link = dir .. "/g12link.ipynb"
  vim.uv.fs_symlink(real, link)
  local buf = J.open(link)
  local nb = buf and NB.get(buf)
  need("G12 the notebook opens through the link", nb ~= nil)
  local win = vim.api.nvim_get_current_win()
  need("G12 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  strike()
  need("G12 the notebook is blocked", H.wait(8000, function() return blocked(nb) end), notice_of(nb))
  set_source(nb, "c2", "y = 2  # through the link")
  J._sync_model(nb)
  vim.api.nvim_set_current_win(win)
  vim.cmd("write")
  local st = vim.uv.fs_lstat(link)
  chk("G12 the link is still a link", st ~= nil and st.type == "link", vim.inspect(st and st.type))
  local doc = decode_file(real)
  chk("G12 the real file has the edit", doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # through the link",
    tostring(doc and src_of(file_cell(doc, "c2"))))
  chk("G12 the buffer is not modified", not vim.bo[buf].modified)
  local leftovers = {}
  for _, d in ipairs({ dir, realdir }) do
    for name in vim.fs.dir(d) do
      if name:find("%.tmp$") then leftovers[#leftovers + 1] = name end
    end
  end
  chk("G12 no temporary file is left", #leftovers == 0, table.concat(leftovers, ","))
  reset_world()
end)

-- ── G13: the backend is lost during :w and the restore is slow ─────────────
case("G13 backend lost during the write", function()
  reset_world()
  local o = open_nb("g13")
  local nb = o.nb
  need("G13 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  set_source(nb, "c2", "y = 2  # saved through the restored backend")
  J._sync_model(nb)
  local n0 = #notes
  local armed = counter.n + 1
  local held = false
  counter.intercept = function(client, n)
    if n ~= armed then return end
    local real = client.call
    client.call = function(self, method, params, cb)
      if method == "restore_session" and not held then
        held = true
        vim.defer_fn(function() real(self, method, params, cb) end, 7000)
        return
      end
      return real(self, method, params, cb)
    end
  end
  local rec = { pid = J.client.pid, kernels = H.kernel_pids(J.client.pid) }
  kernels_of(rec)
  vim.api.nvim_set_current_win(o.win)
  -- the kill and the write in one turn: the first replace_cells waits for a
  -- restore that comes after the call's own 5 s, so it times out; the notebook
  -- is then still detached, and the write waits for the restore and saves again
  vim.uv.kill(rec.pid, "sigkill")
  local t0 = vim.uv.hrtime()
  vim.cmd("write")
  local ms = ms_since(t0)
  counter.intercept = nil
  info(("a write whose backend was lost, with a restore that answers after 7 s, took %.0f ms"):format(ms))
  chk("G13 the restore was held back", held)
  chk("G13 the write waited for the restore", ms >= 6500, ("%.0f ms"):format(ms))
  chk("G13 the notebook is attached again when :w returns", nb.detached == nil, notice_of(nb))
  local doc = decode_file(o.path)
  chk("G13 the file has the edit", doc ~= nil and src_of(file_cell(doc, "c2")) ==
    "y = 2  # saved through the restored backend", tostring(doc and src_of(file_cell(doc, "c2"))))
  chk("G13 the buffer is not modified", not vim.bo[o.buf].modified)
  chk("G13 no error", #level_since(n0, ERROR) == 0, bad_since(n0))
  H.wait(20000, function() return done(nb) end)
  reset_world()
end)

-- ── G14: a recover that fails again ────────────────────────────────────────
case("G14 recover fails again", function()
  reset_world()
  local o = open_nb("g14")
  local nb = o.nb
  need("G14 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  J.config.core_path = "/usr/bin/false"
  strike()
  need("G14 the notebook is blocked", H.wait(15000, function() return blocked(nb) end), notice_of(nb))
  H.wait(1000)
  local stub = J.client
  need("G14 a stub stands", stub ~= nil and stub.blocked ~= nil)
  local n0, spawns = #notes, counter.n
  ex("JupynvimRecover")
  H.wait(2000)
  chk("G14 still blocked after a failed recover", blocked(nb), notice_of(nb))
  local want = T("respawn_failed", "code=1")
  chk("G14 the notice is respawn_failed and names code=1", want ~= "" and notice_of(nb) == want, notice_of(nb))
  local warns = level_since(n0, WARN)
  chk("G14 exactly one warning, the same text", #warns == 1 and warns[1] == want, table.concat(warns, " | "))
  chk("G14 no error", #level_since(n0, ERROR) == 0, bad_since(n0))
  chk("G14 the same stub is back", J.client == stub and J.clients["local"] == stub, tostring(J.client))
  chk("G14 the alias is flagged blocked", J._blocked["local"] == true)
  chk("G14 one start was tried", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
  -- the local stub answers a call that is not about a notebook (G3) with the
  -- line a notebook's own calls fail with
  chk("G14 the stub still answers with the hint",
    stub:call_sync("snapshot", { session_id = nb.session_id }, 2000) == T("blocked_call"))

  vim.api.nvim_set_current_win(o.win)
  vim.bo[o.buf].modified = true
  vim.cmd("write")
  local want_bytes = model_bytes(nb)
  chk("G14 :w after a failed recover writes the model",
    want_bytes ~= nil and H.read(o.path) == want_bytes and not vim.bo[o.buf].modified,
    first_diff(H.read(o.path), want_bytes))

  J.config.core_path = CORE_CFG
  ex("JupynvimRecover")
  need("G14 a recover with a good core restores", H.wait(20000, function() return done(nb) end), notice_of(nb))
  local err, snap = stub:call_sync("snapshot", { session_id = nb.session_id }, 5000)
  chk("G14 the old stub now reaches the new backend", err == nil and type(snap) == "table", tostring(err))
  chk("G14 the kernel is back", H.wait(20000, function() return nb.kernel_started == true end))
  reset_world()
end)

-- ── G15: a run in the turn of a recover ─────────────────────────────────────
case("G15 a run in the turn of a recover", function()
  reset_world()
  J._crash_limit = 1
  local o = open_nb("g15")
  local nb = o.nb
  need("G15 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  strike()
  need("G15 the guard blocks the notebook", H.wait(8000, function() return blocked(nb) end), notice_of(nb))
  H.wait(500)
  J._crash_limit = 3
  local n0 = #notes
  local cell = nb.cells[idx_of(nb, "probe")]
  local before = nb.cell_state[cell.id] and nb.cell_state[cell.id].started_ns
  vim.api.nvim_set_current_win(o.win)
  vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(nb, "probe")].start + 1, 0 })
  -- both in one Lua turn: the run meets the notebook before the restore answers
  ex("JupynvimRecover")
  J.run_cell(o.buf)
  local ran = H.wait(30000, function()
    local st = nb.cell_state[cell.id]
    return st ~= nil and st.exec_state == "idle" and st.started_ns ~= nil and st.started_ns ~= before
      and #(cell.outputs or {}) > 0
  end)
  H.wait(300)
  chk("G15 the run made in the turn of the recover ran on the restored session",
    ran and out_text(cell) == "False\n", out_text(cell) .. " / " .. all_since(n0))
  chk("G15 no error", #level_since(n0, ERROR) == 0, all_since(n0))
  chk("G15 restored", done(nb), notice_of(nb))
  reset_world()
end)

-- ── G16: recovery copy names ────────────────────────────────────────────────
case("G16 recovery copy names", function()
  reset_world()
  -- the function: a name no other string maps to
  need("G16 the naming function exists", type(J._recovery_name) == "function")
  local N = J._recovery_name
  local plain = "^[0-9A-Za-z._-]+$"
  local results = {}
  local function n(str)
    local r = N(str)
    results[#results + 1] = r
    return r
  end
  chk("G16 a plain name stays", n("fake") == "fake" and n("a.b-c_d") == "a.b-c_d")
  -- a file system that ignores case (macOS) would give "psc" and "PSC" one
  -- folder, and so the same remote path on both one copy
  local lower, upper = n("psc"), n("PSC")
  chk("G16 aliases that differ only in case are two names, also when case is ignored",
    lower == "psc" and upper ~= lower and upper:lower() ~= lower:lower() and upper:match(plain) ~= nil,
    lower .. " / " .. upper)
  chk("G16 a path that differs only in case is another name, also when case is ignored",
    n("/a/B.ipynb"):lower() ~= n("/a/b.ipynb"):lower())
  chk("G16 an upper-case name that looks hashed is not the lower-case name",
    n(("A"):rep(16) .. "_x"):lower() ~= n(("a"):rep(16) .. "_x"):lower())
  local dot, dotdot = n("."), n("..")
  chk('G16 "." and ".." are never a name', dot:match("^%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x_") ~= nil and
    dotdot:match("^%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x_") ~= nil, dot .. " / " .. dotdot)
  chk('G16 "a b" and "a_b" are two names', n("a b") ~= n("a_b") and n("a_b") == "a_b")
  chk("G16 two remote paths that differed only by / and _ are two names",
    n("/a/b_c.ipynb") ~= n("/a/b/c.ipynb"))
  local long1, long2 = n("a" .. ("x"):rep(299)), n("b" .. ("x"):rep(299))
  chk("G16 two long strings that differ in their first byte are two names of 197 bytes",
    long1 ~= long2 and #long1 == 197 and #long2 == 197, #long1 .. " / " .. #long2)
  chk("G16 non-ASCII bytes never reach the name", n(("\195\169"):rep(150)):match(plain) ~= nil)
  local hashed = ("0"):rep(16) .. "_x"
  chk("G16 a name of the hashed form is hashed again", n(hashed) ~= hashed)
  local bad
  local seen_lower = {}
  for _, r in ipairs(results) do
    if not r:match(plain) or #r > 200 then bad = r end
    if seen_lower[r:lower()] and seen_lower[r:lower()] ~= r then bad = "collides with another name when case is ignored: " .. r end
    seen_lower[r:lower()] = r
  end
  chk("G16 every name holds only letters, digits, . _ - and is at most 200 bytes", bad == nil, tostring(bad))

  -- end to end: two blocked notebooks keep two copies
  vim.fn.mkdir(dir .. "/g16/a/b", "p")
  local o1 = open_fake("b_c", dir .. "/g16/a")
  -- the first open settles (its kernel starts) before the window is split, or
  -- the open's own window handling closes the first window
  need("G16 the first kernel starts", wait_kernel(o1.nb), tostring(o1.nb.kernel_error))
  vim.cmd("vsplit | enew")
  local o2 = open_fake("c", dir .. "/g16/a/b")
  need("G16 the second kernel starts", wait_kernel(o2.nb), tostring(o2.nb.kernel_error))
  need("G16 the two notebooks are in two windows", o1.win ~= o2.win and vim.api.nvim_win_is_valid(o1.win) and
    vim.api.nvim_win_is_valid(o2.win))
  local before1, before2 = H.read(o1.path), H.read(o2.path)
  J.config.remote.fake.transport_cmd = { "/usr/bin/false" }
  strike_client(J.clients.fake)
  need("G16 both notebooks are blocked", H.wait(15000, function() return blocked(o1.nb) and blocked(o2.nb) end),
    notice_of(o1.nb) .. " / " .. notice_of(o2.nb))
  H.wait(1000)
  set_source(o1.nb, "c2", "y = 2  # g16 one")
  set_source(o2.nb, "c2", "y = 2  # g16 two")
  J._sync_model(o1.nb)
  J._sync_model(o2.nb)
  local n1 = #notes
  vim.api.nvim_set_current_win(o1.win)
  -- a failed write of a notebook stops the rest of a typed line (write_chain_spec):
  -- the call goes through pcall, and the ERROR it says comes after the write
  pcall(vim.cmd, "write")
  -- two commands, as typed: the first one's error is shown before the second
  -- (one command that writes both shows a line that fits to the same words
  -- once: restart_guard2_spec G40b)
  H.wait(300)
  vim.api.nvim_set_current_win(o2.win)
  pcall(vim.cmd, "write")
  local copy1, copy2 = expected_copy(o1.nb.path), expected_copy(o2.nb.path)
  chk("G16 the two copies have different names", copy1 ~= copy2, copy1)
  local errs = errors_settled(n1)
  chk("G16 two errors name the two copies, fitted", #errs == 2 and
    errs[1] == J._fit_own(T("remote_copy", "fake", copy1, "fake", "fake")) and
    errs[2] == J._fit_own(T("remote_copy", "fake", copy2, "fake", "fake")), table.concat(errs, " | "))
  local b1, b2 = model_bytes(o1.nb), model_bytes(o2.nb)
  local got1, got2 = H.read(copy1), H.read(copy2)
  chk("G16 the first copy is the first notebook's", b1 ~= nil and got1 == b1 and
    got1:find("# g16 one", 1, true) ~= nil, got1 and first_diff(got1, b1) or ("no file at " .. copy1))
  chk("G16 the second copy is the second notebook's", b2 ~= nil and got2 == b2 and
    got2:find("# g16 two", 1, true) ~= nil, got2 and first_diff(got2, b2) or ("no file at " .. copy2))
  chk("G16 the remote files are unchanged", H.read(o1.path) == before1 and H.read(o2.path) == before2)
  reset_world()
end)

-- ── G17: a remote alias whose connection is gone ──────────────────────────
-- Losing the connection (network, a laptop that slept) ends the ssh master and
-- the backend together. On a host that needs an interactive login the restart
-- cannot succeed, and only :JupynvimConnect brings the master back. The
-- alias's profile has no transport_cmd while J.connect runs, so connect.lua
-- takes its ssh paths; the ssh commands, the login and the backend's command
-- line are answered here (the alias is not a real host).
case("G17 connection lost", function()
  reset_world()
  local o = open_fake("g17")
  local nb = o.nb
  need("G17 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local master = { up = false, logins = 0, local_core = dir .. "/g17-linux-core" }
  local cf = assert(io.open(master.local_core, "wb"))
  cf:write("not a binary, only bytes for a sha\n")
  cf:close()
  J.config.remote.fake.local_core = master.local_core
  J._binary_verified = J._binary_verified or {}
  J._binary_verified.fake = true

  -- the restart cannot succeed: the alias is blocked, and every line names the reconnect
  local function lose_connection()
    J.config.remote.fake.transport_cmd = { "/usr/bin/false" }
    strike_client(J.clients.fake)
    need("G17 the notebook is blocked", H.wait(15000, function() return blocked(nb) end), notice_of(nb))
    H.wait(500)
    J.config.remote.fake.transport_cmd = nil
  end
  local want_failed = T("respawn_failed_remote", "fake", "code=1", "fake")
  lose_connection()
  local stub = J.clients.fake
  chk("G17 the notice names the reconnect: :JupynvimConnect fake, then :JupynvimRecover",
    want_failed ~= "" and notice_of(nb) == want_failed and
    want_failed:find(":JupynvimConnect fake if the connection is gone, then :JupynvimRecover", 1, true) ~= nil,
    notice_of(nb))
  need("G17 a stub stands in for the alias's backend", stub ~= nil and stub.blocked ~= nil)
  chk("G17 the stub's line names the reconnect and no notebook",
    stub.blocked == T("blocked_call_remote", "fake", "fake") and stub.blocked:find(":JupynvimConnect fake", 1, true)
      ~= nil and not stub.blocked:find("notebook", 1, true), stub.blocked)

  -- part 1: the master is gone, so J.connect opens the login terminal; the login succeeds
  local n0, spawns = #notes, counter.n
  with_fake_ssh(master, function()
    J.connect("fake")
    need("G17 the login ran", H.wait(10000, function() return master.logins == 1 end), tostring(master.logins))
    need("G17 after the login the alias has a live backend, not the stub",
      H.wait(20000, function() return J.clients.fake ~= nil and J.clients.fake.blocked == nil end),
      tostring(J.clients.fake and J.clients.fake.blocked) .. " / " .. all_since(n0))
    local cl = J.client_for("fake")
    chk("G17 client_for returns a live client (the explorer, the language server and :JupynvimOpenRemote use it)",
      cl ~= stub and cl.blocked == nil and alive(cl.pid), tostring(cl.blocked))
    local err, res = cl:call_sync("fs_list", { path = dir }, 5000)
    chk("G17 a file listing through it works", err == nil and type(res) == "table", tostring(err))
    chk("G17 one backend was started for it", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
    chk("G17 the notebook is still blocked, with the reconnect line", blocked(nb) and notice_of(nb) == want_failed,
      notice_of(nb))
    chk("G17 the alias is still flagged blocked (J.recover restores the notebook)", J._blocked.fake == true)
    -- a call on the blocked notebook still fails with its own line
    chk("G17 a call on the blocked notebook still names the reconnect",
      J._nb_client(nb):call_sync("snapshot", { session_id = nb.session_id }, 2000) ==
        T("blocked_call_remote", "fake", "fake"))
  end)
  ex("JupynvimRecover")
  need("G17 :JupynvimRecover restores the notebook", H.wait(20000, function() return done(nb) end),
    notice_of(nb) .. " / " .. all_since(n0))
  chk("G17 the notebook is on the live backend of the alias", nb.client == J.clients.fake and
    J.clients.fake.blocked == nil and alive(J.clients.fake.pid))
  chk("G17 no second backend was started by the recover", counter.n == spawns + 1,
    ("%d -> %d"):format(spawns, counter.n))
  local serr, snap = stub:call_sync("snapshot", { session_id = nb.session_id }, 5000)
  chk("G17 a reference kept to the stub reaches the restored session", serr == nil and type(snap) == "table",
    tostring(serr))
  chk("G17 the lifted stub is forgotten", next(J._lifted_stubs or {}) == nil, vim.inspect(J._lifted_stubs))
  chk("G17 the explorer's window and the login terminal left nothing blocked", J._blocked.fake == nil)

  -- part 2: the master is still alive (the backend alone was lost). The
  -- explorer of part 1 goes, or opening it again would only focus it.
  pcall(function() require("jupynvim.remote.explorer").reset("fake") end)
  if not vim.api.nvim_win_is_valid(o.win) then o.win = vim.fn.bufwinid(o.buf) end
  lose_connection()
  stub = J.clients.fake
  need("G17 a stub stands in again", stub ~= nil and stub.blocked ~= nil)
  local n1, spawns1 = #notes, counter.n
  master.up = true
  with_fake_ssh(master, function()
    J.connect("fake")
    chk("G17 with the master alive, client_for returns a live client at once",
      J.clients.fake ~= nil and J.clients.fake.blocked == nil and alive(J.clients.fake.pid),
      tostring(J.clients.fake and J.clients.fake.blocked) .. " / " .. all_since(n1))
    chk("G17 with the master alive, no login ran", master.logins == 1, tostring(master.logins))
    chk("G17 the notebook is still blocked", blocked(nb), notice_of(nb))
  end)
  ex("JupynvimRecover")
  need("G17 :JupynvimRecover restores the notebook again", H.wait(20000, function() return done(nb) end),
    notice_of(nb) .. " / " .. all_since(n1))
  chk("G17 one backend for the second connect", counter.n == spawns1 + 1, ("%d -> %d"):format(spawns1, counter.n))
  serr, snap = stub:call_sync("snapshot", { session_id = nb.session_id }, 5000)
  chk("G17 the second stub reaches the restored session too", serr == nil and type(snap) == "table", tostring(serr))
  pcall(function() require("jupynvim.remote.explorer").reset("fake") end)
  reset_world()
end)

-- ── G18: a notice that cannot be drawn ──────────────────────────────────────
-- An error while a window takes the notice must not stop the recovery: the
-- notebook would stay detached with no respawn, which is the strand the
-- recovery exists to end.
case("G18 notice error", function()
  reset_world()
  local Notice = require("jupynvim.notebook.notice")
  local o = open_nb("g18")
  need("G18 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local orig = Notice.apply
  Notice.apply = function() error("the winbar cannot be set (this spec)", 0) end
  local spawns = counter.n
  local rec = strike("sigkill")
  kernels_of(rec)
  local ok = H.wait(20000, function() return done(o.nb) end)
  Notice.apply = orig
  chk("G18 the notebook is restored although no window could take the notice", ok,
    notice_of(o.nb) .. " / " .. tostring(o.nb.detached and o.nb.detached.alias))
  chk("G18 exactly one backend was started", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
  chk("G18 the notebook uses it", J.client ~= nil and J.client.blocked == nil and o.nb.client == J.client and
    alive(J.client.pid))
  chk("G18 the notice is the restored text", notice_of(o.nb) == T("restored_kernel"), notice_of(o.nb))
  chk("G18 the probe cell runs on the new kernel", H.run(J, o.buf, idx_of(o.nb, "probe"), 20000) and
    out_text(o.nb:get_cell("probe")) == "False\n", out_text(o.nb:get_cell("probe")))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── G19: :w from the editor's copy keeps the file's form ───────────────────
-- Two copies of the forms notebook are saved and edited in the same cell. Q is
-- written by the backend that is alive (the control). Then the guard blocks P
-- (one crash is the limit) and :w writes P from the editor's copy, which reads
-- the file it replaces: the bytes are the control's, not a canonical layout.
case("G19 :w from the editor's copy keeps the file's form", function()
  reset_world()
  J._crash_limit = 1
  local a = open_nb("g19a", { forms = true })
  vim.cmd("vsplit | enew")
  local b = open_nb("g19b", { forms = true })
  need("G19 both kernels start", wait_kernel(a.nb) and wait_kernel(b.nb),
    tostring(a.nb.kernel_error) .. " / " .. tostring(b.nb.kernel_error))
  local P, Q = a.path, b.path
  for _, x in ipairs({ a, b }) do
    vim.api.nvim_set_current_win(x.win)
    vim.cmd("write")
  end
  local saved = H.read(P)
  need("G19 both copies are saved in the backend's form", saved ~= nil and saved == H.read(Q)
    and saved:find('"w": 2.0', 1, true) ~= nil, first_diff(saved, H.read(Q)))
  for _, x in ipairs({ a, b }) do
    set_source(x.nb, "f5", "y = 3")
    J._sync_model(x.nb)
  end
  vim.api.nvim_set_current_win(b.win)
  vim.cmd("write")
  local QB = H.read(Q)
  need("G19 the control wrote f5", QB ~= nil and QB ~= saved and QB:find('"y = 3"', 1, true) ~= nil)

  local n0 = #notes
  strike()
  need("G19 the guard blocks both notebooks", H.wait(8000, function() return blocked(a.nb) and blocked(b.nb) end),
    notice_of(a.nb) .. " / " .. notice_of(b.nb))
  H.wait(500)
  vim.api.nvim_set_current_win(a.win)
  vim.cmd("write")
  local PB = H.read(P)
  chk("G19 :w wrote the blocked notebook", PB ~= nil and PB ~= saved and not vim.bo[a.buf].modified
    and PB:find('"y = 3"', 1, true) ~= nil, "messages: " .. all_since(n0))
  chk("G19 the file equals the control's", PB == QB, first_diff(QB, PB))
  -- the editor's writer with the tree of the file it replaced gives the same bytes
  local from_copy = Ipynb and type(Ipynb.read_tree) == "function"
    and Ipynb.encode(a.nb:to_model(), Ipynb.read_tree(saved)) or nil
  chk("G19 it was written from the editor's copy, with the file it replaced as the form",
    from_copy ~= nil and PB == from_copy, first_diff(PB, from_copy))
  chk("G19 no error", #level_since(n0, ERROR) == 0, bad_since(n0))
  reset_world()
end)

-- ── G20: the same over a notebook whose cells have no ids ──────────────────
-- An older Jupyter or Colab notebook (nbformat 4.0 to 4.4) has no cell ids;
-- the backend gives the editor's cells fresh ones. P and Q are two copies that
-- are never saved before the edit, so their files stay as written. Q is
-- written by the live backend (the control), then the guard blocks P and :w
-- writes it from the editor's copy, pairing the file's cells by the place each
-- cell had in the file. The two files differ only in the ids each backend
-- made up.
case("G20 :w from the editor's copy over a notebook without cell ids", function()
  reset_world()
  J._crash_limit = 1
  local a = open_nb("g20a", { forms = true, noids = true })
  vim.cmd("vsplit | enew")
  local b = open_nb("g20b", { forms = true, noids = true })
  need("G20 both kernels start", wait_kernel(a.nb) and wait_kernel(b.nb),
    tostring(a.nb.kernel_error) .. " / " .. tostring(b.nb.kernel_error))
  local P, Q = a.path, b.path
  local original = H.read(P)
  need("G20 the files have no cell ids", original ~= nil and not original:find('"id"', 1, true))
  for _, x in ipairs({ a, b }) do
    set_source(x.nb, x.nb.cells[#x.nb.cells].id, "y = 3")
    J._sync_model(x.nb)
  end
  vim.api.nvim_set_current_win(b.win)
  vim.cmd("write")
  local QB = H.read(Q)
  need("G20 the control wrote the edit with its form kept", QB ~= nil and QB:find('"y = 3"', 1, true) ~= nil
    and QB:find('"w": 2.0', 1, true) ~= nil)

  local n0 = #notes
  strike()
  need("G20 the guard blocks both notebooks", H.wait(8000, function() return blocked(a.nb) and blocked(b.nb) end),
    notice_of(a.nb) .. " / " .. notice_of(b.nb))
  H.wait(500)
  vim.api.nvim_set_current_win(a.win)
  vim.cmd("write")
  local PB = H.read(P)
  chk("G20 :w wrote the blocked notebook", PB ~= nil and PB ~= original and not vim.bo[a.buf].modified
    and PB:find('"y = 3"', 1, true) ~= nil, "messages: " .. all_since(n0))
  local function masked(t) return t and (t:gsub('"id": "[^"]*"', '"id": "X"')) end
  chk("G20 the file equals the control's, ids apart", masked(PB) == masked(QB), first_diff(masked(QB), masked(PB)))
  chk("G20 no error", #level_since(n0, ERROR) == 0, bad_since(n0))
  reset_world()
end)

-- ── G21: the same after cells were deleted, inserted and moved ─────────────
-- The editor remembers the place each cell had in the file it read, so a
-- notebook without cell ids keeps the file's form in every cell the user did
-- not touch whatever the edits did to the order. Both copies get the same
-- edits through the editor's own commands: the first cell deleted, one added
-- above the new first cell, the third cell moved up, the last cell edited. Q
-- is written by the live backend (the control), then the guard blocks P and
-- :w writes it from the editor's copy.
case("G21 :w from the editor's copy after cells were deleted, inserted and moved (no ids)", function()
  reset_world()
  J._crash_limit = 1
  local a = open_nb("g21a", { forms = true, noids = true })
  vim.cmd("vsplit | enew")
  local b = open_nb("g21b", { forms = true, noids = true })
  need("G21 both kernels start", wait_kernel(a.nb) and wait_kernel(b.nb),
    tostring(a.nb.kernel_error) .. " / " .. tostring(b.nb.kernel_error))
  local P, Q = a.path, b.path
  local original = H.read(P)
  need("G21 the files have no cell ids", original ~= nil and not original:find('"id"', 1, true))
  local function edit(x)
    vim.api.nvim_set_current_win(x.win)
    local nb, n = x.nb, #x.nb.cells
    CM.goto_cell(x.buf, 1)
    J.delete_cell(x.buf)
    need("G21 the first cell is deleted", H.wait(5000, function() return #nb.cells == n - 1 end))
    CM.goto_cell(x.buf, 1)
    J.add_cell(x.buf, "above")
    need("G21 a cell is added at the top", H.wait(5000, function() return #nb.cells == n end))
    local third = nb.cells[3].id
    CM.goto_cell(x.buf, 3)
    J.move_cell(x.buf, -1)
    need("G21 the third cell moved up", H.wait(5000, function() return nb.cells[2].id == third end))
    set_source(nb, nb.cells[#nb.cells].id, "y = 3")
    J._sync_model(nb)
  end
  edit(a)
  edit(b)
  vim.api.nvim_set_current_win(b.win)
  vim.cmd("write")
  local QB = H.read(Q)
  need("G21 the control wrote the edits with the file's form kept", QB ~= nil and QB ~= original
    and QB:find('"y = 3"', 1, true) ~= nil and QB:find('"w": 2.0', 1, true) ~= nil
    and QB:find('"start_time"', 1, true) < QB:find('"end_time"', 1, true)
    and QB:find('"image/jpeg": [', 1, true) ~= nil)

  local n0 = #notes
  strike()
  need("G21 the guard blocks both notebooks", H.wait(8000, function() return blocked(a.nb) and blocked(b.nb) end),
    notice_of(a.nb) .. " / " .. notice_of(b.nb))
  H.wait(500)
  vim.api.nvim_set_current_win(a.win)
  vim.cmd("write")
  local PB = H.read(P)
  chk("G21 :w wrote the blocked notebook", PB ~= nil and PB ~= original and not vim.bo[a.buf].modified
    and PB:find('"y = 3"', 1, true) ~= nil, "messages: " .. all_since(n0))
  local function masked(t) return t and (t:gsub('"id": "[^"]*"', '"id": "X"')) end
  chk("G21 the file equals the control's, ids apart", masked(PB) == masked(QB), first_diff(masked(QB), masked(PB)))
  chk("G21 no error", #level_since(n0, ERROR) == 0, bad_since(n0))
  reset_world()
end)

-- ── G22: the same after a cell's type was changed ─────────────────────────
-- The user turns the first cell (code) into markdown and the fourth
-- (markdown) into code. The id names each cell whatever its type is now, and
-- the change keeps the cell's metadata and extra fields, so the live backend
-- writes them in the file's form and :w from the editor's copy must too. Both
-- copies get the same changes through the editor's own command; Q is written
-- by the live backend (the control), then the guard blocks P and :w writes it
-- from the editor's copy.
case("G22 :w from the editor's copy after cell types were changed", function()
  reset_world()
  J._crash_limit = 1
  local a = open_nb("g22a", { forms = true })
  vim.cmd("vsplit | enew")
  local b = open_nb("g22b", { forms = true })
  need("G22 both kernels start", wait_kernel(a.nb) and wait_kernel(b.nb),
    tostring(a.nb.kernel_error) .. " / " .. tostring(b.nb.kernel_error))
  local P, Q = a.path, b.path
  for _, x in ipairs({ a, b }) do
    vim.api.nvim_set_current_win(x.win)
    J._save(x.nb)
  end
  local saved = H.read(P)
  need("G22 both copies are saved in the backend's form", saved ~= nil and saved == H.read(Q)
    and saved:find('"w": 2.0', 1, true) ~= nil, first_diff(saved, H.read(Q)))
  for _, x in ipairs({ a, b }) do
    vim.api.nvim_set_current_win(x.win)
    CM.goto_cell(x.buf, 1)
    J.set_cell_type(x.buf, "markdown")
    CM.goto_cell(x.buf, 4)
    J.set_cell_type(x.buf, "code")
    need("G22 the editor's cells have the new types",
      x.nb.cells[1].cell_type == "markdown" and x.nb.cells[4].cell_type == "code")
  end
  vim.api.nvim_set_current_win(b.win)
  vim.cmd("write")
  local QB = H.read(Q)
  local qdoc = decode_file(Q)
  need("G22 the control wrote the new types with the file's form kept", qdoc ~= nil and QB ~= saved
    and qdoc.cells[1].cell_type == "markdown" and qdoc.cells[4].cell_type == "code"
    and QB:find('"tags"', 1, true) ~= nil and QB:find('"tags"', 1, true) < QB:find('"collapsed"', 1, true)
    and QB:find('"slideshow"', 1, true) < QB:find('"editable"', 1, true), first_diff(saved, QB))

  local n0 = #notes
  strike()
  need("G22 the guard blocks both notebooks", H.wait(8000, function() return blocked(a.nb) and blocked(b.nb) end),
    notice_of(a.nb) .. " / " .. notice_of(b.nb))
  H.wait(500)
  vim.api.nvim_set_current_win(a.win)
  vim.cmd("write")
  local PB = H.read(P)
  chk("G22 :w wrote the blocked notebook", PB ~= nil and PB ~= saved and not vim.bo[a.buf].modified,
    "messages: " .. all_since(n0))
  chk("G22 the file equals the control's", PB == QB, first_diff(QB, PB))
  local from_copy = Ipynb and type(Ipynb.read_tree) == "function"
    and Ipynb.encode(a.nb:to_model(), Ipynb.read_tree(saved)) or nil
  chk("G22 it was written from the editor's copy, with the file it replaced as the form",
    from_copy ~= nil and PB == from_copy, first_diff(PB, from_copy))
  chk("G22 no error", #level_since(n0, ERROR) == 0, bad_since(n0))
  reset_world()
end)

-- ── G23: a notebook whose cells repeat an id ───────────────────────────────
-- The file's second cell has the first cell's id. The backend names every
-- cell by its id in each call, so the open gives the second one an id of its
-- own; without that, a live :w (the editor sends its cells' ids, the backend
-- finds each cell by id) wrote the first cell with the second one's outputs
-- and the second with none. Both copies get the same moves through the
-- editor's own command and a live :w; Q is then edited and written by the live
-- backend (the control), then the guard blocks P and :w writes it from the
-- editor's copy. The files differ only in the id each backend made up.
case("G23 a notebook whose cells repeat an id", function()
  reset_world()
  J._crash_limit = 1
  -- Two cells that share an id once shared one image state in the renderer,
  -- and opening such a notebook never returned (each cell's render cleared the
  -- other's image and asked for another render). The watchdog turns that into
  -- a failure instead of a frozen spec.
  local function open_watched(name)
    local timer = vim.uv.new_timer()
    timer:start(60000, 0, vim.schedule_wrap(function()
      chk("G23 " .. name .. " opens within 60 s", false, "J.open did not return")
      finish()
    end))
    local ok, res = pcall(open_nb, name, { forms = true, repeat_id = true })
    timer:stop()
    timer:close()
    if not ok then error(res, 0) end
    return res
  end
  local a = open_watched("g23a")
  vim.cmd("vsplit | enew")
  local b = open_watched("g23b")
  need("G23 both kernels start", wait_kernel(a.nb) and wait_kernel(b.nb),
    tostring(a.nb.kernel_error) .. " / " .. tostring(b.nb.kernel_error))
  local P, Q = a.path, b.path
  local function distinct(nb)
    local seen, ok = {}, true
    for _, c in ipairs(nb.cells) do
      if seen[c.id] then ok = false end
      seen[c.id] = true
    end
    return ok
  end
  chk("G23 the open gave every cell of the first notebook its own id", distinct(a.nb))
  chk("G23 the open gave every cell of the second notebook its own id", distinct(b.nb))
  for _, x in ipairs({ a, b }) do
    vim.api.nvim_set_current_win(x.win)
    local nb = x.nb
    local third = nb.cells[3].id
    CM.goto_cell(x.buf, 3)
    J.move_cell(x.buf, -1)
    need("G23 the third cell moved up", H.wait(5000, function() return nb.cells[2].id == third end))
    CM.goto_cell(x.buf, 2)
    J.move_cell(x.buf, -1)
    need("G23 the third cell is on top", H.wait(5000, function() return nb.cells[1].id == third end))
    vim.cmd("write")
  end
  -- what each file keeps of the two cells that shared an id
  local function check_file(tag, path)
    local doc = decode_file(path)
    if not doc then chk("G23 " .. tag .. " file is JSON", false, "no file") return end
    local plain, plot, f1 = nil, nil, 0
    for _, c in ipairs(doc.cells) do
      if c.id == "f1" then f1 = f1 + 1 end
      if src_of(c) == "x = 1\nprint('a')" then plain = c end
      if src_of(c) == "plot()" then plot = c end
    end
    chk("G23 " .. tag .. " file holds the id f1 once", f1 == 1, tostring(f1))
    chk("G23 " .. tag .. " file: the first cell keeps its stream output",
      plain ~= nil and #plain.outputs == 1 and plain.outputs[1].output_type == "stream"
        and ftext(plain) == "a\nb\n", plain and vim.inspect(plain.outputs):sub(1, 200) or "no such cell")
    chk("G23 " .. tag .. " file: the second cell keeps its image output",
      plot ~= nil and #plot.outputs == 1 and plot.outputs[1].output_type == "display_data"
        and plot.outputs[1].data and plot.outputs[1].data["image/png"] ~= nil,
      plot and vim.inspect(plot.outputs):sub(1, 200) or "no such cell")
  end
  check_file("the first", P)
  check_file("the second", Q)
  for _, x in ipairs({ a, b }) do
    set_source(x.nb, "f5", "y = 3")
    J._sync_model(x.nb)
  end
  vim.api.nvim_set_current_win(b.win)
  vim.cmd("write")
  local QB = H.read(Q)
  need("G23 the control wrote the edit", QB ~= nil and QB:find('"y = 3"', 1, true) ~= nil)

  local n0 = #notes
  strike()
  need("G23 the guard blocks both notebooks", H.wait(8000, function() return blocked(a.nb) and blocked(b.nb) end),
    notice_of(a.nb) .. " / " .. notice_of(b.nb))
  H.wait(500)
  vim.api.nvim_set_current_win(a.win)
  vim.cmd("write")
  local PB = H.read(P)
  chk("G23 :w wrote the blocked notebook", PB ~= nil and not vim.bo[a.buf].modified
    and PB:find('"y = 3"', 1, true) ~= nil, "messages: " .. all_since(n0))
  local function masked(t) return t and (t:gsub('"id": "[^"]*"', '"id": "X"')) end
  chk("G23 the file equals the control's, ids apart", masked(PB) == masked(QB), first_diff(masked(QB), masked(PB)))
  check_file("the blocked notebook's", P)
  chk("G23 no error", #level_since(n0, ERROR) == 0, bad_since(n0))
  reset_world()
end)

-- ── cleanup ─────────────────────────────────────────────────────────────────
G.finish()
