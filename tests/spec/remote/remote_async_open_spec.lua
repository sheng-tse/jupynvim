-- A remote open never waits for its backend.
--
-- Opening a notebook from a remote used to wait in vim.wait (call_sync) for
-- the backend's home, for the reply to `open` and, on the first use of a
-- profile, for the processes that check the backend's binary (ssh, a build,
-- shasum). Plugins queued to run in that wait (a lazy-loaded config) ran
-- inside it, and the notebook showed late. Now the notebook's own buffer is
-- on screen at once with one line saying what is opened, and the answer
-- fills it; <C-c> in it stops the open.
--
-- The remote is a second jupynvim-core started through the profile's
-- transport_cmd behind tests/lib/remote/delay_relay.py, which holds one
-- answer back for as many milliseconds as a request asks for. Every request
-- the backend gets is recorded, and vim.wait, vim.system(...):wait,
-- vim.fn.system and the waiting calls of the RPC client are wrapped, so a
-- wait the plugin makes is seen wherever it hides.
--
--   A1  M.open returns before the reply, with the placeholder named by the
--       remote path on screen, and waits for nothing
--   A2  on the reply the same buffer holds the rendered notebook and its
--       kernel starts (the open carried the start)
--   A3  <C-c> in the placeholder: the buffer is wiped, the stop is said, and
--       the reply that comes later has its session closed
--   A4  a reply later than the wait: today's text, the placeholder wiped,
--       the late reply closed
--   A5  a path relative to a home not yet known: a scratch placeholder, then
--       the named buffer
--   A6  a profile with no transport_cmd (the ssh path): the binary verify
--       runs without a wait, once for two opens, with the same processes
--       the synchronous client_for runs
--   A7  a second open of the name while waiting sends no second request
--   A8  :edit of the placeholder's name while waiting opens no local file
--   and the rest of what an open meets: an error, the URI, :e!, a window
--   that went away, a notebook already open, a backend that does not exist

package.path = "./lua/?.lua;./lua/?/init.lua;./tests/lib/outputs/?.lua;" .. package.path

local started = vim.uv.hrtime()
local fails, failed = 0, {}
local function chk(name, cond, detail)
  if cond then
    io.write("  ok " .. name .. "\n")
  else
    io.write("FAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n")
    fails = fails + 1
    failed[#failed + 1] = name
  end
end
local function section(title, fn)
  io.write("-- " .. title .. "\n")
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then chk(title .. ": ran to the end", false, err) end
end

local tmp = vim.fn.tempname()
local RHOME = tmp .. "/rhome"
vim.fn.mkdir(RHOME, "p")
vim.env.TERM = "xterm-kitty"
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()
local CORE = vim.env.JUPYNVIM_TEST_CORE or vim.fn.fnamemodify("core/target/release/jupynvim-core", ":p")
local KPY = vim.env.JNV_KERNEL_PYTHON or "python3"
local USERBASE = vim.trim(vim.fn.system({ KPY, "-c", "import site; print(site.getuserbase())" }))
local RELAY = vim.fn.fnamemodify("tests/lib/remote/delay_relay.py", ":p")
local TRIGGER = tmp .. "/hold"

-- ── what is watched ───────────────────────────────────────────────────────
-- Waits the plugin makes. The spec's own waits go through real_wait.
local real_wait = vim.wait
local waits = { n = 0, where = {} }
local function counted(kind)
  -- Neovim's own check of its python provider (the first python buffer of a
  -- session) is not the plugin's
  if debug.traceback("", 3):find("/provider/", 1, true) then return end
  waits.n = waits.n + 1
  waits[kind] = (waits[kind] or 0) + 1
  if #waits.where < 8 then waits.where[#waits.where + 1] = kind .. ": " .. debug.traceback("", 3):gsub("\n", " | "):sub(1, 400) end
end
local function wait_reset() waits = { n = 0, where = {} } end
vim.wait = function(...)
  counted("vim.wait")
  return real_wait(...)
end
local real_fn_system, real_fn_systemlist = vim.fn.system, vim.fn.systemlist
vim.fn.system = function(...) counted("vim.fn.system"); return real_fn_system(...) end
vim.fn.systemlist = function(...) counted("vim.fn.systemlist"); return real_fn_systemlist(...) end
local real_system = vim.system
vim.system = function(cmd, opts, on_exit)
  local obj = real_system(cmd, opts, on_exit)
  local wait = obj.wait
  obj.wait = function(self, ...)
    counted("vim.system:wait")
    return wait(self, ...)
  end
  return obj
end

-- Every request each backend gets: { side, method, params, sync }.
local RPC = require("jupynvim.rpc")
local calls = {}
local ON_SEND = {}   -- method -> function(params) run just before that request is written
-- a backend from before fs_stat said the path it stat'ed: its answer to the
-- home lookup carries no path (set by one section)
local STAT_WITHOUT_PATH = false
-- the next home lookup is answered with this error (set by one section)
local STAT_ERROR = nil
-- method -> function(params) giving err, result: the next request of that
-- method is answered here at once, never sent (the backend's own answers
-- queue behind one held back)
local ANSWER = {}
local orig_spawn = RPC.spawn
---@diagnostic disable-next-line: duplicate-set-field
RPC.spawn = function(o)
  local c = orig_spawn(o)
  local call, call_sync, call_blocking = c.call, c.call_sync, c.call_blocking
  c.call = function(self, method, params, cb)
    calls[#calls + 1] = { method = method, params = params or {}, at = vim.uv.hrtime() }
    local hook = ON_SEND[method]
    if hook then hook(params or {}) end
    if ANSWER[method] and cb then
      local answer = ANSWER[method]
      ANSWER[method] = nil
      local e, r = answer(params or {})
      vim.schedule(function() cb(e, r) end)
      return
    end
    if STAT_ERROR and method == "fs_stat" and cb then
      local e = STAT_ERROR
      STAT_ERROR = nil
      vim.schedule(function() cb(e, nil) end)
      return
    end
    if STAT_WITHOUT_PATH and method == "fs_stat" and cb then
      local inner = cb
      cb = function(err, res)
        if type(res) == "table" then res.path = nil end
        return inner(err, res)
      end
    end
    return call(self, method, params, cb)
  end
  c.call_sync = function(self, ...)
    counted("call_sync")
    return call_sync(self, ...)
  end
  c.call_blocking = function(self, ...)
    counted("call_blocking")
    return call_blocking(self, ...)
  end
  return c
end
local function mark() return #calls end
local function got(method, from, want)
  local n = 0
  for i = (from or 0) + 1, #calls do
    local c = calls[i]
    if c.method == method then
      local hit = true
      for k, v in pairs(want or {}) do if c.params[k] ~= v then hit = false end end
      if hit then n = n + 1 end
    end
  end
  return n
end

-- Hold the answer to the next `method` request back for `ms` milliseconds.
-- The relay is told just before the request is written, so the hold is
-- certain to be the answer to it.
local function hold(method, ms)
  ON_SEND[method] = function()
    ON_SEND[method] = nil
    local f = assert(io.open(TRIGGER .. ".new", "w"))
    f:write(tostring(ms))
    f:close()
    os.rename(TRIGGER .. ".new", TRIGGER)
  end
end

local J  = require("jupynvim")
local NB = require("jupynvim.notebook")
J.setup({
  core_path = CORE, auto_install = false, auto_venv = false, log_level = "warn",
  image_renderer = "placeholder",
  remote = {
    -- a backend whose answers can be held back
    slow = { host = "slow.invalid",
             transport_cmd = { "python3", "-I", RELAY, TRIGGER, "env", "JNV_SIDE=remote", "HOME=" .. RHOME,
                               "PYTHONUSERBASE=" .. USERBASE, CORE } },
  },
})
local notes = {}
vim.notify = function(msg, level) notes[#notes + 1] = { text = tostring(msg), level = level } end
local function noted(text, from)
  local n = 0
  for i = (from or 0) + 1, #notes do
    if notes[i].text:find(text, 1, true) then n = n + 1 end
  end
  return n
end
local function wait(ms, cond) return real_wait(ms, cond, 5) end

local function write_nb(path, text)
  local f = assert(io.open(path, "w"))
  f:write(vim.json.encode({
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = "python3", display_name = "Python 3", language = "python" } },
    cells = {
      { cell_type = "markdown", id = "m1", metadata = vim.empty_dict(), source = text },
      { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "x = 1", outputs = {},
        execution_count = vim.NIL },
    },
  }))
  f:close()
end
-- Neovim names a buffer by the real directory (/private/var for /var on a
-- Mac), so names are compared by it
local function realname(p) return vim.uv.fs_realpath(p) or p end
local function bufname_is(b, name)
  return realname(vim.api.nvim_buf_get_name(b)) == realname(name)
end
local function lines(b) return vim.api.nvim_buf_get_lines(b, 0, -1, false) end
local function valid(b) return b ~= nil and vim.api.nvim_buf_is_valid(b) end
local function reset_clock() return vim.uv.hrtime() end
local function ms_since(t) return (vim.uv.hrtime() - t) / 1e6 end
local function say(s) io.write("  . " .. s .. "\n") end

local function wipe_all()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if valid(b) and (NB.get(b) or vim.b[b].jupynvim_opening) then
      NB.remove(b)
      pcall(vim.cmd, "bwipeout! " .. b)
    end
  end
  J._opening, J._opening_from, J._asking = {}, {}, {}
  vim.cmd("enew!")
end

-- the warm client: one request to it answers, so the opens below meet no
-- spawn and no verify
local function warm(alias)
  local cl = J.client_for(alias)
  local err = cl:call_sync("fs_stat", { path = "/" }, 20000)
  assert(not err, "the stub backend does not answer: " .. tostring(err))
  return cl
end
local function settle_reply()
  -- the reply of a held request, before the next section writes a hold
  wait(3000, function() return vim.uv.fs_stat(TRIGGER) == nil end)
end

local PA = RHOME .. "/a.ipynb"
local PB = RHOME .. "/b.ipynb"
write_nb(PA, "alpha")
write_nb(PB, "beta")
warm("slow")

-- ── A1, A2 ────────────────────────────────────────────────────────────────
section("A1 a remote open returns before the reply, with its placeholder on screen", function()
  local m = mark()
  hold("open", 700)
  local t0 = reset_clock()
  wait_reset()
  vim.cmd("enew!")
  local win = vim.api.nvim_get_current_win()
  local b = J.open(PA, { alias = "slow" })
  local took = ms_since(t0)
  say(("M.open returned after %.1f ms (the reply is held 700 ms)"):format(took))
  chk("M.open returns the buffer", valid(b), tostring(b))
  chk("it returned before the reply could come", took < 600, took)
  chk("the buffer is named by the remote path", valid(b) and bufname_is(b, PA), valid(b) and vim.api.nvim_buf_get_name(b))
  chk("it is shown in the window that began the open",
      valid(b) and vim.api.nvim_win_get_buf(win) == b and vim.api.nvim_get_current_win() == win)
  chk("its one line says what is being opened",
      valid(b) and vim.deep_equal(lines(b), { "  Opening slow:" .. PA .. " ...  (<C-c> stops)" }),
      valid(b) and vim.inspect(lines(b)))
  chk("it cannot be changed", valid(b) and vim.bo[b].modifiable == false)
  chk("it is written only by the notebook's own writer", valid(b) and vim.bo[b].buftype == "acwrite")
  chk("it has no swap file and is listed",
      valid(b) and vim.bo[b].swapfile == false and vim.bo[b].buflisted == true)
  chk("it is marked as opening", valid(b) and vim.b[b].jupynvim_opening == true)
  local map = valid(b) and vim.api.nvim_buf_call(b, function() return vim.fn.maparg("<C-c>", "n", false, true) end) or {}
  chk("<C-c> is mapped in it", map.buffer == 1 and tostring(map.lhs):lower() == "<c-c>"
      and map.desc == "jupynvim: stop opening", vim.inspect(map))
  chk("no notebook yet", valid(b) and NB.get(b) == nil)
  chk("the reply is awaited by the open guard", J._opening[PA] == true)
  chk("the request was sent once, carrying the kernel start",
      got("open", m, { path = PA }) == 1 and (function()
        for i = m + 1, #calls do
          if calls[i].method == "open" then return type(calls[i].params.start_kernel) == "table" end
        end
      end)(), got("open", m, { path = PA }))
  chk("no wait of any kind from the open to its return", waits.n == 0, vim.inspect(waits.where))

  -- ── A2 ─────────────────────────────────────────────────────────────────
  io.write("-- A2 on the reply the same buffer holds the rendered notebook\n")
  local ok = wait(15000, function() return valid(b) and NB.get(b) ~= nil end)
  chk("the notebook comes on the reply", ok)
  local nb = valid(b) and NB.get(b)
  chk("in the same buffer", valid(b) and nb ~= nil and nb.buf == b and bufname_is(b, PA))
  chk("the placeholder is gone from it",
      valid(b) and not table.concat(lines(b), "\n"):find("Opening", 1, true) and #lines(b) > 1,
      valid(b) and table.concat(lines(b), "|"):sub(1, 120))
  chk("it is the notebook of that remote", nb ~= nil and nb.alias == "slow" and nb.path == PA)
  local cmap = valid(b) and vim.api.nvim_buf_call(b, function() return vim.fn.maparg("<C-c>", "n", false, true) end) or {}
  local group_left = valid(b) and pcall(vim.api.nvim_get_autocmds, { group = "Jupynvim_opening_" .. b })
  chk("the marks of the placeholder are gone",
      valid(b) and vim.b[b].jupynvim_opening == nil
        and cmap.desc ~= "jupynvim: stop opening" and not group_left,
      valid(b) and ("flag %s, modifiable %s, <C-c> %s, group %s"):format(tostring(vim.b[b].jupynvim_opening),
        tostring(vim.bo[b].modifiable), tostring(cmap.desc), tostring(group_left)))
  chk("it is still shown in the window", valid(b) and vim.api.nvim_win_get_buf(win) == b)
  chk("it holds the cells", nb ~= nil and #nb.cells == 2, nb and #nb.cells)
  chk("the kernel starts, the open having carried the start",
      wait(30000, function() local n = NB.get(b); return n ~= nil and n.kernel_started == true end))
  chk("the open guard is released", J._opening[PA] == nil and J._asking[PA] == nil)
  chk("still no wait of any kind, from the open to the kernel being up", waits.n == 0, vim.inspect(waits.where))
  wipe_all()
end)

-- ── A3 ────────────────────────────────────────────────────────────────────
section("A3 <C-c> in the placeholder stops the open", function()
  settle_reply()
  local m = mark()
  hold("open", 900)
  vim.cmd("enew!")
  local start = #notes
  local b = J.open(PA, { alias = "slow" })
  chk("the placeholder is up", valid(b) and vim.b[b].jupynvim_opening == true)
  vim.api.nvim_feedkeys(vim.keycode("<C-c>"), "x", false)
  chk("the buffer is wiped", not valid(b) and vim.fn.bufexists(PA) == 0, valid(b) and "still there")
  chk("the stop is said once", noted("jupynvim: stopped opening slow:" .. PA, start) == 1, vim.inspect(notes))
  chk("the open guard is released", J._opening[PA] == nil and J._asking[PA] == nil)
  chk("the window shows another buffer", vim.api.nvim_win_get_buf(0) ~= b)
  -- the reply, held 900 ms, finds nobody: its session is closed
  chk("the late reply's session is closed",
      wait(8000, function() return got("close", m) == 1 end), got("close", m))
  chk("no notebook, no buffer came of it", vim.fn.bufexists(PA) == 0 and NB.get(b or -1) == nil)
  chk("nothing else was said", noted("failed", start) == 0)
  wipe_all()
end)

-- the buffer wiped by the user is a stop too
section("A3b wiping the placeholder stops the open", function()
  settle_reply()
  local m = mark()
  hold("open", 700)
  vim.cmd("enew!")
  local start = #notes
  local b = J.open(PA, { alias = "slow" })
  vim.cmd("bwipeout! " .. b)
  chk("the stop is said once", noted("jupynvim: stopped opening slow:" .. PA, start) == 1, vim.inspect(notes))
  chk("the open guard is released", J._opening[PA] == nil)
  chk("the late reply's session is closed", wait(8000, function() return got("close", m) == 1 end), got("close", m))
  wipe_all()
end)

-- ── A4 ────────────────────────────────────────────────────────────────────
section("A4 a reply later than the wait", function()
  settle_reply()
  local m = mark()
  local was = J._remote_open_timeout_ms
  J._remote_open_timeout_ms = 250
  hold("open", 900)
  vim.cmd("enew!")
  local start = #notes
  local b = J.open(PA, { alias = "slow" })
  chk("the placeholder is up", valid(b) and vim.b[b].jupynvim_opening == true)
  chk("the wait ends with today's text",
      wait(5000, function() return noted("jupynvim open failed: timeout", start) == 1 end), vim.inspect(notes))
  chk("the placeholder is wiped", not valid(b) and vim.fn.bufexists(PA) == 0)
  chk("the open guard is released", J._opening[PA] == nil and J._asking[PA] == nil)
  chk("the late reply's session is closed", wait(8000, function() return got("close", m) == 1 end), got("close", m))
  chk("the text is said once", noted("jupynvim open failed: timeout", start) == 1)
  J._remote_open_timeout_ms = was
  -- a retry after it opens
  settle_reply()
  local b2 = J.open(PA, { alias = "slow" })
  chk("an open of the name after it works", wait(15000, function() return valid(b2) and NB.get(b2) ~= nil end))
  wipe_all()
end)

-- ── A5 ────────────────────────────────────────────────────────────────────
section("A5 a path relative to a home not known yet", function()
  settle_reply()
  J._remote_homes.slow = nil
  local m = mark()
  hold("fs_stat", 500)
  vim.cmd("enew!")
  local win = vim.api.nvim_get_current_win()
  wait_reset()
  local start = #notes
  local tb = J.open("~/a.ipynb", { alias = "slow" })
  chk("a scratch placeholder is on screen", valid(tb) and vim.api.nvim_win_get_buf(win) == tb)
  chk("it is a scratch buffer with no name",
      valid(tb) and vim.bo[tb].buftype == "nofile" and vim.bo[tb].bufhidden == "wipe"
        and vim.api.nvim_buf_get_name(tb) == "")
  chk("it says what is being opened",
      valid(tb) and table.concat(lines(tb), "\n"):find("Opening slow:/~/a.ipynb ...", 1, true) ~= nil,
      valid(tb) and vim.inspect(lines(tb)))
  chk("no wait of any kind meanwhile", waits.n == 0, vim.inspect(waits.where))
  chk("the home was asked once", wait(5000, function() return got("fs_stat", m, { path = "/~" }) == 1 end))
  hold("open", 700)
  chk("the name is learned", wait(5000, function() return J._remote_homes.slow ~= nil end))
  chk("the named buffer is on screen, still the placeholder",
      wait(5000, function() return vim.fn.bufexists(PA) == 1 end))
  local b = vim.fn.bufadd(PA)
  chk("the scratch one is gone", not valid(tb))
  chk("the named buffer takes its place in the window", vim.api.nvim_win_get_buf(win) == b)
  chk("it is the placeholder of the notebook",
      vim.b[b].jupynvim_opening == true or NB.get(b) ~= nil, vim.inspect(lines(b)))
  chk("the notebook comes into it", wait(15000, function() return NB.get(b) ~= nil end))
  chk("under the name the backend spells for the home", NB.get(b) ~= nil and NB.get(b).path == PA,
      NB.get(b) and NB.get(b).path)
  chk("one open request, for the spelled name",
      got("open", m) == 1 and got("open", m, { path = PA }) == 1, got("open", m))
  chk("no wait of any kind, to the end", waits.n == 0, vim.inspect(waits.where))
  chk("nothing was said", noted("failed", start) == 0 and noted("stopped", start) == 0, vim.inspect(notes))
  wipe_all()
end)

-- ── A7, A8 ────────────────────────────────────────────────────────────────
section("A7 a second open of the name while waiting sends no second request", function()
  settle_reply()
  local m = mark()
  hold("open", 700)
  vim.cmd("enew!")
  local b = J.open(PA, { alias = "slow" })
  local other = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(other)
  local b2 = J.open(PA, { alias = "slow" })
  chk("it names the same buffer", b2 == b, tostring(b2) .. " vs " .. tostring(b))
  chk("which is shown again", vim.api.nvim_win_get_buf(0) == b)
  chk("one request was sent", got("open", m) == 1, got("open", m))
  chk("the notebook comes once", wait(15000, function() return valid(b) and NB.get(b) ~= nil end))
  wait(300, function() return false end)
  chk("and still one request, one session", got("open", m) == 1 and got("close", m) == 0)
  pcall(vim.cmd, "bwipeout! " .. other)
  wipe_all()
end)

section("A8 :edit of the placeholder's name while waiting opens no local file", function()
  settle_reply()
  local m = mark()
  hold("open", 700)
  vim.cmd("enew!")
  local start = #notes
  local b = J.open(PA, { alias = "slow" })
  pcall(vim.cmd, "edit! " .. vim.fn.fnameescape(PA))
  pcall(vim.cmd, "edit " .. vim.fn.fnameescape(PA))
  chk("the open of the local file never ran", NB.get(b) == nil or NB.get(b).alias == "slow")
  chk("the buffer is still the placeholder, or the notebook of the remote",
      valid(b) and (vim.b[b].jupynvim_opening == true or (NB.get(b) and NB.get(b).alias == "slow")),
      valid(b) and vim.inspect(lines(b)) or "gone")
  chk("the read of the name is said to be another open's",
      noted("is already open from slow", start) >= 1, vim.inspect(notes))
  chk("one request", got("open", m) == 1, got("open", m))
  chk("the notebook comes", wait(15000, function() return valid(b) and NB.get(b) ~= nil end))
  chk("it belongs to the remote", NB.get(b) ~= nil and NB.get(b).alias == "slow")
  chk("no local backend was started for it", J.client == nil)
  wipe_all()
end)

-- ── an error, the URI, :e!, windows, an open notebook ────────────────────
section("an error reply and a missing file", function()
  settle_reply()
  vim.cmd("enew!")
  local start = #notes
  local ghost = RHOME .. "/ghost.ipynb"
  local b = J.open(ghost, { alias = "slow" })
  chk("the placeholder is up", valid(b) and vim.b[b].jupynvim_opening == true or NB.get(b) ~= nil)
  -- a path that is no notebook: the backend answers with an error or an empty notebook
  wait(15000, function() return not valid(b) or NB.get(b) ~= nil or noted("failed", start) > 0 end)
  chk("the open ended, with a notebook or with its error text, never with a stuck placeholder",
      (valid(b) and NB.get(b) ~= nil) or (not valid(b) and noted("jupynvim open failed:", start) == 1),
      vim.inspect(notes))
  chk("the guard is released", J._opening[ghost] == nil and J._asking[ghost] == nil)
  wipe_all()
end)

section("a backend that does not exist", function()
  vim.cmd("enew!")
  local start = #notes
  local b = J.open(PA, { alias = "nosuch" })
  wait(3000, function() return noted("no remote profile", start) > 0 end)
  chk("the text is today's", noted("jupynvim: no remote profile 'nosuch'", start) == 1, vim.inspect(notes))
  chk("no placeholder is left", not valid(b) and vim.fn.bufexists(PA) == 0 or (valid(b) and not vim.b[b].jupynvim_opening))
  chk("the guard is released", J._opening[PA] == nil and J._asking[PA] == nil)
  wipe_all()
end)

section("a jupynvim:// URI", function()
  settle_reply()
  local m = mark()
  hold("open", 500)
  vim.cmd("enew!")
  local win = vim.api.nvim_get_current_win()
  wait_reset()
  vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://slow" .. PA))
  chk("the placeholder shows once the handler's schedule has run",
      wait(3000, function() return vim.fn.bufexists(PA) == 1 and vim.api.nvim_win_get_buf(win) == vim.fn.bufadd(PA) end))
  local b = vim.fn.bufadd(PA)
  chk("it is the notebook's own buffer, still opening or already open",
      vim.b[b].jupynvim_opening == true or NB.get(b) ~= nil)
  chk("the URI buffer is gone", vim.fn.bufexists("jupynvim://slow" .. PA) == 0, vim.fn.bufexists("jupynvim://slow" .. PA))
  chk("the notebook comes into it", wait(15000, function() return NB.get(b) ~= nil end))
  chk("one request", got("open", m, { path = PA }) == 1, got("open", m))
  chk("no wait of any kind", waits.n == 0, vim.inspect(waits.where))
  wipe_all()
end)

section(":e! of an open remote notebook shows the placeholder in the same buffer", function()
  settle_reply()
  vim.cmd("enew!")
  local b = J.open(PA, { alias = "slow" })
  wait(15000, function() return NB.get(b) ~= nil and NB.get(b).kernel_started == true end)
  local m = mark()
  hold("open", 600)
  vim.cmd("edit!")
  chk("the buffer number does not change", valid(b) and vim.api.nvim_get_current_buf() == b)
  chk("the placeholder is up in it",
      wait(3000, function() return valid(b) and vim.b[b].jupynvim_opening == true end), valid(b) and vim.inspect(lines(b)))
  chk("it is the placeholder alone: no cells, no frames",
      valid(b) and #lines(b) == 1 and #vim.api.nvim_buf_get_extmarks(b, -1, 0, -1, {}) == 0,
      valid(b) and (#lines(b) .. " lines, " .. #vim.api.nvim_buf_get_extmarks(b, -1, 0, -1, {}) .. " marks"))
  -- the notebook read again goes only once the new open has answered (it is
  -- put back when the open ends with no notebook)
  chk("a new session is asked for, and the old one stays until it answers", got("close", m) == 0 and got("open", m) == 1,
      ("close %d open %d"):format(got("close", m), got("open", m)))
  chk("the notebook comes back into the same buffer",
      wait(15000, function() return valid(b) and NB.get(b) ~= nil and not vim.b[b].jupynvim_opening end))
  chk("with its cells", NB.get(b) ~= nil and #NB.get(b).cells == 2)
  chk("the old session was closed once the new one answered",
      wait(3000, function() return got("close", m) == 1 end), ("close %d"):format(got("close", m)))
  wipe_all()
end)

section(":e! of an open remote notebook whose new open fails puts the notebook back", function()
  settle_reply()
  vim.cmd("enew!")
  local b = J.open(PA, { alias = "slow" })
  wait(15000, function() return NB.get(b) ~= nil and NB.get(b).kernel_started == true end)
  local nb = NB.get(b)
  local sid = nb and nb.session_id
  local was = J._remote_open_timeout_ms
  J._remote_open_timeout_ms = 200
  local m = mark()
  local start = #notes
  hold("open", 900)
  vim.cmd("edit!")
  chk("the placeholder is up in the buffer",
      wait(3000, function() return valid(b) and vim.b[b].jupynvim_opening == true end), valid(b) and vim.inspect(lines(b)))
  chk("the notebook stays registered while the new open waits", nb ~= nil and NB.get(b) == nb)
  chk("the open times out, and the buffer holds the notebook again",
      wait(5000, function() return valid(b) and not vim.b[b].jupynvim_opening and NB.get(b) == nb end),
      valid(b) and vim.inspect(lines(b)) or "the buffer is gone")
  chk("with its cells on screen, framed", valid(b) and #lines(b) > 1 and #vim.api.nvim_buf_get_extmarks(b, -1, 0, -1, {}) > 0,
      valid(b) and (#lines(b) .. " lines") or "the buffer is gone")
  chk("on its own session, which was not closed", nb ~= nil and nb.session_id == sid
      and got("close", m, { session_id = sid }) == 0, got("close", m))
  chk("the failure is said", noted("jupynvim open failed: timeout", start) == 1, vim.inspect(notes))
  J._remote_open_timeout_ms = was
  -- the answer that comes after the wait has its session closed
  chk("the late answer's session is closed", wait(5000, function() return got("close", m) == 1 end), got("close", m))
  wait(3000, function() return vim.uv.fs_stat(TRIGGER) == nil end)
  wipe_all()
end)

section("a notebook already open is shown, not opened again", function()
  settle_reply()
  vim.cmd("enew!")
  local b = J.open(PA, { alias = "slow" })
  wait(15000, function() return NB.get(b) ~= nil end)
  vim.cmd("enew!")
  local m = mark()
  local b2 = J.open(PA, { alias = "slow" })
  chk("the same buffer is shown", b2 == b and vim.api.nvim_get_current_buf() == b)
  chk("no request", got("open", m) == 0)
  wipe_all()
end)

section("the placeholder goes back to what its window showed when the open fails", function()
  settle_reply()
  local was = J._remote_open_timeout_ms
  J._remote_open_timeout_ms = 200
  hold("open", 900)
  vim.cmd("enew!")
  local prev = vim.api.nvim_get_current_buf()
  local b = J.open(PA, { alias = "slow" })
  chk("the placeholder took the window", vim.api.nvim_win_get_buf(0) == b)
  wait(5000, function() return not valid(b) end)
  chk("the window shows again what it showed", vim.api.nvim_win_get_buf(0) == prev,
      vim.api.nvim_win_get_buf(0) .. " vs " .. prev)
  J._remote_open_timeout_ms = was
  wait(3000, function() return vim.uv.fs_stat(TRIGGER) == nil end)
  wipe_all()
end)

section("a window that went away: the notebook is shown where the user is", function()
  settle_reply()
  hold("open", 500)
  vim.cmd("enew!")
  vim.cmd("vsplit")
  local w1 = vim.api.nvim_get_current_win()
  local b = J.open(PA, { alias = "slow" })
  vim.cmd("close")
  chk("the placeholder is in no window", #vim.fn.win_findbuf(b) == 0)
  chk("the notebook comes", wait(15000, function() return valid(b) and NB.get(b) ~= nil end))
  chk("it is shown in the current window", vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win()) == b)
  wipe_all()
  pcall(vim.api.nvim_win_close, w1, true)
end)

-- ── an old backend, the alternate file ────────────────────────────────────
-- Two files of this machine, the second shown: the window's alternate file is
-- the first. An open swaps buffers in the window (a placeholder in, the
-- named one over the scratch one, the file back when it fails); the window
-- keeps the alternate file an open that waited left it.
local function two_files(tag)
  local O = tmp .. "/" .. tag .. "-other.py"
  local X = tmp .. "/" .. tag .. "-before.py"
  for _, p in ipairs({ O, X }) do
    local f = assert(io.open(p, "w")); f:write("print(1)\n"); f:close()
  end
  vim.cmd("enew!")
  vim.cmd("edit " .. vim.fn.fnameescape(O))
  local ob = vim.api.nvim_get_current_buf()
  vim.cmd("edit " .. vim.fn.fnameescape(X))
  return ob, vim.api.nvim_get_current_buf()
end
local function ctrl_hat() return pcall(vim.cmd, 'exe "normal! \\<C-^>"') end
local function window_alt_of(w) return vim.api.nvim_win_call(w, function() return vim.fn.bufnr("#") end) end
local function names(...)
  local out = {}
  for _, b in ipairs({ ... }) do out[#out + 1] = b .. "=" .. (valid(b) and vim.fn.fnamemodify(vim.api.nvim_buf_get_name(b), ":t") or "gone") end
  return table.concat(out, " ")
end

section("an old backend that cannot say its home: one buffer, on the name it gives", function()
  settle_reply()
  local m = mark()
  J._remote_homes.slow = nil
  STAT_WITHOUT_PATH = true
  local ob, xb = two_files("old")
  local tb = J.open("~/a.ipynb", { alias = "slow" })
  chk("a scratch placeholder is up", valid(tb) and vim.api.nvim_buf_get_name(tb) == "" and vim.b[tb].jupynvim_opening == true)
  local b
  chk("the notebook comes", wait(15000, function()
    b = vim.fn.bufexists(PA) == 1 and vim.fn.bufadd(PA) or nil
    return b ~= nil and NB.get(b) ~= nil
  end))
  STAT_WITHOUT_PATH = false
  local relative = {}
  for _, x in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(x)
    if name:find("/~", 1, true) then relative[#relative + 1] = x .. " " .. name end
  end
  chk("no buffer is left under the name relative to the home", #relative == 0, vim.inspect(relative))
  chk("the notebook is the one buffer of that name", b ~= nil and NB.get(b) ~= nil and NB.get(b).path == PA)
  chk("the home is learned from the reply", J._remote_homes.slow == RHOME, tostring(J._remote_homes.slow))
  chk("the open carried no kernel start (the name was still to be learned)",
      (function()
        for i = m + 1, #calls do
          if calls[i].method == "open" then return calls[i].params.start_kernel == nil end
        end
      end)())
  chk("the kernel starts all the same", wait(30000, function() local n = b and NB.get(b); return n ~= nil and n.kernel_started == true end))
  -- the rename to that name kept the window's alternate file
  chk("the notebook is shown, the file before it its alternate file",
      b ~= nil and vim.api.nvim_get_current_buf() == b and vim.fn.bufnr("#") == xb, names(vim.fn.bufnr("#"), xb))
  local ok = ctrl_hat()
  chk("<C-^> goes back to it", ok and vim.api.nvim_get_current_buf() == xb, ok and names(vim.api.nvim_get_current_buf()) or "E23")
  wipe_all()
  for _, x in ipairs({ ob, xb }) do pcall(vim.cmd, "bwipeout! " .. x) end
end)

section("the alternate file after a notebook's URI is the file before it", function()
  settle_reply()
  local X = tmp .. "/before.py"
  do local f = assert(io.open(X, "w")); f:write("print(1)\n"); f:close() end
  vim.cmd("enew!")
  vim.cmd("edit " .. vim.fn.fnameescape(X))
  local xb = vim.api.nvim_get_current_buf()
  vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://slow" .. PA))
  local b
  wait(15000, function()
    b = vim.fn.bufexists(PA) == 1 and vim.fn.bufadd(PA) or nil
    return b ~= nil and NB.get(b) ~= nil
  end)
  chk("the notebook is shown", b ~= nil and vim.api.nvim_get_current_buf() == b)
  chk("the alternate file is the file before it", vim.fn.bufnr("#") == xb, vim.fn.bufnr("#") .. " vs " .. xb)
  local ok = pcall(vim.cmd, 'exe "normal! \\<C-^>"')
  chk("<C-^> goes back to it", ok and vim.api.nvim_get_current_buf() == xb)
  pcall(vim.cmd, "bwipeout! " .. xb)
  wipe_all()
end)

section("a path relative to a home not known yet: the alternate file is the file before it", function()
  for _, way in ipairs({
    { ":JupynvimOpenRemote slow:~/b.ipynb", function() vim.cmd("JupynvimOpenRemote slow:~/b.ipynb") end },
    { ":JupynvimOpenRemote slow:b.ipynb", function() vim.cmd("JupynvimOpenRemote slow:b.ipynb") end },
    { ":edit jupynvim://slow/~/b.ipynb", function() vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://slow/~/b.ipynb")) end },
  }) do
    settle_reply()
    J._remote_homes.slow = nil
    local ob, xb = two_files("home")
    hold("open", 300)
    way[2]()
    local b
    local came = wait(15000, function()
      b = vim.fn.bufexists(PB) == 1 and vim.fn.bufadd(PB) or nil
      return b ~= nil and NB.get(b) ~= nil
    end)
    chk(way[1] .. ": the notebook comes, named by the absolute path", came)
    chk(way[1] .. ": it is shown in the window", b ~= nil and vim.api.nvim_get_current_buf() == b)
    local alt = vim.fn.bufnr("#")
    chk(way[1] .. ": the alternate file is the file before it", alt == xb, names(alt, xb))
    local ok = ctrl_hat()
    chk(way[1] .. ": <C-^> goes back to it", ok and vim.api.nvim_get_current_buf() == xb,
        ok and names(vim.api.nvim_get_current_buf()) or "E23")
    chk(way[1] .. ": and its own alternate file is the notebook", vim.fn.bufnr("#") == b)
    pcall(J._set_active_alias, nil)
    ON_SEND.open = nil
    wipe_all()
    for _, x in ipairs({ ob, xb }) do pcall(vim.cmd, "bwipeout! " .. x) end
  end
end)

section("an open that ends with no notebook: the window has its file and its alternate file back", function()
  local BAD = RHOME .. "/bad.ipynb"
  do local f = assert(io.open(BAD, "w")); f:write("this is not json"); f:close() end
  local was = J._remote_open_timeout_ms
  for _, way in ipairs({
    { "an error reply", function(start)
        local b = J.open(BAD, { alias = "slow" })
        wait(15000, function() return not valid(b) and noted("jupynvim open failed:", start) > 0 end)
        return noted("jupynvim open failed:", start) == 1
      end },
    { "a timeout", function(start)
        J._remote_open_timeout_ms = 200
        hold("open", 900)
        local b = J.open(PA, { alias = "slow" })
        wait(5000, function() return not valid(b) end)
        J._remote_open_timeout_ms = was
        return noted("jupynvim open failed: timeout", start) == 1
      end },
    { "<C-c> in the placeholder", function(start)
        hold("open", 900)
        local b = J.open(PA, { alias = "slow" })
        if not (valid(b) and vim.b[b].jupynvim_opening) then return false end
        vim.api.nvim_feedkeys(vim.keycode("<C-c>"), "x", false)
        return not valid(b) and noted("jupynvim: stopped opening slow:" .. PA, start) == 1
      end },
    { "a home lookup that timed out", function(start)
        J._remote_homes.slow = nil
        J._remote_open_timeout_ms = 200
        hold("fs_stat", 900)
        local tb = J.open("~/a.ipynb", { alias = "slow" })
        wait(5000, function() return not valid(tb) end)
        J._remote_open_timeout_ms = was
        return noted("jupynvim open failed: timeout", start) == 1
      end },
    { "<C-c> while the home is looked up", function(start)
        J._remote_homes.slow = nil
        hold("fs_stat", 900)
        local tb = J.open("~/a.ipynb", { alias = "slow" })
        if not (valid(tb) and vim.b[tb].jupynvim_opening) then return false end
        vim.api.nvim_feedkeys(vim.keycode("<C-c>"), "x", false)
        local stopped = not valid(tb) and noted("jupynvim: stopped opening slow:/~/a.ipynb", start) == 1
        -- the lookup goes on after the stop: its answer, before the next
        -- section's opens (they would wait on it)
        wait(5000, function() return J._remote_homes.slow ~= nil end)
        return stopped
      end },
    { "a profile that does not exist", function(start)
        J.open(PA, { alias = "nosuch" })
        wait(3000, function() return noted("no remote profile", start) > 0 end)
        return noted("jupynvim: no remote profile 'nosuch'", start) == 1
      end },
  }) do
    settle_reply()
    local ob, xb = two_files("fail")
    local win = vim.api.nvim_get_current_win()
    local start = #notes
    local ended = way[2](start)
    chk(way[1] .. ": the open ended as it says", ended, vim.inspect(notes[#notes]))
    chk(way[1] .. ": the window shows the file again", vim.api.nvim_win_get_buf(win) == xb,
        names(vim.api.nvim_win_get_buf(win), xb))
    local alt = vim.api.nvim_win_call(win, function() return vim.fn.bufnr("#") end)
    chk(way[1] .. ": its alternate file is the one it had", alt == ob, names(alt, ob))
    vim.api.nvim_set_current_win(win)
    local ok = ctrl_hat()
    chk(way[1] .. ": <C-^> goes to it", ok and vim.api.nvim_get_current_buf() == ob,
        ok and names(vim.api.nvim_get_current_buf()) or "E23")
    J._remote_open_timeout_ms = was
    settle_reply()
    ON_SEND.open, ON_SEND.fs_stat = nil, nil
    wipe_all()
    for _, x in ipairs({ ob, xb }) do pcall(vim.cmd, "bwipeout! " .. x) end
  end
  os.remove(BAD)
end)

-- A path relative to a home not known yet names a notebook already open, or
-- one still opening: the scratch placeholder goes, and that notebook is shown.
section("a path relative to a home not known yet, of a notebook already open or opening: the alternate files", function()
  settle_reply()
  vim.cmd("enew!")
  vim.cmd("only!")
  local b = J.open(PA, { alias = "slow" })
  wait(15000, function() return valid(b) and NB.get(b) ~= nil end)
  -- shown in no window: it takes this one, as an open that waited did
  local ob, xb = two_files("again")
  J._remote_homes.slow = nil
  local m = mark()
  local tb = J.open("~/a.ipynb", { alias = "slow" })
  chk("hidden: a scratch placeholder is up", valid(tb) and vim.b[tb].jupynvim_opening == true)
  chk("hidden: once the home is learned the open notebook is shown",
      wait(5000, function() return vim.api.nvim_get_current_buf() == b end))
  chk("hidden: no open request", got("open", m) == 0, got("open", m))
  chk("hidden: its alternate file is the file before it", vim.fn.bufnr("#") == xb, names(vim.fn.bufnr("#"), xb))
  local ok = ctrl_hat()
  chk("hidden: <C-^> goes back to it", ok and vim.api.nvim_get_current_buf() == xb,
      ok and names(vim.api.nvim_get_current_buf()) or "E23")
  for _, x in ipairs({ ob, xb }) do pcall(vim.cmd, "bwipeout! " .. x) end
  -- shown in another window: that window is focused, and this one keeps its
  -- file and its alternate file
  vim.cmd("only!")
  vim.api.nvim_set_current_buf(b)
  local w1 = vim.api.nvim_get_current_win()
  vim.cmd("vsplit")
  local w2 = vim.api.nvim_get_current_win()
  ob, xb = two_files("again")
  J._remote_homes.slow = nil
  tb = J.open("~/a.ipynb", { alias = "slow" })
  chk("shown: a scratch placeholder is up in this window", valid(tb) and vim.api.nvim_win_get_buf(w2) == tb)
  chk("shown: the window that shows the notebook is focused",
      wait(5000, function() return vim.api.nvim_get_current_win() == w1 end))
  chk("shown: this window has its file again", vim.api.nvim_win_get_buf(w2) == xb, names(vim.api.nvim_win_get_buf(w2), xb))
  local alt = window_alt_of(w2)
  chk("shown: and its alternate file", alt == ob, names(alt, ob))
  for _, x in ipairs({ ob, xb }) do pcall(vim.cmd, "bwipeout! " .. x) end
  wipe_all()
  vim.cmd("only!")
  -- still opening: the scratch placeholder goes, the named one is shown
  settle_reply()
  hold("open", 900)
  vim.cmd("enew!")
  w1 = vim.api.nvim_get_current_win()
  local pb = J.open(PA, { alias = "slow" })
  vim.cmd("vsplit")
  w2 = vim.api.nvim_get_current_win()
  ob, xb = two_files("again")
  J._remote_homes.slow = nil
  m = mark()
  -- the home is told at once: the answer to the open is held, and the
  -- backend's answers queue behind it
  ANSWER.fs_stat = function() return nil, { path = RHOME, kind = "dir" } end
  tb = J.open("~/a.ipynb", { alias = "slow" })
  chk("opening: the window of the open under way is focused",
      wait(5000, function() return not valid(tb) and vim.api.nvim_get_current_win() == w1 end))
  chk("opening: it still shows that open's placeholder", valid(pb) and vim.api.nvim_win_get_buf(w1) == pb
      and vim.b[pb].jupynvim_opening == true)
  chk("opening: this window has its file again", vim.api.nvim_win_get_buf(w2) == xb, names(vim.api.nvim_win_get_buf(w2), xb))
  alt = window_alt_of(w2)
  chk("opening: and its alternate file", alt == ob, names(alt, ob))
  chk("opening: no second open request", got("open", m) == 0, got("open", m))
  chk("opening: the notebook comes", wait(15000, function() return valid(pb) and NB.get(pb) ~= nil end))
  for _, x in ipairs({ ob, xb }) do pcall(vim.cmd, "bwipeout! " .. x) end
  wipe_all()
  vim.cmd("only!")
end)

section("a home lookup answered with an error: the open goes on under the name it has", function()
  settle_reply()
  local m = mark()
  J._remote_homes.slow = nil
  STAT_ERROR = "backend exited (code=255) - not connected? :JupynvimConnect"
  local ob, xb = two_files("lookup")
  local start = #notes
  local tb = J.open("~/a.ipynb", { alias = "slow" })
  chk("a scratch placeholder is up", valid(tb) and vim.b[tb].jupynvim_opening == true)
  local b
  chk("the notebook comes, under the absolute name the backend gives", wait(15000, function()
    b = vim.fn.bufexists(PA) == 1 and vim.fn.bufadd(PA) or nil
    return b ~= nil and NB.get(b) ~= nil
  end))
  local relative = {}
  for _, x in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(x):find("/~", 1, true) then relative[#relative + 1] = x end
  end
  chk("no buffer is left under the name relative to the home", #relative == 0, vim.inspect(relative))
  chk("the open went to the backend once, by the relative name", got("open", m) == 1 and got("open", m, { path = "/~/a.ipynb" }) == 1)
  chk("the home is learned from its reply", J._remote_homes.slow == RHOME, tostring(J._remote_homes.slow))
  chk("nothing was said of the failed lookup", noted("failed", start) == 0 and noted("exited", start) == 0, vim.inspect(notes))
  chk("the notebook is shown, the file before it its alternate file",
      b ~= nil and vim.api.nvim_get_current_buf() == b and vim.fn.bufnr("#") == xb, names(vim.fn.bufnr("#"), xb))
  local ok = ctrl_hat()
  chk("<C-^> goes back to it", ok and vim.api.nvim_get_current_buf() == xb, ok and names(vim.api.nvim_get_current_buf()) or "E23")
  wipe_all()
  for _, x in ipairs({ ob, xb }) do pcall(vim.cmd, "bwipeout! " .. x) end
end)

-- ── the other ways in: the explorer, the picker, the command, a reopen ────
section("the explorer's open of a notebook", function()
  settle_reply()
  local EX = require("jupynvim.remote.explorer")
  vim.cmd("enew!")
  vim.cmd("only!")
  local ex_buf = vim.api.nvim_create_buf(false, true)
  vim.b[ex_buf].jupynvim_explorer = true
  vim.api.nvim_set_current_buf(ex_buf)
  local ex_win = vim.api.nvim_get_current_win()
  vim.cmd("botright vsplit")
  local main = vim.api.nvim_get_current_win()
  local ob, xb = two_files("explorer")
  vim.api.nvim_set_current_win(ex_win)
  local m = mark()
  hold("open", 500)
  wait_reset()
  EX._open_node({ win = ex_win, buf = ex_buf, alias = "slow" }, { name = "a.ipynb", path = PA, kind = "file" })
  local b = vim.fn.bufexists(PA) == 1 and vim.fn.bufadd(PA) or -1
  chk("the placeholder is in the editor window", b > 0 and vim.api.nvim_win_get_buf(main) == b
      and vim.b[b].jupynvim_opening == true, vim.inspect(vim.api.nvim_list_wins()))
  chk("it is the active remote the keys follow", J._active_alias == "slow", tostring(J._active_alias))
  chk("no wait of any kind", waits.n == 0, vim.inspect(waits.where))
  chk("the notebook comes", wait(15000, function() return b > 0 and NB.get(b) ~= nil end))
  chk("one request", got("open", m, { path = PA }) == 1)
  chk("the editor window's alternate file is the file it showed", window_alt_of(main) == xb,
      names(window_alt_of(main), xb))
  pcall(J._set_active_alias, nil)
  wipe_all()
  vim.cmd("only!")
  for _, x in ipairs({ ob, xb }) do pcall(vim.cmd, "bwipeout! " .. x) end
end)

section("the picker's open of a notebook", function()
  settle_reply()
  local RP = require("jupynvim.remote.pick")
  vim.cmd("enew!")
  vim.cmd("only!")
  local ob, xb = two_files("picker")
  local m = mark()
  hold("open", 500)
  wait_reset()
  RP.open_in_editor("jupynvim://slow" .. PA)
  local b = vim.fn.bufexists(PA) == 1 and vim.fn.bufadd(PA) or -1
  chk("the placeholder is shown", b > 0 and #vim.fn.win_findbuf(b) == 1 and vim.b[b].jupynvim_opening == true)
  chk("no wait of any kind", waits.n == 0, vim.inspect(waits.where))
  chk("the notebook comes", wait(15000, function() return b > 0 and NB.get(b) ~= nil end))
  chk("one request", got("open", m, { path = PA }) == 1)
  chk("the window's alternate file is the file it showed", b > 0 and vim.api.nvim_get_current_buf() == b
      and vim.fn.bufnr("#") == xb, names(vim.fn.bufnr("#"), xb))
  pcall(J._set_active_alias, nil)
  wipe_all()
  vim.cmd("only!")
  for _, x in ipairs({ ob, xb }) do pcall(vim.cmd, "bwipeout! " .. x) end
end)

section(":JupynvimOpenRemote of a notebook, by an absolute path and by ~/", function()
  settle_reply()
  vim.cmd("enew!")
  local m = mark()
  hold("open", 400)
  wait_reset()
  vim.cmd("JupynvimOpenRemote slow:" .. PA)
  local b = vim.fn.bufexists(PA) == 1 and vim.fn.bufadd(PA) or -1
  chk("the placeholder is up when the command returns", b > 0 and vim.b[b].jupynvim_opening == true)
  chk("no wait of any kind", waits.n == 0, vim.inspect(waits.where))
  chk("the notebook comes", wait(15000, function() return b > 0 and NB.get(b) ~= nil end))
  pcall(J._set_active_alias, nil)
  wipe_all()
  -- by ~/, with the home not known yet
  J._remote_homes.slow = nil
  wait_reset()
  vim.cmd("JupynvimOpenRemote slow:~/b.ipynb")
  chk("a scratch placeholder is up when the command returns",
      vim.b[vim.api.nvim_get_current_buf()].jupynvim_opening == true and vim.api.nvim_buf_get_name(0) == "")
  chk("no wait of any kind", waits.n == 0, vim.inspect(waits.where))
  local b2 = nil
  chk("the notebook comes, named by the absolute path",
      wait(15000, function()
        b2 = vim.fn.bufexists(PB) == 1 and vim.fn.bufadd(PB) or nil
        return b2 ~= nil and NB.get(b2) ~= nil
      end))
  chk("with no wait of any kind to the end", waits.n == 0, vim.inspect(waits.where))
  pcall(J._set_active_alias, nil)
  wipe_all()
end)

section("a notebook closed with :bdelete opens again from its remote", function()
  settle_reply()
  vim.cmd("enew!")
  local b = J.open(PA, { alias = "slow" })
  wait(15000, function() return NB.get(b) ~= nil end)
  local m = mark()
  vim.cmd("bdelete " .. b)
  hold("open", 500)
  wait_reset()
  vim.cmd("edit " .. vim.fn.fnameescape(PA))
  chk("the placeholder is in the buffer it had",
      wait(3000, function() return valid(b) and vim.b[b].jupynvim_opening == true end), valid(b) and vim.inspect(lines(b)))
  chk("no wait of any kind", waits.n == 0, vim.inspect(waits.where))
  chk("the notebook comes back on its remote",
      wait(15000, function() return NB.get(b) ~= nil and NB.get(b).alias == "slow" and not vim.b[b].jupynvim_opening end))
  chk("one new request, and the old session was closed", got("open", m, { path = PA }) == 1 and got("close", m) == 1,
      ("open %d close %d"):format(got("open", m, { path = PA }), got("close", m)))
  wipe_all()
end)

section("the first open of a profile with no backend running", function()
  J.config.remote.cold = { host = "cold.invalid",
    transport_cmd = { "env", "JNV_SIDE=remote", "HOME=" .. RHOME, "PYTHONUSERBASE=" .. USERBASE, CORE } }
  vim.cmd("enew!")
  wait_reset()
  local win = vim.api.nvim_get_current_win()
  local b = J.open(PA, { alias = "cold" })
  chk("the placeholder is up when M.open returns, though no backend ran", valid(b) and vim.api.nvim_win_get_buf(win) == b
      and vim.b[b].jupynvim_opening == true)
  chk("no wait of any kind from M.open to the notebook", (function()
    wait(30000, function() return valid(b) and NB.get(b) ~= nil end)
    return waits.n == 0
  end)(), vim.inspect(waits.where))
  chk("the notebook is the remote's", NB.get(b) ~= nil and NB.get(b).alias == "cold")
  wipe_all()
end)

-- ── A6 the ssh path ───────────────────────────────────────────────────────
section("A6 the binary verify runs without a wait", function()
  local bin = tmp .. "/fakebin"
  vim.fn.mkdir(bin, "p")
  local log = tmp .. "/ssh.log"
  local local_core = tmp .. "/local_core"
  do
    local f = assert(io.open(local_core, "w")); f:write("a backend binary\n"); f:close()
  end
  local sha = vim.fn.sha256("a backend binary\n")
  local f = assert(io.open(bin .. "/ssh", "w"))
  f:write(([[#!/bin/bash
echo "$*" >> "%s"
case "$*" in
  *"-O check"*) exit 0;;
esac
last="${@: -1}"
case "$last" in
  *"uname -sm;"*) printf 'Linux x86_64\njnv-path %%s/.local/bin/jupynvim-core\njnv-sha %%s\n' "%s" "%s"; exit 0;;
  exec\ *) exec env JNV_SIDE=remote HOME="%s" PYTHONUSERBASE="%s" "%s";;
esac
exit 0
]]):format(log, RHOME, sha, RHOME, USERBASE, CORE))
  f:close()
  vim.uv.fs_chmod(bin .. "/ssh", tonumber("755", 8))
  vim.env.PATH = bin .. ":" .. vim.env.PATH
  J.config.remote.viassh = { host = "ssh.invalid", local_core = local_core }
  local function ssh_lines()
    local t = {}
    for l in io.lines(log) do
      -- the control path differs by alias, the rest is the verify
      t[#t + 1] = (l:gsub("ControlPath=%S+", "ControlPath=CP"))
    end
    return t
  end
  local function reset_log() io.open(log, "w"):close() end

  -- the asynchronous verify, two opens at once
  reset_log()
  wait_reset()
  local got_a, got_b, err_a
  local m = mark()
  J.client_for_async("viassh", function(cl, e) got_a, err_a = cl, e end)
  J.client_for_async("viassh", function(cl) got_b = cl end)
  chk("it returns at once, with no client yet", got_a == nil and got_b == nil)
  chk("both get the one backend", wait(20000, function() return got_a ~= nil and got_b ~= nil end), tostring(err_a))
  chk("the same client", got_a ~= nil and got_a == got_b)
  chk("no wait of any kind: no :wait(), vim.fn.system, vim.wait, call_sync", waits.n == 0, vim.inspect(waits.where))
  -- the spawn is logged by the ssh it started, a moment after it
  wait(5000, function()
    for _, l in ipairs(ssh_lines()) do if l:find(" exec ", 1, true) then return true end end
  end)
  local async_lines = ssh_lines()
  local checks, probes, spawns = 0, 0, 0
  for _, l in ipairs(async_lines) do
    if l:find("-O check", 1, true) then checks = checks + 1 end
    if l:find("uname -sm;", 1, true) then probes = probes + 1 end
    if l:find(" exec ", 1, true) then spawns = spawns + 1 end
  end
  chk("one verify for the two: one master check, one probe, one spawn",
      checks == 1 and probes == 1 and spawns == 1, vim.inspect(async_lines))
  chk("a running backend is handed over at once", (function()
    local c; J.client_for_async("viassh", function(cl) c = cl end); return c == got_a
  end)())

  -- the synchronous one, as before
  got_a:stop()
  wait(3000, function() return J.clients.viassh == nil end)
  J.clients.viassh = nil
  J._binary_verified.viassh = nil
  -- the record of the verify just made would make the next one skip its probe
  J._deploy_record_clear("viassh")
  reset_log()
  local c2 = J.client_for("viassh")
  chk("the synchronous client_for still verifies and spawns", c2 ~= nil and c2.job ~= nil)
  wait(5000, function()
    for _, l in ipairs(ssh_lines()) do if l:find(" exec ", 1, true) then return true end end
  end)
  local sync_lines = ssh_lines()
  chk("with the very processes the asynchronous one ran", vim.deep_equal(sync_lines, async_lines),
      vim.inspect(sync_lines) .. " vs " .. vim.inspect(async_lines))
  chk("it did wait, as it does", waits.n > 0)

  -- an open through it, end to end
  c2:stop()
  wait(3000, function() return J.clients.viassh == nil end)
  J.clients.viassh = nil
  J._binary_verified.viassh = nil
  wait_reset()
  vim.cmd("enew!")
  local b = J.open(PA, { alias = "viassh" })
  chk("the placeholder is up at once, before any process answered", valid(b) and vim.b[b].jupynvim_opening == true)
  chk("the notebook comes through the ssh path", wait(30000, function() return valid(b) and NB.get(b) ~= nil end))
  chk("with no wait of any kind", waits.n == 0, vim.inspect(waits.where))
  wipe_all()

  -- a stale linux backend: built here, then uploaded, with no wait. The
  -- tree it is built from is a directory of its own, so no real build is
  -- touched, and the build is a cargo that makes the artifact it is asked for.
  do
    local root = tmp .. "/plugin_root"
    vim.fn.mkdir(root .. "/core/src", "p")
    local fh = assert(io.open(root .. "/core/src/main.rs", "w")); fh:write("fn main() {}\n"); fh:close()
    local fc = assert(io.open(root .. "/core/Cargo.toml", "w")); fc:write('[package]\nname = "x"\nversion = "0.0.1"\n'); fc:close()
    local cargo_log, upload = tmp .. "/cargo.log", tmp .. "/upload.bin"
    local cargo = assert(io.open(bin .. "/cargo", "w"))
    cargo:write(([[#!/bin/bash
echo "$*" >> "%s"
target=""; mf=""
while [ $# -gt 0 ]; do
  case "$1" in --target) target="$2"; shift;; --manifest-path) mf="$2"; shift;; esac
  shift
done
out="$(dirname "$mf")/target/$target/release"
mkdir -p "$out"
printf 'a freshly built backend\n' > "$out/jupynvim-core"
exit 0
]]):format(cargo_log))
    cargo:close()
    vim.uv.fs_chmod(bin .. "/cargo", tonumber("755", 8))
    -- the fake ssh keeps what an upload sends
    local f2 = assert(io.open(bin .. "/ssh", "w"))
    f2:write(([[#!/bin/bash
echo "$*" >> "%s"
case "$*" in
  *"-O check"*) exit 0;;
esac
last="${@: -1}"
case "$last" in
  *"uname -sm;"*) printf 'Linux x86_64\njnv-path %%s/.local/bin/jupynvim-core\n' "%s"; exit 0;;
  exec\ *) exec env JNV_SIDE=remote HOME="%s" PYTHONUSERBASE="%s" "%s";;
  *jnv-deploy*) cat > "%s"; echo "jnv-deploy ok unsigned"; exit 0;;
esac
exit 0
]]):format(log, RHOME, RHOME, USERBASE, CORE, upload))
    f2:close()
    local real_root = J._plugin_root
    J._plugin_root = function() return root end
    -- a build of your own goes up only by opt-in (dev_core)
    J.config.remote.building = { host = "build.invalid", dev_core = true }
    reset_log()
    wait_reset()
    local cl_b, err_b
    J.client_for_async("building", function(cl, e) cl_b, err_b = cl, e end)
    chk("the build and the upload run with no client yet", cl_b == nil)
    chk("the backend is up once they are done", wait(30000, function() return cl_b ~= nil or err_b ~= nil end), tostring(err_b))
    chk("no wait of any kind through the build, the hash, the probe and the upload", waits.n == 0, vim.inspect(waits.where))
    local cargo_lines = {}
    for l in io.lines(cargo_log) do cargo_lines[#cargo_lines + 1] = l end
    chk("the stale backend was cross-built once", #cargo_lines == 1 and cargo_lines[1]:find("zigbuild", 1, true) ~= nil
        and cargo_lines[1]:find("x86_64-unknown-linux-musl", 1, true) ~= nil, vim.inspect(cargo_lines))
    wait(5000, function() return vim.uv.fs_stat(upload) ~= nil and vim.uv.fs_stat(upload).size > 0 end)
    local got_bytes = ""
    do local fu = io.open(upload, "rb"); if fu then got_bytes = fu:read("*a"); fu:close() end end
    chk("what was built is what was uploaded", got_bytes == "a freshly built backend\n", vim.inspect(got_bytes))
    chk("the backend is spawned after it", cl_b ~= nil and cl_b.job ~= nil)
    J._plugin_root = real_root
    if cl_b then pcall(function() cl_b:stop() end) end
  end

  -- a sync client_for while the async verify waits: one deploy and one
  -- backend, not two (two deploys at once would share the release download,
  -- its private copy and the remote's upload): the synchronous caller waits
  -- for the asynchronous verify, as it would for its own, and takes its backend
  do
    local slow = tmp .. "/slowbin"
    vim.fn.mkdir(slow, "p")
    local f3 = assert(io.open(slow .. "/ssh", "w"))
    f3:write(([[#!/bin/bash
echo "$*" >> "%s"
case "$*" in
  *"-O check"*) exit 0;;
esac
last="${@: -1}"
case "$last" in
  *"uname -sm;"*) sleep 1; printf 'Linux x86_64\njnv-path %%s/.local/bin/jupynvim-core\njnv-sha %%s\n' "%s" "%s"; exit 0;;
  exec\ *) exec env JNV_SIDE=remote HOME="%s" PYTHONUSERBASE="%s" "%s";;
esac
exit 0
]]):format(log, RHOME, sha, RHOME, USERBASE, CORE))
    f3:close()
    vim.uv.fs_chmod(slow .. "/ssh", tonumber("755", 8))
    local path1 = vim.env.PATH
    vim.env.PATH = slow .. ":" .. path1
    J.config.remote.twice = { host = "twice.invalid", local_core = local_core }
    J._deploy_record_clear("twice")
    reset_log()
    local ca, ea
    J.client_for_async("twice", function(cl, e) ca, ea = cl, e end)
    wait(300, function() return false end)
    local cs = J.client_for("twice")
    chk("the synchronous call takes the backend the asynchronous verify started",
        cs ~= nil and cs.job ~= nil and ca ~= nil and ca == cs, tostring(ea))
    wait(2000, function() return false end)
    local spawns, probes = 0, 0
    for _, l in ipairs(ssh_lines()) do
      if l:find(" exec ", 1, true) then spawns = spawns + 1 end
      if l:find("uname -sm;", 1, true) then probes = probes + 1 end
    end
    chk("one deploy for the two: one probe, not two", probes == 1, probes)
    chk("one backend was started for the alias, not two", spawns == 1, spawns)
    chk("the alias names it", J.clients.twice == cs)
    if cs then pcall(function() cs:stop() end) end
    vim.env.PATH = path1
  end

  -- a profile that is gone, and a binary check that finds ssh missing
  local e1, c1
  J.client_for_async("nosuch", function(cl, e) c1, e1 = cl, e end)
  chk("a missing profile is an error, in the text client_for raises",
      c1 == nil and tostring(e1):find("jupynvim: no remote profile 'nosuch'", 1, true) ~= nil, tostring(e1))
end)

-- ── the end ────────────────────────────────────────────────────────────────
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if valid(b) and NB.get(b) then pcall(vim.cmd, "bwipeout! " .. b) end
end
local ms = (vim.uv.hrtime() - started) / 1e6
io.write(("remote async open spec: %d failed (%.0f ms)\n"):format(fails, ms))
if fails > 0 then
  io.write("FAILED: " .. table.concat(failed, "; ") .. "\n")
  vim.cmd("cquit 1")
end
io.write("ALL REMOTE-ASYNC-OPEN CHECKS PASSED\n")
vim.cmd("qa!")
