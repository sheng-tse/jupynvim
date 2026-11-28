-- The remote explorer's listing of its root, in the buffer explorer (a
-- config without snacks.picker) and in the snacks picker one. Opening it
-- asks for the alias's backend (client_for), which on the first use after a
-- connect deploys it first: the probe, the release download and the
-- upload, which waits in vim.system():wait(), so on a slow link it takes
-- well over the explorer's guard. Here a client_for stand-in does that wait
-- once per connect, as the real one does, and its backend answers at once,
-- never, or with an error; or client_for itself raises.
--
--   E0 the guard is 35 s, a field of the explorer
--   E1 a deploy longer than the guard: the listing shows, and the guard,
--      which runs out after it, leaves it there; never "timed out"
--   E2 a backend that never answers: "timed out" once the guard ran out,
--      not before, and the next open lists again
--   E3 a client_for that raises: the explorer says so in its buffer at
--      once, and the next open lists again
--   W  the buffer explorer on a new backend (a reconnect, :JupynvimUseJob,
--      a respawn by any caller): connect.lua tells it of every remote
--      spawn (backend_started). W5 an event lists its directory again on
--      the client it came from, never on another, and asks for no backend;
--      W10 a tree listed and watched on one backend is listed and watched
--      again on the new one, with no ask and nothing on the old one; W11 an
--      event of the new backend lists the directory its own watch names,
--      never one an old watch with the same id had; W15 events of two
--      directories at once list each; W12 no state, a state never listed,
--      the same client and the snacks picker get no call; W13 a new
--      backend that dies before it answers leaves the tree as it was; W14
--      a state dropped in the same turn (:JupynvimUseJob resets it), or
--      while its listing is in flight, lists and watches nothing
--   P1 the snacks picker explorer: a root listing that failed is listed
--      again by the next open (the reconnect), which deploys again; one
--      that did not fail is only focused, with nothing listed
--   P2 the same for a filter's file list that failed
--   P3 the same for a client_for that raises, for the root and for a
--      filter: the open does not raise, and the next open lists again
--   P4 what the picker says of a listing that failed goes through the
--      connect's notice, with a short form; a backend that never answered
--      after a deploy that gave a WARN says only what that WARN said, and
--      the listing's line goes to the log (signing_screen G18 has the screen)
--   P5 the rule behind it, connect.lua's _call_failed, for every kind of
--      failed call, and no caller of it prints a failed call straight
--      (signing_screen G19 has the screen, deploy_sign_spec O2 (x) the real
--      callers)
--   P6 how connect.lua's notice() says a line, at every level. An INFO is
--      said at once and, while it is the last message, once more at the next
--      SafeState after a :redraw; a line the command prints after it takes
--      the row. :silent hides a WARN and an INFO. A vim.notify of the user's
--      gets every notice once; one that hands ERROR on to Neovim's own keeps
--      the prompt that holds the line. B12 the read of the last message
--   H  how it holds a WARN or an ERROR: in one float on the row right above
--      the one a one-line message uses, at the right edge, at 'cmdheight' 0,
--      1 and 2 (an INFO never), the row cleared after it at 1 or more; up to
--      three lines, newest at the bottom, a repeat moved down, a fourth
--      dropping the oldest; until a key is typed with no prompt up, at least
--      the grace after its newest line; an ERROR that :silent hid held at
--      once and added to :messages at the next SafeState; each shape of a
--      user's vim.notify; a resize; no window event; a burst; the
--      command-line window; and nothing of ours runs while it is held, so a
--      later line (a vim.notify, an echo, an empty echo, an execute(), an
--      error line, a print) keeps its row and the float stays as it was.
--      At 'cmdheight' 0 an INFO is the float's INFO line, below the held
--      lines: not held, replaced by a newer INFO, removed by a hold and by
--      the first typed key with no prompt up, whatever the grace. In a
--      textlock (a completion function) no float opens: the notice is shown
--      at the next SafeState as if just said.
--      B13 a held notice at 'cmdheight' 0 and 1 and an INFO line at 0, B14
--      the key handler. The
--      echo here is the real one, since notice() reads :messages
--      (signing_screen G1 to G29 have the screen)
--   P7 the lines that say a language server is being installed on the remote,
--      or is not there after that, are such notices: they wrap at 80 columns,
--      and the hit-enter prompt would cover the deploy's notice
--
-- run_all.sh runs it as the other specs:
--   nvim --headless -u NONE -c "luafile tests/spec/remote/explorer_list_spec.lua" -c 'cquit 3'

local fails = 0
-- A FAIL line starts on a line of its own, so run_all.sh's spec_out finds it.
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("\nFAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
-- A case whose code throws is a failure, and the cases after it still run.
local function case(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name, false, tostring(err)) end
end

local REPO = vim.fn.getcwd()
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
local uv = vim.uv

-- The guard, shortened, and the deploy, longer than it.
local GUARD_MS, DEPLOY_S = 1000, 1.6
-- An explorer whose guard is not a field (the code before it was) arms it
-- as a literal 35000 ms deferral: that one is shortened the same way, so
-- this spec judges that code too.
local real_defer = vim.defer_fn
---@diagnostic disable-next-line: duplicate-set-field
vim.defer_fn = function(fn, ms)
  if ms == 35000 then ms = GUARD_MS end
  return real_defer(fn, ms)
end

-- The notices (the picker's WARN for a listing that failed).
local notes = {}
---@diagnostic disable-next-line: duplicate-set-field
local neovims_notify = vim.notify
vim.notify = function(msg, level) notes[#notes + 1] = { msg = tostring(msg), level = level } end

-- The remotes. remotes[alias] = { mode = "answer" | "silent" | "error" |
-- "raise", deploy_s = seconds the first client_for of a connect blocks }.
-- Each counts its client_for calls, its deploys and its calls by method.
local remotes = {}
-- What connect.lua's notice() was given.
local notices = {}
local LISTING = { { name = "a.ipynb", kind = "file" }, { name = "d", kind = "dir" } }
local function new_remote(alias, mode, deploy_s)
  remotes[alias] = { mode = mode, deploy_s = deploy_s or 0, deployed = false, client = nil,
                     client_for = 0, deploys = 0, calls = {} }
  return remotes[alias]
end
local function client_of(r)
  return {
    -- the mode that fails is a backend that went, as a real client's is
    dead = r.mode == "error" or nil,
    on = function() end,
    call = function(_, method, args, cb)
      r.calls[method] = (r.calls[method] or 0) + 1
      if r.mode == "silent" then return end
      -- an answer arrives on the loop, as a real one does
      vim.schedule(function()
        if r.mode == "error" then return cb("the backend exited (code=127) before it answered", nil) end
        if method == "fs_list" then return cb(nil, { path = "/home/u", entries = LISTING }) end
        if method == "find_files" then return cb(nil, { root = "/home/u", files = { "a.ipynb", "d/b.py" } }) end
        cb(nil, { watcher_id = 1 })
      end)
    end,
  }
end
-- A connect: the next client_for deploys again (connect.lua clears its
-- per-session check and stops the old backend).
local function reconnect(alias)
  remotes[alias].deployed = false
  remotes[alias].client = nil
end
package.loaded["jupynvim"] = {
  config = { remote = {} },
  _deploy_said = {},
  _notice = function(level, line, short, full)
    notices[#notices + 1] = { level = level, line = line, short = short, full = full }
    vim.notify(line, level)
  end,
  client_for = function(alias)
    local r = remotes[alias]
    r.client_for = r.client_for + 1
    if not r.deployed then
      r.deployed = true
      r.deploys = r.deploys + 1
      if r.deploy_s > 0 then
        -- the upload's wait: a child process waited on, the event loop
        -- running meanwhile
        vim.system({ "sleep", tostring(r.deploy_s) }):wait()
      end
    end
    if r.mode == "raise" then error("jupynvim: spawn failed: ENOENT", 0) end
    if r.factory and (not r.client or r.client.dead) then r.client = r.factory(r) end
    r.client = r.client or client_of(r)
    return r.client
  end,
}

-- What the connect's rule for a call that failed reads of the editor's own lines (init.lua, recover.lua), on a
-- stand-in: a line of the editor's own starts with "jupynvim:", none is said during a write, and a line is
-- said through vim.notify.
local function with_editor_lines(t)
  t._own_line = function(err) return tostring(err):sub(1, 9) == "jupynvim:" end
  t._start_failure_said, t._write_depth = {}, 0
  t._say_own = function(msg, level) vim.notify(msg, level) end
  t._notify_write = function(msg, level) vim.notify(msg, level) end
  return t
end

-- The connect's own rule for a call that failed, on this stand-in: it reads
-- the notices kept above and speaks through the _notice above.
do
  local J = package.loaded["jupynvim"]
  local real = {}
  require("jupynvim.backend.connect").install(real)
  real._deploy_said, real._notice = J._deploy_said, J._notice
  with_editor_lines(real)
  J._call_failed = real._call_failed
end

local Explorer = require("jupynvim.remote.explorer")
local function text(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then return "(no buffer)" end
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), " | ")
end
local function has(s, part) return s:find(part, 1, true) ~= nil end
local function listed(buf) return has(text(buf), "a.ipynb") end
local function timed_out(buf) return has(text(buf), "timed out") end
local function inspect1(x) return vim.inspect(x, { newline = " ", indent = "" }) end

-- ── E0 the guard ─────────────────────────────────────────────────────────
case("E0 the guard", function()
  chk("E0 the listing's guard is 35 s, a field of the explorer", Explorer._list_timeout_ms == 35000,
      tostring(Explorer._list_timeout_ms))
  Explorer._list_timeout_ms = GUARD_MS
end)

-- ── E1 a deploy longer than the guard ────────────────────────────────────
case("E1 a deploy longer than the guard", function()
  local r = new_remote("slow", "answer", DEPLOY_S)
  local okc, buf = pcall(Explorer.open, "slow")
  chk("E1 the explorer opens", okc and buf ~= nil, tostring(buf))
  vim.wait(DEPLOY_S * 1000 + GUARD_MS + 3000, function() return listed(buf) or timed_out(buf) end, 10)
  chk(("E1 a deploy of %.1f s, the guard %d ms: the listing shows"):format(DEPLOY_S, GUARD_MS),
      listed(buf) and not timed_out(buf), text(buf))
  -- the guard, armed once the backend was there, runs out after the
  -- listing came, and leaves it
  vim.wait(GUARD_MS + 500, function() return timed_out(buf) end, 10)
  chk("E1 and once the guard ran out it still shows, never \"timed out\"", listed(buf) and not timed_out(buf), text(buf))
  chk("E1 one deploy, one listing", r.deploys == 1 and r.calls.fs_list == 1, inspect1(r.calls))
  -- a listing that did not fail: the next open only focuses it
  local before = r.calls.fs_list
  Explorer.open("slow")
  vim.wait(200, function() return false end, 10)
  chk("E1 the next open lists nothing again", r.calls.fs_list == before, inspect1(r.calls))
  Explorer.reset("slow")
end)

-- ── E2 a backend that never answers ──────────────────────────────────────
case("E2 a backend that never answers", function()
  local r = new_remote("silent", "silent", 0)
  -- measured on the clock the guard's timer counts in, the loop's cached
  -- whole milliseconds: by uv.hrtime a timer can fire up to the time since
  -- the loop last ran, plus 1 ms, before its full time
  local t0 = uv.now()
  local buf = Explorer.open("silent")
  chk("E2 right after the open it is loading", has(text(buf), "loading") and not timed_out(buf), text(buf))
  vim.wait(GUARD_MS + 3000, function() return timed_out(buf) end, 10)
  local ms = uv.now() - t0
  chk(("E2 then it says the backend timed out (%.0f ms, the guard %d ms)"):format(ms, GUARD_MS),
      has(text(buf), "[silent] timed out") and has(text(buf), "the remote backend did not respond."), text(buf))
  -- not before: when the message came is measured, so a stall here cannot
  -- fail this, and a guard cut short does
  chk(("E2 and not before the guard ran out (%.0f ms, the guard %d ms)"):format(ms, GUARD_MS), ms >= GUARD_MS, ms)
  -- the backend is back (a reconnect): the next open lists again
  r.mode = "answer"
  reconnect("silent")
  Explorer.open("silent")
  vim.wait(3000, function() return listed(buf) end, 10)
  chk("E2 the next open lists again, and shows the listing", r.calls.fs_list == 2 and listed(buf) and not timed_out(buf),
      inspect1(r.calls) .. " " .. text(buf))
  chk("E2 it deployed again", r.deploys == 2, r.deploys)
  Explorer.reset("silent")
end)

-- ── E3 a client_for that raises ──────────────────────────────────────────
case("E3 a client_for that raises", function()
  local r = new_remote("boom", "raise", 0)
  local okc, buf = pcall(Explorer.open, "boom")
  chk("E3 the open itself does not raise", okc, tostring(buf))
  if not okc then
    -- the old code raised out of the open: its buffer is the explorer's
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.b[b].jupynvim_explorer and vim.b[b].jupynvim_alias == "boom" then buf = b end
    end
  end
  vim.wait(100, function() return false end, 10)
  chk("E3 the explorer says so in its buffer at once",
      has(text(buf), "[boom] error") and has(text(buf), "spawn failed: ENOENT"), text(buf))
  r.mode = "answer"
  reconnect("boom")
  Explorer.open("boom")
  vim.wait(3000, function() return listed(buf) end, 10)
  chk("E3 the next open lists again, and shows the listing", r.calls.fs_list == 1 and listed(buf),
      inspect1(r.calls) .. " " .. text(buf))
  Explorer.reset("boom")
end)

-- ── W the buffer explorer on a new backend ───────────────────────────────
-- Before _G.Snacks is set, so the buffer explorer is the one in use. Every
-- new remote backend passes connect.lua's spawn_client, which puts it in
-- routing and then calls Explorer.backend_started(alias, client); here the
-- row does both by hand. A new backend has no watch of the old one's, and
-- numbers its watches from 1 again, as every jupynvim-core does.
case("W the buffer explorer on a new backend", function()
  local HOME, D = "/home/u", "/home/u/d"
  -- A backend's client, as rpc.lua's: `calls` by method (each call's
  -- arguments, in order), `handlers` by method with `ons` counting `on`,
  -- `dead`. A call on a dead client fails on the loop; one that r.hold()
  -- takes waits for release(); any other is answered on the loop. fs_list
  -- answers r.files[path] (the home for "~"), fs_watch numbers its watches
  -- from 1 unless r.next_id() picks the id.
  local function answer(r, c, method, args)
    if method == "fs_list" then
      local p = args.path == "~" and HOME or args.path
      return { path = p, entries = r.files[p] or { { name = "b.py", kind = "file" } } }
    elseif method == "fs_watch" then
      c.n = c.n + 1
      local id = r.next_id and r.next_id(c, args.path) or c.n
      c.ids[args.path] = id
      return { watcher_id = id, path = args.path }
    end
    return {}
  end
  local function w_client(r)
    local c = { calls = {}, handlers = {}, ons = 0, dead = false, held = {}, ids = {}, n = 0, job = 1 }
    function c.on(self, method, fn) self.handlers[method] = fn; self.ons = self.ons + 1 end
    function c.call(self, method, args, cb)
      cb = cb or function() end
      self.calls[method] = self.calls[method] or {}
      table.insert(self.calls[method], args or {})
      if self.dead then
        vim.schedule(function() cb("backend not running - :JupynvimConnect first", nil) end)
        return
      end
      if r.hold and r.hold(method, args or {}, self) then
        self.held[#self.held + 1] = { method = method, args = args or {}, cb = cb }
        return
      end
      local res = answer(r, self, method, args or {})
      vim.schedule(function() cb(nil, res) end)
    end
    return c
  end
  -- the held calls answered, on the loop
  local function release(r, c)
    local held = c.held
    c.held = {}
    vim.schedule(function()
      for _, h in ipairs(held) do h.cb(nil, answer(r, c, h.method, h.args)) end
    end)
  end
  -- what an exit does: rpc.lua marks the client dead and connect.lua takes
  -- it out of routing at once; on the loop each held call fails
  local function exit(r, c, code)
    c.dead, c.job = true, nil
    if r.client == c then r.client = nil end
    local held = c.held
    c.held = {}
    vim.schedule(function()
      for _, h in ipairs(held) do
        h.cb("backend exited (code=" .. tostring(code) .. ") - not connected? :JupynvimConnect", nil)
      end
    end)
  end
  local function remote()
    local r = new_remote("w", "answer", 0)
    r.files = { [HOME] = { { name = "a.ipynb", kind = "file" }, { name = "d", kind = "dir" } } }
    -- every client a client_for made, in order
    r.made = {}
    r.factory = function(rr)
      local c = w_client(rr)
      rr.made[#rr.made + 1] = c
      return c
    end
    return r
  end
  local function n_of(c, method, path)
    local n = 0
    for _, a in ipairs(c.calls[method] or {}) do
      if path == nil or a.path == path then n = n + 1 end
    end
    return n
  end
  local function total(c)
    local n = 0
    for _, list in pairs(c.calls) do n = n + #list end
    return n
  end
  local function paths(c, method)
    local t = {}
    for _, a in ipairs(c.calls[method] or {}) do t[#t + 1] = tostring(a.path) end
    table.sort(t)
    return table.concat(t, ",")
  end
  local function shown(c) return ("calls %s, ons %d"):format(inspect1(c.calls), c.ons) end
  local function settle(ms) vim.wait(ms, function() return false end, 10) end
  -- Enter on the line of NAME, through the explorer's own mapping
  local function enter(st, name)
    local line
    for l, n in pairs(st.line_nodes) do
      if n.name == name then line = l end
    end
    assert(line, "no line for " .. name .. " in " .. text(st.buf))
    vim.api.nvim_set_current_win(st.win)
    vim.api.nvim_win_set_cursor(st.win, { line, 0 })
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  end
  -- a tree on the backend the open asks for (A): the home listed and
  -- watched, then d opened by Enter, listed and watched
  local function tree(r)
    local buf = Explorer.open("w")
    local st = Explorer._states.w
    vim.wait(2000, function() return has(text(buf), "a.ipynb") and st.watchers[HOME] ~= nil end, 10)
    enter(st, "d")
    vim.wait(2000, function() return has(text(buf), "b.py") and st.watchers[D] ~= nil end, 10)
    assert(has(text(buf), "b.py") and st.watchers[HOME] and st.watchers[D],
      "the tree on A: " .. text(buf) .. " " .. inspect1(st.watchers))
    return r.client, st, buf
  end
  -- the old backend stopped, a new one (B) put in routing and told
  local function swap(r, A, code)
    exit(r, A, code or 143)
    local B = w_client(r)
    r.client = B
    return B
  end
  local function row(name, fn)
    local ok, err = pcall(fn)
    if not ok then chk(name, false, tostring(err)) end
    pcall(Explorer.reset, "w")
  end

  -- an event lists its directory again 200 ms later, on the client the
  -- event came from
  row("W5", function()
    -- (i) the backend dies within those 200 ms (a job that writes into a
    -- watched directory and ends)
    local r = remote()
    local A = tree(r)
    local asks, made, lists = r.client_for, #r.made, n_of(A, "fs_list")
    A.handlers.fs_event({ { watcher_id = A.ids[D], kind = "create", paths = { D .. "/c.py" } } })
    exit(r, A, 137)
    settle(400)
    chk("W5 (i) an event, then its backend died within 200 ms: no ask, no backend started, nothing listed",
      r.client_for == asks and #r.made == made and n_of(A, "fs_list") == lists,
      ("asks %d -> %d, clients made %d -> %d; %s"):format(asks, r.client_for, made, #r.made, shown(A)))
    Explorer.reset("w")
    -- (ii) the backend alive
    r = remote()
    A = tree(r)
    asks, lists = r.client_for, n_of(A, "fs_list", D)
    A.handlers.fs_event({ { watcher_id = A.ids[D], kind = "create", paths = { D .. "/c.py" } } })
    settle(400)
    chk("W5 (ii) an event, its backend alive: d listed once more on that client, no ask",
      n_of(A, "fs_list", D) == lists + 1 and r.client_for == asks,
      ("asks %d -> %d; %s"):format(asks, r.client_for, shown(A)))
    Explorer.reset("w")
    -- (iii) an event of the old backend, still stopping, once the new one
    -- took the tree, under an id the new one's watch of d has
    r = remote()
    A = tree(r)
    local B = w_client(r)
    r.client = B
    Explorer.backend_started("w", B)
    local st = Explorer._states.w
    vim.wait(2000, function() return st.watchers[D] ~= nil and st.watchers[D] == B.ids[D] end, 10)
    settle(50)
    local a0, b0 = n_of(A, "fs_list"), n_of(B, "fs_list")
    A.handlers.fs_event({ { watcher_id = B.ids[D], kind = "create", paths = { D .. "/c.py" } } })
    settle(400)
    chk("W5 (iii) an event of the old backend under an id of the new one's watch: nothing listed on either",
      n_of(A, "fs_list") == a0 and n_of(B, "fs_list") == b0, "old " .. shown(A) .. "; new " .. shown(B))
    Explorer.reset("w")
  end)

  row("W10", function()
    local r = remote()
    local A, st, buf = tree(r)
    local asks, a_calls = r.client_for, total(A)
    local B = swap(r, A)
    -- the new backend's ids differ from the old one's here (11 and 12)
    r.next_id = function(c) return c == B and c.n + 10 or c.n end
    -- what one render adds to the buffer's changedtick, measured here
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    Explorer._render(st)
    local per = vim.api.nvim_buf_get_changedtick(buf) - tick
    tick = vim.api.nvim_buf_get_changedtick(buf)
    Explorer.backend_started("w", B)
    vim.wait(2000, function() return n_of(B, "fs_watch") >= 2 end, 10)
    settle(100)
    chk("W10 on the new backend one fs_list of each listed directory (B23: K = 2)",
      paths(B, "fs_list") == HOME .. "," .. D, shown(B))
    chk("W10 and one fs_watch of each, with one handler for its events",
      paths(B, "fs_watch") == HOME .. "," .. D and B.ons == 1 and B.handlers.fs_event ~= nil, shown(B))
    chk("W10 the tree's watches are the new backend's only",
      st.watchers[HOME] == B.ids[HOME] and st.watchers[D] == B.ids[D] and vim.tbl_count(st.watchers) == 2,
      inspect1(st.watchers) .. " B " .. inspect1(B.ids))
    chk("W10 no ask for a backend, and nothing on the old one", r.client_for == asks and total(A) == a_calls,
      ("asks %d -> %d; old %s"):format(asks, r.client_for, shown(A)))
    chk("W10 d stays open with b.py under it", st.expanded[D] == true and has(text(buf), "b.py")
      and has(text(buf), "a.ipynb"), text(buf))
    local renders = per > 0 and (vim.api.nvim_buf_get_changedtick(buf) - tick) / per or -1
    chk(("B23 a new backend for a tree of 2 listed directories: %d fs_list, %d fs_watch, %g render, %d on the old one")
      :format(n_of(B, "fs_list"), n_of(B, "fs_watch"), renders, total(A) - a_calls),
      n_of(B, "fs_list") == 2 and n_of(B, "fs_watch") <= 2 and renders == 1 and total(A) == a_calls)
    -- what the tree knew of the old backend's watches is dropped: nothing of
    -- it holds the old client once this row lets it go
    local gone = setmetatable({ A }, { __mode = "v" })
    A, r.made = nil, {}
    collectgarbage("collect")
    collectgarbage("collect")
    chk("W10 nothing the explorer keeps holds the old backend's client", gone[1] == nil, tostring(gone[1]))
    Explorer.reset("w")
  end)

  row("W11 (i)", function()
    local r = remote()
    local A, st, buf = tree(r)
    local B = swap(r, A)
    Explorer.backend_started("w", B)
    vim.wait(2000, function() return st.watchers[D] ~= nil and st.watchers[D] == B.ids[D] end, 10)
    settle(50)
    local lists, a_calls = n_of(B, "fs_list", D), total(A)
    r.files[D] = { { name = "b.py", kind = "file" }, { name = "c.py", kind = "file" } }
    B.handlers.fs_event({ { watcher_id = B.ids[D], kind = "create", paths = { D .. "/c.py" } } })
    vim.wait(1000, function() return has(text(buf), "c.py") end, 10)
    chk("W11 (i) an event of the new backend's watch of d lists d on it, and c.py shows",
      n_of(B, "fs_list", D) == lists + 1 and has(text(buf), "c.py") and total(A) == a_calls,
      shown(B) .. " | " .. text(buf))
    Explorer.reset("w")
  end)

  row("W11 (ii)", function()
    local r = remote()
    local A, st = tree(r)
    -- the old backend numbered the home 1 and d 2; the new one numbers d 1
    -- and the home 2, and its watch of d answers when released
    local a_ids = { [HOME] = A.ids[HOME], [D] = A.ids[D] }
    local B = swap(r, A)
    r.next_id = function(c, p) if c == B then return p == D and a_ids[HOME] or a_ids[D] end return c.n end
    local holding = true
    r.hold = function(m, a, c) return holding and c == B and m == "fs_watch" and a.path == D end
    Explorer.backend_started("w", B)
    vim.wait(2000, function() return st.watchers[HOME] == a_ids[D] and #B.held == 1 end, 10)
    local home0, d0 = n_of(B, "fs_list", HOME), n_of(B, "fs_list", D)
    -- an event under the id the old backend's watch of the home had, before
    -- the new backend's watch of d has said it is that id
    B.handlers.fs_event({ { watcher_id = a_ids[HOME], kind = "create", paths = { D .. "/c.py" } } })
    settle(400)
    chk(("W11 (ii) an event under id %d before the new backend's watch named it lists nothing (never %s, the old"
      .. " entry's path)"):format(a_ids[HOME], HOME),
      n_of(B, "fs_list", HOME) == home0 and n_of(B, "fs_list", D) == d0, shown(B))
    holding = false
    release(r, B)
    vim.wait(2000, function() return st.watchers[D] == a_ids[HOME] end, 10)
    B.handlers.fs_event({ { watcher_id = a_ids[HOME], kind = "create", paths = { D .. "/c.py" } } })
    vim.wait(1000, function() return n_of(B, "fs_list", D) > d0 end, 10)
    settle(50)
    chk(("W11 (ii) once it did, an event under id %d lists %s, the directory the new backend's watch names, and"
      .. " not %s"):format(a_ids[HOME], D, HOME),
      n_of(B, "fs_list", D) == d0 + 1 and n_of(B, "fs_list", HOME) == home0, shown(B))
    settle(250)
    B.handlers.fs_event({ { watcher_id = a_ids[D], kind = "create", paths = { HOME .. "/n.py" } } })
    vim.wait(1000, function() return n_of(B, "fs_list", HOME) > home0 end, 10)
    settle(50)
    chk(("W11 (ii) and one under id %d lists %s"):format(a_ids[D], HOME),
      n_of(B, "fs_list", HOME) == home0 + 1 and n_of(B, "fs_list", D) == d0 + 1, shown(B))
    Explorer.reset("w")
  end)

  row("W15", function()
    -- a file made in d and one in the home at once (signing_screen g24 does
    -- it on the real core): an event of each watch within the 200 ms the
    -- first one waits, and each directory is listed again
    local r = remote()
    local A, st, buf = tree(r)
    local B = swap(r, A)
    Explorer.backend_started("w", B)
    vim.wait(2000, function() return st.watchers[D] == B.ids[D] and st.watchers[HOME] == B.ids[HOME] end, 10)
    settle(50)
    local home0, d0 = n_of(B, "fs_list", HOME), n_of(B, "fs_list", D)
    r.files[D] = { { name = "b.py", kind = "file" }, { name = "c.py", kind = "file" } }
    r.files[HOME] = { { name = "a.ipynb", kind = "file" }, { name = "d", kind = "dir" }, { name = "n.py", kind = "file" } }
    B.handlers.fs_event({ { watcher_id = B.ids[D], kind = "create", paths = { D .. "/c.py" } } })
    B.handlers.fs_event({ { watcher_id = B.ids[HOME], kind = "create", paths = { HOME .. "/n.py" } } })
    vim.wait(1000, function() return has(text(buf), "c.py") and has(text(buf), "n.py") end, 10)
    settle(300)
    chk("W15 events of two watched directories within 200 ms: each is listed once more, and both new files show",
      n_of(B, "fs_list", D) == d0 + 1 and n_of(B, "fs_list", HOME) == home0 + 1 and has(text(buf), "c.py")
        and has(text(buf), "n.py"), shown(B) .. " | " .. text(buf))
    -- two events of one directory within those 200 ms: one listing
    B.handlers.fs_event({ { watcher_id = B.ids[D], kind = "modify", paths = { D .. "/c.py" } } })
    B.handlers.fs_event({ { watcher_id = B.ids[D], kind = "modify", paths = { D .. "/b.py" } } })
    vim.wait(1000, function() return n_of(B, "fs_list", D) > d0 + 1 end, 10)
    settle(300)
    chk("W15 and two events of one directory within 200 ms list it once", n_of(B, "fs_list", D) == d0 + 2
      and n_of(B, "fs_list", HOME) == home0 + 1, shown(B))
    Explorer.reset("w")
  end)

  row("W12", function()
    -- (a) no state for the alias
    local r = remote()
    local C = w_client(r)
    Explorer.backend_started("w", C)
    settle(150)
    chk("W12 (a) a new backend for an alias with no explorer state: no call on it (B23: 0 calls)",
      total(C) == 0 and C.ons == 0, shown(C))
    -- (b) a state never listed: the explorer's own first open, before its
    -- answer (that open is what spawned the backend)
    r = remote()
    r.hold = function(m, a) return m == "fs_list" and a.path == "~" end
    Explorer.open("w")
    local A = r.client
    local B = w_client(r)
    Explorer.backend_started("w", B)
    settle(150)
    chk("W12 (b) a state whose listing has not answered: no call on the new backend",
      Explorer._states.w ~= nil and total(B) == 0 and B.ons == 0, shown(B))
    Explorer.reset("w")
    release(r, A)
    settle(50)
    -- (c) the same client
    r = remote()
    A = tree(r)
    local before = total(A)
    Explorer.backend_started("w", A)
    settle(150)
    chk("W12 (c) the client the tree is listed on: no call on it", total(A) == before, shown(A))
    Explorer.reset("w")
    -- (d) the snacks picker in use: its tree has no watch, and is left as it is
    r = remote()
    A = tree(r)
    B = w_client(r)
    local snacks0, g0 = package.loaded["snacks"], _G.Snacks
    package.loaded["snacks"] = { picker = {} }
    _G.Snacks = package.loaded["snacks"]
    local ok, err = pcall(Explorer.backend_started, "w", B)
    settle(150)
    package.loaded["snacks"], _G.Snacks = snacks0, g0
    chk("W12 (d) the snacks picker in use: no call on the new backend", ok and total(B) == 0 and B.ons == 0,
      tostring(err) .. " " .. shown(B))
    Explorer.reset("w")
  end)

  row("W13", function()
    local r = remote()
    local A, st, buf = tree(r)
    local B = swap(r, A)
    r.hold = function(m, _, c) return c == B and m == "fs_list" end
    local asks = r.client_for
    Explorer.backend_started("w", B)
    vim.wait(2000, function() return #B.held == 2 end, 10)
    exit(r, B, 137)
    settle(300)
    chk("W13 the new backend dies before it answers: the tree keeps its listing, d open with b.py",
      #B.calls.fs_list == 2 and st.expanded[D] == true and has(text(buf), "b.py") and has(text(buf), "a.ipynb"),
      shown(B) .. " | " .. text(buf))
    chk("W13 and no ask for a backend, no watch on the dead one", r.client_for == asks and n_of(B, "fs_watch") == 0,
      ("asks %d -> %d; %s"):format(asks, r.client_for, shown(B)))
    Explorer.reset("w")
  end)

  row("W14", function()
    -- (i) :JupynvimUseJob: client_for spawns (and tells), then the explorer
    -- is reset, in the same turn
    local r = remote()
    local A = tree(r)
    local B = swap(r, A)
    Explorer.backend_started("w", B)
    Explorer.reset("w")
    settle(300)
    chk("W14 (i) a state reset in the turn that told it of the new backend: no call on it",
      total(B) == 0 and B.ons == 0, shown(B))
    -- the reset dropped what the state knew of its watches: nothing the
    -- explorer keeps holds the old backend's client, once the open's
    -- listing guard (which holds the state) has run out
    local gone = setmetatable({ A }, { __mode = "v" })
    A, r.made = nil, {}
    settle(GUARD_MS + 100)
    collectgarbage("collect")
    collectgarbage("collect")
    chk("W14 (i) after the reset nothing the explorer keeps holds the old backend's client", gone[1] == nil,
      tostring(gone[1]))
    -- (ii) the new backend dies in that turn
    r = remote()
    A = tree(r)
    B = swap(r, A)
    Explorer.backend_started("w", B)
    exit(r, B, 137)
    settle(300)
    chk("W14 (ii) a new backend that died before the re-listing ran: no call on it", total(B) == 0 and B.ons == 0,
      shown(B))
    Explorer.reset("w")
    -- (iii) a state dropped while the re-listing waits for its answers (a
    -- :JupynvimDisconnect right after the reconnect): no watch on the new
    -- backend for it
    r = remote()
    A = tree(r)
    B = swap(r, A)
    r.hold = function(m, _, c) return c == B and m == "fs_list" end
    Explorer.backend_started("w", B)
    vim.wait(2000, function() return #B.held == 2 end, 10)
    Explorer.reset("w")
    release(r, B)
    settle(300)
    chk("W14 (iii) a state dropped while its re-listing was in flight: no watch on the new backend for it",
      n_of(B, "fs_list") == 2 and n_of(B, "fs_watch") == 0 and B.ons == 0, shown(B))
    Explorer.reset("w")
  end)
end)

-- ── the snacks picker explorer ───────────────────────────────────────────
-- A stand-in for Snacks.picker: pick() makes a picker and runs its finder,
-- find() runs it again (as snacks does: the list is found anew), focus()
-- and close() count. The filter is empty unless a case sets one.
local pickers = {}
local function stub_picker(opts)
  local p = { opts = opts, closed = false, focused = 0, finds = 0, pattern = "", items = {} }
  p.matcher = { opts = {} }
  p.input = { filter = { meta = {} } }
  p.list = { set_target = function() end, win = { win = vim.api.nvim_get_current_win() } }
  function p.focus(self) self.focused = self.focused + 1 end
  function p.close(self)
    self.closed = true
    if opts.on_close then opts.on_close() end
  end
  function p.find(self)
    self.finds = self.finds + 1
    local filter = { is_empty = function() return self.pattern == "" end }
    self.items = opts.finder(opts, { picker = self, filter = filter })
  end
  return p
end
_G.Snacks = {
  picker = {
    pick = function(opts)
      local p = stub_picker(opts)
      pickers[#pickers + 1] = p
      p:find()
      return p
    end,
    get = function() return {} end,
  },
}
package.loaded["snacks"] = _G.Snacks
local function shows(p, name)
  for _, it in ipairs(p.items or {}) do
    if it.jv_path and vim.fs.basename(it.jv_path) == name then return true end
  end
  return false
end
local function warned(part)
  for _, n in ipairs(notes) do
    if has(n.msg, part) then return true end
  end
  return false
end

-- ── P1 a root listing that failed ────────────────────────────────────────
case("P1 the picker explorer lists again after a failed listing", function()
  notes = {}
  local r = new_remote("pk", "error", 0)
  Explorer.open("pk")
  chk("P1 setup: with snacks.picker the explorer is the picker one", #pickers == 1, #pickers)
  local p = pickers[#pickers]
  vim.wait(3000, function() return warned("fs_list failed") end, 10)
  chk("P1 the listing failed: its WARN", warned("fs_list failed"), inspect1(notes))
  chk("P1 setup: one deploy, one listing", r.deploys == 1 and r.calls.fs_list == 1, inspect1(r.calls))
  -- the reconnect after a fix: connect clears the deploy check and opens
  -- the explorer, which is still on screen
  r.mode = "answer"
  reconnect("pk")
  local finds = p.finds
  Explorer.open("pk")
  vim.wait(3000, function() return shows(p, "a.ipynb") end, 10)
  chk("P1 the next open focuses the picker and finds again", p.focused == 1 and p.finds > finds,
      ("focused %d, finds %d then %d"):format(p.focused, finds, p.finds))
  chk("P1 and lists again, which deploys again", r.calls.fs_list == 2 and r.deploys == 2,
      inspect1(r.calls) .. " deploys " .. r.deploys)
  chk("P1 the picker shows the listing", shows(p, "a.ipynb") and shows(p, "d"), inspect1(p.items))
  -- a listing that did not fail: the next open only focuses it
  finds = p.finds
  Explorer.open("pk")
  vim.wait(200, function() return false end, 10)
  chk("P1 an open after a listing that did not fail only focuses: nothing found or listed again",
      p.focused == 2 and p.finds == finds and r.calls.fs_list == 2,
      ("focused %d, finds %d then %d, %s"):format(p.focused, finds, p.finds, inspect1(r.calls)))
  chk("P1 one picker in all", #pickers == 1, #pickers)
end)

-- ── P2 a filter's file list that failed ──────────────────────────────────
case("P2 the picker explorer lists again after a failed file list", function()
  notes = {}
  local r = remotes.pk
  local p = pickers[#pickers]
  r.mode = "error"
  p.pattern = "b"
  p:find()
  vim.wait(3000, function() return warned("find_files failed") end, 10)
  chk("P2 the filter's file list failed: its WARN", warned("find_files failed"), inspect1(notes))
  r.mode = "answer"
  reconnect("pk")
  local finds = p.finds
  Explorer.open("pk")
  vim.wait(3000, function() return shows(p, "b.py") end, 10)
  chk("P2 the next open finds again and lists the files", p.finds > finds and r.calls.find_files == 2 and shows(p, "b.py"),
      ("finds %d then %d, %s"):format(finds, p.finds, inspect1(r.calls)))
  p.pattern = ""
  Explorer.reset("pk")
end)

-- ── P3 a client_for that raises ──────────────────────────────────────────
case("P3 the picker explorer after a client_for that raises", function()
  notes = {}
  local r = new_remote("pkr", "raise", 0)
  local n0 = #pickers
  local okc, e = pcall(Explorer.open, "pkr")
  chk("P3 the open does not raise", okc, tostring(e))
  chk("P3 setup: a picker of its own", #pickers == n0 + 1, #pickers)
  local p = pickers[#pickers]
  -- the error is a line of the editor's own: it says why, as it is, at WARN (M._call_failed), not behind what failed
  chk("P3 it says why", warned("spawn failed: ENOENT") and not warned("fs_list failed") and #notes == 1
      and notes[1].level == vim.log.levels.WARN, inspect1(notes))
  r.mode = "answer"
  reconnect("pkr")
  local finds = p.finds
  Explorer.open("pkr")
  vim.wait(3000, function() return shows(p, "a.ipynb") end, 10)
  chk("P3 the next open finds again, deploys and lists", p.finds > finds and r.deploys == 2 and r.calls.fs_list == 1
      and shows(p, "a.ipynb"), ("finds %d then %d, deploys %d, %s"):format(finds, p.finds, r.deploys, inspect1(r.calls)))
  -- a filter's file list
  notes = {}
  r.mode = "raise"
  reconnect("pkr")
  p.pattern = "b"
  local okf, ef = pcall(p.find, p)
  chk("P3 a filter's list: the find does not raise", okf, tostring(ef))
  chk("P3 a filter's list: it says why", warned("spawn failed: ENOENT") and not warned("find_files failed") and #notes == 1
      and notes[1].level == vim.log.levels.WARN, inspect1(notes))
  r.mode = "answer"
  reconnect("pkr")
  finds = p.finds
  Explorer.open("pkr")
  vim.wait(3000, function() return shows(p, "b.py") end, 10)
  chk("P3 a filter's list: the next open finds again and lists the files",
      p.finds > finds and r.calls.find_files == 1 and shows(p, "b.py"),
      ("finds %d then %d, %s"):format(finds, p.finds, inspect1(r.calls)))
  p.pattern = ""
  Explorer.reset("pkr")
end)

-- ── P4 what a listing that failed says ───────────────────────────────────
case("P4 the picker explorer says a listing failed in one line", function()
  local J = package.loaded["jupynvim"]
  local Log = require("jupynvim.log")
  local real_warn, logged = Log.warn, {}
  ---@diagnostic disable-next-line: duplicate-set-field
  Log.warn = function(m) logged[#logged + 1] = tostring(m) end
  local real_notify, straight = vim.notify, 0
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.notify = function(msg, level)
    if #notices == 0 then straight = straight + 1 end
    real_notify(msg, level)
  end
  local WHY = "the backend exited (code=127) before it answered"
  local ok, err = pcall(function()
    -- a listing that failed, and no deploy that said why
    notes, notices, logged, straight = {}, {}, {}, 0
    local r = new_remote("pk4", "error", 0)
    Explorer.open("pk4")
    local p = pickers[#pickers]
    vim.wait(3000, function() return #notices > 0 end, 10)
    local n = notices[1] or {}
    chk("P4 the listing's failure goes through the notice, not vim.notify straight", #notices == 1 and straight == 0,
        inspect1(notices) .. " straight " .. straight)
    chk("P4 a WARN, the whole line, a short form that fits 50 columns, and the whole line for the log",
        n.level == vim.log.levels.WARN and n.line == "jupynvim: fs_list failed: " .. WHY
        and n.short == "jupynvim: listing failed; see the log" and #n.short <= 38 and n.full == n.line, inspect1(n))
    -- the same for a filter's file list
    notes, notices = {}, {}
    p.pattern = "b"
    p:find()
    vim.wait(3000, function() return #notices > 0 end, 10)
    n = notices[1] or {}
    chk("P4 a filter's file list: the same", #notices == 1 and n.line == "jupynvim: find_files failed: " .. WHY
        and n.short == "jupynvim: listing failed; see the log" and n.full == n.line, inspect1(notices))
    p.pattern = ""
    -- a backend that never answered, after a deploy that gave a WARN: that
    -- notice says why, and it stays the last line
    notes, notices, logged = {}, {}, {}
    J._deploy_said.pk4 = { level = vim.log.levels.ERROR, line = "jupynvim: pk4: backend refused" }
    reconnect("pk4")
    local before = r.calls.fs_list
    Explorer.open("pk4")
    vim.wait(3000, function() return r.calls.fs_list > before and #logged > 0 end, 10)
    vim.wait(100, function() return #notices > 0 end, 10)
    chk("P4 the deploy said why: nothing over its notice, and the log has the line",
        #notices == 0 and #notes == 0 and logged[1] == "jupynvim: fs_list failed: " .. WHY,
        inspect1(notices) .. " " .. inspect1(logged))
    -- a backend that did answer: that failure is its own
    notes, notices = {}, {}
    r.client.heard = true
    p.pattern = "b"
    p:find()
    vim.wait(3000, function() return #notices > 0 end, 10)
    chk("P4 a backend that answered, after a deploy that gave a WARN: its failure is said",
        #notices == 1 and notices[1].line == "jupynvim: find_files failed: " .. WHY, inspect1(notices))
    p.pattern = ""
    -- no client at all: nothing else will say why
    notes, notices = {}, {}
    local rr = new_remote("pk4r", "raise", 0)
    J._deploy_said.pk4r = { level = vim.log.levels.WARN, line = "jupynvim: pk4r: no signed backend" }
    Explorer.open("pk4r")
    chk("P4 a client_for that raises is said, whatever the deploy said", #notices == 0 and #notes == 1
        and notes[1].msg == "jupynvim: spawn failed: ENOENT" and notes[1].level == vim.log.levels.WARN
        and rr.client_for >= 1, inspect1(notices) .. " " .. inspect1(notes))
    local pr = pickers[#pickers]
    -- a line of the editor's own is said once in a turn of the loop (M._call_failed): the find is a turn later
    vim.wait(100, function() return false end, 10)
    notes, notices = {}, {}
    pr.pattern = "b"
    pr:find()
    chk("P4 a client_for that raises under a filter is said", #notices == 0 and #notes == 1
        and notes[1].msg == "jupynvim: spawn failed: ENOENT" and notes[1].level == vim.log.levels.WARN,
        inspect1(notices) .. " " .. inspect1(notes))
    pr.pattern = ""
  end)
  Log.warn = real_warn
  vim.notify = real_notify
  J._deploy_said.pk4, J._deploy_said.pk4r = nil, nil
  Explorer.reset("pk4")
  Explorer.reset("pk4r")
  assert(ok, err)
end)

-- ── P5 who says a call that failed ───────────────────────────────────────
case("P5 a call that failed: who says it", function()
  local J = package.loaded["jupynvim"]
  local Log = require("jupynvim.log")
  local real_warn, logged = Log.warn, {}
  ---@diagnostic disable-next-line: duplicate-set-field
  Log.warn = function(m) logged[#logged + 1] = tostring(m) end
  local ERROR, WARN = vim.log.levels.ERROR, vim.log.levels.WARN
  -- what one call says: the notices, the notes (each notice is a note too,
  -- the stand-in's _notice prints one) and the log
  local function say(alias, cl, opts)
    notes, notices, logged = {}, {}, {}
    J._call_failed(alias, "open", "the reason", cl, opts)
    return { notices = notices, notes = notes, logged = logged }
  end
  local LINE = "jupynvim: open failed: the reason"
  local ok, err = pcall(function()
    J._deploy_said.pk5 = { level = ERROR, line = "jupynvim: pk5: backend refused" }
    local r = say("pk5", { dead = true })
    chk("P5 dead, never answered, the deploy said why: only the log has it",
        #r.notices == 0 and #r.notes == 0 and #r.logged == 1 and r.logged[1] == LINE, inspect1(r))
    r = say("pk5", {})
    chk("P5 alive, never answered, the deploy said why: nothing else will say a timeout, so it is said in one line",
        #r.notices == 1 and r.notices[1].line == LINE and r.notices[1].level == ERROR and r.notices[1].full == LINE
        and vim.deep_equal(r.notices[1].short, { "jupynvim: open failed; see the log", "jupynvim: open failed" }),
        inspect1(r))
    r = say("pk5", { dead = true, heard = true })
    chk("P5 a backend that answered, the deploy said why: its own error, whole, straight to the message line",
        #r.notices == 0 and #r.notes == 1 and r.notes[1].msg == LINE and r.notes[1].level == ERROR and #r.logged == 0,
        inspect1(r))
    r = say("pk5", { heard = true }, { fit = true })
    chk("P5 and with fit, through the notice", #r.notices == 1 and r.notices[1].line == LINE, inspect1(r))
    r = say("pk5", nil)
    chk("P5 no client at all, the deploy said why: said in one line", #r.notices == 1 and r.notices[1].line == LINE,
        inspect1(r))
    J._deploy_said.pk5 = nil
    r = say("pk5", { dead = true })
    chk("P5 dead, never answered, the deploy said nothing: said in one line",
        #r.notices == 1 and r.notices[1].line == LINE and #r.logged == 0, inspect1(r))
    for _, alias in ipairs({ false, "", "local" }) do
      J._deploy_said[alias or "x"] = { level = ERROR, line = "stale" }
      r = say(alias or nil, { dead = true })
      chk(("P5 a local backend (%s): the plain line, whatever it heard"):format(tostring(alias or nil)),
          #r.notices == 0 and #r.notes == 1 and r.notes[1].msg == LINE and r.notes[1].level == ERROR, inspect1(r))
      J._deploy_said[alias or "x"] = nil
    end
    r = say("pk5", { heard = true }, { line = "own wording: the reason", level = WARN })
    chk("P5 wording and a level of the caller's own", #r.notes == 1 and r.notes[1].msg == "own wording: the reason"
        and r.notes[1].level == WARN, inspect1(r))
    r = say("pk5", {}, { line = "own wording: the reason", short = "own short" })
    chk("P5 and its short form", #r.notices == 1 and r.notices[1].line == "own wording: the reason"
        and r.notices[1].short == "own short", inspect1(r))
    -- every caller goes through it: a failed call printed straight would
    -- stop at a hit-enter prompt, or cover the refusal
    local straight = {}
    for _, f in ipairs({ "init", "backend/commands", "remote/explorer", "remote/explorer_picker", "remote/pick", "remote/term" }) do
      local p = REPO .. "/lua/jupynvim/" .. f .. ".lua"
      for n, l in ipairs(vim.fn.readfile(p)) do
        local what = l:match('vim%.notify%("[^"]-([%a_]+) failed: " %.%. tostring')
        if what and vim.tbl_contains({ "open", "fs_read", "fs_write", "find_files", "fs_list", "search", "proc_spawn", "create",
            "delete", "rename" }, what) then
          straight[#straight + 1] = f .. ":" .. n .. " " .. what
        end
      end
    end
    chk("P5 no caller prints a failed call straight", #straight == 0, table.concat(straight, ", "))
  end)
  Log.warn = real_warn
  J._deploy_said.pk5 = nil
  assert(ok, err)
end)

case("P6 a notice", function()
  -- connect.lua's own notice(), not the stand-in's, on the real echo: it
  -- reads :messages. Neovim's messages go to stderr here. A WARN or an ERROR
  -- it holds is the H case's; these are the rows every level shares.
  local J = {}
  require("jupynvim.backend.connect").install(J)
  with_editor_lines(J)
  J._notice_grace_ms = 0    -- a key typed ends a held line at once here
  local ERROR, WARN, INFO = vim.log.levels.ERROR, vim.log.levels.WARN, vim.log.levels.INFO
  local real_echo, spec_notify, real_cmd = vim.api.nvim_echo, vim.notify, vim.cmd
  local cmdheight0 = vim.o.cmdheight
  local echoes, redraws, seen, order
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.api.nvim_echo = function(chunks, history, opts)
    echoes[#echoes + 1] = { text = chunks[1][1], hl = chunks[1][2], history = history, err = opts and opts.err }
    order[#order + 1] = "echo"
    return real_echo(chunks, history, opts or {})
  end
  vim.cmd = setmetatable({}, { __index = real_cmd, __call = function(_, c)
    if c == "redraw" then
      redraws = redraws + 1
      order[#order + 1] = "redraw"
    else
      return real_cmd(c)
    end
  end })
  local function safe() vim.api.nvim_exec_autocmds("SafeState", {}) end
  -- what an earlier row left pending or held goes first
  local function fresh()
    echoes, redraws, seen, order = {}, 0, {}, {}
    vim.api.nvim_feedkeys(" ", "tx", false)
    safe()
    echoes, redraws, seen, order = {}, 0, {}, {}
    real_cmd("messages clear")
  end
  -- the line a command prints of its own, as :cc's "(1 of 1)"
  local function plain(line) real_echo({ { line } }, true, {}) end
  local function in_messages(line)
    local n = 0
    for _, l in ipairs(vim.split(vim.api.nvim_exec2("messages", { output = true }).output or "", "\n")) do
      if vim.trim(l) == line then n = n + 1 end
    end
    return n
  end
  local function autocmds()
    local okg, au = pcall(vim.api.nvim_get_autocmds, { group = "jupynvim_notice", event = "SafeState" })
    return okg and #au or 0
  end
  -- a notice inside a literal :silent
  _G.__p6_notice = function(level, line) J._notice(level, line, "p6 short") end
  local function silent(level, line)
    real_cmd(("silent lua _G.__p6_notice(%d, %q)"):format(level, line))
  end
  local ok, err = pcall(function()
    vim.notify = neovims_notify
    -- an INFO: said, and once more at the next SafeState while it is last
    fresh()
    J._notice(INFO, "p6 an info", "p6 short")
    safe()
    chk("P6 an INFO while it is last: the same line again", #echoes == 2 and echoes[2].text == "p6 an info"
        and echoes[2].hl == nil and echoes[2].history == false and in_messages("p6 an info") == 1, inspect1(echoes))
    fresh()
    J._notice(INFO, "p6 an info", "p6 short")
    plain("(1 of 1): n")
    safe()
    chk("P6 an INFO gives way to the command's own line", #echoes == 1, inspect1(echoes))
    -- a literal :silent hides a WARN and an INFO, as it says
    for _, l in ipairs({ { WARN, "WARN" }, { INFO, "INFO" } }) do
      fresh()
      silent(l[1], "p6 silent line")
      local n = #echoes
      safe()
      chk(("P6 :silent: a %s stays hidden: no echo, not in :messages"):format(l[2]),
          #echoes == n and in_messages("p6 silent line") == 0, inspect1(echoes))
    end
    -- B12: one read of the last message, with :messages at its 500-line
    -- history. Rule 5's limits: 5 ms at a 1-minute load of 8 or less, five
    -- times that above.
    fresh()
    for i = 1, 500 do plain("p6 fill " .. i) end
    local lines = #vim.split(vim.api.nvim_exec2("messages", { output = true }).output or "", "\n")
    local read, ms = nil, {}
    for i = 1, 20 do
      local t0 = uv.hrtime()
      read = vim.api.nvim_exec2("1messages", { output = true }).output
      ms[i] = (uv.hrtime() - t0) / 1e6
    end
    table.sort(ms)
    local load1, lim = uv.loadavg(), 5
    if load1 > 8 then lim = 25 end
    chk(("B12 one read of the last message, %d lines of history: median of 20 %.3f ms, at most %d ms (load %.2f)")
        :format(lines, ms[10], lim, load1), lines >= 500 and vim.trim(read) == "p6 fill 500" and ms[10] <= lim, read)

    -- a vim.notify of the user's gets it, at its level, and nothing is left for later
    fresh()
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.notify = function(m, l) seen[#seen + 1] = { m, l } end
    J._notice(ERROR, "p6 for snacks", "p6 short")
    chk("P6 a vim.notify of the user's gets the line and the level, and nothing is echoed besides",
        #seen == 1 and seen[1][1] == "p6 for snacks" and seen[1][2] == ERROR and #echoes == 0, inspect1({ seen, echoes }))
    chk("P6 and a :redraw follows it, as any notice", redraws == 2, redraws)
    safe()
    chk("P6 and nothing at SafeState", #seen == 1 and #echoes == 0 and redraws == 2, inspect1({ seen, echoes }))
    J._notice(WARN, "p6 warn for snacks", "p6 short")
    safe()
    chk("P6 a WARN too", #seen == 2 and seen[2][2] == WARN and #echoes == 0 and autocmds() == 0, inspect1({ seen, echoes }))
    -- nvim-notify's is a table that can be called
    fresh()
    ---@diagnostic disable-next-line: assign-type-mismatch
    vim.notify = setmetatable({}, { __call = function(_, m, l) seen[#seen + 1] = { m, l } end })
    local okt, terr = pcall(J._notice, ERROR, "p6 for a table", "p6 short")
    chk("P6 a vim.notify that is a callable table gets it too", okt and #seen == 1 and seen[1][1] == "p6 for a table"
        and seen[1][2] == ERROR and #echoes == 0, tostring(terr))
    safe()
    chk("P6 and nothing at SafeState", #seen == 1 and #echoes == 0, inspect1({ seen, echoes }))
    -- one that hands ERROR on to Neovim's own: the error path after all,
    -- whatever it did to the text
    for _, w in ipairs({ { "keeps the text", function(m) return m end, "p6 handed on" },
                         { "rewrites it", function(m) return "[app] " .. m end, "[app] p6 handed on" } }) do
      fresh()
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.notify = function(m, l, o) return neovims_notify(w[2](m), l, o) end
      pcall(J._notice, ERROR, "p6 handed on", "p6 short")
      chk(("P6 a vim.notify that hands it on and %s: Neovim's error path has the line"):format(w[1]),
          #echoes == 1 and echoes[1].err == true and echoes[1].text == w[3], inspect1(echoes))
      chk(("P6 a vim.notify that hands it on and %s: no :redraw follows it, which would take its prompt away")
          :format(w[1]), redraws == 1, redraws)
      safe()
      chk(("P6 a vim.notify that hands it on and %s: nothing at SafeState"):format(w[1]), #echoes == 1 and redraws == 1,
          inspect1(echoes))
    end
    vim.notify = neovims_notify
    -- :messages shows a control character as ^[, so the line reads as not kept
    fresh()
    local okc, cerr = pcall(J._notice, ERROR, "p6 \27 x", "p6 short")
    local okw, werr = pcall(J._notice, WARN, "p6 \27 y", "p6 short")
    local oks, serr = pcall(safe)
    chk("P6 a line with a control character: no raise", okc and okw and oks, tostring(cerr or werr or serr))
  end)
  vim.api.nvim_feedkeys(" ", "tx", false)   -- a line still held ends here, whatever row stopped
  vim.api.nvim_echo, vim.notify, vim.cmd = real_echo, spec_notify, real_cmd
  vim.o.cmdheight = cmdheight0
  _G.__p6_notice = nil
  assert(ok, err)
end)

case("H a held notice", function()
  -- A WARN or an ERROR is held in one float on the row right above the one a
  -- one-line message uses, at the right edge, at every 'cmdheight': up to
  -- three lines, newest at the bottom, until a key is typed with no prompt
  -- up, at least M._notice_grace_ms after its newest line. Nothing runs while
  -- it is held, so no later line takes it and it takes none.
  local J = {}
  require("jupynvim.backend.connect").install(J)
  with_editor_lines(J)
  local grace0 = J._notice_grace_ms
  J._notice_grace_ms = 0    -- a key typed ends a held line at once, but in the grace rows
  local ERROR, WARN, INFO = vim.log.levels.ERROR, vim.log.levels.WARN, vim.log.levels.INFO
  local real_echo, spec_notify, real_cmd, real_on_key, real_mode =
    vim.api.nvim_echo, vim.notify, vim.cmd, vim.on_key, vim.api.nvim_get_mode
  local ch0, lines0, cols0 = vim.o.cmdheight, vim.o.lines, vim.o.columns
  local ns = vim.api.nvim_create_namespace("jupynvim_notice")
  local echoes, redraws, order, keyfns = {}, 0, {}, {}
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.api.nvim_echo = function(chunks, history, opts)
    echoes[#echoes + 1] = { text = chunks[1] and chunks[1][1], hl = chunks[1] and chunks[1][2], history = history,
      err = opts and opts.err }
    order[#order + 1] = "echo"
    return real_echo(chunks, history, opts or {})
  end
  vim.cmd = setmetatable({}, { __index = real_cmd, __call = function(_, c)
    if c == "redraw" then
      redraws = redraws + 1
      order[#order + 1] = "redraw"
    else
      return real_cmd(c)
    end
  end })
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.on_key = function(fn, id, opts)
    keyfns[#keyfns + 1] = { fn = fn, ns = id }
    return real_on_key(fn, id, opts)
  end
  vim.notify = neovims_notify
  local function held() return J._notice_held and J._notice_held() or nil end
  -- the INFO line's text at 'cmdheight' 0, or false
  local function info() return J._notice_info and J._notice_info() or false end
  local function floats()
    local t = {}
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then t[#t + 1] = w end
    end
    return t
  end
  local function hwin() local f = floats(); return #f == 1 and f[1] or nil end
  local function hcfg()
    local w = hwin()
    if not w then return {} end
    local c = vim.api.nvim_win_get_config(w)
    return { relative = c.relative, row = c.row, col = c.col, width = c.width, height = c.height, zindex = c.zindex,
      focusable = c.focusable }
  end
  local function hlines()
    local w = hwin()
    return w and vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false) or {}
  end
  local function hls()   -- the highlight of each line, by its extmark
    local w, t = hwin(), {}
    if not w then return t end
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(w), ns, 0, -1, { details = true })) do
      t[m[2] + 1] = m[4].hl_group
    end
    return t
  end
  local function typed_key() vim.api.nvim_feedkeys(" ", "tx", false) end
  local function fed_key() vim.api.nvim_feedkeys("j", "nx", false) end
  local function safe() vim.api.nvim_exec_autocmds("SafeState", {}) end
  local function reset()
    local g = J._notice_grace_ms
    J._notice_grace_ms = 0
    typed_key(); safe(); typed_key()
    J._notice_grace_ms = g
    echoes, redraws, order = {}, 0, {}
    real_cmd("messages clear")
  end
  local function say(level, text) return pcall(J._notice, level, text, text) end
  local function same(a, b) return vim.deep_equal(a, b) end
  local function in_messages(line)
    local n = 0
    for _, l in ipairs(vim.split(vim.api.nvim_exec2("messages", { output = true }).output or "", "\n")) do
      if vim.trim(l) == line then n = n + 1 end
    end
    return n
  end
  local function autocmds(group, event)
    local okg, au = pcall(vim.api.nvim_get_autocmds, { group = group, event = event })
    return okg and #au or 0
  end
  local function wait_ms(n) vim.wait(n, function() return false end, 5) end
  -- the row a one-line message uses is lines - max(cmdheight, 1); the hold is right above it
  local function want_row(height) return vim.o.lines - math.max(vim.o.cmdheight, 1) - height end
  _G.__h_notice = function(level, line) J._notice(level, line, line) end
  local function silent(level, line) real_cmd(("silent lua _G.__h_notice(%d, %q)"):format(level, line)) end
  local ok, err = pcall(function()
    -- placement, at 'cmdheight' 0, 1 and 2
    for _, ch in ipairs({ 0, 1, 2 }) do
      vim.o.cmdheight = ch
      reset()
      local t = "jupynvim: h1 refused at " .. ch
      say(ERROR, t)
      local c, w = hcfg(), hwin()
      local tag = ("H%d cmdheight %d:"):format(ch + 1, ch)
      chk(tag .. " an ERROR is held at once, in one float", same(held(), { t }) and #floats() == 1, inspect1(held()))
      chk(tag .. " its line is the text with a blank each side, in ErrorMsg",
          same(hlines(), { " " .. t .. " " }) and same(hls(), { "ErrorMsg" }), inspect1({ hlines(), hls() }))
      chk(tag .. " on the row right above the one a one-line message uses, at the right edge",
          c.relative == "editor" and c.height == 1 and c.width == #t + 2 and c.row == want_row(1)
            and c.col == vim.o.columns - c.width, inspect1(c))
      chk(tag .. " zindex 99 (under the popup menu's 100), never focusable", c.zindex == 99 and c.focusable == false,
          inspect1(c))
      chk(tag .. " MsgArea for its Normal and no wrap, on that window alone",
          w ~= nil and vim.wo[w].winhighlight == "Normal:MsgArea" and vim.wo[w].wrap == false,
          w and (vim.wo[w].winhighlight .. " " .. tostring(vim.wo[w].wrap)))
      reset()
      local t4 = "jupynvim: h4 an info " .. ch
      say(INFO, t4)
      if ch == 0 then
        -- at 'cmdheight' 0 a repaint wipes Neovim's own line, so the INFO is
        -- the float's INFO line: not held, no highlight, nothing pending
        local c4 = hcfg()
        chk("H4 cmdheight 0: an INFO is not held but is the float's INFO line, its text with a blank each side, no highlight",
            same(held(), {}) and info() == t4 and #floats() == 1 and same(hlines(), { " " .. t4 .. " " })
              and same(hls(), {}), inspect1({ held(), info(), hlines(), hls() }))
        chk("H4 cmdheight 0: the INFO line is on the row right above the one a one-line message uses, at the right edge, zindex 99",
            c4.row == want_row(1) and c4.col == vim.o.columns - c4.width and c4.width == #t4 + 2 and c4.height == 1
              and c4.zindex == 99, inspect1(c4))
        chk("H4 cmdheight 0: the INFO line arms nothing (no show-once-more): :redraw, the line, :redraw, in :messages once",
            info() == t4 and autocmds("jupynvim_notice") == 0 and same(order, { "redraw", "echo", "redraw" })
              and in_messages(t4) == 1, inspect1({ order, autocmds("jupynvim_notice"), in_messages(t4) }))
      else
        chk(("H4 cmdheight %d: an INFO is never held"):format(ch), same(held(), {}) and #floats() == 0 and not info(),
            inspect1({ held(), info() }))
      end
    end

    -- the row and its clear echo at 1, none at 0
    vim.o.cmdheight = 1
    reset()
    say(WARN, "jupynvim: h5 refused")
    chk("H5 cmdheight 1: said, held, the row cleared, painted: :redraw, the line, :redraw, an empty echo, :redraw",
        same(order, { "redraw", "echo", "redraw", "echo", "redraw" }) and echoes[1].text == "jupynvim: h5 refused"
          and echoes[1].hl == "WarningMsg" and echoes[1].history == true and echoes[2].text == ""
          and echoes[2].history == false and same(held(), { "jupynvim: h5 refused" }), inspect1({ order, echoes }))
    chk("H5 so it is on screen once, held, and in :messages once", in_messages("jupynvim: h5 refused") == 1
        and same(held(), { "jupynvim: h5 refused" }), in_messages("jupynvim: h5 refused"))
    reset()
    say(ERROR, "jupynvim: h5 error")
    chk("H5 an ERROR the same, by a plain echo in ErrorMsg, never the error path",
        same(order, { "redraw", "echo", "redraw", "echo", "redraw" }) and echoes[1].hl == "ErrorMsg"
          and not echoes[1].err and echoes[2].text == "" and same(held(), { "jupynvim: h5 error" }),
        inspect1({ order, echoes }))
    vim.o.cmdheight = 2
    reset()
    say(WARN, "jupynvim: h5 at 2")
    chk("H5 cmdheight 2: the row cleared too", same(order, { "redraw", "echo", "redraw", "echo", "redraw" })
        and echoes[2].text == "" and same(held(), { "jupynvim: h5 at 2" }), inspect1(order))
    vim.o.cmdheight = 0
    reset()
    say(WARN, "jupynvim: h6 refused")
    chk("H6 cmdheight 0: no clear echo: :redraw, the line, :redraw", same(order, { "redraw", "echo", "redraw" })
        and same(held(), { "jupynvim: h6 refused" }), inspect1({ order, held() }))
    -- inside an autocommand, as the BufReadCmd of a remote file is
    vim.o.cmdheight = 1
    local group = vim.api.nvim_create_augroup("h_notice", { clear = true })
    vim.api.nvim_create_autocmd("BufReadCmd", { group = group, pattern = "hnotice://*", callback = function()
      J._notice(ERROR, "jupynvim: h6 inside", "jupynvim: h6 inside")
    end })
    reset()
    real_cmd("edit hnotice://x" .. tostring(uv.hrtime()))
    local n6 = #echoes
    safe()
    chk("H6 inside an autocommand: said once, held, the row cleared, and nothing at SafeState",
        n6 == 2 and #echoes == 2 and echoes[1].text == "jupynvim: h6 inside" and echoes[2].text == ""
          and same(held(), { "jupynvim: h6 inside" }) and in_messages("jupynvim: h6 inside") == 1,
        inspect1({ echoes, held() }))
    vim.api.nvim_del_augroup_by_id(group)
    reset()
    local verbose = vim.o.verbose
    vim.o.verbose = 1
    local okv = say(ERROR, "jupynvim: h6 verbose")
    vim.o.verbose = verbose
    chk("H6 under 'verbose' too", okv and same(held(), { "jupynvim: h6 verbose" }), inspect1(held()))

    -- the stack: up to three, newest at the bottom; a repeat moves down; a fourth drops the oldest
    vim.o.cmdheight = 1
    reset()
    local a, b, c3, d = "jupynvim: h7 a much longer refusal, said first", "jupynvim: h7 拒否 b", "jupynvim: h7 c",
      "jupynvim: h7 d"
    say(ERROR, a); say(WARN, b); say(ERROR, c3)
    local c = hcfg()
    chk("H7 three notices: one float, three lines, the newest at the bottom", #floats() == 1 and same(held(), { a, b, c3 })
        and same(hlines(), { " " .. a .. " ", " " .. b .. " ", " " .. c3 .. " " }), inspect1(hlines()))
    chk("H7 each line in its own highlight", same(hls(), { "ErrorMsg", "WarningMsg", "ErrorMsg" }), inspect1(hls()))
    chk("H7 as wide as its widest line's display width, three rows, above the message row, at the right edge",
        c.width == vim.api.nvim_strwidth(a) + 2 and c.height == 3 and c.row == want_row(3)
          and c.col == vim.o.columns - c.width, inspect1(c))
    say(ERROR, a)
    chk("H8 a text already held moves to the bottom, not twice", same(held(), { b, c3, a })
        and same(hlines(), { " " .. b .. " ", " " .. c3 .. " ", " " .. a .. " " }) and hcfg().height == 3,
        inspect1(hlines()))
    say(WARN, d)
    c = hcfg()
    chk("H9 a fourth drops the oldest", same(held(), { c3, a, d }) and c.height == 3
        and c.width == vim.api.nvim_strwidth(a) + 2 and same(hls(), { "ErrorMsg", "ErrorMsg", "WarningMsg" }),
        inspect1({ held(), c }))
    say(WARN, b); say(WARN, c3)
    c = hcfg()
    chk("H9 once its widest line is gone the float narrows to the widest left, by display cells (a CJK line)",
        same(held(), { d, b, c3 }) and c.width == vim.api.nvim_strwidth(b) + 2 and c.width < #b + 2
          and c.col == vim.o.columns - c.width, inspect1(c))
    reset()
    say(WARN, "jupynvim: h8 x"); say(ERROR, "jupynvim: h8 y"); say(WARN, "jupynvim: h8 x")
    chk("H8 a repeat with one other line held: two lines, the repeat at the bottom, not twice",
        same(held(), { "jupynvim: h8 y", "jupynvim: h8 x" }) and #hlines() == 2 and hcfg().height == 2
          and same(hls(), { "ErrorMsg", "WarningMsg" }), inspect1({ held(), hlines() }))

    -- the grace and the end
    chk("H10 the grace is 2000 ms by default", grace0 == 2000, grace0)
    J._notice_grace_ms = 50
    reset()
    say(WARN, "jupynvim: h12 refused")
    typed_key()
    chk("H12 a key typed within the grace does not end it", same(held(), { "jupynvim: h12 refused" }) and #floats() == 1,
        inspect1(held()))
    wait_ms(80)
    fed_key()
    chk("H13 a key the plugin feeds after the grace does not end it", same(held(), { "jupynvim: h12 refused" })
        and #floats() == 1, inspect1(held()))
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.api.nvim_get_mode = function() return { mode = "r", blocking = false } end
    local okp = pcall(typed_key)
    vim.api.nvim_get_mode = real_mode
    chk("H14 a key typed at a prompt (mode r) does not end it", okp and same(held(), { "jupynvim: h12 refused" })
        and #floats() == 1, inspect1(held()))
    keyfns = {}
    typed_key()
    chk("H12 a key typed after the grace ends it", same(held(), {}) and #floats() == 0, inspect1(held()))
    local removed = false
    for _, k in ipairs(keyfns) do if k.fn == nil and k.ns == ns then removed = true end end
    chk("H15 the end leaves nothing: no float, no key handler, no resize autocommand, nothing pending", removed
        and #floats() == 0 and autocmds("jupynvim_notice_row") == 0 and autocmds("jupynvim_notice") == 0,
        inspect1({ removed, #floats(), autocmds("jupynvim_notice_row"), autocmds("jupynvim_notice") }))
    reset()
    say(WARN, "jupynvim: h24 older")
    wait_ms(80)
    say(ERROR, "jupynvim: h24 newer")
    typed_key()
    chk("H24 a newer notice adds a line and starts the grace again", same(held(), { "jupynvim: h24 older", "jupynvim: h24 newer" }),
        inspect1(held()))
    wait_ms(80)
    typed_key()
    chk("H24 and a key after its grace ends both", same(held(), {}) and #floats() == 0, inspect1(held()))
    J._notice_grace_ms = 0

    -- the INFO line at 'cmdheight' 0: below the held lines, not held, replaced
    -- by a newer INFO, removed by a hold and by the first typed key
    vim.o.cmdheight = 0
    reset()
    local i1, i2 = "jupynvim: h25 first info", "jupynvim: h25 second info"
    say(INFO, i1); say(INFO, i2)
    chk("H25 cmdheight 0, two INFOs: the float shows only the second, each once in :messages",
        info() == i2 and same(held(), {}) and #floats() == 1 and same(hlines(), { " " .. i2 .. " " })
          and in_messages(i1) == 1 and in_messages(i2) == 1, inspect1({ info(), hlines(), in_messages(i1) }))
    reset()
    local w26, w26b, i26, i26b = "jupynvim: h26 refused", "jupynvim: h26 refused again", "jupynvim: h26 info",
      "jupynvim: h26 info again"
    say(INFO, i26)
    local pre = info()
    say(WARN, w26)
    chk("H26 cmdheight 0, an INFO line then a WARN: the WARN takes the INFO line's place",
        pre == i26 and same(hlines(), { " " .. w26 .. " " }) and same(hls(), { "WarningMsg" }) and not info()
          and same(held(), { w26 }), inspect1({ pre, hlines(), hls(), info() }))
    reset()
    say(WARN, w26); say(INFO, i26)
    c = hcfg()
    chk("H26 cmdheight 0, a WARN held then an INFO: the INFO line below it, two rows, a highlight on the held line only",
        same(hlines(), { " " .. w26 .. " ", " " .. i26 .. " " }) and c.height == 2 and c.row == want_row(2)
          and same(hls(), { "WarningMsg" }) and same(held(), { w26 }) and info() == i26,
        inspect1({ hlines(), hls(), c }))
    say(INFO, i26b)
    chk("H26 cmdheight 0, another INFO replaces the INFO line", same(hlines(), { " " .. w26 .. " ", " " .. i26b .. " " })
        and info() == i26b and same(held(), { w26 }), inspect1(hlines()))
    pre = info()
    say(WARN, w26b)
    chk("H26 cmdheight 0, then a WARN: held below the first, the INFO line gone",
        pre == i26b and same(hlines(), { " " .. w26 .. " ", " " .. w26b .. " " }) and not info()
          and same(held(), { w26, w26b }) and same(hls(), { "WarningMsg", "WarningMsg" }),
        inspect1({ pre, hlines(), info() }))
    reset()
    local h27 = { "jupynvim: h27 a", "jupynvim: h27 b", "jupynvim: h27 c" }
    local i27 = "jupynvim: h27 an INFO line wider than each held line"
    for _, t in ipairs(h27) do say(ERROR, t) end
    say(INFO, i27)
    c = hcfg()
    chk("H27 cmdheight 0, three held then a wider INFO: four lines, as wide as the INFO line, right above the message row, at the right edge",
        same(held(), h27) and info() == i27 and #hlines() == 4 and hlines()[4] == " " .. i27 .. " " and c.height == 4
          and c.row == want_row(4) and c.width == vim.api.nvim_strwidth(i27) + 2 and c.col == vim.o.columns - c.width,
        inspect1({ held(), hlines(), c }))
    J._notice_grace_ms = 1e9
    reset()
    say(WARN, w26); say(INFO, i26)
    pre = same(hlines(), { " " .. w26 .. " ", " " .. i26 .. " " })
    typed_key()
    c = hcfg()
    chk("H28 cmdheight 0, a held line and an INFO line, a typed key within the grace: the INFO line goes, the held line stays, one row",
        pre and same(held(), { w26 }) and not info() and same(hlines(), { " " .. w26 .. " " }) and c.height == 1
          and c.row == want_row(1), inspect1({ pre, held(), info(), hlines(), c }))
    reset()
    say(INFO, i26)
    fed_key()
    chk("H28 cmdheight 0, only an INFO line: a key the plugin feeds keeps it", info() == i26 and #floats() == 1,
        inspect1({ info(), #floats() }))
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.api.nvim_get_mode = function() return { mode = "r", blocking = false } end
    local okr = pcall(typed_key)
    vim.api.nvim_get_mode = real_mode
    chk("H28 cmdheight 0, only an INFO line: a key typed at a prompt (mode r) keeps it",
        okr and info() == i26 and #floats() == 1, inspect1({ info(), #floats() }))
    pre = info()
    keyfns = {}
    typed_key()
    local gone28 = false
    for _, k in ipairs(keyfns) do if k.fn == nil and k.ns == ns then gone28 = true end end
    chk("H28 cmdheight 0, only an INFO line: a typed key ends it whatever the grace, and leaves nothing",
        pre == i26 and not info() and #floats() == 0 and gone28 and autocmds("jupynvim_notice_row") == 0
          and autocmds("jupynvim_notice") == 0,
        inspect1({ pre, info(), #floats(), gone28, autocmds("jupynvim_notice_row"), autocmds("jupynvim_notice") }))
    J._notice_grace_ms = 50
    reset()
    say(WARN, w26)
    wait_ms(70)
    say(INFO, i26)
    pre = same(hlines(), { " " .. w26 .. " ", " " .. i26 .. " " })
    typed_key()
    chk("H29 cmdheight 0, an INFO line does not start the grace again: a typed key past the held line's grace ends both",
        pre and #floats() == 0 and same(held(), {}) and not info(), inspect1({ pre, held(), info(), #floats() }))
    J._notice_grace_ms = 0
    reset()
    say(INFO, i1)
    silent(INFO, "jupynvim: h30 hidden")
    local over = same(hlines(), { " " .. i1 .. " " }) and info() == i1
    local l30 = hlines()
    reset()
    silent(INFO, "jupynvim: h30 hidden")
    chk("H30 cmdheight 0, an INFO :silent hid changes nothing: over an INFO line it stays as it was, with none no float",
        over and #floats() == 0 and not info(), inspect1({ l30, #floats(), info() }))
    reset()
    say(INFO, i1)
    pre = info()
    vim.o.cmdheight = 1
    say(INFO, i2)
    chk("H32 an INFO line at cmdheight 0, then cmdheight 1 and a kept INFO: the INFO line goes, the show-once-more is armed",
        pre == i1 and #floats() == 0 and not info() and autocmds("jupynvim_notice") == 1,
        inspect1({ pre, #floats(), info() }))
    vim.o.cmdheight = 0
    reset()
    say(INFO, i1)
    pre = info()
    vim.o.cmdheight = 1
    say(WARN, w26)
    chk("H32 an INFO line at cmdheight 0, then cmdheight 1 and a WARN: the float has the WARN only",
        pre == i1 and same(hlines(), { " " .. w26 .. " " }) and not info() and same(held(), { w26 }),
        inspect1({ pre, hlines(), info() }))
    vim.o.cmdheight = 1

    -- the command-line window
    reset()
    local in_cmdwin, h11ok, h11err, h11held, h11f = false, true, nil, nil, 0
    vim.api.nvim_create_autocmd("CmdwinEnter", { once = true, callback = function()
      in_cmdwin = vim.fn.getcmdwintype() ~= ""
      h11ok, h11err = pcall(J._notice, ERROR, "jupynvim: h11 cmdwin", "jupynvim: h11 cmdwin")
      h11held, h11f = held(), #floats()
    end })
    pcall(real_cmd, "normal! q:")
    chk("H11 the notice ran inside the command-line window", in_cmdwin, in_cmdwin)
    chk("H11 nothing raised there", h11ok, h11err)
    chk("H11 and it is held there, in a float", same(h11held, { "jupynvim: h11 cmdwin" }) and h11f == 1,
        inspect1({ h11held, h11f }))
    safe()
    chk("H11 and at SafeState it is in :messages exactly once", in_messages("jupynvim: h11 cmdwin") == 1,
        in_messages("jupynvim: h11 cmdwin"))

    -- the option's global value
    reset()
    local gl = vim.go.winhighlight
    say(WARN, "jupynvim: h16")
    chk("H16 the float's highlight does not leak into the option's global value", vim.go.winhighlight == gl,
        vim.go.winhighlight)
    real_cmd("new")
    chk("H16 nor into a new window", vim.wo.winhighlight == gl, vim.wo.winhighlight)
    real_cmd("close")

    -- a literal :silent, at 1 and at 0
    for _, ch in ipairs({ 1, 0 }) do
      vim.o.cmdheight = ch
      local tag = ("H17 cmdheight %d, :silent:"):format(ch)
      reset()
      silent(WARN, "jupynvim: h17 w")
      silent(INFO, "jupynvim: h17 i")
      chk(tag .. " a WARN and an INFO: nothing held, nothing in :messages", same(held(), {}) and #floats() == 0
          and in_messages("jupynvim: h17 w") == 0 and in_messages("jupynvim: h17 i") == 0, inspect1(held()))
      silent(ERROR, "jupynvim: h17 e")
      chk(tag .. " an ERROR: held at once, not yet in :messages", same(held(), { "jupynvim: h17 e" })
          and in_messages("jupynvim: h17 e") == 0, inspect1(held()))
      echoes, order = {}, {}
      safe()
      local want = ch == 0 and { "echo", "redraw" } or { "echo", "redraw", "echo" }
      chk(tag .. (ch == 0 and " at SafeState it is echoed with history, then a :redraw"
                  or " at SafeState it is echoed with history, a :redraw, then the row cleared"),
          same(order, want) and echoes[1].text == "jupynvim: h17 e" and echoes[1].hl == "ErrorMsg"
            and echoes[1].history == true and (ch == 0 or echoes[2].text == ""), inspect1({ order, echoes }))
      chk(tag .. " and it is in :messages once, still held, nothing left pending",
          in_messages("jupynvim: h17 e") == 1 and same(held(), { "jupynvim: h17 e" })
            and autocmds("jupynvim_notice", "SafeState") == 0, inspect1(held()))
    end
    vim.o.cmdheight = 1
    reset()
    silent(ERROR, "jupynvim: h17 first")
    silent(WARN, "jupynvim: h17 second")
    safe()
    chk("H17 :silent, an ERROR then a WARN: the ERROR comes back and is held, the WARN does not",
        in_messages("jupynvim: h17 first") == 1 and in_messages("jupynvim: h17 second") == 0
          and same(held(), { "jupynvim: h17 first" }), inspect1(held()))

    -- each shape of a vim.notify of the user's, at 'cmdheight' 1 and 0 (an INFO at 0 is H31's)
    local function shape(ch, label, fn, level, want, want_redraws)
      vim.o.cmdheight = ch
      reset()
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.notify = fn
      local text = ("jupynvim: h18 %s%s"):format(ch == 0 and "ch0 " or "", label)
      pcall(J._notice, level, text, text)
      local r = redraws
      vim.notify = neovims_notify
      chk(("H18 %sa vim.notify that %s: %s"):format(ch == 0 and "cmdheight 0, " or "", label,
            want and "held" or "nothing held"),
          same(held(), want and { text } or {}) and #floats() == (want and 1 or 0) and r == want_redraws
            and not info(),
          inspect1({ held(), r, #floats(), info() }))
    end
    for _, ch in ipairs({ 1, 0 }) do
      shape(ch, "shows it itself, at WARN", function() end, WARN, false, 2)
      shape(ch, "shows it itself, at ERROR", function() end, ERROR, false, 2)
      shape(ch, "hands a WARN on", function(m, l, o) return neovims_notify(m, l, o) end, WARN, true, 2)
      shape(ch, "rewrites a WARN and hands it on", function(m, l, o) return neovims_notify("[app] " .. m, l, o) end,
        WARN, true, 2)
      if ch == 1 then
        shape(ch, "hands an INFO on", function(m, l, o) return neovims_notify(m, l, o) end, INFO, false, 2)
      end
      shape(ch, "hands an ERROR on to the error path", function(m, l, o) return neovims_notify(m, l, o) end, ERROR,
        true, 1)
      shape(ch, "is a callable table", setmetatable({}, { __call = function() end }), ERROR, false, 2)
    end
    -- and at 0: an INFO it hands on to Neovim's own is the INFO line
    vim.o.cmdheight = 0
    reset()
    local t31 = "jupynvim: h31 handed on"
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.notify = function(m, l, o) return neovims_notify(m, l, o) end
    pcall(J._notice, INFO, t31, t31)
    local on31, f31, h31 = info(), #floats(), held()
    reset()
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.notify = function() end
    pcall(J._notice, INFO, "jupynvim: h31 its own", "jupynvim: h31 its own")
    vim.notify = neovims_notify
    chk("H31 cmdheight 0, a vim.notify of the user's: one that hands an INFO on gives the INFO line, nothing held; one that shows it itself, no float",
        on31 == t31 and f31 == 1 and same(h31, {}) and #floats() == 0 and not info(),
        inspect1({ on31, f31, h31, #floats(), info() }))
    vim.o.cmdheight = 1

    -- a resize
    reset()
    say(WARN, "jupynvim: h19")
    vim.o.lines, vim.o.columns = lines0 + 6, cols0 + 20
    vim.api.nvim_exec_autocmds("VimResized", {})
    c = hcfg()
    chk("H19 a resize moves it to the row above the new message row, at the new right edge",
        c.row == want_row(1) and c.col == vim.o.columns - c.width and c.zindex == 99 and c.focusable == false,
        inspect1(c))
    vim.o.lines, vim.o.columns = lines0, cols0
    vim.api.nvim_exec_autocmds("VimResized", {})
    chk("H19 and back", hcfg().row == want_row(1) and hcfg().col == vim.o.columns - hcfg().width, inspect1(hcfg()))
    -- H33: at 'cmdheight' 0, a held line and an INFO line move together
    vim.o.cmdheight = 0
    reset()
    say(WARN, "jupynvim: h33 refused"); say(INFO, "jupynvim: h33 info")
    vim.o.lines, vim.o.columns = lines0 + 6, cols0 + 20
    vim.api.nvim_exec_autocmds("VimResized", {})
    c = hcfg()
    chk("H33 cmdheight 0, a held line and an INFO line, a resize: the two-line float above the new message row, at the new right edge",
        info() == "jupynvim: h33 info" and #hlines() == 2 and c.height == 2 and c.row == want_row(2)
          and c.col == vim.o.columns - c.width, inspect1({ info(), c }))
    vim.o.lines, vim.o.columns = lines0, cols0
    vim.api.nvim_exec_autocmds("VimResized", {})
    c = hcfg()
    chk("H33 and back", info() == "jupynvim: h33 info" and c.height == 2 and c.row == want_row(2)
        and c.col == vim.o.columns - c.width, inspect1(c))
    vim.o.cmdheight = 1

    -- no window or buffer event for a notebook to rebuild on
    local ev = {}
    local evg = vim.api.nvim_create_augroup("h_events", { clear = true })
    for _, e in ipairs({ "WinNew", "WinClosed", "WinEnter", "BufEnter", "BufWinEnter" }) do
      vim.api.nvim_create_autocmd(e, { group = evg, callback = function() ev[#ev + 1] = e end })
    end
    reset(); ev = {}
    say(WARN, "jupynvim: h20 first")
    local h20 = held()
    say(ERROR, "jupynvim: h20 second")
    typed_key()
    chk("H20 opening, adding to and closing the float fire no WinNew, WinClosed, WinEnter, BufEnter", #ev == 0
        and same(h20, { "jupynvim: h20 first" }) and same(held(), {}), inspect1({ ev, h20 }))
    -- H34: the INFO line's open, change and close at 'cmdheight' 0
    vim.o.cmdheight = 0
    reset(); ev = {}
    say(INFO, "jupynvim: h34 first")
    local i34 = info()
    say(INFO, "jupynvim: h34 second")
    local i34b = info()
    typed_key()
    chk("H34 cmdheight 0, opening, changing and closing the INFO line fire none of those five events",
        #ev == 0 and i34 == "jupynvim: h34 first" and i34b == "jupynvim: h34 second" and not info() and #floats() == 0,
        inspect1({ ev, i34, i34b }))
    vim.o.cmdheight = 1
    vim.api.nvim_del_augroup_by_id(evg)

    -- a burst
    reset()
    for i = 1, 50 do say(i % 2 == 0 and ERROR or WARN, "jupynvim: h21 burst " .. i) end
    chk("H21 a burst of 50: one float with the last three, nothing pending", #floats() == 1
        and same(held(), { "jupynvim: h21 burst 48", "jupynvim: h21 burst 49", "jupynvim: h21 burst 50" })
        and #hlines() == 3 and autocmds("jupynvim_notice", "SafeState") == 0, inspect1(held()))

    -- the later lines after a held ERROR, at 1 and at 0: nothing of ours runs
    for _, ch in ipairs({ 1, 0 }) do
      vim.o.cmdheight = ch
      reset()
      local t = "jupynvim: h22 refused"
      say(ERROR, t)
      local c0, l0 = hcfg(), hlines()
      local laters = {
        { "a vim.notify INFO", function() vim.notify("jupynvim: kernel 'x' started", INFO) end },
        { "a vim.notify WARN", function() vim.notify("jupynvim: LSP probe failed on fake", WARN) end },
        { "echo 'x'", function() real_cmd("echo 'x'") end },
        { "echo ''", function() real_cmd("echo ''") end },
        { "vim.fn.execute('echo 1')", function() vim.fn.execute("echo 1") end },
        { "an ErrorMsg echo", function() real_echo({ { "an error line", "ErrorMsg" } }, true, {}) end },
        { "a print inside a command", function() real_cmd("lua print('a print inside a command')") end },
      }
      for _, l in ipairs(laters) do
        echoes, redraws = {}, 0
        l[2]()
        safe()
        local mine = #vim.tbl_filter(function(x) return x.text == t or x.text == "" end, echoes)
        chk(("H22 cmdheight %d, %s after a held ERROR: no echo of ours, no :redraw, the float as it was"):format(ch, l[1]),
            mine == 0 and redraws == 0 and same(held(), { t }) and same(hcfg(), c0) and same(hlines(), l0),
            inspect1({ mine, redraws, hcfg() }))
      end
      -- B14 with H23: 1000 SafeStates while held
      echoes, redraws = {}, 0
      for _ = 1, 1000 do safe() end
      chk(("H23 cmdheight %d: 1000 SafeStates while held: no echo, no :redraw, no autocommand of ours"):format(ch),
          #echoes == 0 and redraws == 0 and autocmds("jupynvim_notice") == 0 and same(held(), { t }),
          inspect1({ #echoes, redraws, autocmds("jupynvim_notice") }))
    end
    -- H23 at 'cmdheight' 0 with only an INFO line: nothing of ours runs either
    vim.o.cmdheight = 0
    reset()
    say(INFO, "jupynvim: h23 info")
    local l23, c23 = hlines(), hcfg()
    echoes, redraws = {}, 0
    for _ = 1, 1000 do safe() end
    chk("H23 cmdheight 0: 1000 SafeStates with only an INFO line: no echo, no :redraw, no autocommand of ours, the line unchanged",
        info() == "jupynvim: h23 info" and #echoes == 0 and redraws == 0 and autocmds("jupynvim_notice") == 0
          and same(hlines(), l23) and same(hcfg(), c23), inspect1({ info(), #echoes, redraws, autocmds("jupynvim_notice") }))

    -- H35: a textlock (a completion function), where no float can open or
    -- change: nothing raised, nothing held then; at the next SafeState each
    -- notice is shown as if just said
    J._notice_grace_ms = 1e9   -- its keys are typed
    real_cmd("enew")
    local b35 = vim.api.nvim_get_current_buf()
    _G.__h_cf = function(findstart)
      if findstart == 1 then J._notice(_G.__h_lv, _G.__h_tx, _G.__h_sh or _G.__h_tx) return 0 end
      return {}
    end
    vim.bo.completefunc = "v:lua.__h_cf"
    -- mode "tx" (typed) by default; "x" for keys that are not typed, which
    -- leave an INFO line alone
    local function in_lock(level, t, mode)
      _G.__h_lv, _G.__h_tx = level, t
      local okf, ferr = pcall(vim.api.nvim_feedkeys, vim.keycode("ia<C-x><C-u><Esc>"), mode or "tx", false)
      local raised = not okf or vim.api.nvim_exec2("messages", { output = true }).output:find("E565", 1, true) ~= nil
        or vim.api.nvim_exec2("messages", { output = true }).output:find("E5108", 1, true) ~= nil
      return raised, ferr
    end
    vim.o.cmdheight = 0
    reset()
    local t35 = "jupynvim: h35 info"
    local r35 = in_lock(INFO, t35)
    local f35, a35 = #floats(), autocmds("jupynvim_notice")
    safe()
    chk("H35 cmdheight 0, an INFO in a textlock: nothing raised, no float then, one SafeState autocommand; after it the INFO line",
        not r35 and f35 == 0 and a35 == 1 and info() == t35 and same(hlines(), { " " .. t35 .. " " }),
        inspect1({ r35, f35, a35, info(), hlines() }))
    reset()
    local w35a, w35b = "jupynvim: h35 held first", "jupynvim: h35 in the lock"
    say(WARN, w35a)
    local l35 = hlines()
    r35 = in_lock(WARN, w35b)
    local h35, l35b, hl35 = held(), hlines(), hls()
    safe()
    chk("H35 cmdheight 0, a WARN in a textlock while a line is held: held and the float as they were; after SafeState both held, it at the bottom",
        not r35 and same(h35, { w35a }) and same(l35b, l35) and same(hl35, { "WarningMsg" })
          and same(held(), { w35a, w35b }) and same(hlines(), { " " .. w35a .. " ", " " .. w35b .. " " }),
        inspect1({ r35, h35, l35b, held() }))
    vim.o.cmdheight = 1
    reset()
    local w35c = "jupynvim: h35 at 1"
    r35 = in_lock(WARN, w35c)
    local o35, h35c = vim.deepcopy(order), held()
    chk("H35 cmdheight 1, a WARN in a textlock: nothing raised, nothing held then, no clear echo after its line",
        not r35 and same(o35, { "redraw", "echo", "redraw" }) and same(h35c, {}) and #floats() == 0,
        inspect1({ r35, o35, h35c }))
    order, echoes = {}, {}
    safe()
    chk("H35 cmdheight 1, after SafeState: held, then a :redraw and the clear echo",
        same(held(), { w35c }) and same(order, { "redraw", "echo" }) and echoes[1].text == ""
          and in_messages(w35c) == 1, inspect1({ held(), order, echoes }))
    -- a held line and an INFO line left from 0, then at 1 a kept INFO in the
    -- lock: the float cannot change then, so the INFO line goes at
    -- SafeState, which shows the INFO once more
    vim.o.cmdheight = 0
    reset()
    local w35d, i35a = "jupynvim: h35 held", "jupynvim: h35 from 0"
    say(WARN, w35d); say(INFO, i35a)
    local pre35 = same(hlines(), { " " .. w35d .. " ", " " .. i35a .. " " }) and info() == i35a
    vim.o.cmdheight = 1
    local i35 = "jupynvim: h35 info at 1"
    r35 = in_lock(INFO, i35, "x")
    local mid35, l35m = info(), hlines()
    order, echoes = {}, {}
    safe()
    chk("H35 a held line and an INFO line from cmdheight 0, then at 1 an INFO in a textlock: the float as it was; at SafeState the INFO line goes and the INFO is shown once more",
        not r35 and pre35 and mid35 == i35a and same(l35m, { " " .. w35d .. " ", " " .. i35a .. " " }) and not info()
          and same(hlines(), { " " .. w35d .. " " }) and same(held(), { w35d }) and same(order, { "redraw", "echo" })
          and echoes[1].text == i35, inspect1({ r35, pre35, mid35, l35m, info(), hlines(), order, echoes }))
    -- and an INFO line alone: the float cannot close then, so it goes at SafeState
    vim.o.cmdheight = 0
    reset()
    say(INFO, i35a)
    pre35 = info() == i35a and #floats() == 1
    vim.o.cmdheight = 1
    r35 = in_lock(INFO, i35, "x")
    mid35, l35m = info(), hlines()
    local f35c = #floats()
    order, echoes = {}, {}
    safe()
    chk("H35 an INFO line alone from cmdheight 0, then at 1 an INFO in a textlock: the float as it was; at SafeState it closes, leaving nothing, and the INFO is shown once more",
        not r35 and pre35 and mid35 == i35a and f35c == 1 and same(l35m, { " " .. i35a .. " " }) and not info()
          and #floats() == 0 and autocmds("jupynvim_notice_row") == 0 and same(order, { "redraw", "echo" })
          and echoes[1].text == i35, inspect1({ r35, pre35, mid35, f35c, info(), #floats(), order, echoes }))
    -- H40: a WARN whose line is wider than the message line, in a textlock
    -- at 50 columns: nothing raised; the whole line is in :messages, then
    -- the short, and at the next SafeState the short is held
    vim.o.columns, vim.o.cmdheight = 50, 1
    reset()
    local l40 = "jupynvim: fake: v0.5.0 backend refused: bad signature; no backend started"
    local s40 = "jupynvim: fake: backend refused"
    _G.__h_sh = s40
    r35 = in_lock(WARN, l40)
    _G.__h_sh = nil
    local h40, m40 = held(), vim.split(vim.trim(vim.api.nvim_exec2("messages", { output = true }).output or ""), "\n")
    safe()
    chk("H40 50 columns, a WARN in a textlock whose line does not fit: nothing raised (no E565, no E5108); :messages ends"
        .. " with the whole line, then the short; after SafeState the short is held",
        not r35 and same(h40, {}) and m40[#m40 - 1] == l40 and m40[#m40] == s40 and in_messages(l40) == 1
          and same(held(), { s40 }), inspect1({ r35, h40, m40, held() }))
    vim.o.columns = cols0
    J._notice_grace_ms = 0
    reset()
    real_cmd("bwipeout! " .. b35)
    _G.__h_cf, _G.__h_lv, _G.__h_tx = nil, nil, nil

    -- H36 to H39, B19: a line wider than the message line. The short form is
    -- said and held as any notice is, and right before it the whole line
    -- (a newline a space) goes into :messages, echoed while 'messagesopt'
    -- is wait:0 (so no hit-enter prompt waits) and followed by a :redraw;
    -- the user's 'messagesopt' is back after. The screen of it is
    -- signing_screen g19d's, the prompt's absence with a UI install_spec's
    -- "a first open says one line".
    local function msg_lines()
      return vim.split(vim.trim(vim.api.nvim_exec2("messages", { output = true }).output or ""), "\n")
    end
    local echo_spy = vim.api.nvim_echo
    local mo_at = {}
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.api.nvim_echo = function(chunks, history, opts)
      mo_at[#mo_at + 1] = { text = chunks[1] and chunks[1][1], mo = vim.o.messagesopt }
      return echo_spy(chunks, history, opts)
    end
    local mo0 = vim.o.messagesopt
    vim.o.messagesopt = "hit-enter,history:321"
    vim.o.columns = 50
    local room = vim.v.echospace
    local SHORT = "jupynvim: fake: backend refused"
    local DEPLOY = "jupynvim: fake: v0.5.0 backend refused: bad signature; no backend started"
    local NL_LINE, NL_WHOLE = "jupynvim: h36 a line\n  with a newline, wider than the message line",
      "jupynvim: h36 a line with a newline, wider than the message line"
    for _, ch in ipairs({ 0, 1, 2 }) do
      vim.o.cmdheight = ch
      for _, lv in ipairs({ { WARN, "WARN" }, { ERROR, "ERROR" }, { INFO, "INFO" } }) do
        for _, l in ipairs({ { DEPLOY, DEPLOY, "a deploy line" }, { NL_LINE, NL_WHOLE, "a line with a newline" } }) do
          reset()
          mo_at = {}
          local modes = {}
          J._notice(lv[1], l[1], SHORT)
          modes[#modes + 1] = vim.api.nvim_get_mode().mode
          local m = msg_lines()
          local tag = ("H36 50 columns, cmdheight %d, %s, %s:"):format(ch, lv[2], l[3])
          chk(tag .. " :messages ends with the whole line (a newline a space), then the short, each once",
              vim.fn.strdisplaywidth(l[2]) > room and m[#m - 1] == l[2] and m[#m] == SHORT and in_messages(l[2]) == 1
                and in_messages(SHORT) == 1,
              inspect1({ room, m[#m - 1], m[#m] }))
          if lv[1] == INFO then
            if ch == 0 then
              chk(tag .. " the INFO line is the short, nothing held", info() == SHORT and same(held(), {}),
                  inspect1({ info(), held() }))
            end
          else
            chk(tag .. " the float holds the short", same(held(), { SHORT }) and same(hlines(), { " " .. SHORT .. " " }),
                inspect1({ held(), hlines() }))
          end
          chk(tag .. " order: the notice's :redraw, the whole line's echo (history) and its :redraw, then the short's echo",
              same({ order[1], order[2], order[3], order[4] }, { "redraw", "echo", "redraw", "echo" })
                and echoes[1].text == l[2] and echoes[1].history == true and echoes[2].text == SHORT,
              inspect1({ order, echoes[1] and echoes[1].text, echoes[2] and echoes[2].text }))
          chk(tag .. " the whole line is echoed while 'messagesopt' is wait:0 with the user's history; theirs is back"
              .. " after; the mode is never r",
              mo_at[1] and mo_at[1].text == l[2] and mo_at[1].mo == "wait:0,history:321"
                and mo_at[2] and mo_at[2].mo == "hit-enter,history:321" and vim.o.messagesopt == "hit-enter,history:321"
                and not vim.tbl_contains(modes, "r"), inspect1({ mo_at, vim.o.messagesopt, modes }))
        end
      end
    end
    vim.o.cmdheight = 1
    -- H37: a line that fits, and one exactly the room: said once, nothing added
    for _, w in ipairs({ { "jupynvim: h37 fits", "a line that fits" },
                         { "jupynvim: h37 " .. ("x"):rep(room - #"jupynvim: h37 "), "a line exactly the room" } }) do
      reset()
      J._notice(WARN, w[1], SHORT)
      chk(("H37 50 columns, %s (%d cells of %d): said once, no added echo, :messages has it once and no short"):format(
          w[2], vim.fn.strdisplaywidth(w[1]), room), #echoes == 2 and echoes[1].text == w[1] and echoes[2].text == ""
          and in_messages(w[1]) == 1 and in_messages(SHORT) == 0 and same(held(), { w[1] }),
          inspect1({ #echoes, echoes[1] and echoes[1].text, held() }))
    end
    -- H38: :silent
    _G.__h_notice2 = function(level, line, short) J._notice(level, line, short) end
    reset()
    real_cmd(("silent lua _G.__h_notice2(%d, %q, %q)"):format(WARN, DEPLOY, SHORT))
    safe()
    chk("H38 50 columns, a WARN :silent hid whose line does not fit: nothing in :messages, the whole line neither",
        in_messages(DEPLOY) == 0 and in_messages(SHORT) == 0, inspect1(msg_lines()))
    reset()
    real_cmd(("silent lua _G.__h_notice2(%d, %q, %q)"):format(ERROR, DEPLOY, SHORT))
    local mid38 = in_messages(DEPLOY)
    safe()
    local m38 = msg_lines()
    chk("H38 50 columns, an ERROR :silent hid whose line does not fit: after SafeState :messages ends with the whole line,"
        .. " then the short, each once; the short held",
        mid38 == 0 and m38[#m38 - 1] == DEPLOY and m38[#m38] == SHORT and in_messages(DEPLOY) == 1
          and in_messages(SHORT) == 1 and same(held(), { SHORT }), inspect1({ mid38, m38, held() }))
    _G.__h_notice2 = nil
    -- H39: each shape of a vim.notify of the user's (H18's): their notify
    -- gets the short alone, and no whole line of ours goes to :messages
    for _, sh in ipairs({
      { "hands a WARN on", function(m, l, o) return neovims_notify(m, l, o) end, WARN },
      { "hands an ERROR on", function(m, l, o) return neovims_notify(m, l, o) end, ERROR },
      { "shows it itself", function() end, WARN },
      { "rewrites it and hands it on", function(m, l, o) return neovims_notify("[app] " .. m, l, o) end, WARN },
    }) do
      reset()
      local got = {}
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.notify = function(m, l, o) got[#got + 1] = m; return sh[2](m, l, o) end
      pcall(J._notice, sh[3], DEPLOY, SHORT)
      vim.notify = neovims_notify
      chk(("H39 50 columns, a vim.notify of the user's that %s: it got the short alone, no whole line of ours in"
          .. " :messages"):format(sh[1]), same(got, { SHORT }) and in_messages(DEPLOY) == 0
          and #vim.tbl_filter(function(e) return e.text == DEPLOY end, echoes) == 0, inspect1({ got, msg_lines() }))
    end
    -- B19: a held notice whose line does not fit, at 50 columns
    do
      local load19 = uv.loadavg()
      local f19 = load19 > 8 and 5 or 1
      reset()
      local spy = vim.cmd
      vim.cmd = real_cmd
      local ms = {}
      for i = 1, 20 do
        local t0 = uv.hrtime()
        J._notice(WARN, DEPLOY .. " " .. i, SHORT .. " " .. i)
        ms[i] = (uv.hrtime() - t0) / 1e6
      end
      vim.cmd = spy
      table.sort(ms)
      chk(("B19 50 columns: one held notice whose line does not fit (the whole line added): median of 20 %.3f ms, at most"
          .. " %d ms (load %.2f)"):format(ms[10], 5 * f19, load19), ms[10] <= 5 * f19 and in_messages(DEPLOY .. " 20") == 1,
          ms[10])
    end
    vim.api.nvim_echo = echo_spy
    vim.o.messagesopt = mo0
    vim.o.columns = cols0
    reset()

    -- B13: one held notice (said, held, :redraw), its :redraw the real one;
    -- B14: the key handler while held. Rule 5's limits: 5 ms and 0.05 ms at
    -- a 1-minute load of 8 or less, five times that above.
    local load13 = uv.loadavg()
    local f = load13 > 8 and 5 or 1
    for _, ch in ipairs({ 0, 1 }) do
      vim.o.cmdheight = ch
      reset()
      local spy = vim.cmd
      vim.cmd = real_cmd
      local ms = {}
      for i = 1, 20 do
        local t0 = uv.hrtime()
        J._notice(WARN, "jupynvim: budget " .. i, "jupynvim: budget " .. i)
        ms[i] = (uv.hrtime() - t0) / 1e6
      end
      vim.cmd = spy
      table.sort(ms)
      chk(("B13 cmdheight %d: one held notice: median of 20 %.3f ms, at most %d ms (load %.2f)")
          :format(ch, ms[10], 5 * f, load13), ms[10] <= 5 * f
          and same(held(), { "jupynvim: budget 18", "jupynvim: budget 19", "jupynvim: budget 20" }), ms[10])
    end
    vim.o.cmdheight = 0
    reset()
    do
      local spy = vim.cmd
      vim.cmd = real_cmd
      local ms = {}
      for i = 1, 20 do
        local t0 = uv.hrtime()
        J._notice(INFO, "jupynvim: info budget " .. i, "jupynvim: info budget " .. i)
        ms[i] = (uv.hrtime() - t0) / 1e6
      end
      vim.cmd = spy
      table.sort(ms)
      chk(("B13 cmdheight 0: one INFO, its line in the float: median of 20 %.3f ms, at most %d ms (load %.2f)")
          :format(ms[10], 5 * f, load13), ms[10] <= 5 * f and info() == "jupynvim: info budget 20" and #floats() == 1,
          ms[10])
    end
    vim.o.cmdheight = 1
    reset()
    J._notice_grace_ms = 1e9
    keyfns = {}
    say(WARN, "jupynvim: b14")
    local fn
    for _, k in ipairs(keyfns) do if k.fn and k.ns == ns then fn = k.fn end end
    local kms = {}
    for i = 1, 1000 do
      local t0 = uv.hrtime()
      if fn then fn("j", "j") end
      kms[i] = (uv.hrtime() - t0) / 1e6
    end
    table.sort(kms)
    chk(("B14 the key handler while held: median of 1000 %.4f ms, at most %.2f ms (load %.2f)")
        :format(kms[500], 0.05 * f, load13), fn ~= nil and kms[500] <= 0.05 * f and same(held(), { "jupynvim: b14" }),
        kms[500])
    J._notice_grace_ms = 0

    -- H41: a call to a remote backend that never answered (M._call_failed),
    -- its line too long for the message line: at 80 columns the held row is
    -- the short form that names the log; at 50 (38 cells) that does not
    -- fit for find_files, and the held row is its narrower form, whole, not
    -- a cut; a short the caller gives stays
    local REASON = "the backend did not answer within 30 s; the request timed out waiting for its reply"
    for _, w in ipairs({ { 80, {}, "jupynvim: find_files failed; see the log" },
                         { 50, {}, "jupynvim: find_files failed" },
                         { 50, { dead = true }, "jupynvim: find_files failed" } }) do
      vim.o.columns, vim.o.cmdheight = w[1], 1
      reset()
      local ok41, err41 = pcall(J._call_failed, "fk", "find_files", REASON, w[2])
      chk(("H41 %d columns, find_files on a remote backend that never answered (%s): the held row is %s"):format(w[1],
          w[2].dead and "it went, no deploy said why" or "still running", w[3]),
          ok41 and same(held(), { w[3] }) and vim.fn.strdisplaywidth(w[3]) <= vim.v.echospace,
          inspect1({ err41, held(), vim.v.echospace }))
    end
    vim.o.columns = 50
    reset()
    local ok41s, err41s = pcall(J._call_failed, "fk", "fs_list", REASON, {},
      { level = WARN, short = "jupynvim: listing failed; see the log", fit = true })
    chk("H41 50 columns, a short the caller gives stays: the held row is jupynvim: listing failed; see the log",
        ok41s and same(held(), { "jupynvim: listing failed; see the log" }), inspect1({ err41s, held() }))
    vim.o.columns = cols0
    reset()
    J._notice_grace_ms = 0
  end)
  J._notice_grace_ms = 0
  vim.api.nvim_feedkeys(" ", "tx", false)   -- a line still held ends here, whatever row stopped
  vim.api.nvim_echo, vim.notify, vim.cmd, vim.on_key, vim.api.nvim_get_mode =
    real_echo, spec_notify, real_cmd, real_on_key, real_mode
  vim.o.cmdheight, vim.o.lines, vim.o.columns = ch0, lines0, cols0
  _G.__h_notice = nil
  assert(ok, err)
end)

case("P7 the LSP's install lines", function()
  new_remote("pk7", "answer")
  notices = {}
  local Lsp = require("jupynvim.remote.lsp")
  Lsp._ensure_provisioned("pk7", { "basedpyright-langserver", "--stdio" }, function() end)
  vim.wait(2000, function() return #notices > 0 end, 5)
  local n = notices[1] or {}
  chk("P7 it goes through the notice, with a short form, the whole line in the log",
      #notices == 1 and n.line:find("installing LSP 'basedpyright-langserver' on pk7", 1, true) ~= nil
        and n.short == "jupynvim: installing LSP on pk7 ..." and n.full == n.line, inspect1(notices))
  -- the install ends with code 0 and every probe still finds nothing
  local r = new_remote("pk7b", "answer")
  local runs = {}
  r.client = { on = function() end, call = function(_, method, args, cb)
    runs[#runs + 1] = method
    local probe = table.concat(args.argv or {}, " "):find("command -v", 1, true) ~= nil
    vim.schedule(function() cb(nil, { code = probe and 1 or 0, stdout = "", stderr = "" }) end)
  end }
  notices = {}
  local done
  Lsp._ensure_provisioned("pk7b", { "basedpyright-langserver", "--stdio" }, function(c) done = c or "nil" end)
  vim.wait(2000, function() return done ~= nil end, 5)
  chk("P7 setup: probe, install, probe", #runs == 3 and done == "nil", inspect1({ runs, done }))
  local want = "jupynvim: 'basedpyright-langserver' installed but not found on pk7b PATH"
  n = notices[#notices] or {}
  chk("P7 installed but not found: through the notice, at ERROR, with a short form, the whole line in the log",
      #notices == 2 and n.level == vim.log.levels.ERROR and n.line == want
        and n.short == "jupynvim: basedpyright-langserver not found on pk7b" and n.full == want, inspect1(notices))
end)

if fails > 0 then
  io.write(("\nEXPLORER LIST: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
else
  io.write("\nALL EXPLORER LIST CHECKS PASSED\n")
  vim.cmd("qa!")
end
