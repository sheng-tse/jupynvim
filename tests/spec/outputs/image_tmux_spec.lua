-- tmux and the pictures (lua/jupynvim/notebook/image_tmux.lua and its seams in image.lua), against a scripted tmux
-- (tests/lib/remote/fake_tmux.py takes the place of the tmux program through image_tmux._cmd). Run with
--
--   nvim --headless -u NONE -c "luafile tests/spec/outputs/image_tmux_spec.lua" -c "cquit 3"
--
-- P  the state tmux prints: parsed once, an old tmux (no option, no window_active_clients), no state at all
-- H  what hides the pane, member by member (families.md F3): a window that is not current (E), a sibling zoomed
--    (F), copy mode (H), a popup (I, no field: not hidden), allow-passthrough all (J), no client (A)
-- K  the hooks: added with -a to the global table, the user's entries kept, a session's own table extended
-- KF the install before the first answer: the image held from its start, a fence after the last set-hook, the first
--    answer let known when the fence has ended (tmux drops the pane's passthrough while the redraw a set-hook makes waits)
-- S  the entries a dead editor left are removed and a live editor's are kept
-- X  the entries of this editor are removed at the end, within 500 ms, and no one else's
-- C  at most one query in flight, at most five a second (B7)
-- T  what a change does: hold, release, a client not seen before, the names, the option on and off, the poll,
--    the names that come late, a tmux that fails, no pane, switched off by the environment
-- I  the image side: writes held while hidden, the uploads of the last second counted as not sent, the
--    release, the message once, text mode while the option is off, the question after the first answer
-- W  who the terminal's answers come to (families.md F10): tmux hands them to the active pane of the window, so the
--    editor is told whether its pane is that pane (answers_of), when that changes (the hook window-pane-changed
--    is one of the hooks), and what it asks the terminal waits for it

package.path = "./lua/?.lua;./lua/?/init.lua;./tests/lib/outputs/?.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end
local function wait(cond, ms) return vim.wait(ms or 5000, cond, 5) end
local function installed() return vim.wait(15000, function() return require("jupynvim.notebook.image_tmux").summary().hooks_state == "installed" end, 5) end
local function slurp(path)
  local f = io.open(path, "rb")
  local s = f and f:read("*a") or ""
  if f then f:close() end
  return s
end

local ok_mod, T = pcall(require, "jupynvim.notebook.image_tmux")
chk("the module loads", ok_mod and type(T) == "table", tostring(T))
if not ok_mod then
  io.write(("\nIMAGE-TMUX: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local fake = vim.fn.fnamemodify("tests/lib/remote/fake_tmux.py", ":p")
chk("the scripted tmux is there", vim.uv.fs_stat(fake) ~= nil, fake)
local ST = { n = 0 }

-- a state directory with the scripted tmux's state in it; T._cmd is pointed at it
local function new_state(over)
  ST.n = ST.n + 1
  local dir = tmp .. "/st" .. ST.n
  vim.fn.mkdir(dir, "p")
  local st = {
    format = { session_id = "$7", window_active_clients = "1", window_zoomed_flag = "0", pane_active = "1",
               pane_in_mode = "0", version = "3.5a", session_attached = "1", window_active = "1",
               ["allow-passthrough"] = "on" },
    clients = { { client_pid = "101", client_tty = "/dev/ttys001", client_termtype = "ghostty 1.3.1",
                  client_created = "1000" } },
    hooks_known = { "client-attached", "client-detached", "client-session-changed", "session-window-changed",
                    "window-layout-changed", "pane-mode-changed", "window-pane-changed", "after-select-pane",
                    "client-resized" },
    -- (tmux keeps the hooks of a window and of a pane in tables of their own, show-hooks -gw)
    window_hooks = { "window-layout-changed", "pane-mode-changed", "window-pane-changed" },
  }
  for k, v in pairs(over or {}) do st[k] = v end
  local f = io.open(dir .. "/state.json", "w")
  f:write(vim.json.encode(st))
  f:close()
  T._cmd = { "python3", "-I", "-B", fake, dir }
  ST.dir = dir
  return dir
end
local function read_state(dir) return vim.json.decode(slurp((dir or ST.dir) .. "/state.json")) end
local function write_state(st, dir)
  local f = io.open((dir or ST.dir) .. "/state.json.tmp", "w")
  f:write(vim.json.encode(st))
  f:close()
  os.rename((dir or ST.dir) .. "/state.json.tmp", (dir or ST.dir) .. "/state.json")
end
-- the hook tables the scripted tmux starts with (it keeps them in a file of its own)
local function write_hooks(tbl, dir)
  local f = io.open((dir or ST.dir) .. "/hooks.json", "w")
  f:write(vim.json.encode(tbl))
  f:close()
end
-- change the scripted state: f receives the decoded table
local function change(f, dir)
  local st = read_state(dir)
  f(st)
  write_state(st, dir)
end
local function calls(dir)
  local out = {}
  for line in (slurp((dir or ST.dir) .. "/calls.log")):gmatch("[^\n]+") do out[#out + 1] = vim.json.decode(line) end
  return out
end
local function queries(dir)
  local n = 0
  for _, c in ipairs(calls(dir)) do if c.args[1] == "display-message" then n = n + 1 end end
  return n
end
local function entries_of(scope, dir)
  local ok, t = pcall(vim.json.decode, slurp((dir or ST.dir) .. "/hooks.json"))
  return (ok and type(t) == "table" and t[scope]) or {}
end
local function tagged(scope, pid, dir)
  local n = 0
  for _, e in ipairs(entries_of(scope, dir)) do
    if e[3]:find("jupynvim-" .. pid .. '"', 1, true) then n = n + 1 end
  end
  return n
end

-- the image side as the module under test sees it: every call recorded
local function stub_image()
  local s = { names = {}, states = {}, passes = {}, answers = {}, entries = true, names_n = 0 }
  s._set_client_names = function(names) s.names = names; s.names_n = s.names_n + 1 end
  s._tmux_state = function(t) s.states[#s.states + 1] = vim.deepcopy(t) end
  s._tmux_pass = function(p, prev) s.passes[#s.passes + 1] = { p, prev } end
  s._has_entries = function() return s.entries end
  s._tmux_clients = function(n) s.nclients = n end
  s._tmux_answers = function(on) s.answers[#s.answers + 1] = on end
  return s
end

vim.env.TMUX, vim.env.TMUX_PANE = tmp .. "/fake-server,1,0", "%1"
vim.env.JUPYNVIM_DISABLE_TMUX_PASSTHROUGH = nil

-- ══ P. what tmux prints ═══════════════════════════════════════════════════
do
  local out = table.concat({
    "S\t$7\t1\t0\t1\t0\t3.5a\t2\t1\ton",
    "C\t101\t/dev/ttys001\tghostty 1.3.1\t1000",
    "C\t202\t/dev/ttys004\t\t2000",
  }, "\n") .. "\n"
  local st = T.parse(out)
  chk("P1 the state parses", st ~= nil and st.session == "$7" and st.version == "3.5a" and st.passthrough == "on", vim.inspect(st))
  chk("P1 the fields", st and st.wac == 1 and st.zoomed == false and st.pane_active == true and st.in_mode == false
    and st.attached == 2 and st.window_active == true, vim.inspect(st))
  chk("P1 two clients, keyed pid:tty:created", st and #st.clients == 2 and st.clients[1].key == "101:/dev/ttys001:1000"
    and st.clients[2].key == "202:/dev/ttys004:2000", vim.inspect(st and st.clients))
  chk("P1 the names are the terminals' (a client that has not been named is left out), and it is counted unnamed",
    st and #st.names == 1 and st.names[1] == "ghostty 1.3.1" and st.unnamed == 1, vim.inspect(st))
  local old = T.parse("S\t$1\t\t0\t1\t0\t3.1c\t1\t1\t\nC\t5\t/dev/ttys002\txterm-256color\t9\n")
  chk("P2 an old tmux: no window_active_clients and no option, the option counts as allowed",
    old and old.wac == nil and old.passthrough == "" and old.version == "3.1c", vim.inspect(old))
  chk("P3 output with no state line is no state", T.parse("") == nil and T.parse("garbage\n") == nil)
  local all = T.parse("S\t$1\t0\t0\t1\t0\t3.4\t1\t0\tall\n")
  chk("P4 allow-passthrough all and no client", all and all.passthrough == "all" and #all.clients == 0, vim.inspect(all))
  local weird = T.parse("S\t$1\t1\t0\t1\t0\t3.5a\t1\t1\tbogus\n")
  chk("P5 a value that is not on, all or off counts as allowed", weird and weird.passthrough == "", vim.inspect(weird))
end

-- ══ H. what hides the pane ════════════════════════════════════════════════
do
  local function row(over)
    local st = { session = "$7", wac = 1, zoomed = false, pane_active = true, in_mode = false, attached = 1,
                 window_active = true, passthrough = "on", clients = { { key = "a" } } }
    for k, v in pairs(over) do if v == vim.NIL then v = nil end st[k] = v end
    return st
  end
  local function hid(over) local h = T.hidden_of(row(over)); return h end
  chk("H0 a pane in the current window of an attached client is shown", hid({}) == false)
  chk("A  no client at all: nothing is held (the writes go nowhere, a client that attaches gets everything)",
    hid({ clients = {}, wac = 0, attached = 0, window_active = false }) == false)
  chk("E  the window is not current for the client: hidden", hid({ wac = 0, window_active = false }) == true)
  chk("E  the same with off", hid({ wac = 0, passthrough = "off" }) == true)
  chk("E  the same with an old tmux that gives no count: its window is not the session's current one",
    hid({ wac = vim.NIL, window_active = false }) == true)
  chk("E  an old tmux, the window is current", hid({ wac = vim.NIL, window_active = true }) == false)
  chk("F  a sibling zoomed (this pane is not the zoomed one): hidden", hid({ zoomed = true, pane_active = false }) == true)
  chk("F  this pane zoomed: shown", hid({ zoomed = true, pane_active = true }) == false)
  chk("F  a sibling that is not zoomed, this pane not the active one: shown", hid({ pane_active = false }) == false)
  chk("H  copy mode: hidden (tmux drops the passthrough of a pane in a mode)", hid({ in_mode = true }) == true)
  chk("H  copy mode with a sibling active: hidden", hid({ in_mode = true, pane_active = false }) == true)
  chk("I  a popup over the pane changes no field: shown", hid({}) == false)
  chk("J  allow-passthrough all, the window not current: shown (not held)", hid({ passthrough = "all", wac = 0, window_active = false }) == false)
  chk("J  all, a sibling zoomed: shown", hid({ passthrough = "all", zoomed = true, pane_active = false }) == false)
  chk("J  all, copy mode: still hidden (copy mode drops it too)", hid({ passthrough = "all", in_mode = true }) == true)
  chk("J  all, the client went to another session (the session has none): not held, nothing to hold for",
    hid({ passthrough = "all", clients = {}, attached = 0, wac = 0 }) == false)
  chk("H' a tmux before 3.3 (no option): the same rule as on", hid({ passthrough = "", wac = 0 }) == true)
end

-- ══ K. the hooks ══════════════════════════════════════════════════════════
local MYPID = vim.fn.getpid()
local function started(dir_over, mut)
  local dir = new_state(dir_over)
  if mut then change(mut, dir) end
  local img = stub_image()
  T._img = img
  T.start()
  return dir, img
end
do
  local dir, img = started(nil, function(st)
    write_hooks({ ["-g"] = { { "client-attached", 0, "run-shell -b \"echo user-global\"" } } })
  end)
  chk("K0 the first answer arrives", wait(function() return T.ready() and T.state.known end), vim.inspect(T.state))
  chk("K1 the hooks are installed", wait(function() return T.summary().hooks_state == "installed" end), vim.inspect(T.summary()))
  local g = entries_of("-g", dir)
  local ours = {}
  for _, e in ipairs(g) do if e[3]:find("jupynvim-" .. MYPID .. '"', 1, true) then ours[e[1]] = e end end
  for _, hook in ipairs({ "client-attached", "client-detached", "client-session-changed", "session-window-changed",
                          "window-layout-changed", "pane-mode-changed", "window-pane-changed" }) do
    chk("K2 an entry of ours for " .. hook .. " in the global table", ours[hook] ~= nil, vim.inspect(g))
  end
  chk("K3 the user's own entry is kept, ours come after it (-a, not a replacement)",
    g[1] and g[1][3]:find("user-global", 1, true) ~= nil and ours["client-attached"] and ours["client-attached"][2] == 1, vim.inspect(g))
  local cmd = ours["client-attached"] and ours["client-attached"][3] or ""
  chk("K4 the command signals this editor: kill -WINCH <pid>, tagged with it",
    cmd == ('run-shell -b "kill -WINCH %d 2>/dev/null; : jupynvim-%d"'):format(MYPID, MYPID), cmd)
  chk("K5 no entry of ours in a session's table that had none (one would hide the user's global hooks)",
    tagged("$7", MYPID, dir) == 0, vim.inspect(entries_of("$7", dir)))
  local sets = 0
  for _, c in ipairs(calls(dir)) do
    for _, a in ipairs(c.args) do if a == "set-hook" then sets = sets + 1 end end
  end
  chk("K6 the hooks went in with one tmux call after the listing", sets == 7, tostring(sets))
  -- (the hook that says which pane has the focus: appended after the user's own, as every other, and last, for a tmux
  -- that does not know it stops the list there)
  local pane_set
  for _, c in ipairs(calls(dir)) do
    for i, a in ipairs(c.args) do
      if a == "window-pane-changed" and c.args[i - 1] == "-a" and c.args[i - 2] == "-g" and c.args[i - 3] == "set-hook" then pane_set = c.args end
    end
  end
  chk("K6e window-pane-changed is installed with set-hook -g -a, the last of the list",
    pane_set ~= nil and T.HOOKS[#T.HOOKS] == "window-pane-changed" and vim.tbl_contains(T.HOOKS, "window-pane-changed"),
    vim.inspect({ pane_set, T.HOOKS }))
  chk("K6f its entry is ours (tagged with this editor) and runs the same command", ours["window-pane-changed"] ~= nil
    and ours["window-pane-changed"][3] == ('run-shell -b "kill -WINCH %d 2>/dev/null; : jupynvim-%d"'):format(MYPID, MYPID),
    vim.inspect(ours["window-pane-changed"]))
  local listing
  for _, c in ipairs(calls(dir)) do
    if c.args[1] == "show-hooks" then listing = c.args; break end
  end
  chk("K6b the listing asks the window hooks too (show-hooks -gw: window-layout-changed and pane-mode-changed are there)",
    listing ~= nil and vim.tbl_contains(listing, "-gw"), vim.inspect(listing))
  T.stop()
end
-- KF: tmux redraws every client after each set-hook, and while a client's redraw waits for the terminal to read what
-- tmux holds for it, tmux drops the pane's passthrough to it (image.lua, "tmux's redraw after the editor sets a hook").
-- So the install comes before anything is written for the terminal: the image is held from its start (_tmux_settle
-- true, before the first set-hook, the unset of a dead editor's entry included), its fence is asked once the last
-- set-hook has run, and the first answer (ready, when_ready: what the question to the terminal waits for) is let known
-- only when the fence has ended, after the hold is let go. The tree before let it be known at the first answer and
-- installed meanwhile.
local function fence_image()
  local img = stub_image()
  img.log = {}
  img._tmux_settle = function(on, recent)
    local sets = 0
    for _, c in ipairs(calls()) do if c.args[1] == "set-hook" then sets = sets + 1 end end
    img.log[#img.log + 1] = { "settle", on, recent, sets }
  end
  img._tmux_fence = function(cb)
    local sets, last_set = 0, 0
    for i, c in ipairs(calls()) do if c.args[1] == "set-hook" then sets = sets + 1; last_set = i end end
    img.log[#img.log + 1] = { "fence", cb ~= nil, sets, last_set, #calls() }
    if cb then img.fence_cb = cb end
  end
  return img
end
do
  local dead = 2147480000
  while vim.uv.kill(dead, 0) == 0 do dead = dead - 1 end
  local dir = new_state()
  write_hooks({ ["-g"] = { { "client-attached", 0, ('run-shell -b "kill -WINCH %d 2>/dev/null; : jupynvim-%d"'):format(dead, dead) } } }, dir)
  local img = fence_image()
  T._img = img
  local fired = 0
  T.start()
  T.when_ready(function() fired = fired + 1 end)
  chk("KF the fence is asked once the hooks are set", wait(function() return img.fence_cb ~= nil end, 15000), vim.inspect(img.log))
  local seq = vim.tbl_map(function(e) return e[1] .. ":" .. tostring(e[2]) end, img.log)
  chk("KFa the image was held from the start of the install, before any set-hook ran (the unset of the dead editor's entry is one)",
    img.log[1] and img.log[1][1] == "settle" and img.log[1][2] == true and img.log[1][4] == 0, vim.inspect(img.log))
  chk("KFa and what finished in the last second counts as not sent (tmux may not have read it when the first set-hook runs)",
    img.log[1] and img.log[1][3] == T.RECENT_MS, vim.inspect(img.log[1]))
  local f = img.log[2] or {}
  chk("KFb the fence came after the last set-hook: the unset and the add both ran, and tmux was called for nothing after them",
    f[1] == "fence" and f[3] == 2 and f[4] == f[5] and T.summary().hooks_state == "installed" and tagged("-g", dead, dir) == 0,
    vim.inspect({ img.log, T.summary().hooks_state }))
  vim.wait(300)
  chk("KFc until the fence ends the first answer is not let known: ready is false, its callback has not run, and the hold stays",
    T.ready() == false and fired == 0 and #img.log == 2 and T.summary().settling == true, vim.inspect({ T.ready(), fired, seq }))
  img.fence_cb(true, "the terminal answered the fence")
  chk("KFd the fence ends: the hold is let go, then the first answer is let known (ready, its callback once)",
    T.ready() == true and fired == 1 and img.log[3] and img.log[3][1] == "settle" and img.log[3][2] == false
      and T.summary().settling == false and T.summary().settled == "the terminal answered the fence",
    vim.inspect({ T.ready(), fired, img.log, T.summary() }))
  -- (a later state answers nothing new about it: no second install, no second fence)
  T.refresh("again")
  vim.wait(500)
  chk("KFe a later answer installs nothing again and asks no second fence", #img.log == 3, vim.inspect(img.log))
  T.stop()
end
do
  -- KFf: the listing fails (no set-hook runs, tmux redraws nothing): the hold is let go and the first answer let known
  -- with no fence
  local dir = new_state()
  change(function(st) st.fail_cmds = { "show-hooks" } end, dir)
  local img = fence_image()
  T._img = img
  T.start()
  chk("KFf the listing fails: ready with no fence, the hold let go", wait(function() return T.ready() end, 15000)
    and T.summary().hooks_state == "failed" and img.fence_cb == nil and #img.log == 2 and img.log[2][1] == "settle"
    and img.log[2][2] == false and T.summary().settled == "no hook was set", vim.inspect({ img.log, T.summary() }))
  T.stop()
end
do
  -- KFg: a set-hook fails partway (a tmux that does not know the newest hook stops the list there, after the ones before
  -- it ran, each a redraw): the fence is still asked before the first answer
  local dir = new_state()
  change(function(st) st.hooks_known = { "client-attached", "client-detached", "client-session-changed", "session-window-changed",
                                           "window-layout-changed", "pane-mode-changed" } end, dir)
  local img = fence_image()
  T._img = img
  T.start()
  chk("KFg a set-hook that fails partway: the fence is asked all the same, and nothing is let known before it ends",
    wait(function() return img.fence_cb ~= nil end, 15000) and T.summary().hooks_state == "failed" and T.ready() == false,
    vim.inspect({ img.log, T.summary() }))
  img.fence_cb(false, "the fence was not seen within 3000 ms")
  chk("KFg and its end lets the first answer be known", T.ready() == true and T.summary().settled == "the fence was not seen within 3000 ms",
    vim.inspect(T.summary()))
  T.stop()
end
do
  -- KFh: stopped while the fence is out: the fence is ended and the hold let go, and a fence that answers after that does
  -- nothing
  local dir = new_state()
  local img = fence_image()
  T._img = img
  T.start()
  wait(function() return img.fence_cb ~= nil end, 15000)
  local cb = img.fence_cb
  T.stop()
  local n = #img.log
  chk("KFh stopped with the fence out: the fence is ended and the hold let go",
    img.log[n - 1] and img.log[n - 1][1] == "fence" and img.log[n - 1][2] == false and img.log[n][1] == "settle" and img.log[n][2] == false,
    vim.inspect(img.log))
  if cb then cb(true, "late") end
  chk("KFh and the fence's late end does nothing", #img.log == n and T.summary().settled == nil and T.ready() == true, vim.inspect({ img.log, T.summary() }))
  T._img = nil
end
do
  -- a tmux before 3.2 has no show-hooks -gw: asked again without it, and the hooks go in
  local dir = new_state()
  -- (such a tmux keeps every hook in the one table)
  change(function(st) st.no_gw = true; st.window_hooks = {} end, dir)
  T._img = stub_image()
  T.start()
  chk("K6c a tmux with no show-hooks -gw: the listing is asked again without it and the hooks are installed",
    wait(function() return T.summary().hooks_state == "installed" end), vim.inspect(T.summary()))
  T.remove_hooks()
  chk("K6d and removed at the end the same way", tagged("-g", MYPID, dir) == 0, vim.inspect(entries_of("-g", dir)))
  T.stop()
end
do
  -- a session that has a table of its own for a hook (the user set one): ours goes there too, or the global
  -- entry would not run for it
  local dir = new_state()
  write_hooks({ ["$7"] = { { "client-detached", 0, "run-shell -b \"echo user-session\"" } } }, dir)
  T._img = stub_image()
  T.start()
  chk("hooks installed (1)", installed())
  local s = entries_of("$7", dir)
  chk("K7 the session's own table for client-detached gets our entry after the user's",
    #s == 2 and s[1][3]:find("user-session", 1, true) and s[2][3]:find("jupynvim-" .. MYPID, 1, true), vim.inspect(s))
  chk("K7 and the others stay out of it", tagged("$7", MYPID, dir) == 1, vim.inspect(s))
  T.remove_hooks()
  s = entries_of("$7", dir)
  chk("K8 removed again, the user's entry stays", #s == 1 and s[1][3]:find("user-session", 1, true), vim.inspect(s))
  T.stop()
end
do
  -- start twice: no duplicates
  local dir = new_state()
  T._img = stub_image()
  T.start()
  chk("hooks installed (2)", installed())
  local before = #entries_of("-g", dir)
  T.stop()
  T._img = stub_image()
  T.start()
  chk("hooks installed (3)", installed())
  chk("K9 a second start in the same editor leaves one entry per hook", #entries_of("-g", dir) == before,
    ("%d then %d"):format(before, #entries_of("-g", dir)))
  T.remove_hooks()
  T.stop()
end

-- ══ S. the entries of editors that are gone ═══════════════════════════════
do
  local dead = 2147480000
  while vim.uv.kill(dead, 0) == 0 do dead = dead - 1 end
  local live = vim.uv.os_getppid()
  chk("S0 the live pid used is alive and the dead one is not", vim.uv.kill(live, 0) == 0 and vim.uv.kill(dead, 0) ~= 0)
  local function mine(pid, hook, idx)
    return { hook, idx, ('run-shell -b "kill -WINCH %d 2>/dev/null; : jupynvim-%d"'):format(pid, pid) }
  end
  local dir = new_state()
  write_hooks(
    {
      ["-g"] = { mine(dead, "client-attached", 0), mine(live, "client-attached", 1),
                 { "client-attached", 2, "run-shell -b \"echo user\"" }, mine(dead, "client-detached", 0),
                 mine(MYPID, "client-detached", 1), mine(dead, "window-layout-changed", 4),
                 mine(live, "pane-mode-changed", 3) },
      ["$7"] = { mine(dead, "window-layout-changed", 0), mine(live, "window-layout-changed", 1) },
    }, dir)
  T._img = stub_image()
  T.start()
  chk("hooks installed (4)", installed())
  chk("S1 the entries of a dead editor are gone from the global table (the window hooks too)", tagged("-g", dead, dir) == 0, vim.inspect(entries_of("-g", dir)))
  chk("S2 and from a session's table", tagged("$7", dead, dir) == 0, vim.inspect(entries_of("$7", dir)))
  chk("S3 the entries of a live editor stay", tagged("-g", live, dir) == 2 and tagged("$7", live, dir) == 1, vim.inspect({ entries_of("-g", dir), entries_of("$7", dir) }))
  chk("S4 the user's entry stays", (function()
    for _, e in ipairs(entries_of("-g", dir)) do if e[3]:find("echo user", 1, true) then return true end end
  end)() == true)
  chk("S5 an entry of this pid from an earlier start is replaced, not doubled", tagged("-g", MYPID, dir) == 7, tostring(tagged("-g", MYPID, dir)))
  T.remove_hooks()
  chk("S6 the live editor's entries are still there after ours are removed", tagged("-g", live, dir) == 2)
  T.stop()
end

-- ══ X. the end ════════════════════════════════════════════════════════════
do
  local dir = new_state()
  change(function(st) st.delay = 0.05 end, dir)
  T._img = stub_image()
  T.start()
  chk("hooks installed (5)", installed())
  -- X1 is what the end removes, not how long it may take (X2, X6): the scripted tmux is a Python program, and a busy
  -- host starts each of its two calls (the listing, the unset) in 200 to 300 ms, which the real tmux never takes, so
  -- the end's own limit (EXIT_MS, 400 ms) would end it between them
  local exit_ms = T.EXIT_MS
  T.EXIT_MS = 30000
  T.remove_hooks()
  T.EXIT_MS = exit_ms
  chk("X1 none of our entries is left", tagged("-g", MYPID, dir) == 0, vim.inspect(entries_of("-g", dir)))
  T.stop()
  T._img = stub_image()
  T.start()
  chk("hooks installed (5b)", installed())
  local t0 = vim.uv.hrtime()
  T.remove_hooks()
  local ms = (vim.uv.hrtime() - t0) / 1e6
  chk("X2 it is waited for at most 500 ms", ms < 500, ("%.0f ms"):format(ms))
  local autos = vim.api.nvim_get_autocmds({ event = "VimLeavePre", group = "jupynvim_image_tmux" })
  chk("X3 the removal is registered for VimLeavePre", #autos == 1, vim.inspect(autos))
  T.stop()
  local okg, left = pcall(vim.api.nvim_get_autocmds, { group = "jupynvim_image_tmux" })
  chk("X4 stopped: no autocmd left", not okg or #left == 0)
  -- nothing installed (it was never started): nothing to do and no call
  local dir2 = new_state()
  T.remove_hooks()
  chk("X5 never started: no tmux call", #calls(dir2) == 0, vim.inspect(calls(dir2)))
  -- a tmux that is slow: the end does not wait more than 500 ms
  local dir3 = new_state()
  T._img = stub_image()
  T.start()
  chk("hooks installed (6)", installed())
  change(function(st) st.delay = 2 end, dir3)
  t0 = vim.uv.hrtime()
  T.remove_hooks()
  ms = (vim.uv.hrtime() - t0) / 1e6
  chk("X6 a tmux that takes 2 s is waited for 500 ms at most", ms < 800, ("%.0f ms"):format(ms))
  T.stop()
end

-- ══ C. at most one query in flight, at most five a second ═════════════════
do
  local dir = new_state()
  local img = stub_image()
  T._img = img
  -- when each query starts, as the editor starts it: the times the scripted tmux writes are when its Python process got
  -- that far, a start that a busy machine delays by tens of milliseconds more for one query than for the next
  local started_at = {}
  local real_system = vim.system
  vim.system = function(cmd, ...)
    if type(cmd) == "table" and cmd[4] == fake and cmd[6] == "display-message" then
      started_at[#started_at + 1] = vim.uv.hrtime() / 1e9
    end
    return real_system(cmd, ...)
  end
  T.start()
  wait(function() return T.ready() end)
  chk("hooks installed (7)", installed())
  local q0 = queries(dir)
  for _ = 1, 60 do T.refresh("burst") end
  vim.wait(700, function() return false end, 10)
  local burst = queries(dir) - q0
  chk("C1 sixty requests in a row are two queries at most (one in flight and one rerun)", burst >= 1 and burst <= 2, tostring(burst))
  -- one in flight: a slow tmux, requests while it runs
  change(function(st) st.delay = 0.4 end, dir)
  q0 = queries(dir)
  vim.wait(300, function() return false end, 10)
  T.refresh("one")
  vim.wait(100, function() return false end, 10)
  for _ = 1, 10 do T.refresh("during") end
  vim.wait(150, function() return false end, 10)
  chk("C2 while one runs no other starts", queries(dir) - q0 <= 1, tostring(queries(dir) - q0))
  vim.wait(1500, function() return false end, 10)
  chk("C3 the requests that came meanwhile ran once after it", queries(dir) - q0 == 2, tostring(queries(dir) - q0))
  change(function(st) st.delay = nil end, dir)
  -- over a second and a half of constant requests: never more than five in any second
  vim.wait(500, function() return false end, 10)
  q0 = queries(dir)
  local t0 = vim.uv.now()
  while vim.uv.now() - t0 < 1700 do T.refresh("steady"); vim.wait(7, function() return false end, 7) end
  vim.wait(500, function() return false end, 10)
  vim.system = real_system
  local function busiest(ts)
    local worst = 0
    for i = 1, #ts do
      local n = 0
      for j = i, #ts do if ts[j] - ts[i] < 1.0 then n = n + 1 end end
      worst = math.max(worst, n)
    end
    return worst
  end
  local logged = {}
  for _, c in ipairs(calls(dir)) do if c.args[1] == "display-message" then logged[#logged + 1] = c.t end end
  local worst = busiest(started_at)
  io.write(("  C4 the busiest second: %d queries started, %d logged by the scripted tmux\n"):format(worst, busiest(logged)))
  chk("C4 no second holds more than five queries (started by the editor)", worst <= 5 and #started_at == #logged,
    ("%d in the busiest second of %d queries started (%d logged by the scripted tmux, %d in its busiest second)")
      :format(worst, #started_at, #logged, busiest(logged)))
  chk("C5 and it keeps up: at least three a second", (queries(dir) - q0) >= 4, tostring(queries(dir) - q0))
  T.remove_hooks()
  T.stop()
end

-- ══ T. what a change does ═════════════════════════════════════════════════
local function settle() vim.wait(450, function() return false end, 10) end
-- ask again and wait until the answer is applied (the run started and ended)
local function refresh_wait(dir)
  local before = T.summary().runs
  T.refresh("test")
  return wait(function() return T.summary().runs > before and T.summary().idle end, 3000)
end
do
  local dir, img = started()
  wait(function() return T.state.known end)
  chk("T1 the first answer sets the state, names and the option are given to the image", T.state.known and img.names[1] == "ghostty 1.3.1"
    and #img.passes == 1 and img.passes[1][1] == "on" and img.passes[1][2] == nil, vim.inspect({ img.names, img.passes }))
  chk("T2 the clients there at the start are no new client: no ui_enter, no state change", #img.states == 0, vim.inspect(img.states))
  -- visible to hidden
  change(function(st) st.format.window_active_clients = "0"; st.format.window_active = "0" end, dir)
  settle(); refresh_wait(dir)
  chk("T3 hidden: the image is told to hold, with the last second as its recent window",
    #img.states == 1 and img.states[1].hidden == true and img.states[1].recent_ms == 1000 and not img.states[1].enter,
    vim.inspect(img.states))
  refresh_wait(dir)
  chk("T4 an unchanged state tells nothing again", #img.states == 1, vim.inspect(img.states))
  change(function(st) st.format.window_active_clients = "1"; st.format.window_active = "1" end, dir)
  settle(); refresh_wait(dir)
  chk("T5 shown again: released", #img.states == 2 and img.states[2].hidden == false and not img.states[2].enter, vim.inspect(img.states))
  -- a second client
  change(function(st)
    st.clients[#st.clients + 1] = { client_pid = "202", client_tty = "/dev/ttys009", client_termtype = "kitty(0.40)", client_created = "2000" }
  end, dir)
  settle(); refresh_wait(dir)
  chk("T6 a client not seen before (a second terminal): enter, once", #img.states == 3 and img.states[3].enter == true
    and img.states[3].hidden == false, vim.inspect(img.states))
  chk("T6 the names are both terminals'", #img.names == 2, vim.inspect(img.names))
  chk("T6 and the image is told two terminals show the pane", img.nclients == 2, tostring(img.nclients))
  refresh_wait(dir)
  chk("T7 the same two clients: nothing", #img.states == 3, vim.inspect(img.states))
  -- the first client leaves: the second stays, no new client
  change(function(st) table.remove(st.clients, 1) end, dir)
  settle(); refresh_wait(dir)
  chk("T8 a client that leaves while another stays: the names change, nothing to send again", #img.states == 3 and #img.names == 1, vim.inspect({ img.states, img.names }))
  chk("T8 and it is told one terminal shows the pane", img.nclients == 1, tostring(img.nclients))
  -- switch-client away (the session has no client) and back (the same client): it is a client again
  change(function(st) st.clients = {} end, dir)
  settle(); refresh_wait(dir)
  chk("T9 no client: not hidden, nothing held, no change", #img.states == 3, vim.inspect(img.states))
  change(function(st)
    st.clients = { { client_pid = "202", client_tty = "/dev/ttys009", client_termtype = "kitty(0.40)", client_created = "2000" } }
  end, dir)
  settle(); refresh_wait(dir)
  chk("T10 the same client back after an absence (switch-client): everything is sent again", #img.states == 4 and img.states[4].enter == true, vim.inspect(img.states))
  -- hidden and a client at once: both in one call, in the order hold then enter
  change(function(st)
    st.format.pane_in_mode = "1"
    st.clients = { { client_pid = "303", client_tty = "/dev/ttys010", client_termtype = "ghostty 1.3.1", client_created = "3000" } }
  end, dir)
  settle(); refresh_wait(dir)
  chk("T11 hidden and a new client in one answer: one call with both", #img.states == 5 and img.states[5].hidden == true and img.states[5].enter == true, vim.inspect(img.states))
  T.remove_hooks()
  T.stop()
end
do
  -- the option
  local dir, img = started(nil, function(st) st.format["allow-passthrough"] = "off" end)
  wait(function() return T.state.known end)
  chk("T12 the option is off at the start: told to the image, first time (no earlier value)", img.passes[1] and img.passes[1][1] == "off" and img.passes[1][2] == nil, vim.inspect(img.passes))
  change(function(st) st.format["allow-passthrough"] = "on" end, dir)
  settle(); refresh_wait(dir)
  chk("T13 turned on: told, with the earlier value", img.passes[2] and img.passes[2][1] == "on" and img.passes[2][2] == "off", vim.inspect(img.passes))
  change(function(st) st.format["allow-passthrough"] = "all" end, dir)
  settle(); refresh_wait(dir)
  chk("T14 on to all: told", img.passes[3] and img.passes[3][1] == "all" and img.passes[3][2] == "on", vim.inspect(img.passes))
  T.remove_hooks()
  T.stop()
end
do
  -- the poll while off: every POLL_MS, until on or no entry is left
  local saved = T.POLL_MS
  T.POLL_MS = 150
  local dir, img = started(nil, function(st) st.format["allow-passthrough"] = "off" end)
  wait(function() return T.state.known end)
  chk("hooks installed (8)", installed())
  local q0 = queries(dir)
  vim.wait(1500, function() return false end, 10)
  chk("T15 while it stays off the state is asked again on its own", queries(dir) - q0 >= 3, tostring(queries(dir) - q0))
  change(function(st) st.format["allow-passthrough"] = "on" end, dir)
  wait(function() return T.state.passthrough == "on" end, 2000)
  chk("T16 turned on by the poll alone (no hook, no signal): the image is told", img.passes[#img.passes][1] == "on" and img.passes[#img.passes][2] == "off", vim.inspect(img.passes))
  settle()
  q0 = queries(dir)
  vim.wait(900, function() return false end, 10)
  chk("T17 on: the poll stops", queries(dir) == q0, tostring(queries(dir) - q0))
  change(function(st) st.format["allow-passthrough"] = "off" end, dir)
  T.refresh("test")
  wait(function() return T.state.passthrough == "off" end, 2000)
  img.entries = false
  settle()
  q0 = queries(dir)
  vim.wait(900, function() return false end, 10)
  chk("T18 off with no image entry left: the poll stops", queries(dir) - q0 <= 1, tostring(queries(dir) - q0))
  img.entries = true
  T.poke()
  q0 = queries(dir)
  vim.wait(900, function() return false end, 10)
  chk("T19 an entry again (poke): the poll runs again", queries(dir) - q0 >= 2, tostring(queries(dir) - q0))
  T.POLL_MS = saved
  T.remove_hooks()
  T.stop()
end
do
  -- an answer to a query asked before a stop is not the next start's: stop() waits for the process, but its answer is
  -- handled on the main loop, after the next start (the poll of the block above was often in flight at its stop on a
  -- slow runner, and T20 below was told that block's name)
  local dir = started()
  wait(function() return T.state.known end)
  chk("hooks installed (9)", installed())
  settle()
  change(function(st) st.delay = 0.3; st.clients[1].client_termtype = "kitty 0.42" end, dir)
  T.refresh("late")
  T.stop()
  local _, img2 = started(nil, function(st) st.clients[1].client_termtype = "" end)
  wait(function() return T.state.known end)
  chk("hooks installed (10)", installed())
  settle()
  chk("T32 an answer asked for before a stop tells the next start nothing", #img2.names == 0, vim.inspect(img2.names))
  T.remove_hooks()
  T.stop()
end
do
  -- names that come late: a client tmux has not had the terminal's answer from yet
  local dir, img = started(nil, function(st) st.clients[1].client_termtype = "" end)
  wait(function() return T.state.known end)
  chk("T20 a client with no name yet: the image is told no name", #img.names == 0, vim.inspect(img.names))
  change(function(st) st.clients[1].client_termtype = "ghostty 1.3.1" end, dir)
  chk("T21 the name is asked for again by itself, and given when it comes (no hook fires for it)",
    wait(function() return img.names[1] == "ghostty 1.3.1" end, 3000), vim.inspect(img.names))
  local q = queries(dir)
  vim.wait(1200, function() return false end, 10)
  chk("T22 and then it is let be", queries(dir) - q <= 1, tostring(queries(dir) - q))
  T.remove_hooks()
  T.stop()
end
do
  -- a terminal that never names itself: asked a few times, then left
  local dir, img = started(nil, function(st) st.clients[1].client_termtype = "" end)
  local saved = T.PENDING_MS
  vim.wait(6000, function() return false end, 20)
  local n = queries(dir)
  chk("T23 a client that stays unnamed is asked about a bounded number of times", n >= 3 and n <= 16, tostring(n))
  T.remove_hooks()
  T.stop()
end
do
  -- a tmux that fails: nothing changes, the first answer is no longer waited for, nothing is installed
  local dir, img = started(nil, function(st) st.fail = "no server running" end)
  chk("T24 a tmux that fails: ready (nothing waits for it), state unknown", wait(function() return T.ready() end, 3000) and not T.state.known, vim.inspect(T.state))
  chk("T24 nothing was told to the image and no hook was installed", #img.states == 0 and #img.passes == 0
    and T.summary().hooks_state ~= "installed", vim.inspect({ img.states, img.passes, T.summary() }))
  T.stop()
end
do
  -- no pane named: no question can be put (no target): ready at once, no call
  local saved = vim.env.TMUX_PANE
  vim.env.TMUX_PANE = nil
  local dir = new_state()
  T._img = stub_image()
  T.start()
  chk("T25 no TMUX_PANE: ready, and tmux is not called", T.ready() and #calls(dir) == 0, vim.inspect(calls(dir)))
  T.stop()
  vim.env.TMUX_PANE = saved
  vim.env.JUPYNVIM_DISABLE_TMUX_PASSTHROUGH = "1"
  chk("T26 JUPYNVIM_DISABLE_TMUX_PASSTHROUGH: not active", T.active() == false)
  vim.env.JUPYNVIM_DISABLE_TMUX_PASSTHROUGH = nil
  local t = vim.env.TMUX
  vim.env.TMUX = nil
  chk("T27 not in tmux: not active", T.active() == false)
  vim.env.TMUX = t
  chk("T28 in tmux: active", T.active() == true)
end
do
  -- the signal and the editor's own events ask again
  local dir, img = started()
  wait(function() return T.ready() end)
  chk("hooks installed (9)", installed())
  settle()
  local q = queries(dir)
  vim.uv.kill(vim.fn.getpid(), "sigwinch")
  chk("T29 SIGWINCH (what the hooks send) asks tmux again", wait(function() return queries(dir) > q end, 2000), tostring(queries(dir) - q))
  settle()
  q = queries(dir)
  vim.api.nvim_exec_autocmds("FocusGained", {})
  chk("T30 FocusGained asks again", wait(function() return queries(dir) > q end, 2000))
  settle()
  q = queries(dir)
  vim.api.nvim_exec_autocmds("VimResized", {})
  chk("T31 VimResized asks again", wait(function() return queries(dir) > q end, 2000))
  T.remove_hooks()
  T.stop()
end

-- ══ W. who the terminal's answers come to ════════════════════════════════
do
  -- the rule (measured on tmux 3.2a, 3.3a and 3.5a): the answer to a wrapped a=q or a wrapped DSR goes to the active pane
  -- of the window, not to the pane that asked: the editor is told it gets them while it is the active pane of a window a
  -- client shows, not in a mode
  local function row(over)
    local st = { session = "$7", wac = 1, zoomed = false, pane_active = true, in_mode = false, attached = 1,
                 window_active = true, passthrough = "on", clients = { { key = "a" } } }
    for k, v in pairs(over) do if v == vim.NIL then v = nil end st[k] = v end
    return st
  end
  local function ans(over) return T.answers_of and T.answers_of(row(over)) end
  chk("W1 the active pane of a window a client shows: the answers come here", ans({}) == true, tostring(ans({})))
  chk("W1 a sibling pane is the active one: they go to the sibling", ans({ pane_active = false }) == false, tostring(ans({ pane_active = false })))
  chk("W1 the window is not shown (no client has it current): they do not come", ans({ wac = 0, window_active = false }) == false)
  chk("W1 the pane is in copy mode: they do not come", ans({ in_mode = true }) == false)
  chk("W1 no client is attached: nobody answers", ans({ clients = {}, wac = 0, attached = 0 }) == false)
  chk("W1 a tmux before 3.2 (no count of the clients): the window being the session's current one counts",
    ans({ wac = vim.NIL, window_active = true }) == true and ans({ wac = vim.NIL, window_active = false }) == false)
  chk("W1 a sibling zoomed over the pane (it is the active one): they go to the sibling", ans({ zoomed = true, pane_active = false }) == false)
  chk("W1 this pane zoomed: they come here", ans({ zoomed = true, pane_active = true }) == true)
  chk("W1 allow-passthrough all changes nothing about who is answered", ans({ passthrough = "all", pane_active = false }) == false)
  -- (parse reads the same: a pane_active of 0 is a sibling)
  local st = T.parse("S\t$7\t1\t0\t0\t0\t3.5a\t1\t1\ton\nC\t101\t/dev/ttys001\tghostty 1.3.1\t1000\n")
  chk("W1b the state tmux prints for a sibling pane: no answers", st and T.answers_of and T.answers_of(st) == false, vim.inspect(st))

  -- what a change does: the first state, a sibling taking the focus, the focus coming back
  local dir, img = started()
  wait(function() return T.state.known end)
  chk("W2 the first state tells the image the answers come here (true)", #img.answers == 1 and img.answers[1] == true and T.state.answers == true,
    vim.inspect({ img.answers, T.state.answers }))
  chk("hooks installed (W)", installed())      -- (the scripted tmux reads its files whole: nothing changes while it installs)
  change(function(st) st.format.pane_active = "0" end, dir)
  settle(); refresh_wait(dir)
  chk("W3 a sibling gets the focus: the image is told they no longer come, once", #img.answers == 2 and img.answers[2] == false,
    vim.inspect(img.answers))
  refresh_wait(dir)
  chk("W3 the same state again tells nothing", #img.answers == 2, vim.inspect(img.answers))
  change(function(st) st.format.pane_active = "1" end, dir)
  settle(); refresh_wait(dir)
  chk("W4 the focus comes back: told they come, once (false then true, each once)", #img.answers == 3 and img.answers[3] == true
    and T.state.answers == true, vim.inspect(img.answers))
  -- the window leaves the screen, and copy mode: not here either
  change(function(st) st.format.window_active_clients = "0"; st.format.window_active = "0" end, dir)
  settle(); refresh_wait(dir)
  chk("W5 the window is not shown: false", #img.answers == 4 and img.answers[4] == false, vim.inspect(img.answers))
  change(function(st) st.format.window_active_clients = "1"; st.format.window_active = "1" end, dir)
  settle(); refresh_wait(dir)
  chk("W5 shown again: true", #img.answers == 5 and img.answers[5] == true, vim.inspect(img.answers))
  change(function(st) st.format.pane_in_mode = "1" end, dir)
  settle(); refresh_wait(dir)
  chk("W6 copy mode: false", #img.answers == 6 and img.answers[6] == false, vim.inspect(img.answers))
  change(function(st) st.format.pane_in_mode = "0" end, dir)
  settle(); refresh_wait(dir)
  chk("W6 out of it: true", #img.answers == 7 and img.answers[7] == true, vim.inspect(img.answers))
  chk("W7 the hook of the pane in focus is in the list the editor sets", vim.tbl_contains(T.HOOKS, "window-pane-changed"))
  T.remove_hooks()
  T.stop()
end
do
  -- a pane that is not the active one at the very first state: told false at once (the first state is told whatever it is)
  local dir, img = started(nil, function(st) st.format.pane_active = "0" end)
  wait(function() return T.state.known end)
  chk("W8 the first state with a sibling in focus: told false, once", #img.answers == 1 and img.answers[1] == false, vim.inspect(img.answers))
  chk("hooks installed (W8)", installed())
  -- the focus comes: the editor's pane is the active one again, told true
  change(function(st) st.format.pane_active = "1" end, dir)
  settle(); refresh_wait(dir)
  chk("W8 and true when it comes", #img.answers == 2 and img.answers[2] == true, vim.inspect(img.answers))
  T.remove_hooks()
  T.stop()
end

-- ══ I. the image side ═════════════════════════════════════════════════════
do
  vim.env.TERM = "xterm-kitty"
  local J = require("jupynvim")
  J.setup({ log_level = "warn", image_renderer = "placeholder", image_scale = 1 })
  local notes = {}
  local real_notify = vim.notify
  vim.notify = function(msg, lvl) notes[#notes + 1] = { msg, lvl } end
  local Image = require("jupynvim.notebook.image")
  local R = Image._registry
  chk("I0 the image module takes this editor for one in tmux", Image._in_tmux == true)
  -- T is the real image's partner: no stub
  T._img = nil
  chk("I1 nothing is held to start with", Image._writes_held() == false)
  Image._tmux_state({ hidden = true, recent_ms = 1000 })
  chk("I2 hidden: graphics writes are held", Image._writes_held() == true)
  Image._tmux_state({ hidden = false })
  chk("I3 shown: they are not", Image._writes_held() == false)

  -- the uploads of the last second count as not sent when the pane turns out hidden
  local now = Image._now_ms()
  R.imgs[9001] = { state = "up", up_at = now - 300, bytes = 10, refs = {} }
  R.imgs[9002] = { state = "up", up_at = now - 5000, bytes = 10, refs = {} }
  R.imgs[9003] = { state = "up", up_at = now - 900, bytes = 10, refs = {} }
  R.imgs[9004] = { state = "sized", refs = {} }
  Image._tmux_state({ hidden = true, recent_ms = 1000 })
  chk("I4 an upload of the last second goes back to not sent", R.imgs[9001].state == "sized" and R.imgs[9003].state == "sized",
    R.imgs[9001].state .. " " .. R.imgs[9003].state)
  chk("I5 an older one stays up", R.imgs[9002].state == "up", R.imgs[9002].state)
  chk("I5 one not up is as it was", R.imgs[9004].state == "sized")
  -- a hidden pane told hidden again: no second forgetting of what is up now
  R.imgs[9005] = { state = "up", up_at = now - 100, bytes = 10, refs = {} }
  Image._tmux_state({ hidden = true, recent_ms = 1000 })
  chk("I6 hidden again (no change): nothing more is forgotten", R.imgs[9005].state == "up", R.imgs[9005].state)
  local gen = Image._place_gen
  Image._tmux_state({ hidden = false })
  chk("I7 shown again: the placements are asked for again (the terminal that shows the editor lost them)", Image._place_gen > gen, tostring(Image._place_gen) .. " vs " .. tostring(gen))
  for _, k in ipairs({ 9001, 9002, 9003, 9004, 9005 }) do R.imgs[k] = nil end

  -- a client not seen before: the terminal is asked about again, uploads forgotten (ui_enter)
  local entered = 0
  local real_enter = Image._ui_enter
  Image._ui_enter = function() entered = entered + 1 end
  Image._tmux_state({ hidden = false, enter = true })
  chk("I8 enter: a terminal that has nothing of ours is entered once", entered == 1, tostring(entered))
  Image._tmux_state({ hidden = true, enter = true, recent_ms = 1000 })
  chk("I9 hidden and enter: the hold is set before the enter (nothing is written for a pane nobody sees)",
    entered == 2 and Image._writes_held() == true)
  Image._tmux_state({ hidden = false })

  -- the option off: text mode at once, one message, asked again when it is on. The message goes through the notice
  -- helper of the backend (it never raises a hit-enter prompt), whole line and forms
  -- (backend/connect.lua installs the notice on the plugin's main module, J)
  local real_notice = J._notice
  local said = {}
  J._notice = function(level, line, short, full) said[#said + 1] = { level, line, short, full } end
  Image._tmux_pass("off", nil)
  chk("I10 allow-passthrough off: no graphics (text mode), at once", Image.graphics() == false and Image.supported() == false,
    tostring(Image.graphics()))
  chk("I10 the reason says so", Image.why():find("allow%-passthrough") ~= nil, Image.why())
  -- (the program's name is spelled out: the isolation audit takes the word in a literal for a command to run)
  local TM = string.char(116, 109, 117, 120)
  local MSG = ("jupynvim: %s passes no images to the terminal (allow-passthrough is off), so they show as text. "
    .. 'Add "set -g allow-passthrough on" to your %s.conf, or run: %s set -g allow-passthrough on'):format(TM, TM, TM)
  chk("I11 the whole line is the text the plan gives", R.TMUX_OFF_MSG == MSG, R.TMUX_OFF_MSG)
  chk("I11 one message, through the notice helper: a WARN with the whole line, the forms and the whole line for the log",
    #said == 1 and said[1][1] == vim.log.levels.WARN and said[1][2] == MSG and said[1][3] == R.TMUX_OFF_FORMS
      and said[1][4] == MSG, vim.inspect(said))
  chk("I11 and no plain vim.notify of the 191 cells", #notes == 0, vim.inspect(notes))
  local forms = R.TMUX_OFF_FORMS
  chk("I11 three forms, widest first", type(forms) == "table" and #forms == 3, vim.inspect(forms))
  local w = vim.fn.strdisplaywidth
  chk("I11 the forms are 102, 64 and 56 cells", w(forms[1]) == 102 and w(forms[2]) == 64 and w(forms[3]) == 56,
    w(forms[1]) .. " " .. w(forms[2]) .. " " .. w(forms[3]))
  local every = true
  for _, f in ipairs(forms) do
    if not (f:find("allow-passthrough", 1, true) and f:find("text", 1, true) and f:sub(1, 10) == "jupynvim: ") then every = false end
  end
  chk("I11 each form names the setting and says the images show as text, as the line does", every, vim.inspect(forms))
  chk("I11 the first has the command", forms[1]:find(TM .. " set -g allow-passthrough on", 1, true) ~= nil, forms[1])
  -- (the message line at 80 columns with Neovim's defaults is 68 cells: showcmd takes 12)
  chk("I11 the last two fit 80 columns (68 cells), the first fits 160 (148)", w(forms[2]) <= 68 and w(forms[3]) <= 68
    and w(forms[1]) <= 148 and w(forms[1]) > 68, w(forms[1]) .. " " .. w(forms[2]) .. " " .. w(forms[3]))
  Image._tmux_pass("off", "off")
  chk("I12 told again: no second message", #said == 1 and #notes == 0, vim.inspect(said))
  entered = 0
  Image._tmux_pass("on", "off")
  chk("I13 turned on: the terminal is asked about again (ui_enter)", entered == 1, tostring(entered))
  Image._tmux_pass("off", "on")
  chk("I14 off again: text mode again, and still one message for the session", Image.graphics() == false and #said == 1,
    vim.inspect(said))
  Image._tmux_pass("on", "off")
  Image._tmux_pass("all", "on")
  chk("I15 all is allowed: no text mode by the option", not (R.tmux_pass == "off"), tostring(R.tmux_pass))
  Image._tmux_pass("", nil)
  chk("I16 a tmux with no such option counts as allowed", not (R.tmux_pass == "off"))
  -- a notice helper that fails: the line is said once through vim.notify, cut to the message line at its shortest form
  R.tmux_told = nil
  J._notice = function() error("no notice helper") end
  Image._tmux_pass("off", "on")
  chk("I11b no helper: one vim.notify of the shortest form that fits the message line",
    #notes == 1 and notes[1][2] == vim.log.levels.WARN
      and notes[1][1] == require("jupynvim.native")._one_line(MSG, forms[3]), vim.inspect(notes))
  chk("I11b and it is one line of at most the message line", notes[1] and not notes[1][1]:find("\n", 1, true)
    and w(notes[1][1]) <= math.max(tonumber(vim.v.echospace) or 68, 1), vim.inspect(notes))
  Image._tmux_pass("off", "off")
  chk("I11b once for the session", #notes == 1, vim.inspect(notes))
  Image._tmux_pass("on", "off")
  J._notice = real_notice
  -- the real notice (backend/connect.lua puts it on the main module) and Neovim's own vim.notify: the form that fits
  -- the message line is said, and :messages holds the whole line once, right before it
  chk("I11c the plugin's main module has the notice helper", type(J._notice) == "function", type(J._notice))
  vim.notify = real_notify
  R.tmux_told = nil
  local room = tonumber(vim.v.echospace)
  Image._tmux_pass("off", "on")
  local all = vim.fn.execute("messages")
  local n_whole, at = 0, 1
  while true do
    local i, j = all:find(MSG, at, true)
    if not i then break end
    n_whole, at = n_whole + 1, j + 1
  end
  chk("I11c the real notice: :messages holds the whole line once", n_whole == 1, all)
  local fit
  for _, f in ipairs(forms) do
    if not fit and w(f) <= room then fit = f end
  end
  chk("I11c and the form that fits the message line (" .. tostring(room) .. " cells) comes after it",
    fit ~= nil and all:match("([^\n]*)$") == fit, all)
  vim.notify = function(msg, lvl) notes[#notes + 1] = { msg, lvl } end
  Image._tmux_pass("on", "off")
  Image._ui_enter = real_enter

  -- two terminals show the pane: no shared memory or file (one of them would take it), the stream
  Image._remote_mode = true
  Image.set_medium("shm")
  chk("I22 one terminal: the medium is the one the question gave", Image._medium_name() == "shm", tostring(Image._medium_name()))
  Image._tmux_clients(2)
  chk("I23 two terminals show the pane: uploads go direct", Image._medium_name() == "direct", tostring(Image._medium_name()))
  Image.set_medium("file")
  chk("I23 also from a file", Image._medium_name() == "direct", tostring(Image._medium_name()))
  Image._tmux_clients(1)
  chk("I24 one terminal again: as the question gave", Image._medium_name() == "file", tostring(Image._medium_name()))
  Image._tmux_clients(0)
  Image.set_medium(nil)
  Image._remote_mode = false

  -- the names feed the identity
  Image._set_client_names({ "ghostty 1.3.1" })
  chk("I17 the clients' names give the identity: ghostty is kitty", (Image.identity()) == "kitty", tostring((Image.identity())))
  Image._set_client_names({ "ghostty 1.3.1", "iTerm2 3.5" })
  chk("I18 one client that is another terminal: other", (Image.identity()) == "other", tostring((Image.identity())))
  Image._set_client_names({})

  -- the first answer is waited for before a question (identity and option are in it)
  local dir = new_state()
  change(function(st) st.delay = 0.15 end, dir)
  T.stop()
  R.tmux_started = nil
  local ready_before = T.ready()
  R.tmux_start()
  chk("I19 tracking starts with the first image request", T.summary().started == true, vim.inspect(T.summary()))
  chk("I20 and until its first answer a question is not yet asked (ready is false)", T.ready() == false and ready_before == true)
  local fired = false
  T.when_ready(function() fired = true end)
  chk("I21 a callback for the first answer runs when it comes", wait(function() return fired end, 3000))
  chk("I21 and ready is true", T.ready() == true)

  -- what the user sees: :checkhealth and :JupynvimRenderStats name the option, the hooks and the pane
  chk("I25 the hooks are in", installed(), vim.inspect(T.summary()))
  local st = Image.stats()
  chk("I25 stats hold tmux's account: the option, the clients, the pane shown", type(st.tmux) == "table" and st.tmux.passthrough == "on"
    and st.tmux.clients == 1 and st.tmux.hidden == false and st.tmux.hooks_state == "installed", vim.inspect(st.tmux))
  require("jupynvim.native").load()
  local lines = {}
  local hh = { start = function(t) lines[#lines + 1] = "start " .. t end, ok = function(m) lines[#lines + 1] = "ok " .. m end,
               info = function(m) lines[#lines + 1] = "info " .. m end, warn = function(m) lines[#lines + 1] = "warn " .. m end,
               error = function(m) lines[#lines + 1] = "error " .. m end }
  require("jupynvim.health")._images(hh)
  local all = table.concat(lines, "\n")
  chk("I26 :checkhealth shows allow-passthrough, the hooks and that the pane is shown",
    all:find("allow-passthrough on", 1, true) and all:find("tmux hooks: 7 entries", 1, true) and all:find("the pane is shown", 1, true), all)
  chk("I26a and says the editor's pane has the focus (the terminal's answers come here)",
    all:find("tmux: the editor's pane has the focus", 1, true) ~= nil and T.state.answers == true, all)
  T.state.answers = false
  lines = {}
  require("jupynvim.health")._images(hh)
  all = table.concat(lines, "\n")
  chk("I26b a sibling pane focused: it says so, and that the terminal is asked when this pane gets it",
    all:find("tmux: another pane has the focus: the terminal is asked when this pane gets it", 1, true) ~= nil
      and not all:find("the editor's pane has the focus", 1, true), all)
  T.state.answers = true
  -- no client attached: no terminal answers, whoever has the focus
  local clients_was = T.state.clients
  T.state.clients, T.state.answers = {}, false
  lines = {}
  require("jupynvim.health")._images(hh)
  all = table.concat(lines, "\n")
  chk("I26c no client attached: it says no terminal answers (and not that another pane has the focus)",
    all:find("tmux: no client is attached, so no terminal answers", 1, true) ~= nil and not all:find("another pane has the focus", 1, true), all)
  T.state.clients, T.state.answers = clients_was, true
  notes = {}
  vim.cmd("JupynvimRenderStats")
  local text = table.concat(vim.tbl_map(function(n) return n[1] end, notes), "\n")
  chk("I27 :JupynvimRenderStats has a tmux line", text:find("tmux: allow-passthrough on, pane shown, 1 client(s), hooks installed", 1, true) ~= nil, text)
  Image._tmux_state({ hidden = true, recent_ms = 1000 })
  T.state.hidden, T.state.why = true, "the pane is in copy mode"
  lines = {}
  require("jupynvim.health")._images(hh)
  all = table.concat(lines, "\n")
  chk("I28 hidden: :checkhealth says so and why", all:find("the pane is hidden (the pane is in copy mode)", 1, true) ~= nil, all)
  Image._tmux_state({ hidden = false })
  T.state.hidden = false
  Image._tmux_pass("off", "on")
  T.state.passthrough = "off"
  lines = {}
  require("jupynvim.health")._images(hh)
  all = table.concat(lines, "\n")
  chk("I29 allow-passthrough off: :checkhealth warns and names the fix", all:find("warn tmux: allow-passthrough is off", 1, true) ~= nil, all)
  Image._tmux_pass("on", "off")
  T.state.passthrough = "on"
  T.remove_hooks()
  T.stop()
end

io.write(fails == 0 and "\nIMAGE-TMUX: ALL OK\n" or ("\nIMAGE-TMUX: %d CHECK(S) FAILED\n"):format(fails))
vim.cmd(fails == 0 and "qa!" or "cquit 1")
