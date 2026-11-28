-- Backend lifecycle: locating and spawning jupynvim-core, the SSH
-- ControlMaster helpers, cross-building and uploading the linux binary, and
-- the connect / use_job / disconnect entry points.
--
-- install(M) writes onto the main module table, so callers keep reaching these
-- as jupynvim.connect / jupynvim.client_for / jupynvim._ensure_client.

local RPC   = require("jupynvim.rpc")
local Image = require("jupynvim.notebook.image")
local Log   = require("jupynvim.log")

local Connect = {}

function Connect.install(M)
-- ---------- backend helpers ----------

-- `--version` of a jupynvim-core binary, e.g. "0.4.5", or nil and why. A
-- version found once is kept (backend/probes.lua) for as long as the binary
-- is not changed, so a first open runs no process for it; `fresh` runs the
-- binary regardless, for a check that wants to see it run.
local function binary_version(bin, fresh)
  return require("jupynvim.backend.probes").core_version(bin, { fresh = fresh })
end
M._binary_version = binary_version

-- Every connect and deploy notice: one line that fits the message line
-- (native.lua _one_line: `short` when `line` does not fit), so a connect
-- never stops at a hit-enter prompt, which swallows the key typed next; the
-- whole story, `full`, goes to the log. The :redraw before and after
-- matters as much as the fit. Inside an Ex command (:JupynvimConnect typed,
-- or a mapping of it) each message goes on a row of its own, so two
-- one-line notices, or a notice and the line a command prints after it,
-- made two rows and Neovim asked for Enter. :redraw ends that run of rows
-- (no wait for Enter is pending after it and the next message starts the
-- message line again), so each message replaces the one before; :messages
-- keeps them all.
--
-- ERROR is said by nvim_echo where vim.notify is Neovim's own. Its vim.notify
-- at ERROR is Neovim's error path: inside an autocommand (a :w or :edit of a
-- remote file) that prints a head on a row of its own, and the :redraw after
-- it then clears both rows, so the reason never stays on screen; inside
-- vim.cmd("edit ...") it raises at the caller instead. A notice is a report,
-- so nothing here needs that path.
--
-- The message row does not keep a line: the command can print after it
-- (:cc's "(1 of 1)"), a mode message takes it (-- INSERT --), another
-- plugin's echo or a print takes it, a repaint wipes it at 'cmdheight' 0,
-- and :silent hides it. So a WARN or an ERROR is held where none of those
-- go: in one float on the row right above the one a one-line message uses
-- (lines - max(cmdheight, 1) - height), at the right edge, at every height.
-- No one-line message, mode message, echo or print covers it, and it covers
-- none; a message of several lines scrolls the message grid over it until
-- the next repaint. Its zindex, 99, is under the popup menu's 100 and under
-- messages and the command line (200), so a completion menu is never hidden.
-- - Said where Neovim's own vim.notify shows it, a WARN or an ERROR that
--   :messages kept is held, and at 'cmdheight' 1 or more the row is cleared
--   after a :redraw, so the line is on screen once (held) and in :messages
--   once. Whether it was kept is read right after it is said: read later,
--   :cc's own line would make it look lost.
-- - An ERROR that :silent hid is held at once and, since :silent keeps
--   errors, said with history at the next SafeState. A WARN :silent hid is
--   what :silent says: nothing.
-- - An INFO is never held. At 'cmdheight' 1 or more, at the next SafeState,
--   if it is still the last message, it is shown once more after a :redraw;
--   a later line takes it.
-- - At 'cmdheight' 0 a message of Neovim's own is on screen only until the
--   next repaint (a :redraw, a buffer change, a split), and one said before
--   a blocking wait is painted during it only when a :redraw follows, which
--   wipes it. So there an INFO that is then the last message is the float's
--   INFO line, below the held lines, in no highlight. It is not held: a
--   newer such INFO replaces it, a held line removes it, and the first key
--   typed with no prompt up removes it whatever the grace, as Neovim's own
--   line goes at the repaint that key makes. It shows nothing once more
--   (that echo would stay on the last row under it: the line twice).
-- - Up to three lines are held, newest at the bottom, each in its level's
--   highlight; one already held moves to the bottom, and a fourth drops the
--   oldest. The INFO line is a fourth row, never counted.
-- - The hold ends at the first key typed (vim.on_key's second argument is not
--   empty, so a mapping's rest and a fed key do not) with no prompt up (that
--   key answers the prompt) and at least M._notice_grace_ms after its newest
--   line, so a key already on its way when a background check refuses (an i
--   typed right after :edit) does not end it at once. A key within the grace
--   takes only the INFO line away.
-- - Nothing else runs while it is held: no SafeState autocommand, no timer,
--   only a VimResized that moves it. The pending SafeState work is one
--   autocommand in a group cleared on each arm, run once: a burst leaves one,
--   and a :autocmd! of the user's strands nothing. No window or buffer event
--   fires for the float (noautocmd), or a notebook would rebuild on each.
-- - Where no float can open, change or close (a textlock: a completion
--   function, an on_lines callback, a foldexpr), nothing is held then, no
--   INFO line comes or goes and the row is not cleared: at the next
--   SafeState, out of the lock, each such notice is shown as if it had just
--   been said and kept.
--
-- A vim.notify of the user's (snacks, noice) gets every notice once, ERROR
-- too, and nothing is pending. One that hands a WARN or an ERROR on to
-- Neovim's own puts it in the last message, and it is held as ours is (an
-- INFO at 'cmdheight' 0 is the INFO line). One that hands ERROR on is in
-- that error path after all: v:errmsg is then not empty, whatever its text;
-- it is held and no :redraw follows, so its hit-enter prompt holds the line.
--
-- The whole line: where Neovim's own vim.notify says a short form, the
-- whole `line` (its newlines as spaces) goes into :messages right before
-- it, so :messages has the whole line and then the short, and the log has
-- `full`. That echo is longer than the message line, which would stop at a
-- hit-enter prompt: 'messagesopt' is wait:0 for it alone (set with
-- noautocmd, the user's value put back at once) and a :redraw follows, so
-- nothing waits and no window is resized, as a raised 'cmdheight' would.
-- :silent adds nothing (it keeps nothing of either); an ERROR it hid is
-- added at the next SafeState, the whole line before the short. A
-- vim.notify of the user's gets the short alone: their notifier keeps its
-- own history. A Neovim with no 'messagesopt' adds nothing.
--
-- notice() returns whether the line reaches the user: false only for a
-- WARN or an INFO on Neovim's own vim.notify that no message kept (a
-- :silent around the command), which nothing shows later.
local function neovim_notify()
  if type(vim.notify) ~= "function" then return false end   -- nvim-notify's is a table
  local src = debug.getinfo(vim.notify, "S").source
  return src:find("vim/_core/editor", 1, true) ~= nil or src:find("vim/_editor", 1, true) ~= nil
end
local function last_message()
  local ok, m = pcall(vim.api.nvim_exec2, "1messages", { output = true })
  return ok and vim.trim(m.output or "") or ""
end
-- add_whole(whole, hl): the whole line into :messages with no hit-enter
-- prompt (above); nothing where 'messagesopt' cannot be set
local function add_whole(whole, hl)
  local okm, mo = pcall(function() return vim.o.messagesopt end)
  if not okm or type(mo) ~= "string" then return end
  local function set(v) return pcall(vim.cmd, { cmd = "set", args = { "messagesopt=" .. v }, mods = { noautocmd = true } }) end
  if not set("wait:0," .. (mo:match("history:%d+") or "history:500")) then return end
  pcall(vim.api.nvim_echo, { { whole, hl } }, true, {})
  set(mo)
  pcall(vim.cmd, "redraw")
end
local hold_ns = vim.api.nvim_create_namespace("jupynvim_notice")
local HELD_MAX = 3
M._notice_grace_ms = 2000
-- held: { text, hl, line } oldest first; held_at: when the newest was held
-- (ms); info: the INFO line at 'cmdheight' 0, { text, line }, or nil
local hold_buf, hold_win, pending
local held, held_at, info = {}, 0, nil
local function now_ms() return vim.uv.hrtime() / 1e6 end
M._notice_held = function()
  local t = {}
  for i, h in ipairs(held) do t[i] = h.text end
  return t
end
M._notice_info = function() return info and info.text or nil end
-- the end of the hold and the INFO line: false, with nothing changed, where
-- the float cannot close (a textlock)
local function hold_end()
  local win = hold_win
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.cmd, ("noautocmd call nvim_win_close(%d, v:true)"):format(win))
    if vim.api.nvim_win_is_valid(win) then return false end
  end
  vim.on_key(nil, hold_ns)
  pcall(vim.api.nvim_del_augroup_by_name, "jupynvim_notice_row")
  held, info, hold_win = {}, nil, nil
  return true
end
-- right above the row a one-line message uses, at the right edge: the held
-- lines, then the INFO line
local function hold_place()
  local width, height = 1, #held
  for _, h in ipairs(held) do width = math.max(width, vim.api.nvim_strwidth(h.line)) end
  if info then
    width, height = math.max(width, vim.api.nvim_strwidth(info.line)), height + 1
  end
  width = math.min(width, vim.o.columns)
  return { relative = "editor", width = width, height = height,
    row = math.max(0, vim.o.lines - math.max(vim.o.cmdheight, 1) - height), col = vim.o.columns - width }
end
-- the float as held and info say: false where it cannot open or change (a
-- textlock). The lines are set first, so a lock changes nothing.
local function render()
  return pcall(function()
    if not (hold_buf and vim.api.nvim_buf_is_valid(hold_buf)) then
      hold_buf = vim.api.nvim_create_buf(false, true)
    end
    local lines = {}
    for i, h in ipairs(held) do lines[i] = h.line end
    if info then lines[#lines + 1] = info.line end
    vim.api.nvim_buf_set_lines(hold_buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(hold_buf, hold_ns, 0, -1)
    for i, h in ipairs(held) do
      if h.hl then vim.api.nvim_buf_set_extmark(hold_buf, hold_ns, i - 1, 0, { end_col = #h.line, hl_group = h.hl }) end
    end
    local cfg = hold_place()
    if hold_win and vim.api.nvim_win_is_valid(hold_win) then
      return vim.api.nvim_win_set_config(hold_win, cfg)
    end
    cfg.style, cfg.focusable, cfg.zindex, cfg.noautocmd = "minimal", false, 99, true
    hold_win = vim.api.nvim_open_win(hold_buf, false, cfg)
    vim.api.nvim_set_option_value("winhighlight", "Normal:MsgArea", { win = hold_win, scope = "local" })
    vim.api.nvim_set_option_value("wrap", false, { win = hold_win, scope = "local" })
    vim.api.nvim_create_autocmd("VimResized", {
      group = vim.api.nvim_create_augroup("jupynvim_notice_row", { clear = true }),
      callback = function()
        if hold_win and vim.api.nvim_win_is_valid(hold_win) then pcall(vim.api.nvim_win_set_config, hold_win, hold_place()) end
      end,
    })
  end)
end
local function on_key(_, typed)
  if not typed or typed == "" or vim.api.nvim_get_mode().mode:sub(1, 1) == "r" then return end
  if #held == 0 or now_ms() - held_at >= M._notice_grace_ms then
    hold_end()   -- nothing returned: a string would be taken as the key's replacement
    return
  end
  if info then
    local was = info
    info = nil
    if not render() then info = was end
  end
end
-- hold(text, hl): a WARN or an ERROR held, the INFO line gone; false, with
-- nothing changed, where the float cannot open or change
local function hold(text, hl)
  local was_held, was_info = vim.deepcopy(held), info
  for i = #held, 1, -1 do
    if held[i].text == text then table.remove(held, i) end
  end
  held[#held + 1] = { text = text, hl = hl, line = " " .. text .. " " }
  while #held > HELD_MAX do table.remove(held, 1) end
  info = nil
  if not render() then
    held, info = was_held, was_info
    return false
  end
  held_at = now_ms()
  vim.on_key(on_key, hold_ns)
  return true
end
-- info_line(text): the INFO line at 'cmdheight' 0; it never sets held_at.
-- false, with nothing changed, where the float cannot open or change
local function info_line(text)
  local was_info = info
  info = { text = text, line = " " .. text .. " " }
  if not render() then
    info = was_info
    return false
  end
  vim.on_key(on_key, hold_ns)
  return true
end
-- an INFO said at 'cmdheight' 1 or more takes an INFO line left from 0 away:
-- false, with nothing changed, where the float cannot change (a textlock)
local function info_gone()
  if not info then return true end
  if #held == 0 then return hold_end() end
  local was = info
  info = nil
  if render() then return true end
  info = was
  return false
end
-- The work left for the next SafeState: a notice no float could take is
-- shown as if just said and kept, an unsaid ERROR enters :messages, an INFO
-- still last is shown once more. Run once.
local function pending_run()
  local p = pending
  pending = nil
  pcall(vim.api.nvim_del_augroup_by_name, "jupynvim_notice")
  if not p then return end
  local again, shown = p.info, false
  for _, r in ipairs(p.retry) do
    if r.hl then
      again = nil
      shown = hold(r.text, r.hl) or shown
    elseif vim.o.cmdheight == 0 then
      shown = info_line(r.text) or shown
    else
      info_gone()
      again = r.text
    end
  end
  again = again and last_message() == vim.trim(again) and again
  -- an ERROR :silent hid: its whole line first where the short was said
  for _, u in ipairs(p.unsaid) do
    if u.whole ~= u.text then add_whole(u.whole, "ErrorMsg") end
    vim.api.nvim_echo({ { u.text, "ErrorMsg" } }, true, {})
  end
  if #p.unsaid == 0 and not again and not shown then return end
  pcall(vim.cmd, "redraw")
  if again then
    vim.api.nvim_echo({ { again } }, false, {})
  elseif vim.o.cmdheight >= 1 then
    vim.api.nvim_echo({ { "" } }, false, {})
  end
end
local function arm(again, unsaid, retry)
  pending = pending or { unsaid = {}, retry = {} }
  pending.info = again
  if unsaid then pending.unsaid[#pending.unsaid + 1] = unsaid end
  if retry then pending.retry[#pending.retry + 1] = retry end
  local group = vim.api.nvim_create_augroup("jupynvim_notice", { clear = true })
  vim.api.nvim_create_autocmd("SafeState", { group = group, once = true, callback = pending_run })
end
-- a notice no float could take, for the next SafeState
local function retry(text, hl) arm(pending and pending.info or nil, nil, { text = text, hl = hl }) end
-- a WARN or an ERROR said after an INFO: the INFO gives way to it
local function info_gives_way()
  if not pending then return end
  pending.info = nil
  if #pending.unsaid == 0 and #pending.retry == 0 then
    pending = nil
    pcall(vim.api.nvim_del_augroup_by_name, "jupynvim_notice")
  end
end
-- The first of FORMS whose display width fits the message line, else the
-- last, which notice() cuts to fit.
local function first_fit(forms)
  for _, f in ipairs(forms) do
    if vim.fn.strdisplaywidth(f) <= vim.v.echospace then return f end
  end
  return forms[#forms]
end
M._first_fit = first_fit

-- The forms of a deploy notice for ALIAS, widest first: SHORT, then each of
-- FORMS (the caller's narrower ones) not yet in the list, then, for a short
-- that starts "jupynvim: <alias>: ", the same with no alias. A message line
-- of 38 cells (50 columns) is too narrow for many shorts with a long alias
-- (fake-login-01 is 13 cells), and a cut there can end inside the very word
-- that says what happened (an arch: ppc64le cut to ppc64 names another
-- one); the form with no alias keeps it whole, and the line in :messages
-- and the log names the alias. Pure: it reads no width and changes neither
-- argument.
function M._notice_forms(alias, short, forms)
  local all, seen = {}, {}
  local function add(f)
    if type(f) == "string" and not seen[f] then
      seen[f] = true
      all[#all + 1] = f
    end
  end
  add(short)
  for _, f in ipairs(forms or {}) do add(f) end
  local p = ("jupynvim: %s: "):format(tostring(alias))
  if type(short) == "string" and short:sub(1, #p) == p then add("jupynvim: " .. short:sub(#p + 1)) end
  return all
end

-- `short` is one form, or a list of forms, widest first: the message line
-- has the line when it fits, else the first form that fits.
local function notice(level, line, short, full)
  local L = vim.log.levels
  if full then
    if level == L.INFO then Log.info(full) else Log.warn(full) end
  end
  pcall(vim.cmd, "redraw")
  if type(short) == "table" then short = first_fit(short) end
  local okf, fit = pcall(function() return require("jupynvim.native")._one_line(line, short) end)
  local text = okf and type(fit) == "string" and fit or (short or line)
  local whole = (line:gsub("%s*\n%s*", " "))
  local hl = level == L.ERROR and "ErrorMsg" or level == L.WARN and "WarningMsg" or nil
  if not neovim_notify() then
    if level == L.ERROR then vim.v.errmsg = "" end
    vim.notify(text, level)
    if level == L.ERROR and vim.v.errmsg ~= "" then
      if not hold(text, hl) then retry(text, hl) end
      return true
    end
    if (hl or vim.o.cmdheight == 0) and last_message():find(vim.trim(text), 1, true) then
      if hl then
        if not hold(text, hl) then retry(text, hl) end
      elseif vim.o.cmdheight == 0 then
        if not info_line(text) then retry(text, nil) end
      end
    end
    pcall(vim.cmd, "redraw")
    return true
  end
  if text ~= whole then add_whole(whole, hl) end
  if level == L.ERROR then
    vim.api.nvim_echo({ { text, "ErrorMsg" } }, true, {})
  else
    vim.notify(text, level)
  end
  local kept = last_message() == vim.trim(text)
  if not hl then
    if kept and vim.o.cmdheight == 0 then
      if not info_line(text) then retry(text, nil) end
    elseif kept then
      if info_gone() then arm(text) else retry(text, nil) end
    end
  elseif kept then
    info_gives_way()
    if not hold(text, hl) then
      retry(text, hl)
    elseif vim.o.cmdheight >= 1 then
      pcall(vim.cmd, "redraw")
      vim.api.nvim_echo({ { "" } }, false, {})
    end
  elseif level == L.ERROR then
    if not hold(text, hl) then retry(text, hl) end
    arm(nil, { text = text, whole = whole })
  end
  pcall(vim.cmd, "redraw")
  return kept or level == L.ERROR
end
M._notice = notice   -- for the commands and the tests

-- What a caller says of a call to a backend that failed. `cl` is the client
-- it asked, nil when none could be started. Its line is "jupynvim: <what>
-- failed: <err>", or opts.line for wording of its own, at opts.level (ERROR).
--
-- A remote backend that died without ever answering, after this session's
-- deploy gave a WARN or ERROR, has that notice to say why, and spawn_client's
-- on_exit speaks for such a death unless it was stopped on purpose (it shows
-- the notice again, or says the exit). This line would repeat the notice or
-- say the client is gone, and cover it or stop at a hit-enter prompt, so it
-- goes to the log. A client still alive is not that: its timeout has no one
-- else to say it.
--
-- Any other failure to reach a remote backend is a connect notice: one line
-- through notice(), opts.short where the line does not fit; by default that
-- it failed and to see the log, or where that does not fit either (a 50
-- column message line) that it failed. What a backend that answered says of the
-- request, and what a local backend says, is an error like any other: the
-- whole line, unless opts.fit asks for the notice's one line there too.
--
-- An error that is a line of the editor's own (M._own_line: a blocked
-- notebook's hint, the recovery's "the kernel is restarting") says why no
-- backend answered, not what failed: it is shown at WARN, once per turn of the
-- loop (a death fails every call it left in one turn), fitted to the message
-- area (M._say_own). A backend that did not start, with no notebook bound to
-- it, said its line when it exited, and the open that started it fails with
-- the same line: it is not said again (M._start_failure_said, cleared when the
-- alias gets a new backend). While a notebook or a jupynvim:// file is
-- written, what is said is shown after the write and stays readable
-- (M._notify_write, M._say_own). Every other line is said at once: a WARN with
-- no newline fitted (M._say_own), any other as it is.
--
-- The write's own call (opts.write, while the write runs: write_remote) says
-- why the write failed at ERROR, shown after the write, as every failed write
-- does: a literal :silent hides a WARN and keeps it out of :messages, never an
-- ERROR. A line of the editor's own is said at ERROR, not at WARN, and a
-- start failure is not said again only when it was said at ERROR during this
-- write (M._said_error_in_write, by say_exit), never when it was said before
-- the write. (A backend that died before it answered after a deploy notice
-- has that notice to say why, at ERROR inside a write: spawn_client.)
local said_this_turn = {}
function M._call_failed(alias, what, err, cl, opts)
  opts = opts or {}
  local msg = tostring(err)
  local L = vim.log.levels
  local own_write = opts.write == true and M._write_depth > 0
  for a, said in pairs(M._start_failure_said or {}) do
    if said == msg and (not own_write or M._said_error_in_write(msg)) then
      Log.info("not said again, the start of the " .. a .. " backend said it: " .. msg)
      return
    end
  end
  if M._own_line(msg) then
    if said_this_turn[msg] and not own_write then return end
    said_this_turn[msg] = true
    vim.schedule(function() said_this_turn[msg] = nil end)
    return M._say_own(msg, own_write and L.ERROR or L.WARN)
  end
  local line = opts.line or ("jupynvim: %s failed: %s"):format(what, msg)
  local level = opts.level or L.ERROR
  local remote = alias ~= nil and alias ~= "" and alias ~= "local"
  if remote and cl and cl.dead and not cl.heard and M._deploy_said[alias] then return Log.warn(line) end
  local function say_now()
    if level == vim.log.levels.WARN and not line:find("\n", 1, true) then
      M._say_own(line, level)
    else
      M._notify_write(line, level)
    end
  end
  if M._write_depth > 0 then return say_now() end
  if remote and not (cl and cl.heard and not opts.fit) then
    return M._notice(level, line, opts.short
      or { ("jupynvim: %s failed; see the log"):format(what), ("jupynvim: %s failed"):format(what) }, line)
  end
  say_now()
end

local install_tried = false
M._reset_install_tried = function() install_tried = false end

-- The in-process library comes with the core's install. A current core
-- with no library (a plugin manager that never ran a build hook, or an
-- update from before the library), or a core this first open just
-- installed, gets it here: in a Neovim of its own, so opening the notebook
-- never waits for it, and once per session. Every core gets it, the
-- plugin's own, core_path and one on PATH alike: the library's place is the
-- plugin's whatever core runs, and this checks the library's own need. A
-- build of your own is left to cargo, a directory the installer cannot
-- write is left alone, and a release that does not publish the library,
-- or one that did not load here, is not asked again; nor is one this
-- machine cannot check, while its ssh-keygen and release keys stay the
-- ones that could not. A library the user turned off, or one they point at
-- with JUPYNVIM_NATIVE or native.path, is not fetched either.
local lib_tried = false
M._reset_lib_tried = function() lib_tried = false end
local function maybe_fetch_lib(root, want)
  if lib_tried or M.config.auto_install == false then return end
  lib_tried = true
  local ok, err = pcall(function()
    local Install = require("jupynvim.backend.install")
    local t = Install._lib_target()
    if not t or not Install.lib_needs_install(root, want) then return end
    local tag = Install._detect_tag(root)
    if tag and Install.known_bad(tag, "lib-" .. t.target, root) then return end
    -- only the library this Neovim would load: never one the user turned
    -- off or replaced with a file of their own, nor one this Neovim cannot
    -- load (native.lua decides, from the same settings its loader reads)
    local okw, wanted, why = pcall(function() return require("jupynvim.native").plugin_lib_wanted() end)
    if not (okw and wanted) then
      Log.debug("libjupynvim background install skipped: " .. tostring(okw and why or wanted))
      return
    end
    local started, start_why = Install.run_lib_background(root, function(done, msg)
      -- what the loader's advice (native.lua status().fix) goes by
      M._lib_bg_state = done and "done" or "failed"
      -- A download refused on its signature, or a release base the
      -- installer must not download from, is a security matter the user
      -- has to see: one line that fits the message line (at most 68
      -- characters, native.lua _one_line), so it never stops at a hit-enter
      -- prompt that would swallow the next key, and held as the connect
      -- notices are (notice() above): at a startup open the open's next
      -- line (the kernel's) takes the message row right after it, before
      -- it can be read. The whole text goes to the
      -- log. Any other failure (not published, offline, does not load
      -- here) stays in the log.
      --
      -- A machine that cannot check signatures at all downloaded nothing:
      -- its line names the way to a library, and the installer remembers
      -- the verdict with the ssh-keygen and release keys it was found with,
      -- so it is said once and not at every first open.
      local text = tostring(msg)
      local sig = not done and text:match("jnv%-lib fail signature: ([^\n]*)")
      local base = not done and text:find("jnv%-lib fail JUPYNVIM_RELEASE_BASE must start with ")
      if sig or base then
        local line, short
        local full = "libjupynvim background install refused the download: " .. text
        if base then
          line, short = "jupynvim: JUPYNVIM_RELEASE_BASE must start with https:// or file://",
            "jupynvim: bad JUPYNVIM_RELEASE_BASE"
        elseif sig:find("^cannot be checked here, ") then
          line, short = "jupynvim: libjupynvim not checked here; build it, or native = false",
            "jupynvim: libjupynvim not checked here"
          full = ("libjupynvim was not downloaded: its signature cannot be checked on this machine (%s). "
            .. "Build it with cargo build --release in %s/core, or turn it off with native = false in setup(). "
            .. "A changed ssh-keygen or keys/allowed_signers is checked again at once. The install said: %s"):format(
            sig:gsub("^cannot be checked here, ", ""), root, text)
        else
          -- by the reasons install.lua _verify_download gives
          if sig:find("^%S+%.sig from %S+ could not be downloaded %(") then
            line = "jupynvim: libjupynvim download refused: could not be checked"
          elseif sig:find("^%S+ publishes no signature for %S+$") then
            line = "jupynvim: libjupynvim download refused: no signature"
          else
            line = "jupynvim: libjupynvim download refused: bad signature"
          end
          short = "jupynvim: libjupynvim download refused"
        end
        notice(vim.log.levels.WARN, line, short, full)
      end
      Log.info("libjupynvim background install: " .. text)
      -- a missing library is looked for again on its next use
      local N = done and package.loaded["jupynvim.native"]
      if N then pcall(N._forget_missing) end
    end)
    if started then
      M._lib_bg_state = "running"
    else
      Log.warn("libjupynvim background install did not start: " .. tostring(start_why))
    end
  end)
  if not ok then Log.warn("libjupynvim background install: " .. tostring(err)) end
end
-- The loader asks for it too, at a first use outside a notebook open (a .md
-- file, a remote notebook): native.lua when_ready.
M._maybe_fetch_lib = maybe_fetch_lib

-- Only lazy.nvim's build hook ever installed the binary. Any other plugin
-- manager (vim.pack, packer or mini.deps without a hook, a manual clone) left
-- it missing, and an update that skipped the hook left an old one next to
-- newer Lua (#33). So the binary has to match the plugin's version, and when
-- it is missing or stale the matching release is fetched here, once per
-- session, unless auto_install is off.
--
-- What it says, it says at a notebook's first open, often the first one
-- after an install or an update: each line through notice(), so the open
-- never stops at a hit-enter prompt (a path in a line is longer than any
-- message line). The line as it was goes to :messages and the log; the
-- message line has the first of its forms that fits, the cause first.
-- What it raises the open says the same way (M._core_failed).
local core_raised
local function core_say(level, line, forms)
  notice(level, line, first_fit(forms), line)
end
local function core_raise(line, forms)
  core_raised = { line = line, forms = forms }
  error(line, 0)
end
-- The caller that could not get the local backend (a notebook open) says
-- why: what locate_core raised as its notice, anything else as it is.
function M._core_failed(err)
  local r, line = core_raised, tostring(err)
  core_raised = nil
  if r and r.line == line then
    notice(vim.log.levels.ERROR, line, first_fit(r.forms), line)
  else
    vim.notify(line, vim.log.levels.ERROR)
  end
end
local function locate_core()
  core_raised = nil
  if M.config.core_path then
    local okr, root = pcall(M._plugin_root)
    if okr and root then maybe_fetch_lib(root, require("jupynvim.backend.install").source_version(root)) end
    return M.config.core_path
  end
  -- Ask the one helper that knows where the plugin lives; this used to repeat
  -- the :h:h:h path math and broke silently, falling back to a bare name that
  -- is not on PATH, when this file moved a directory deeper.
  local root = M._plugin_root()
  local candidate = root .. "/core/target/release/jupynvim-core"
  local Install = require("jupynvim.backend.install")
  local want = Install.source_version(root)
  local exists = vim.fn.executable(candidate) == 1
  local have, err
  if exists then have, err = binary_version(candidate) end
  if have and (not want or have == want) then
    maybe_fetch_lib(root, want)
    return candidate
  end
  -- A cargo build of your own is never downloaded over, whatever it reports;
  -- a stale one, or one that does not run here, only gets a hint.
  if exists and Install.is_dev_build(root) then
    if have then
      core_say(vim.log.levels.WARN, ("jupynvim: jupynvim-core is v%s but the plugin is v%s. Rebuild it with " ..
        "cargo build --release."):format(have, tostring(want)),
        { ("jupynvim: jupynvim-core v%s; rebuild it"):format(have), ("jupynvim: core v%s; rebuild it"):format(have),
          "jupynvim: rebuild jupynvim-core" })
    else
      core_say(vim.log.levels.WARN, ("jupynvim: jupynvim-core at %s does not run here (%s). Rebuild it with " ..
        "cargo build --release."):format(candidate, err ~= "" and err or "no version"),
        { "jupynvim: jupynvim-core does not run; rebuild it", "jupynvim: core does not run; rebuild it",
          "jupynvim: broken core; rebuild it" })
    end
    return candidate
  end
  -- One on PATH, a system package or a manual install, will do when it
  -- matches. It has to match, or an update never reaches it and a leftover
  -- copy shadows the download for good. Failing that, a stale one that runs
  -- is the fallback, the local one first. One that does not run is none: it
  -- was the glibc build older installers renamed in, and spawning it only
  -- traded a clear message for a backend that died at once.
  local fallback = have and candidate or nil
  local why = have and ("is v%s but the plugin is v%s"):format(have, tostring(want))
    or exists and ("at " .. candidate .. " does not run here (" .. (err ~= "" and err or "no version") .. ")")
    or ("is not installed at " .. candidate)
  if vim.fn.executable("jupynvim-core") == 1 then
    local pv = binary_version("jupynvim-core")
    if pv and (not want or pv == want) then
      maybe_fetch_lib(root, want)
      return "jupynvim-core"
    end
    if pv and not fallback then
      fallback = "jupynvim-core"
      why = why .. (", and the one on PATH is v%s"):format(pv)
    end
  end
  if M.config.auto_install == false or install_tried then
    if fallback then
      core_say(vim.log.levels.WARN, "jupynvim: jupynvim-core " .. why .. ". Run :JupynvimInstall.",
        { "jupynvim: old jupynvim-core; :JupynvimInstall", "jupynvim: old core; :JupynvimInstall" })
      return fallback
    end
    core_raise("jupynvim: jupynvim-core " .. why .. ". Run :JupynvimInstall or set core_path, " ..
      "and see :checkhealth jupynvim.", exists
        and { "jupynvim: jupynvim-core does not run; :JupynvimInstall", "jupynvim: core does not run; :JupynvimInstall",
              "jupynvim: bad core; :JupynvimInstall" }
        or { "jupynvim: no jupynvim-core; run :JupynvimInstall", "jupynvim: no jupynvim-core; :JupynvimInstall",
             "jupynvim: no core; :JupynvimInstall" })
  end
  install_tried = true
  core_say(vim.log.levels.INFO, "jupynvim: jupynvim-core " .. why .. ", fetching the matching release...",
    { ("jupynvim: fetching jupynvim-core %s..."):format(want and ("v" .. want .. " ") or ""),
      "jupynvim: fetching jupynvim-core ..." })
  -- The core only: the library follows in the background, so the install
  -- that opening this notebook waits for is no longer than before it. What
  -- the install says, it says as this open's notices (core_say).
  local ok, ierr = pcall(Install.run, root, { no_cargo = true, lib_later = true, say = core_say })
  if ok and vim.fn.executable(candidate) == 1 then
    maybe_fetch_lib(root, want)
    return candidate
  end
  if fallback then
    -- The install's error already ends a sentence; Lua 5.1's gsub matches an end-anchored pattern
    -- again on the empty end after a final period, so one that both takes one and adds one says two.
    local msg = (tostring(ierr):gsub("^jupynvim: ", ""):gsub("%s+$", ""))
    if msg:sub(-1) ~= "." then msg = msg .. "." end
    core_say(vim.log.levels.WARN, "jupynvim: " .. msg .. " Using " .. fallback .. " as it is.",
      { "jupynvim: install failed; old jupynvim-core in use", "jupynvim: install failed; old core" })
    return fallback
  end
  core_raise(tostring(ierr), { "jupynvim: jupynvim-core install failed; :JupynvimInstall",
    "jupynvim: install failed; :JupynvimInstall", "jupynvim: core install failed" })
end
M._locate_core = locate_core

-- Path to this plugin's repo root (.../jupynvim).
function M._plugin_root()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  -- Walk up looking for the plugin's own entry point rather than counting
  -- directories. This function moved one level deeper when the backend split
  -- out, and a fixed :h:h:h silently returned lua/ instead of the repo root,
  -- so locate_core could not find the binary any more.
  local dir = vim.fn.fnamemodify(src, ":h")
  for _ = 1, 8 do
    if vim.fn.filereadable(dir .. "/lua/jupynvim/init.lua") == 1 then return dir end
    local up = vim.fn.fnamemodify(dir, ":h")
    if up == dir then break end
    dir = up
  end
  return vim.fn.fnamemodify(src, ":h:h:h:h")
end

-- Forward declarations: these helpers are defined further down but referenced
-- by ensure_remote_binary (just below). Without forward-declaring, the refs
-- would resolve to nil globals and the upload would silently no-op.
local control_path, master_alive, ssh_base

-- ---------- processes that do not freeze the editor ----------
--
-- The checks that verify a remote backend run ssh, a build, shasum, curl
-- and ssh-keygen. Run through sys() (backend/async.lua), the same code serves
-- two callers: the synchronous client_for, which waits for each process, and
-- client_for_async, which runs it in a coroutine (M._async) where sys()
-- starts the process and yields until its exit resumes the coroutine, so the
-- editor never waits.
local Async = require("jupynvim.backend.async")
local sys, guarded = Async.system, Async.guarded
local in_async = Async.in_async
M._sys = sys   -- exposed for tests
M._async = Async.run

-- Map a Linux remote's `uname -m` to the musl target triple we cross-build. Covers
-- x86 (PSC, most cloud VMs) and arm64 (AWS Graviton, GCP Tau T2A, etc.).
local ARCH_TRIPLE = {
  x86_64 = "x86_64-unknown-linux-musl",
  amd64 = "x86_64-unknown-linux-musl",
  aarch64 = "aarch64-unknown-linux-musl",
  arm64 = "aarch64-unknown-linux-musl",
}

-- The build of your own a profile uploads by opt-in: the cross-compiled
-- linux binary on THIS machine for the remote's architecture (dev_core; built
-- by :JupynvimCrossBuild, cargo zigbuild, musl targets), or the file
-- `local_core` names.
local function locate_local_linux_core(profile, triple)
  if profile and profile.local_core then return vim.fn.expand(profile.local_core) end
  triple = triple or "x86_64-unknown-linux-musl"
  return M._plugin_root() .. "/core/target/" .. triple .. "/release/jupynvim-core"
end

-- Newest mtime across the backend sources. Lets a connect tell whether the
-- cross-built linux binary predates the code it is meant to be carrying.
local function core_source_mtime()
  local root = M._plugin_root() .. "/core"
  local files = vim.fn.glob(root .. "/src/**/*.rs", false, true)
  table.insert(files, root .. "/Cargo.toml")
  table.insert(files, root .. "/Cargo.lock")
  local newest = 0
  for _, f in ipairs(files) do
    local t = vim.fn.getftime(f)
    if t > newest then newest = t end
  end
  return newest
end

-- Version declared in core/Cargo.toml (the [package] one, which comes first).
local function core_manifest_version()
  return require("jupynvim.backend.install").source_version(M._plugin_root())
end

-- The release tag of a plugin version, whole (0.5.0-beta.1 is
-- v0.5.0-beta.1): the release cache's folder, the asset's URL and the
-- signature's namespace all hang on it.
local function release_tag(ver) return "v" .. ver end

-- Version baked into an already-built artifact. main.rs logs
-- "jupynvim-core starting (v<CARGO_PKG_VERSION>)", so the string is in there.
-- Only a regular file is read: a FIFO there would stop the read, with
-- Neovim on it.
local function artifact_version(bin)
  local st = vim.uv.fs_stat(bin)
  if not st or st.type ~= "file" then return nil end
  local f = io.open(bin, "rb")
  if not f then return nil end
  local blob = f:read("*a"); f:close()
  return blob and blob:match("jupynvim%-core starting %(v([0-9][%w%.%-%+]*)%)") or nil
end

-- Is the linux artifact we would upload older than the source it came from?
local function linux_core_stale(triple)
  local bin = M._plugin_root() .. "/core/target/" .. triple .. "/release/jupynvim-core"
  local bin_t = vim.fn.getftime(bin)
  if bin_t < 0 then return true, "missing" end
  if bin_t < core_source_mtime() then return true, "older than core/" end
  -- mtime alone lies. A build that ran but did not relink, a copy, an rsync, a
  -- touch: each leaves a NEWER file still carrying OLDER code, and then this
  -- reports "fresh" forever and the remote never gets an update. Found on
  -- 2026-08-28: the musl artifact was newer than Cargo.toml by mtime but held
  -- v0.4.3 against a v0.4.5 manifest, so PSC had been running v0.4.3 for
  -- weeks. The artifact records the version it was built from, so ask it.
  local want, got = core_manifest_version(), artifact_version(bin)
  if want and got and want ~= got then
    return true, ("built from v%s but the manifest says v%s"):format(got, want)
  end
  return false
end
M._core_source_mtime = core_source_mtime   -- exposed for tests
M._artifact_version = artifact_version
M._linux_core_stale = linux_core_stale     -- exposed for tests

-- The cross build of the linux backend. core/ is a workspace that also
-- holds the in-process library, so it names the backend's package: a build
-- of the whole workspace would compile the library for musl too, only for
-- cargo to drop a crate type that target cannot make.
function M._cross_build_cmd(triple)
  return { "cargo", "zigbuild", "--release", "--target", triple, "--package", "jupynvim-core",
           "--manifest-path", M._plugin_root() .. "/core/Cargo.toml" }
end

-- Cross-build the linux binary HERE if it has fallen behind the source. We
-- never build on the remote: a login node is not a build box, and PSC would
-- not thank us for it. Nothing used to keep this artifact in step, so it went
-- weeks stale while every connect compared it, found no change, and uploaded
-- nothing. Synchronous, because the upload right after depends on it. True
-- when there is a build to upload (a fresh one, or the older one a failed
-- build left). Each notice goes through notice(), so a connect never stops
-- at a hit-enter prompt; the build's error and the one-time setup go to the
-- log, and when no build is left the caller's notice says what to do. A
-- build that cannot even start (no cargo on PATH: vim.system raises for a
-- program that is not there) is a failed build like any other.
local function cross_build_if_stale(triple)
  local stale, why = linux_core_stale(triple)
  if not stale then return true end
  -- narrower forms name the triple's arch, then nothing (the line names all)
  notice(vim.log.levels.INFO, "jupynvim: linux binary " .. why .. ", cross-building " .. triple .. " ...",
    { "jupynvim: cross-building " .. triple .. " ...", "jupynvim: cross-building " .. triple:match("^[^-]+") .. " ...",
      "jupynvim: cross-building ..." })
  local cmd = M._cross_build_cmd(triple)
  local started, res = guarded(function() return sys(cmd, { text = true }) end)
  local bin = M._plugin_root() .. "/core/target/" .. triple .. "/release/jupynvim-core"
  if not started or res.code ~= 0 then
    local have = vim.fn.filereadable(bin) == 1
    local older = have and ", so the older build at " .. bin .. " goes up" or ""
    if not started then
      Log.warn(("cross build of %s could not start %s (%s)%s; one-time setup: install Rust (rustup), then "
        .. "brew install zig; cargo install cargo-zigbuild; rustup target add %s"):format(
        triple, tostring(cmd[1]), vim.trim(tostring(res)), older, triple))
    else
      Log.warn(("cross build of %s failed (exit %s)%s; one-time setup: brew install zig; "
        .. "cargo install cargo-zigbuild; rustup target add %s; its last output: %s"):format(
        triple, tostring(res.code), older, triple, vim.trim((res.stderr or ""):sub(-2000))))
    end
    if have then
      notice(vim.log.levels.WARN, "jupynvim: cross-build failed, the older build goes up; see the log",
        { "jupynvim: cross-build failed; see the log", "jupynvim: cross-build failed" })
    end
    return have
  end
  notice(vim.log.levels.INFO, "jupynvim: cross-build done, uploading to the remote",
    { "jupynvim: cross-build done; uploading", "jupynvim: cross-build done" })
  return true
end
M._cross_build_if_stale = cross_build_if_stale   -- exposed for tests

-- Persistent record of "alias A already carries binary sha S, on arch X".
-- Written only once the remote copy is confirmed to hold that sha, and dropped
-- when a spawn exits 127 (the binary is gone). This is what lets a reconnect
-- that changes nothing skip the deploy probes altogether: on a loaded cluster
-- login node a single ssh channel costs tens of seconds, so the cheapest round
-- trip is the one we never make. Stored next to the ControlMaster sockets.
local function deploy_record_file()
  return vim.fn.stdpath("cache") .. "/jupynvim/deployed.json"
end

-- Read only when it is a regular file, and written under a name of its own
-- and renamed in (install.lua _kept_read, _kept_write): a FIFO or a
-- directory at its path reads as no record, and the next write replaces it.
local function deploy_records()
  local raw = require("jupynvim.backend.install")._kept_read(deploy_record_file())
  if not raw then return {} end
  local ok, t = pcall(vim.json.decode, raw)
  return (ok and type(t) == "table") and t or {}
end

local function deploy_records_write(all)
  local Install = require("jupynvim.backend.install")
  assert(Install._make_dir(vim.fn.stdpath("cache") .. "/jupynvim"))
  local ok, why = Install._kept_write(deploy_record_file(), vim.json.encode(all))
  if not ok then Log.warn(("could not write %s: %s"):format(deploy_record_file(), tostring(why))) end
end

-- The record vouches for one file on one host. An alias pointed at a new
-- host, or a profile given a new core_path, is a different target, and the
-- record must not answer for it.
function M._deploy_record_get(alias, host, core_path)
  local r = deploy_records()[alias]
  if type(r) == "table" and r.arch and r.sha and r.host == host and r.core_path == core_path then
    return r
  end
  return nil
end

-- Where the signed release asset `asset` of `tag` is cached here.
local function release_dest(tag, asset)
  return vim.fn.stdpath("cache") .. "/jupynvim/release/" .. tag .. "/" .. asset
end
local function release_cached(dest) return require("jupynvim.backend.install").release_cached(dest) end

-- Whether the signed release a connect to `profile` uploads is cached here
-- already, so it needs no download (:checkhealth asks when there is no
-- curl): with a deploy record, whether the release for the arch it names
-- is; with none, true when the release for every arch is (whatever the
-- probe finds is there), false when none is, and nil when only some are.
function M._release_cached_for(alias, profile)
  local ver = core_manifest_version()
  if not ver then return false end
  local tag = release_tag(ver)
  local rec = M._deploy_record_get(alias, profile.host, profile.core_path or "~/.local/bin/jupynvim-core")
  if rec and ARCH_TRIPLE[rec.arch] then return release_cached(release_dest(tag, "jupynvim-core-" .. ARCH_TRIPLE[rec.arch])) end
  local some, all = false, true
  for _, t in pairs(ARCH_TRIPLE) do
    if release_cached(release_dest(tag, "jupynvim-core-" .. t)) then some = true else all = false end
  end
  if all then return true end
  if some then return nil end
  return false
end

-- `path` is what the probe found core_path to be there (jnv-path): a record
-- hit spawns it, so the backend that starts is the file the record vouches
-- for. A record kept before it named the path has none, and its spawn
-- resolves core_path there itself.
function M._deploy_record_set(alias, arch, sha, host, core_path, path)
  local all = deploy_records()
  all[alias] = { arch = arch, sha = sha, host = host, core_path = core_path, path = path }
  deploy_records_write(all)
end

function M._deploy_record_clear(alias)
  local all = deploy_records()
  if all[alias] == nil then return end
  all[alias] = nil
  deploy_records_write(all)
end

-- The two commands a deploy runs on the remote, each as
--   /bin/sh -c '<script>' <name> '<arg>' ...
-- so that whatever the login shell is (bash, zsh, csh, tcsh, fish), it only
-- reads single-quoted words, and the script itself is POSIX sh. Each word
-- is quoted by M._sh_quote, never by vim.fn.shellescape(), so this
-- Neovim's own 'shell' changes none of them. Every line ends with ; or
-- then, so joining the lines into one is safe. Every argument is used only
-- when a check here passes it: no quote, backslash, backtick, ! or newline
-- can reach the remote shell. And no script here has a ! unless a blank
-- follows it (DEPLOY_SH's [ ! -d), because csh and tcsh read ! as history
-- even inside single quotes, so under such a login shell any other ! would
-- change or refuse the whole command.
--
-- core_path is expanded once, by the remote's /bin/sh in the probe
-- (RESOLVE_SH, from _core_path_arg's word), and the path it finds is what
-- the upload writes and the spawn runs (_build_ssh_cmd), single-quoted, so
-- a login shell never reads a variable of it, and a slurm step on a compute
-- node whose environment differs still runs the file the probe found.
--
-- RESOLVE_SH sets c from $1: ~ is $HOME, ~/rest is $HOME/rest, ~user/rest
-- is that user's home and rest, and anything else is expanded as it is,
-- each by eval of an assignment in double quotes. That eval only expands
-- parameters: _core_path_arg lets no quote, backslash, backtick,
-- parenthesis, ; & | < > or newline through, and every $ it lets through
-- names a variable. A parameter that fails (${NAME:?word} with NAME unset)
-- stops sh there, so nothing after it runs.
--
-- No sh tilde-expands a value or the inside of those double quotes, so a ~
-- that an expansion left at the start of c (${SCRATCH:-~}/bin with SCRATCH
-- unset, or a variable whose value starts with ~) is resolved the same way
-- by a second step: ~ and ~/rest from $HOME, and ~name or ~name/rest only
-- after each character of name has passed the check (a letter, digit, dot,
-- underscore, tilde or hyphen), one character at a time so that the script
-- has no !, and then by eval of h=~name. That check costs most shells time
-- that grows with the square of the name's length, so a name of more than
-- 256 characters is refused before it (no system has a user name that
-- long). Anything else, a name with another
-- character or one the remote has no user for (h still starts with ~),
-- makes sh exit 3 before any jnv-path line, so no path that starts with ~
-- is ever used. The first step's ~user/rest stays: its name, which
-- _core_path_arg checked, may have bytes 0x80 to 0xFF, a name the second
-- step's check refuses.
local RESOLVE_SH = [==[p=$1; case $p in "~") c=$HOME ;; "~/"*) eval "c=\"\$HOME/${p#??}\"" ;; "~"*/*) u=${p%%/*}; eval "c=$u/\"${p#*/}\"" ;; *) eval "c=\"$p\"" ;; esac; case $c in "~") c=$HOME ;; "~/"*) c="$HOME/${c#??}" ;; "~"*) u=${c%%/*}; v=${u#?}; [ ${#v} -le 256 ] || exit 3; while [ -n "$v" ]; do r=${v#?}; case ${v%"$r"} in [A-Za-z0-9._~-]) ;; *) exit 3 ;; esac; v=$r; done; eval "h=$u"; case $h in "~"*) exit 3 ;; esac; case $c in */*) c="$h/${c#*/}" ;; *) c=$h ;; esac ;; esac;]==]

-- The probe: the remote's OS and arch on one line, then jnv-keep when the
-- binary at the path core_path resolves to is a file that can run in a
-- directory this user cannot write (a shared install: nothing can be
-- uploaded there, and the connect goes on with it), then that path
-- (jnv-path), then the marker of the binary at that path (jnv-sha, its
-- sha256), read only while that binary is there, a file it can run, so a
-- binary removed on its own, or a directory at core_path, is uploaded to
-- again rather than trusted on its marker. Read by tag. Nothing here
-- remembers a directory that cannot be written: each probe looks again.
local PROBE_SH = "uname -sm; " .. RESOLVE_SH .. [==[ if test -f "$c" && test -x "$c"; then d=.; case $c in */*) d=${c%/*}; d=${d:-/} ;; esac; test -w "$d" || printf "jnv-keep\n"; fi; printf "jnv-path %s\n" "$c"; if test -f "$c" && test -x "$c"; then printf "jnv-sha %s\n" "$(cat "$c.sha256" 2>/dev/null)"; fi; exit 0]==]

-- The upload, in the same channel as the bytes it receives on stdin. It
-- replaces the binary only once the bytes are right: their sha256 must be
-- the one of the file this machine checked (a cut connection fails here),
-- and for a signed release ssh-keygen there must verify its signature,
-- wherever the fixed self-test signature shows that ssh-keygen can (OpenSSH
-- 8.1 or newer); with an older one, or none, the sha256 alone stands, bound
-- to the signature checked here, and the answer says so. The verify is
-- good only when ssh-keygen exits 0 and its stdout starts with the Good
-- line for this namespace (the rule of the check here); its stderr is kept
-- apart, since OpenSSH 8.1 to 8.6 print a warning there for a key line
-- with an option (a retired key's valid-before) and still verify. When it
-- refuses, the reason is the last line of its stderr, else of its stdout
-- (where it says "Could not verify signature." for a key the lines do not
-- list), else its exit code, so the answer always says why. Then a rename
-- into place, the marker (readable by all, as the binary is: another
-- account's probe reads it), and one answer line: "jnv-deploy ok <how>",
-- "jnv-deploy fail <why>", or "jnv-deploy keep <why>" when the bytes could
-- not be written beside a binary that can run, so the remote just goes on
-- with that one (a backend installed where this user cannot write). A
-- directory at core_path is refused before anything is written (mv would
-- move the binary into it, and the backend could never start). What a
-- killed upload left beside core_path goes once it is a day old (SIGKILL,
-- a reboot or a command left blocked on its stderr leaves one; a live
-- upload is younger and its file changes). Arguments: the path the probe
-- found core_path to be there (never empty: _remote_literal_ok), the
-- sha256, signed or unsigned, the namespace, the signature's body, the
-- self-test's body and key line, then the release key lines.
local DEPLOY_SH = ([==[
c=$1; want=$2; mode=$3; ns=$4; body=$5; tbody=$6; tline=$7; shift 7;
case $c in */*) d=${c%/*}; d=${d:-/} ;; *) d=. ;; esac;
t=$c.up.$$;
fail() { rm -f "$t" "$t.sig" "$t.as" "$t.err" "$t.tm" "$t.ts" "$t.ta"; echo "jnv-deploy fail $1"; exit 1; };
[ ! -d "$c" ] || fail "core_path is a directory there";
mkdir -p "$d" || fail "could not make $d";
for o in "$c".up.*; do [ -z "$(find "$o" -prune -mtime +0 2>/dev/null)" ] || rm -f "$o"; done;
umask 077;
cat > "$t" || { if test -f "$c" && test -x "$c"; then rm -f "$t"; echo "jnv-deploy keep could not write $t"; exit 1; fi; fail "could not write $t"; };
got=$(sha256sum "$t" 2>/dev/null || shasum -a 256 "$t" 2>/dev/null);
got=${got%% *};
[ -n "$got" ] || fail "neither sha256sum nor shasum is here";
[ "$got" = "$want" ] || fail "the upload arrived damaged (sha256 $got)";
how=unsigned;
if [ "$mode" = signed ]; then
how="checksum (ssh-keygen here cannot check signatures)";
printf "%s\n" "-----BEGIN SSH SIGNATURE-----" "$tbody" "-----END SSH SIGNATURE-----" > "$t.ts";
printf "%s\n" "$tline" > "$t.ta";
printf "%s\n" "jupynvim signature self-test" > "$t.tm";
if ssh-keygen -Y verify -f "$t.ta" -I jupynvim-selftest -n jupynvim-selftest -s "$t.ts" < "$t.tm" > /dev/null 2>&1; then
printf "%s\n" "-----BEGIN SSH SIGNATURE-----" "$body" "-----END SSH SIGNATURE-----" > "$t.sig";
printf "%s\n" "$@" > "$t.as";
out=$(ssh-keygen -Y verify -f "$t.as" -I jupynvim-release -n "$ns" -s "$t.sig" < "$t" 2> "$t.err") || { e=$?; r=$(tail -n 1 "$t.err"); [ -n "$r" ] || r=$(printf "%s\n" "$out" | tail -n 1); [ -n "$r" ] || r="ssh-keygen exited $e"; fail "signature: $r"; };
case $out in "Good \"$ns\" signature for jupynvim-release with "*) how=signature ;; *) fail "signature: ssh-keygen gave no Good line" ;; esac;
fi;
fi;
chmod 755 "$t" || fail "could not chmod $t";
mv -f "$t" "$c" || fail "could not replace $c";
printf "%s" "$want" > "$c.sha256";
chmod 644 "$c.sha256" 2>/dev/null;
rm -f "$t.sig" "$t.as" "$t.err" "$t.tm" "$t.ts" "$t.ta";
echo "jnv-deploy ok $how"
]==]):gsub("\n", " ")

local UNSAFE_CORE_PATH = "core_path has a character the remote shell cannot take"
local UNSAFE_CORE_DOLLAR = "core_path has a $ that names no variable"
local UNSAFE_CORE_HOME = "core_path names a home directory, not a file"
local UNSAFE_RESOLVED = "core_path resolves to a path the remote shell cannot take"

-- `s` as one word of a POSIX shell, in single quotes, with each ' and each \
-- in it outside them behind a backslash ('\'' and '\\'). Every word that goes
-- to a remote shell is quoted so, never by vim.fn.shellescape(), which
-- follows this Neovim's own 'shell' (for fish it doubles every backslash,
-- for csh and tcsh it escapes ! and a newline) while the remote's login
-- shell is another. A \ is put outside the quotes too because fish reads
-- both ' and \ as escapes inside single quotes; every other shell reads the
-- same word.
function M._sh_quote(s)
  return "'" .. (s:gsub("['\\]", "'\\%0'")) .. "'"
end

-- Whether `s` may go to the remote as one single-quoted word: letters,
-- digits, space and + / = @ . _ : , " ~ $ - only, at most 4096 bytes.
function M._remote_arg_ok(s)
  return type(s) == "string" and #s <= 4096 and s:find('^[A-Za-z0-9 %+/=@%._:,"~%$%-]+$') ~= nil
end

-- Whether `path`, a path the probe found core_path to be there, may go to
-- the remote as one single-quoted word for the upload and the spawn: not
-- empty, at most 4096 bytes, and none of ' \ ! " ` or a control byte (csh
-- reads ! as history even in single quotes).
function M._remote_literal_ok(path)
  return type(path) == "string" and #path > 0 and #path <= 4096 and not path:find("['\\!\"`%z\1-\31]")
end

-- The parameter operators of POSIX sh that a ${NAME<op>word} may use.
local PARAM_OPS2 = { [":-"] = true, [":="] = true, [":?"] = true, [":+"] = true, ["##"] = true, ["%%"] = true }
local PARAM_OPS1 = { ["-"] = true, ["="] = true, ["?"] = true, ["+"] = true, ["#"] = true, ["%"] = true }

-- core_path as the remote's /bin/sh is given it to expand (RESOLVE_SH's
-- $1): one single-quoted word, or nil and why. Only letters, digits,
-- space, + / = @ . _ : , ~ $ { } # % ^ * ? [ ] - and bytes 0x80 to 0xFF
-- pass, at most 4096 bytes, a leading ~ only as ~, ~/... or ~user/...
-- (user of letters, digits, . _ - and bytes 0x80 to 0xFF); else
-- UNSAFE_CORE_PATH, but UNSAFE_CORE_HOME for a ~user with no slash, which
-- names a home directory, never the backend's file. Every $ must name a
-- variable: $NAME (NAME is
-- [A-Za-z_][A-Za-z0-9_]*, not _ alone, which is the last argument in bash
-- and sh), ${NAME}, ${#NAME}, or ${NAME<op>word} with a POSIX operator and
-- a word of the same bytes, its own parameters nested and its braces
-- balanced; any other ($1, $$, $_, ${1}, ${#}, ${x*}, a lone or trailing $,
-- an unclosed ${) is UNSAFE_CORE_DOLLAR. Each plain $NAME goes as ${NAME},
-- so no sh reads what follows into the name (bash 3.2 does with a
-- non-ASCII letter in a UTF-8 locale).
function M._core_path_arg(p)
  if type(p) == "string" and p:find("^~[A-Za-z0-9%._%-\128-\255]+$") then return nil, UNSAFE_CORE_HOME end
  if type(p) ~= "string" or #p > 4096
    or not p:find("^[A-Za-z0-9 %+/=@%._:,~%$%-{}#%%%^%*%?%[%]\128-\255]+$")
    or (p:sub(1, 1) == "~" and p ~= "~" and not p:find("^~[A-Za-z0-9%._%-\128-\255]*/")) then
    return nil, UNSAFE_CORE_PATH
  end
  -- one pass: `open` holds, for each ${NAME<op> not yet closed, the depth
  -- of plain braces inside its word
  local out, open, i, n = {}, {}, 1, #p
  while i <= n do
    local b = p:sub(i, i)
    if b == "$" then
      local name = p:match("^[A-Za-z_][A-Za-z0-9_]*", i + 1)
      if name then
        if name == "_" then return nil, UNSAFE_CORE_DOLLAR end
        out[#out + 1] = "${" .. name .. "}"
        i = i + 1 + #name
      elseif p:sub(i + 1, i + 1) == "{" then
        local j = i + 2
        local len = p:sub(j, j) == "#" and "#" or ""
        j = j + #len
        name = p:match("^[A-Za-z_][A-Za-z0-9_]*", j)
        if not name or name == "_" then return nil, UNSAFE_CORE_DOLLAR end
        j = j + #name
        if p:sub(j, j) == "}" then
          out[#out + 1] = "${" .. len .. name .. "}"
          i = j + 1
        else
          local op = (PARAM_OPS2[p:sub(j, j + 1)] and p:sub(j, j + 1)) or (PARAM_OPS1[p:sub(j, j)] and p:sub(j, j))
          if len ~= "" or not op then return nil, UNSAFE_CORE_DOLLAR end
          out[#out + 1] = "${" .. name .. op
          open[#open + 1] = 0
          i = j + #op
        end
      else
        return nil, UNSAFE_CORE_DOLLAR
      end
    elseif #open > 0 and (b == "{" or b == "}") then
      local d = open[#open]
      if b == "{" then open[#open] = d + 1
      elseif d > 0 then open[#open] = d - 1
      else open[#open] = nil end
      out[#out + 1] = b
      i = i + 1
    else
      local j = p:find("[%${}]", i + 1) or (n + 1)
      out[#out + 1] = p:sub(i, j - 1)
      i = j
    end
  end
  if #open > 0 then return nil, UNSAFE_CORE_DOLLAR end
  return M._sh_quote(table.concat(out))
end

-- The probe's command line for core_path, or nil and why.
function M._probe_cmd(core_path)
  local arg, why = M._core_path_arg(core_path)
  if not arg then return nil, why end
  return "/bin/sh -c " .. M._sh_quote(PROBE_SH) .. " jnv-probe " .. arg
end

-- The upload's command line, or nil and why. `path` is what the probe found
-- core_path to be there; `art` is what local_artifact below resolved:
-- { sha, source = "release" | "local" | "cross", tag, sig }. A release goes
-- up signed, with its signature and the plugin's release keys; a build of
-- your own unsigned, checked there by its sha256 only.
function M._deploy_cmd(path, art, plugin_dir)
  if not M._remote_literal_ok(path) then return nil, UNSAFE_RESOLVED end
  local Install = require("jupynvim.backend.install")
  local T = Install.SIG_SELFTEST
  local signed = art.source == "release"
  local ns, body, keys = "-", "-", {}
  if signed then
    local why
    body, why = Install.sig_body(art.sig)
    if not body then return nil, "the signature: " .. tostring(why) end
    local a, awhy = Install.allowed_signers(plugin_dir)
    if not a then return nil, awhy end
    ns, keys = Install.sig_namespace(art.tag), a.lines
  end
  local args = { art.sha, signed and "signed" or "unsigned", ns, body, T.body, T.allowed }
  vim.list_extend(args, keys)
  for i, a in ipairs(args) do
    if not M._remote_arg_ok(a) then
      return nil, ("argument %d has a character the remote shell cannot take"):format(i + 1)
    end
  end
  local words = { "/bin/sh -c", M._sh_quote(DEPLOY_SH), "jnv-deploy", M._sh_quote(path) }
  for _, a in ipairs(args) do words[#words + 1] = M._sh_quote(a) end
  return table.concat(words, " ")
end

-- The spawn's word for core_path when no probe of this Neovim has resolved
-- it (auto_install = false, a deploy that stopped before its probe, no
-- master yet, a record kept before it named the path): the remote's
-- /bin/sh resolves it as the probe would, then runs it. Nil for a
-- core_path _core_path_arg refuses.
local function inline_core_word(core_path)
  local arg = M._core_path_arg(core_path)
  return arg and ("/bin/sh -c " .. M._sh_quote(RESOLVE_SH .. ' exec "$c"') .. " jnv-core " .. arg) or nil
end

-- What the probe of this Neovim found each alias's core_path to be there:
-- { host, core_path, path }, the path the spawn then runs. Set after the
-- probe and on a record hit (the record's path), cleared at the start of
-- each deploy check and by M.disconnect.
M._core_resolved = M._core_resolved or {}

-- What a remote is given: your own build when the profile opts in to one
-- (local_core = <path>, or dev_core = true for the cross build of this
-- checkout), else the signed release of the plugin's version.
local function deploy_source(profile)
  if profile.local_core then return "local" end
  if profile.dev_core == true then return "cross" end
  return "release"
end

-- Release downloads that failed in this Neovim, by URL: { reason, at },
-- curl's reason and the time of the failure (vim.uv.now()). A release host
-- that silently drops packets while ssh to the remote still works costs
-- curl's whole retry time (about 46 s) on the UI thread, so a connect that
-- was not asked for (an open, a search, the explorer's first use) within
-- RELEASE_RETRY_MS of the failure does not pay it again; one after that
-- tries again, and so does :JupynvimConnect at once. A success forgets the
-- failure; a failure again starts its time anew.
M._release_dl_failed = M._release_dl_failed or {}
M.RELEASE_RETRY_MS = 60000
-- The download each alias's last deploy found failed (alias to URL): set
-- when its own download fails and when it skips one that failed (before
-- the probe or after), cleared when the host answered it. A backend's exit
-- reads it (spawn_client's gone()).
M._dl_failed_for = M._dl_failed_for or {}
-- The start :JupynvimConnect leads to, while the command runs it and at no
-- other time: nil, or { alias, started } (connect_start). A start for that
-- alias made meanwhile is the command's own, so its deploy was asked for
-- (client_for), and `started` says one was made. Nothing is kept between
-- the command and a later deploy, so nothing else can take it or lose it.
M._connecting = nil
-- Installs already said to keep their backend in this Neovim (a backend
-- that can run where this user cannot write), by alias, host and
-- core_path: later connects log it and say nothing.
M._deploy_kept_told = M._deploy_kept_told or {}

-- Whether a refusal of fetch_signed or verify_sig is the same for any arch,
-- so a probe of the remote's arch could change nothing: the base, nothing
-- to check signatures with here, no curl here, this machine's disk (a
-- download that could not be stored, temp files the self-test could not
-- write), a download that failed, and one the user stopped. A release that
-- publishes no asset, or a bad or missing signature, is about one asset,
-- and another arch has its own.
local function same_for_any_arch(kind, reason)
  return kind == "base" or kind == "unchecked" or kind == "local" or kind == "nocurl" or kind == "interrupted"
    or (kind == "network" and not tostring(reason):find("^signature: "))
end

-- What a deploy keeps of a remote command's stdout. Its answers are a few
-- lines.
local DEPLOY_OUT_MAX = 65536
-- What it keeps of the command's stderr: the end, for the log. Text a remote
-- chooses goes through vim.trim and Lua's patterns on the UI thread, where
-- no key is read and some shapes cost the square of their length, so nothing
-- longer than this reaches them.
local DEPLOY_ERR_KEPT = 1024
-- How much stderr a deploy reads before it stops the command. stderr
-- decides nothing, so a remote that is only noisy (set -x in a long rc
-- file) goes on past what is kept; an end to it is still needed, since
-- nothing else ends a command that prints there without end.
local DEPLOY_ERR_MAX = 16 * 1048576

-- What the probe's first line says, `uname -sm`: the remote's OS and arch,
-- or nil when it is anything else (a probe that failed, or a remote that
-- answered something no uname prints). Only short words pass, so nothing
-- longer reaches a notice or the deploy record.
local function probe_platform(line)
  local sys, arch = (line or ""):match("^([%w_%./%-]+)%s+([%w_%.%-]+)%s*$")
  if sys and #sys <= 32 and #arch <= 32 then return sys, arch end
end

-- A deploy's ssh command, run to its end: vim.system(argv):wait(), except
-- that no remote can grow this Neovim or hold its UI thread by what it
-- prints. The first DEPLOY_OUT_MAX bytes of stdout and the last
-- DEPLOY_ERR_KEPT of stderr are kept; past that on stdout, or past
-- DEPLOY_ERR_MAX on stderr, ssh is killed and this returns at once with
-- `over` set to that limit, and a Ctrl-C does the same with `interrupted`
-- set. Neither waits for the pipes to close, which can take as long as the
-- connection: with a ControlMaster the master holds them, not ssh. Returns
-- { stdout, stderr, code, over, interrupted }, with no code when ssh was
-- killed here.
local function run_bounded(argv)
  local res, over
  local out, out_size, err, err_size = {}, 0, "", 0
  -- inside a coroutine of M._async: the process, and the resume of the
  -- coroutine that an output past its cap calls at once
  local proc, cut
  local function past_cap()
    if proc and cut then
      pcall(proc.kill, proc, 9)
      cut({ cut = true })
    end
  end
  local function on_out(_, data)
    if not data then return end
    if out_size < DEPLOY_OUT_MAX then out[#out + 1] = data:sub(1, DEPLOY_OUT_MAX - out_size) end
    out_size = out_size + #data
    if out_size > DEPLOY_OUT_MAX then
      over = DEPLOY_OUT_MAX
      past_cap()
    end
  end
  local function on_err(_, data)
    if not data then return end
    err = (err .. data):sub(-DEPLOY_ERR_KEPT)
    err_size = err_size + #data
    if err_size > DEPLOY_ERR_MAX then
      over = DEPLOY_ERR_MAX
      past_cap()
    end
  end
  local done = true
  if in_async() then
    -- no wait: the coroutine is resumed by ssh's exit, or at once by an
    -- output past its cap (ssh killed, its pipes not waited for)
    local r = sys(argv, { stdout = on_out, stderr = on_err }, nil, {
      started = function(p, resume)
        proc, cut = p, resume
        if over then past_cap() end
      end,
    })
    if not r.cut then res = r end
  else
    local p = vim.system(argv, { stdout = on_out, stderr = on_err }, function(r) res = r end)
    done = vim.wait(2147483647, function() return res ~= nil or over end, nil, true)
    if not res then pcall(p.kill, p, 9) end
  end
  local function text(s) return (s:gsub("\r\n", "\n")) end
  return { stdout = text(res and res.stdout or table.concat(out)),
    stderr = text(res and res.stderr or err):sub(-DEPLOY_ERR_KEPT), code = res and res.code,
    over = over, interrupted = not done }
end
M._run_bounded = run_bounded   -- exposed for tests

-- Ensure the remote alias has the current backend binary at profile.core_path,
-- uploading it over the SSH ControlMaster if the remote copy is missing or
-- stale (sha256 mismatch). By default that is the signed release binary of
-- the plugin's version for the remote's arch, downloaded once per tag into
-- stdpath("cache")/jupynvim/release/<tag>/, checked here when downloaded
-- and again right before every upload, and checked by the remote before it
-- replaces the old one (DEPLOY_SH). A build of your own goes up only when
-- the profile opts in, and with auto_install = false nothing else does. A
-- release or a cross build is a Linux binary, so only a Linux remote gets
-- one; any other keeps what it has unless the profile names a file for it
-- (local_core). PSC blocks scp/sftp, so the bytes stream as ssh's stdin.
-- Synchronous (must finish before the backend spawns). Best-effort: on any
-- problem we warn and let the spawn use whatever's already on the remote.
-- `asked` is true for the deploy of the start :JupynvimConnect leads to
-- (client_for): it tries a release download that failed less than
-- RELEASE_RETRY_MS ago at once.
local function ensure_remote_binary(alias, profile, asked)
  M._deploy_said[alias] = nil
  M._core_resolved[alias] = nil
  if profile.transport_cmd then return end  -- custom transport: user owns deployment
  local cp = control_path(alias)
  if not cp or not master_alive(alias, profile) then return end
  local Install = require("jupynvim.backend.install")
  -- Same default as ad-hoc connects: a fixed home path, NOT a bare name
  -- (non-interactive ssh exec doesn't source .profile, so ~/.local/bin is
  -- not on PATH and a bare name fails with exit 127).
  local core_path = profile.core_path or "~/.local/bin/jupynvim-core"
  local root = M._plugin_root()
  local source = deploy_source(profile)
  local ver = core_manifest_version()
  local L = vim.log.levels

  -- every notice here goes through notice() (one line, never a hit-enter
  -- prompt, the whole story in the log)
  local function prefix(s) return ("jupynvim: %s: %s"):format(alias, s) end
  -- notice(), and a WARN or ERROR is kept for this alias: a backend that
  -- then cannot start there (spawn_client's on_exit) shows it again, or
  -- `gone`, the line to show then in place of the generic one. `forms` are
  -- narrower forms of the short, the cause in each. The notice and the
  -- line for that exit (not_started) show the first of them that fits:
  -- the short, `forms`, then the short with no alias (M._notice_forms), so
  -- a 50 column message line gets a whole form, never a cut one.
  local function say(level, line, short, full, gone, forms)
    local all = M._notice_forms(alias, short, forms)
    if level >= L.WARN then
      M._deploy_said[alias] = { level = level, line = line, short = short, gone = gone, forms = all }
    end
    return notice(level, line, all, full)
  end

  -- One ssh channel over the ControlMaster. Returns (stdout, exit_code, the
  -- end of the last line of its stderr, whether a Ctrl-C ended it): no
  -- stdout from one that printed too much, or that a Ctrl-C ended.
  local function ssh(cmd)
    local c = ssh_base(cp, profile.host)
    table.insert(c, cmd)
    local res = run_bounded(c)
    local said = vim.trim(res.stderr):sub(-200):match("[^\n]*$")
    if res.over or res.interrupted then return "", res.code or -1, said, res.interrupted end
    return res.stdout, res.code or -1, said
  end

  -- What a notice of a deploy stopped short says of its retry (defined
  -- below, once the release's URL and cache are at hand).
  local retry_words
  -- The notice for a release that cannot go up, by the kind fetch_signed
  -- or verify_sig gave, with the reason in full in the log. `arch` is nil
  -- when the refusal comes before the probe; `earlier` is true for a
  -- download that failed less than RELEASE_RETRY_MS ago and is not tried
  -- again by this deploy, which was not asked for.
  local function release_refused(kind, reason, arch, earlier)
    reason = tostring(reason)
    local full = ("remote %s: the signed v%s backend%s was not uploaded: %s"):format(
      alias, tostring(ver), arch and (" for " .. arch) or "", reason)
    if kind == "absent" then
      say(L.WARN, prefix(("no signed v%s backend for %s; dev_core uploads yours"):format(tostring(ver), tostring(arch))),
        prefix("no signed backend"),
        full .. ("; set dev_core = true in remote.%s to upload a build of your own"):format(alias))
    elseif kind == "unchecked" and reason:find("ssh-keygen was interrupted", 1, true) then
      say(L.WARN, prefix("signature check interrupted; " .. retry_words()), prefix("check interrupted"), full)
    elseif kind == "unchecked" then
      -- by sig_ready's reasons; the key file's: none, or no key line in it,
      -- is no release key, one it cannot read or use is unusable
      local what
      if reason:find("keys/allowed_signers", 1, true) then
        what = (reason:find("lists no release key", 1, true) or reason:find("has no keys/allowed_signers", 1, true))
          and "no release key" or "release key file unusable"
      else
        what = reason:find("ssh-keygen not found", 1, true) and "ssh-keygen missing"
          or reason:find("cannot check signatures", 1, true) and "ssh-keygen too old"
          or reason:find("gave no answer", 1, true) and "ssh-keygen gave no answer"
          or "ssh-keygen failed"
      end
      -- a build of your own goes up without a check here
      say(L.ERROR, prefix("backend not checked: " .. what), prefix("backend not checked"),
        full .. ("; set dev_core = true or local_core = <path> in remote.%s to upload a build of your own"):format(alias))
    elseif kind == "nocurl" then
      say(L.WARN, prefix("curl not found; install it or set dev_core"), prefix("curl not found"),
        full .. ("; install curl, or set dev_core = true or local_core = <path> in remote.%s to upload a build of"
          .. " your own"):format(alias))
    elseif kind == "interrupted" then
      say(L.WARN, prefix("download interrupted; " .. retry_words()), prefix("download interrupted"), full)
    elseif kind == "base" then
      say(L.ERROR, ("jupynvim: %s (it is %s); nothing was downloaded"):format(reason,
        tostring(os.getenv("JUPYNVIM_RELEASE_BASE"))), "jupynvim: bad JUPYNVIM_RELEASE_BASE", full)
    elseif kind == "local" then
      -- this machine's disk, not the network or ssh-keygen: the log says
      -- which dir
      if reason:find("^the signature self%-test could not write") then
        say(L.WARN, prefix("backend not checked: could not write temp files"), prefix("backend not checked"), full)
      else
        say(L.WARN, prefix("could not store the backend download; see the log"), prefix("backend not stored"), full)
      end
    elseif kind == "network" and not reason:find("^signature: ") then
      -- a download that failed names the opt-ins, one not tried again the
      -- way to try it at once
      say(L.WARN, prefix(earlier and "backend download failed; :JupynvimConnect retries"
          or "backend download failed; set dev_core or local_core"),
        prefix("backend download failed"),
        full .. ("; set dev_core = true or local_core = <path> in remote.%s to upload a build of your own;"
          .. " a connect %d s after the failure tries it again, :JupynvimConnect at once"):format(alias,
          M.RELEASE_RETRY_MS / 1000))
    else
      local what = kind == "missing" and "no signature"
        or kind == "network" and "signature not downloaded"
        or "bad signature"
      say(L.ERROR, prefix(("v%s backend refused: %s"):format(tostring(ver), what)),
        prefix("backend refused"), full)
    end
  end
  -- A backend kept where this user cannot write: the WARN the first time
  -- in this Neovim for this alias, host and core_path that it reaches the
  -- user (a :silent hides it, and it is said again later), and after that
  -- the log alone. Either way it is kept for this alias, so a backend there
  -- that then cannot start shows it again.
  local function kept(full)
    local line, short = prefix("could not write to core_path; it keeps its backend"), prefix("core_path not writable")
    local key = alias .. "\0" .. tostring(profile.host) .. "\0" .. core_path
    if M._deploy_kept_told[key] then
      Log.warn(full .. " (said earlier in this Neovim)")
      M._deploy_said[alias] = { level = L.WARN, line = line, short = short, forms = M._notice_forms(alias, short) }
      return
    end
    if say(L.WARN, line, short, full) then M._deploy_kept_told[key] = true end
  end
  local function version_unknown()
    say(L.WARN, prefix("no signed backend: the plugin's version is unknown"), prefix("no signed backend"),
      ("remote %s: %s/core/Cargo.toml names no version, so no release can be chosen"):format(alias, root))
  end
  -- sha256_of gave nothing: the file went (another Neovim replacing a
  -- cached release at that moment), it cannot be read, or no tool here
  -- could hash it.
  local function not_hashed(bin)
    if not vim.uv.fs_stat(bin) then
      say(L.WARN, prefix("the backend file went; " .. retry_words()), prefix("backend file gone"),
        ("remote %s: %s was gone when it came to be hashed, so nothing was uploaded"):format(alias, bin))
      return
    end
    if not vim.uv.fs_access(bin, "R") then
      say(L.WARN, prefix("cannot read the cached backend; backend not uploaded"), prefix("backend unreadable"),
        ("remote %s: %s cannot be read here, so nothing was uploaded"):format(alias, bin))
      return
    end
    say(L.WARN, prefix("no shasum or sha256sum here; backend not uploaded"), prefix("backend not hashed"),
      ("remote %s: neither shasum nor sha256sum could hash %s"):format(alias, bin))
  end
  local cached = release_cached

  local function release_url(tag, asset) return Install._release_base() .. "/" .. tag .. "/" .. asset end
  local function failed_earlier(why) return why .. "; it failed earlier in this Neovim" end
  -- A deploy stopped short before it has its file (a Ctrl-C at the probe,
  -- the download or the signature check, a cached file that went) leaves a
  -- remembered failure as it was, so its notice names a retry that is true:
  -- the next connect, unless a connect that was not asked for would skip
  -- the download until RELEASE_RETRY_MS after a failure is over (a release
  -- to upload, a failed download of it for some arch that recent, nothing
  -- cached for that arch). Then only :JupynvimConnect tries it.
  retry_words = function()
    if source == "release" and ver then
      local tag = release_tag(ver)
      for _, triple in pairs(ARCH_TRIPLE) do
        local asset = "jupynvim-core-" .. triple
        local failed = M._release_dl_failed[release_url(tag, asset)]
        if failed and vim.uv.now() - (tonumber(failed.at) or 0) < M.RELEASE_RETRY_MS
            and not cached(release_dest(tag, asset)) then
          return ":JupynvimConnect retries"
        end
      end
    end
    return "the next connect retries"
  end
  -- The failure kept for a download this deploy does not try again: one
  -- for `dest` that failed less than RELEASE_RETRY_MS ago, with nothing
  -- cached for it, in a deploy that was not asked for. Else nil.
  local function skipped(url, dest)
    local failed = M._release_dl_failed[url]
    if not failed or asked or (dest and cached(dest)) then return nil end
    if vim.uv.now() - (tonumber(failed.at) or 0) >= M.RELEASE_RETRY_MS then return nil end
    -- skipped by this alias's deploy, here or before the probe: the
    -- failure is this alias's too (spawn_client's gone())
    M._dl_failed_for[alias] = url
    return failed
  end

  -- fetch_signed, unless that download failed less than RELEASE_RETRY_MS
  -- ago in a deploy that was not asked for (skipped): then that failure
  -- again, with no network, and true as a fourth value. The download
  -- (about 5 MB, up to curl's retries on a slow link) blocks the UI, so it
  -- says so when it starts, and only then: nothing is said for a release
  -- already cached, or one refused before it is downloaded.
  local function fetch(tag, asset, dest)
    local url = release_url(tag, asset)
    local failed = skipped(url, dest)
    if failed then
      return false, failed_earlier(tostring(failed[1])), "network", true
    end
    local tried
    local ok, reason, kind = Install.fetch_signed(tag, asset, dest, root, function()
      tried = true
      say(L.INFO, ("jupynvim: downloading the signed v%s backend for %s ..."):format(tostring(ver), alias),
        "jupynvim: downloading backend ...", ("remote %s: downloading %s"):format(alias, url))
    end)
    if not ok and kind == "network" and not tostring(reason):find("^signature: ") then
      M._release_dl_failed[url] = { tostring(reason), at = vim.uv.now() }
      M._dl_failed_for[alias] = url
    elseif ok or (tried and kind ~= "interrupted" and kind ~= "nocurl") then
      -- the host answered (a release it does not publish, a signature that
      -- does not verify, a .sig it could not give, included); a Ctrl-C, or
      -- a curl that could not start, says nothing of it
      M._release_dl_failed[url] = nil
      M._dl_failed_for[alias] = nil
    end
    return ok, reason, kind
  end

  -- The file to upload for a triple: art = { bin, sha, source, tag, sig,
  -- asset }, or nil after its notice and whether that failure is the same
  -- for any arch. local_core's file is the same for every arch, so it is
  -- resolved once.
  local any_arch
  local function local_artifact(triple, arch)
    if any_arch then return any_arch end
    local art
    if source == "cross" then
      cross_build_if_stale(triple)
      local bin = locate_local_linux_core(profile, triple)
      if vim.fn.filereadable(bin) ~= 1 then
        say(L.WARN, prefix("no cross build for dev_core; run :JupynvimCrossBuild"),
          prefix("no cross build for dev_core"),
          ("remote %s: dev_core = true, but there is no linux build at %s: run :JupynvimCrossBuild "
            .. "(one-time setup: brew install zig; cargo install cargo-zigbuild; rustup target add %s)"):format(
            alias, bin, triple))
        return nil, false
      end
      art = { bin = bin, source = "cross" }
    elseif source == "local" then
      local bin = locate_local_linux_core(profile, triple)
      -- a regular file only: a FIFO there would stop the hash that reads it
      local st = vim.uv.fs_stat(bin)
      if not (st and st.type == "file") or vim.fn.filereadable(bin) ~= 1 then
        say(L.WARN, prefix("local_core points at no file"), "jupynvim: local_core points at no file",
          ("remote %s: local_core points at no file: %s"):format(alias, bin), nil,
          { "jupynvim: local_core points at no file", "jupynvim: local_core: no file" })
        return nil, true
      end
      art = { bin = bin, source = "local" }
    else
      if not ver then
        version_unknown()
        return nil, true
      end
      local tag, asset = release_tag(ver), "jupynvim-core-" .. triple
      local dest = release_dest(tag, asset)
      local ok, reason, kind, earlier = fetch(tag, asset, dest)
      if not ok then
        release_refused(kind, reason, arch, earlier)
        return nil, same_for_any_arch(kind, reason)
      end
      art = { bin = dest, sig = dest .. ".sig", source = "release", tag = tag, asset = asset }
    end
    art.sha = Install.sha256_of(art.bin)
    if not art.sha then
      not_hashed(art.bin)
      return nil, true
    end
    if source == "local" then any_arch = art end
    return art
  end

  -- What does not hang on the arch is settled before the probe, so a
  -- deploy that cannot go anywhere spends no channel on it (20-50 s on a
  -- loaded login node): local_core's file, and for a release with nothing
  -- cached yet (so a download must come first), the plugin's version, the
  -- release base, a download of it that failed earlier in this Neovim (a
  -- failed download is the same for any arch, as same_for_any_arch says),
  -- whether signatures can be checked here and whether there is a curl to
  -- download with. A cached release still gets its probe: the remote may
  -- hold it already.
  local function settle_before_probe()
    if source == "local" then return local_artifact(nil, nil) ~= nil end
    if source ~= "release" then return true end
    if not ver then
      version_unknown()
      return false
    end
    local triples, seen = {}, {}
    for _, t in pairs(ARCH_TRIPLE) do
      if not seen[t] then
        seen[t] = true
        triples[#triples + 1] = t
      end
    end
    table.sort(triples)
    for _, t in ipairs(triples) do
      if cached(release_dest(release_tag(ver), "jupynvim-core-" .. t)) then return true end
    end
    local base, bwhy = Install._release_base_ok()
    if not base then
      release_refused("base", bwhy, nil)
      return false
    end
    for _, t in ipairs(triples) do
      local failed = skipped(release_url(release_tag(ver), "jupynvim-core-" .. t))
      if failed then
        release_refused("network", failed_earlier(tostring(failed[1])), nil, true)
        return false
      end
    end
    local ready, rwhy, rkind = Install.sig_ready(root)
    if not ready then
      if rkind == "local" then
        release_refused("local", rwhy, nil)
      else
        release_refused("unchecked", "signature: cannot be checked here, " .. tostring(rwhy), nil)
      end
      return false
    end
    local nocurl = Install._curl_missing()
    if nocurl then
      release_refused("nocurl", nocurl, nil)
      return false
    end
    return true
  end

  -- Everything below is on the UI thread, and on a loaded cluster login node a
  -- single ssh channel costs 20-50s (measured on PSC: `hostname` over a live
  -- ControlMaster took 21s/45s/47s back to back). So spend as few round trips
  -- as possible. Three savings, in order:
  --
  --   1. If the artifact we would upload is byte-identical to what we last
  --      confirmed on this alias, there is nothing to deploy and no reason to
  --      ask the remote about it. Zero round trips. The record is persisted,
  --      so this holds across nvim restarts, which is exactly the deploy loop
  --      of restarting nvim and reconnecting.
  --   2. Otherwise fold the arch probe and the marker read into ONE channel
  --      instead of two, and only once an artifact can come of it.
  --   3. The upload writes the marker in its own channel, so a cold deploy
  --      costs two channels in all.
  --
  -- Correctness rests on the record only ever being written after the remote
  -- copy is confirmed to hold that sha, naming the host and path it vouches
  -- for, and being dropped when a spawn dies before the backend answers.
  -- spawn_client's on_exit does that.
  -- A core_path the remote shell cannot take ends the deploy before
  -- anything else is looked at, checked or fetched.
  local probe_cmd, pwhy = M._probe_cmd(core_path)
  if not probe_cmd then
    say(L.WARN, prefix(pwhy), prefix("bad core_path"),
      ("remote %s: core_path %q %s; nothing was sent"):format(alias, core_path, (pwhy:gsub("^core_path ", ""))))
    return
  end
  -- A bare name is found on the remote's PATH when the backend starts, and
  -- an upload could only land in the login directory, a file nothing runs.
  if not core_path:find("[/$]") and core_path:sub(1, 1) ~= "~" then
    say(L.WARN, prefix("core_path is a bare name; backend not uploaded"), prefix("backend not uploaded"),
      ("remote %s: core_path %q has no directory, so the remote's PATH decides what runs and nothing was uploaded;"
        .. " name a path to have the backend uploaded there"):format(alias, core_path))
    return
  end
  -- auto_install = false promises that nothing is downloaded without being
  -- asked, and a connect does not ask: no release goes up, cached or not,
  -- with or without a record, and no channel is spent on it. A build of
  -- your own is asked for. What the remote has stays, and nothing is said
  -- of it: a backend placed there by hand runs, and only when there is
  -- none does on_exit say `gone`. The log has the line. Since nothing said
  -- it, the entry is `unsaid`: the reason stays in each form of the line
  -- for the exit (`forms`, at any width), and a setup_cmd or slurm wrapper
  -- in front, whose exit on_exit says, adds it to that line.
  if source == "release" and M.config.auto_install == false then
    Log.warn(("remote %s: auto_install = false, so the signed release was neither downloaded nor uploaded and"
      .. " core_path (%s) stays as it is; set dev_core = true or local_core = <path> in remote.%s to upload a build"
      .. " of your own"):format(alias, core_path, alias))
    M._deploy_said[alias] = { level = L.WARN, line = prefix("auto_install is off; backend not uploaded"),
      short = prefix("auto_install is off"), gone = prefix("auto_install is off; no backend started"),
      forms = { prefix("auto_install off; none started"), prefix("auto_install is off"), "jupynvim: auto_install is off",
        "jupynvim: auto_install off" },
      unsaid = "auto_install is off", unsaid_short = "auto_install off" }
    return
  end
  local record = M._deploy_record_get(alias, profile.host, core_path) or {}
  -- the spawn runs the path this probe, or the record, found core_path to
  -- be there
  local function resolved(path)
    M._core_resolved[alias] = { host = profile.host, core_path = core_path, path = path }
  end

  -- (1) Zero-round-trip path. If the host behind the alias changed arch, the
  -- remembered arch and sha still agree with each other, so that is caught
  -- only when the spawn dies before answering and on_exit drops the record.
  -- local_core's file is the same for every arch, known to this build or
  -- not.
  local arch, remote_sha
  local have  -- { triple, art } already resolved, so it is not built twice
  if record.arch and record.sha and (ARCH_TRIPLE[record.arch] or source == "local") then
    local art, any = local_artifact(ARCH_TRIPLE[record.arch], record.arch)
    if art and art.sha == record.sha then
      -- deployed, on the record's word; one kept before it named the path
      -- leaves the spawn to resolve core_path there itself
      if M._remote_literal_ok(record.path) then resolved(record.path) end
      return true
    end
    if not art and any then return end  -- no arch the probe could name would change that
    have = { triple = ARCH_TRIPLE[record.arch], art = art }
  elseif not settle_before_probe() then
    return
  end

  -- (2) One channel for both probes rather than two. Nothing goes up
  -- without its answer: no build is right for a remote it cannot name, and
  -- the deploy record cannot say it is Linux.
  local probe, pcode, perr, stopped = ssh(probe_cmd)
  if stopped then
    say(L.WARN, prefix("remote check interrupted; " .. retry_words()), prefix("check interrupted"),
      ("remote %s: its probe was interrupted; nothing is recorded, so the next connect looks again"):format(alias))
    return
  end
  local lines = vim.split(probe or "", "\n", { plain = true })
  local sys
  sys, arch = probe_platform(lines[1])
  if not sys then
    say(L.WARN, prefix("no OS or arch from the remote; backend not uploaded"), prefix("backend not uploaded"),
      ("remote %s: its probe (exit %s) named no OS and arch: %q; its stderr ended: %q; nothing was uploaded"):format(
        alias, tostring(pcode), (lines[1] or ""):sub(1, 80), perr))
    return
  end
  -- the path the remote's sh resolved core_path to, and the marker beside
  -- it, each by its tag; a path runs to the marker's line or the end, so a
  -- newline in it is seen (and refused) rather than cut there. jnv-keep, on
  -- the line right before the path's, says the backend there can run and
  -- its directory cannot be written.
  local path
  local keep = (probe or ""):find("^[^\n]*\njnv%-keep\njnv%-path ") ~= nil
  local after = (probe or ""):match("\njnv%-path (.*)$")
  if after then
    local p, m = after:match("^(.-)\njnv%-sha ([^\n]*)\n?$")
    if p then path, remote_sha = p, m else path = (after:gsub("\n$", "")) end
  end
  if not path then
    say(L.WARN, prefix("core_path does not resolve there; backend not uploaded"), prefix("bad core_path"),
      ("remote %s: the remote's sh could not expand core_path %q (exit %s); its stderr ended: %q; nothing was uploaded"):format(
        alias, core_path, tostring(pcode), perr))
    return
  end
  if not M._remote_literal_ok(path) then
    say(L.WARN, prefix(UNSAFE_RESOLVED), prefix("bad core_path"),
      ("remote %s: core_path %q resolves there to %q, which is empty, too long, or has a quote, backslash, !, backtick"
        .. " or control character, so it cannot go to the remote shell as one word; nothing was uploaded"):format(
        alias, core_path, path))
    return
  end
  resolved(path)
  -- The probe cannot tell whether a backend is there (one placed by hand
  -- has no marker), so the notice says only what was done; on_exit knows
  -- when none started.
  if sys ~= "Linux" and source ~= "local" then
    say(L.WARN, prefix(("%s: nothing uploaded; local_core uploads yours"):format(sys)),
      prefix(("%s, not uploaded"):format(sys)),
      ("remote %s runs %s and the %s is a Linux binary, so nothing was uploaded and core_path (%s) stays as it is;"
        .. " put a backend for %s there yourself, or set local_core = <path> in remote.%s to upload one"):format(
        alias, sys, source == "cross" and "cross build" or "signed release", core_path, sys, alias),
      prefix(("%s: no backend started; local_core uploads yours"):format(sys)))
    return
  end
  remote_sha = (remote_sha or ""):match("(%x+)") or ""
  local triple = ARCH_TRIPLE[arch]
  if not triple and source ~= "local" then
    say(L.WARN, ("jupynvim: unsupported remote arch '%s' on %s; deploy jupynvim-core yourself"):format(arch, alias),
      prefix("unsupported arch " .. arch),
      ("remote %s: its arch %s has no jupynvim-core build; put one at core_path (%s) yourself"):format(
        alias, arch, core_path))
    return
  end
  local art
  if have and have.triple == triple then
    art = have.art
  else
    art = local_artifact(triple, arch)
  end
  if not art then return end
  if remote_sha == art.sha then                    -- already current
    M._deploy_record_set(alias, arch, art.sha, profile.host, core_path, path)
    return
  end
  -- A backend that can run where this user cannot write (a shared install):
  -- nothing can go up there, so nothing is tried, and the connect goes on
  -- with it. Each probe looks again, so the first connect after the
  -- directory can be written uploads.
  if keep then
    kept(("remote %s: core_path (%s, %s there) is a backend that can run in a directory this user cannot write, so"
      .. " nothing was uploaded and the connect goes on with it"):format(alias, core_path, path))
    return
  end

  -- A release goes up from a private copy of the cached one, in a fresh
  -- dir under Neovim's own temp dir that only this user can enter: a clone
  -- where the file system can make one (APFS, btrfs, XFS), else a copy, so
  -- its bytes never pass through Lua. Its signature is checked once more on
  -- that copy, the sha256 the remote checks is taken of it, and it is what
  -- goes up, so nothing that rewrites the cache meanwhile changes what is
  -- uploaded, even to a remote that can check only the sha256. Returns the
  -- copy { dir, bin, sig }, or nil, why and the kind: verify_sig's, "bad"
  -- or "missing" for a cached file that is gone, or "copy" when the copy
  -- cannot be made.
  local function checked_copy()
    local dir = vim.fn.tempname()
    local made, merr = vim.uv.fs_mkdir(dir, 448)  -- 0700
    if not made then return nil, ("could not make %s: %s"):format(dir, tostring(merr)), "copy" end
    local pc = { dir = dir, bin = dir .. "/" .. vim.fs.basename(art.bin) }
    pc.sig = pc.bin .. ".sig"
    for _, f in ipairs({ { art.bin, pc.bin, "the download is gone", "bad" },
                         { art.sig, pc.sig, "no signature", "missing" } }) do
      local copied, cerr, cname = vim.uv.fs_copyfile(f[1], f[2], { excl = true, ficlone = true })
      if not copied then
        vim.fn.delete(dir, "rf")
        if cname == "ENOENT" and not vim.uv.fs_stat(f[1]) then return nil, f[3], f[4] end
        return nil, ("could not copy %s: %s"):format(f[1], tostring(cerr)), "copy"
      end
    end
    local ok, why, kind = Install.verify_sig(pc.bin, pc.sig, art.tag, root)
    if ok then return pc end
    vim.fn.delete(dir, "rf")
    return nil, why, kind
  end

  -- A cached release that fails its check is dropped and fetched again
  -- once; one that cannot be checked here, or whose check could not write
  -- its temp files here (kind local), is kept (nothing is wrong with it)
  -- and not uploaded.
  local pc  -- the private copy of a release, removed however this ends
  if art.source == "release" then
    local why, kind, earlier
    pc, why, kind = checked_copy()
    if not pc and kind ~= "unchecked" and kind ~= "copy" and kind ~= "local" then
      Log.warn(("remote %s: the cached %s failed its check before the upload (%s); fetching it again"):format(
        alias, art.bin, tostring(why)))
      vim.fn.delete(art.bin)
      vim.fn.delete(art.sig)
      local fok, freason, fkind, fearlier = fetch(art.tag, art.asset, art.bin)
      if fok then
        pc, why, kind = checked_copy()
      else
        why, kind, earlier = freason, fkind, fearlier
      end
    end
    if not pc then
      if kind == "copy" then
        say(L.WARN, prefix("could not copy the backend to upload it; see the log"), prefix("backend not copied"),
          ("remote %s: the backend %s was not uploaded: %s"):format(alias, art.bin, tostring(why)))
      else
        release_refused(kind, why, arch, earlier)
      end
      return
    end
  end

  local function upload()
    -- the file that goes up, and the signature that goes with it
    local up, upsig = art.bin, art.sig
    if pc then
      up, upsig = pc.bin, pc.sig
      art.sha = Install.sha256_of(up)
      if not art.sha then
        not_hashed(up)
        return
      end
      if remote_sha == art.sha then
        M._deploy_record_set(alias, arch, art.sha, profile.host, core_path, path)
        return
      end
    end

    local cmd, cwhy = M._deploy_cmd(path, vim.tbl_extend("force", art, { sig = upsig }), root)
    if not cmd then
      if cwhy == UNSAFE_RESOLVED then
        say(L.WARN, prefix(cwhy), prefix("bad core_path"),
          ("remote %s: core_path %q resolves there to %q; nothing was sent"):format(alias, core_path, path))
      else
        say(L.ERROR, prefix(("v%s backend refused: bad signature"):format(tostring(ver))), prefix("backend refused"),
          ("remote %s: the upload of %s could not be put together: %s"):format(alias, art.bin, tostring(cwhy)))
      end
      return
    end

    say(L.INFO, "jupynvim: uploading backend to " .. alias .. " ...", "jupynvim: uploading backend ...")
    -- The file is ssh's stdin, opened by a shell: its bytes never pass
    -- through Lua (a 12 MB binary used to be read into a Lua string first).
    local argv = { "/bin/sh", "-c", 'f=$1; shift; exec "$@" < "$f"', "jnv-upload", up }
    vim.list_extend(argv, ssh_base(cp, profile.host))
    table.insert(argv, cmd)
    local res = run_bounded(argv)
    local status, detail
    for line in res.stdout:gmatch("[^\n]+") do
      local s, d = line:match("^jnv%-deploy (%a+) ?(.*)$")
      if s then status, detail = s, d end
    end
    if res.interrupted and status ~= "ok" then
      -- the release that was going up is cached here, so whatever download
      -- is held back the next connect does retry this
      say(L.WARN, prefix("upload interrupted; the next connect retries"), prefix("upload interrupted"),
        ("remote %s: the upload of %s was interrupted; nothing is recorded, so the next connect looks again"):format(
          alias, art.bin))
    elseif res.over then
      say(L.ERROR, prefix("too much output; upload stopped"), "jupynvim: backend upload failed",
        ("remote %s printed over %d bytes during the upload of %s, so it was stopped"):format(
          alias, res.over, art.bin))
    elseif status == "ok" then
      M._deploy_record_set(alias, arch, art.sha, profile.host, core_path, path)
      local full = ("remote %s: backend %s (%s, sha256 %s) is at %s (%s there); the remote checked it by: %s"):format(
        alias, art.bin, art.source, art.sha, core_path, path, tostring(detail))
      local short = ("jupynvim: backend updated on %s"):format(alias)
      local narrow = { "jupynvim: backend updated" }
      if art.source ~= "release" then
        say(L.INFO, ("jupynvim: your backend build updated on %s (%s)"):format(alias,
          art.source == "local" and "local_core" or "dev_core"), short, full, nil, narrow)
      elseif detail == "signature" then
        say(L.INFO, ("jupynvim: backend v%s updated on %s (signature checked)"):format(tostring(ver), alias), short, full,
          nil, narrow)
      else
        say(L.INFO, ("jupynvim: backend v%s updated on %s (checksum checked there)"):format(tostring(ver), alias),
          short, full, nil, narrow)
      end
    elseif status == "keep" then
      kept(("remote %s: %s, so the backend already at core_path (%s) stays and the connect goes on with it"):format(
        alias, tostring(detail), core_path))
    elseif status == "fail" then
      detail = tostring(detail)
      -- cut by characters, so a reason with a non-ASCII path keeps whole ones
      say(L.ERROR, ("jupynvim: %s refused the backend: %s"):format(alias, vim.fn.strcharpart(detail, 0, 40)),
        ("jupynvim: %s refused the backend"):format(alias),
        ("remote %s refused the backend %s and kept what it had: %s"):format(alias, art.bin, detail), nil,
        { "jupynvim: remote refused the backend" })
    else
      say(L.ERROR, ("jupynvim: binary upload to %s failed (exit %s)"):format(alias, tostring(res.code)),
        "jupynvim: backend upload failed",
        ("remote %s: the upload gave no answer (exit %s): %s"):format(alias, tostring(res.code),
          vim.trim(res.stderr or "")))
    end
  end
  local oku, uerr = pcall(upload)
  if pc then vim.fn.delete(pc.dir, "rf") end
  if not oku then error(uerr, 0) end
end
M._ensure_remote_binary = ensure_remote_binary   -- exposed for tests

-- Multi-client storage. Keyed by alias ("local" for the default local backend,
-- or any user-defined remote alias from M.config.remote). Lets you have a
-- local notebook AND multiple remote notebooks open simultaneously, each
-- routed to the right backend by their buffer's stored alias.
M.clients = M.clients or {}
-- The last WARN or ERROR of this session's deploy for each alias
-- ({ level, line, short, gone, forms, unsaid, unsaid_short }), reset when a
-- deploy starts and on a disconnect or reconnect. `unsaid` is set (to the
-- reason, as a phrase) when the deploy only logged the line: then nothing
-- on screen or in :messages has said it, and the line for the backend's
-- exit has to.
M._deploy_said = M._deploy_said or {}
-- The remote backends spawned for each alias at its profile's host and
-- core_path ({ key, answered, <the clients still running> }), reset by a
-- disconnect and when the profile names another host or core_path. A
-- client leaves the list when it exits, and sets `answered` then if it
-- answered. Once one has answered, core_path is there, so a later early
-- exit behind a setup_cmd or slurm wrapper is the wrapper's own
-- (spawn_client's on_exit).
M._core_spawns = M._core_spawns or {}

-- The list for ALIAS at its profile's host and core_path.
local function core_spawns(alias)
  local p = (M.config.remote or {})[alias] or {}
  local key = tostring(p.host) .. "\0" .. tostring(p.core_path or "~/.local/bin/jupynvim-core")
  local s = M._core_spawns[alias]
  if not s or s.key ~= key then
    s = { key = key }
    M._core_spawns[alias] = s
  end
  return s
end

-- Whether a backend in the list S has answered: one that has exited, or
-- one still running (a backend stopped on purpose whose exit has not come
-- yet, as when :JupynvimUseJob replaces it).
local function core_answered(s)
  if s.answered then return true end
  for _, c in ipairs(s) do
    if c.heard then return true end
  end
  return false
end

-- A backend that could not start after the deploy said `said`: the deploy's
-- notice with the fact only the exit knows. Its line is `gone`, else the
-- deploy's line with the fact; where that does not fit, the first form
-- that fits the message line, the cause first: the deploy's line alone
-- (the fact is in :messages, where the whole line goes), the short form
-- with the fact, then the entry's own narrower forms (or its short; say()
-- keeps its short, the caller's forms and the short with no alias, so at
-- 50 columns the cause is whole there too). When
-- the deploy said its line, the bare fact is the last form, since
-- :messages has the reason; when it only logged it (`unsaid`), every form
-- keeps the reason. An entry with a `gone` line has no deploy line to
-- show: its line says what happened. Returns line and short for notice().
local function not_started(alias, said)
  local tail = "; no backend started"
  local forms = {}
  if not said.gone then forms[#forms + 1] = said.line end
  if said.short then forms[#forms + 1] = said.short .. tail end
  if said.forms and #said.forms > 0 then
    vim.list_extend(forms, said.forms)
  elseif said.short then
    forms[#forms + 1] = said.short
  end
  if not said.unsaid then forms[#forms + 1] = ("jupynvim: %s: no backend started"):format(alias) end
  return said.gone or (said.line .. tail), first_fit(forms)
end
M._not_started = not_started

-- Internal: spawn a backend process with the given cmd vector and wire it up
-- with TTY attach + event handlers. Stores in M.clients[alias] for routing.
-- `trust` is set when the verify this spawn follows took the deploy record's
-- word with no probe. Spawns until the next verify share it. `bare` is set
-- when the command runs the backend at core_path itself, with no setup_cmd
-- and no slurm wrapper in front that could be what exits. `on_registered`
-- (optional) runs with the client right after it is registered, before the TTY
-- attach below waits on the event loop: the recovery holds the calls of the
-- sessions it restores there, so a call made during that wait is held too.
local function spawn_client(cmd_vec, alias, trust, bare, on_registered)
  Log.info(string.format("spawning core (%s): %s", alias, table.concat(cmd_vec, " ")))
  local spawns = alias ~= "local" and core_spawns(alias) or nil
  -- a backend that does not start says so once per spawn (recover.lua): the
  -- one started now has not said anything yet
  if M._start_failure_said then M._start_failure_said[alias] = nil end
  local client
  -- What ends with this backend, settled once, the moment its exit is
  -- known: rpc.lua calls this inside the exit callback (on_gone), before
  -- it fails the calls in flight and before anything scheduled runs, so
  -- whatever runs next (a failed call's callback, an answer's callback, an
  -- event's handler) finds the state the exit leaves. Plain Lua only.
  --   The backend leaves the list of those running, marking it if it
  --   answered, and leaves routing. :JupynvimUseJob and a reconnect stop
  --   the old backend and spawn the new one at once: the old one's exit
  --   arrives after, and must not take the new one out of routing.
  --   A remote backend that was not stopped on purpose ends while a failed
  --   download is remembered for the alias: the verify is cleared, so the
  --   next use deploys. Within RELEASE_RETRY_MS of the failure that is the
  --   skip and its WARN, after it one try. With none remembered (no
  --   download named for the alias, or one since forgotten) the verify
  --   stands, so a read-only install, a remote other than Linux and an arch
  --   with no release spend no probe on a respawn. A stop on purpose (a
  --   reconnect, :JupynvimUseJob, :JupynvimDisconnect, Client:stop by any
  --   caller) clears nothing, whether the stopped backend was still in
  --   routing or not. Keyed by alias: a failure for another remote's arch
  --   never costs this one a probe.
  local went = false
  local function gone()
    if went then return end
    went = true
    if spawns then
      if client and client.heard then spawns.answered = true end
      for i = #spawns, 1, -1 do
        if spawns[i] == client then table.remove(spawns, i) end
      end
    end
    if M.clients[alias] == client then M.clients[alias] = nil end
    if alias == "local" and M.client == client then M.client = nil end
    if alias ~= "local" and not (client and client.stopping) and M._release_dl_failed[M._dl_failed_for[alias]]
        and M._binary_verified then
      M._binary_verified[alias] = nil
    end
  end
  -- A remote backend that exits 127 (nothing at core_path), 126 (a file that
  -- cannot run) or 1 (the same two under a csh or tcsh login shell) before it
  -- answers, after this session's deploy for the alias gave a WARN or ERROR:
  -- that notice, else nil. For a bare spawn it died for want of what that
  -- notice says did not go up. A setup_cmd, a slurm wrapper or the srun of
  -- :JupynvimUseJob that the remote lacks exits 127 too, and that exit is its
  -- own: it is said, and when the deploy only logged its line (`unsaid`) and
  -- no backend has answered from core_path (core_spawns), with the reason,
  -- which nothing else said, claiming nothing of what exited. Once one has
  -- answered, core_path is there and the exit is the wrapper's: said alone.
  -- Any other code (255 is ssh's own) is the exit's.
  local function early_said(code)
    return alias ~= "local" and (code == 126 or code == 127 or code == 1)
      and not (client and client.heard) and M._deploy_said[alias] or nil
  end
  local function deploy_cause(code)
    return bare and early_said(code) or nil
  end
  client = RPC.spawn({
    cmd = cmd_vec,
    env = vim.tbl_extend("force", vim.fn.environ(), {
      JUPYNVIM_LOG = M.config.log_level,
    }),
    -- A call in flight as it dies hears that notice too, not the exit: the
    -- explorer's first listing shows what it hears in its own buffer.
    exit_text = function(code)
      local said = not (client and client.stopping) and deploy_cause(code) or nil
      if not said then return nil end
      local line = not_started(alias, said)
      return (line:gsub("^jupynvim: ", ""))
    end,
    on_gone = gone,
    -- the name the exit is logged with (recover.lua): a remote alias's 255 and
    -- a Slurm alias's 253 are not read as the codes they are
    exit_reason = function(c, code, signal)
      return M._exit_reason(c, alias, code, signal)
    end,
    on_exit = function(code, signal, pending)
      -- already run when rpc.lua called on_gone; a spawn that reports only
      -- the exit gets it here
      gone()
      -- Its executions died with it: the cells of the runs it took are
      -- released, whichever backend is registered now.
      local okr, bound = pcall(M._release_client_cells, client)
      if not okr then
        Log.warn("releasing the cells of an exited backend: " .. tostring(bound))
        bound = nil
      end
      -- The kernels the kernel API (jupynvim.api) started on it are gone too.
      local api = package.loaded["jupynvim.api.kernel"]
      if api then
        local oka, aerr = pcall(api._on_client_exit, client)
        if not oka then Log.warn("jupynvim.api: an exited backend: " .. tostring(aerr)) end
      end
      -- That notice is shown again in place of the exit, which goes to the
      -- log, and it says no backend started; behind a wrapper the exit
      -- names an unsaid reason. A bare spawn takes `said` below before
      -- `unsaid` is read. This backend has left the list of those running
      -- by now (gone()), marking it if it answered.
      local said = deploy_cause(code)
      local early = early_said(code)
      local unsaid = early and early.unsaid and not (spawns and core_answered(spawns)) and early or nil
      -- A remote backend that died before it ever answered did not start.
      -- That counts against the deploy record only when the spawn rested on
      -- the record alone: 127 for a binary gone, 126 for another arch. After
      -- a probe found the binary, or once any backend under the same verify
      -- answered, an early death is srun rejecting a job, a failing setup_cmd,
      -- which exits 127 too for a command the login shell lacks, or ssh's own
      -- 255, and dropping the record put the 20-50s probe back on every
      -- later connect. A backend that answered and later exits says nothing
      -- about the binary either.
      if alias ~= "local" and code ~= 0 and not (client and client.heard) then
        local trusted = trust ~= nil
        for _, c in ipairs(trust and trust.spawns or {}) do
          if c.heard then trusted = false; break end
        end
        if trusted and code ~= 255 then
          pcall(M._deploy_record_clear, alias)
        end
        if M._binary_verified then M._binary_verified[alias] = nil end
      end
      -- One exit, one message. A backend stopped on purpose (a reconnect,
      -- :JupynvimUseJob, :JupynvimDisconnect, :JupynvimReset) did not die:
      -- saying it exited would put a warning over the reconnect that replaced
      -- it. Its notebooks are settled all the same (recover.lua: detached,
      -- replaced, or quietly stopped).
      if client and client.stopping then
        Log.info(("jupynvim-core (%s) stopped (code=%s)"):format(alias, tostring(code)))
        return M._backend_exited(client, alias, code, signal, pending, bound)
      end
      -- A notice the exit has just said (the deploy's, or the one for a
      -- reason the deploy did not say) is passed on as `spoken`: recover.lua
      -- settles the notebooks and fails the calls in flight with that line,
      -- and says nothing of its own. Any other exit is said there. Inside a
      -- write that notice is why the write failed (its call fails with the
      -- spoken line, which M._call_failed does not say again), so it is an
      -- ERROR, as every failed write's line is, which a literal :silent does
      -- not hide; the level is taken now, while the write runs.
      local in_write = M._write_depth > 0
      if said then
        local level = in_write and vim.log.levels.ERROR or said.level
        vim.schedule(function()
          local line, short = not_started(alias, said)
          notice(level, line, short,
            ("remote %s: jupynvim-core exited (%s) before it answered, after the deploy %s: %s"):format(
              alias, M._exit_reason(client, alias, code, signal),
              said.unsaid and "logged (and did not say)" or "said", said.line))
        end)
        local line = not_started(alias, said)
        return M._backend_exited(client, alias, code, signal, pending, bound, (line:gsub("^jupynvim: ", "")))
      end
      if unsaid then
        local reason = M._exit_reason(client, alias, code, signal)
        local why, brief = unsaid.unsaid, unsaid.unsaid_short or unsaid.unsaid
        local whole = ("jupynvim-core (%s) exited (%s); %s"):format(alias, reason, why)
        vim.schedule(function()
          notice(in_write and vim.log.levels.ERROR or vim.log.levels.WARN, whole,
            first_fit({ ("jupynvim-core exited (%s); %s"):format(reason, why), ("jupynvim-core exited; %s"):format(why),
              ("jupynvim-core exited; %s"):format(brief), ("jupynvim: %s"):format(brief) }),
            ("remote %s: jupynvim-core exited (%s) before it answered, with a setup_cmd or slurm wrapper in front"
              .. " that may be what exited, after the deploy logged (and did not say): %s"):format(alias, reason, unsaid.line))
        end)
        return M._backend_exited(client, alias, code, signal, pending, bound, whole)
      end
      -- What becomes of the notebooks bound to it and of its calls in flight
      -- (lua/jupynvim/backend/recover.lua); it says the exit.
      return M._backend_exited(client, alias, code, signal, pending, bound)
    end,
  })
  if spawns then table.insert(spawns, client) end
  -- A second notebook may open while Image.attach waits for the backend.
  -- Registered at once, before anything below can wait on the event loop: a
  -- backend started to replace a dead one answers kitty_attach through
  -- call_sync, and a call that runs meanwhile must find this client, not start
  -- a second backend.
  M.clients[alias] = client
  if alias == "local" then M.client = client end
  -- the wrapper of a remote backend says how the alias's last session ended
  -- (see _build_ssh_cmd); the exit it was waiting for is named by it
  if alias ~= "local" then
    client.on_prev_exit = function(state, arg) M._prev_exit(alias, client, state, arg) end
  end
  if trust then table.insert(trust.spawns, client) end
  if on_registered then on_registered(client) end
  -- A tree the remote explorer shows was listed and watched on the backend
  -- this one follows: told now, it lists and watches it again on this one.
  -- Read from package.loaded, so a spawn never loads the explorer.
  local ex = alias ~= "local" and package.loaded["jupynvim.remote.explorer"]
  if ex and ex.backend_started then pcall(ex.backend_started, alias, client) end
  -- The handlers go on with the registration: a notebook opened during that
  -- wait starts its kernel through this client, and a notification that
  -- finds no handler is dropped ("installing ipykernel...", its first
  -- events). `client` goes along, so an event counts only for the notebooks
  -- it owns.
  client:on("cell_event", function(args)
    local p = args[1] or args
    M._handle_cell_event(p, client)
  end)
  -- how the kernel the open started goes (see M._on_kernel_starting)
  client:on("kernel_starting", function(args)
    M._on_kernel_starting(args[1] or args, client)
  end)
  client:on("kernel_start_done", function(args)
    M._on_kernel_start_done(args[1] or args, client)
  end)
  client:on("kernel_ready", function(args)
    M._on_kernel_ready(args[1] or args, client)
  end)
  client:on("widget_event", function(args)
    require("jupynvim.notebook.widgets").handle_event(args[1] or args)
  end)
  -- The kernel API hears the notes of its own kernels, when it is loaded:
  -- the outputs and the end of a run, and what happens to a kernel.
  client:on("code_event", function(args)
    local api = package.loaded["jupynvim.api.kernel"]
    if not api then return end
    local oka, aerr = pcall(api._on_code_event, args[1] or args, client)
    if not oka then Log.warn("jupynvim.api: a code_event: " .. tostring(aerr)) end
  end)
  client:on("kernel_event", function(args)
    local p = args[1] or args
    local api = package.loaded["jupynvim.api.kernel"]
    if api then
      local oka, aerr = pcall(api._on_kernel_event, p, client)
      if not oka then Log.warn("jupynvim.api: a kernel_event: " .. tostring(aerr)) end
    end
    -- The state notes belong to the API: the notebook layer only logged
    -- them, after a vim.inspect of each.
    local ev = type(p) == "table" and p.event or nil
    local kind = type(ev) == "table" and ev.kind or nil
    if kind == "status" or kind == "started" or kind == "stopped" then return end
    M._handle_kernel_event(p, client)
  end)
  -- The backend's first frame: its pid, version and log file. (The client
  -- keeps it as client.info.)
  client:on("backend_info", function(args)
    local p = args[1] or args
    if type(p) ~= "table" then return end
    Log.info(string.format("backend_info (%s): pid=%s version=%s log=%s", alias,
      tostring(p.pid), tostring(p.version), tostring(p.log)))
  end)
  -- Backend-initiated user-facing messages (e.g. "installing ipykernel into
  -- this env..." during a first-use kernel start).
  client:on("user_message", function(args)
    local p = args[1] or args
    local lvl = ({ info = vim.log.levels.INFO, warn = vim.log.levels.WARN,
                   error = vim.log.levels.ERROR })[p.level or "info"] or vim.log.levels.INFO
    vim.notify("jupynvim: " .. tostring(p.text or ""), lvl)
  end)
  -- Native Kitty graphics. Only the local backend can write to this terminal,
  -- so only it is attached. Once a terminal UI has been attached, Image.attach
  -- encodes every escape in Lua and writes it through the UI with
  -- nvim_ui_send (Neovim 0.12+) or on the editor's stderr (Neovim 0.11); the
  -- backend is only told not to write, and no tty is probed. In an editor
  -- that never had one (headless), or on Neovim 0.11 one whose stderr is not
  -- a terminal, the backend's local mode on tty_path is tried first; when it
  -- cannot open it (an editor with no controlling tty) the escapes are
  -- encoded in Lua as well and written on the fallback path. Either way
  -- nothing is written while no terminal shows the editor.
  local tty_path = vim.env.JUPYNVIM_TTY or "/dev/tty"
  -- A remote backend never becomes the image writer: every notebook's images
  -- would then go through it and stop with it. It is only told not to write,
  -- without waiting for the answer (two blocking round trips over SSH before).
  if alias == "local" then
    Image.attach(client, tty_path)
  else
    Image.attach_remote(client)
  end

  return client
end

-- M.client_for is defined below after the SSH helpers are declared (Lua
-- needs `resolve` and `build_ssh_cmd` to be in scope at definition time).

function M._ensure_client(on_registered)
  if M.client and M.client.job then return M.client end
  M.client = spawn_client({ locate_core() }, "local", nil, nil, on_registered)
  return M.client
end

-- Starts a local backend and registers it as M.clients["local"] and M.client,
-- like _ensure_client, without asking M.client first: the recovery's respawn
-- of the local backend has just seen it exit and has checked M.clients["local"]
-- itself. `on_registered` runs the moment it is registered (see spawn_client).
function M._spawn_local(on_registered)
  return spawn_client({ locate_core() }, "local", nil, nil, on_registered)
end

-- The backend a notebook's operations go to, spawned when it is not running:
-- a remote notebook (nb.alias set) its own remote, a local one the local
-- backend. Every per-notebook request goes through this or _live_client,
-- never through M.client, which is the local backend only.
function M._nb_client(nb)
  -- A notebook the recovery gave up on (lua/jupynvim/backend/recover.lua)
  -- never reaches a backend: a stub answers its calls with the hint.
  if nb and nb.detached and nb.detached.blocked then
    return RPC.stub(nb.detached.message or M._notice_text.blocked_call)
  end
  if nb and nb.alias then return M.client_for(nb.alias) end
  return M._ensure_client()
end

-- The notebook's own backend only while it runs, else nil. Closing a session
-- as its buffer goes and asking the kernel for completions use this: neither
-- is worth spawning a backend for, least of all a remote one over SSH.
function M._live_client(nb)
  if not nb then return nil end
  -- A notebook the recovery gave up on has no backend to reach: teardown and
  -- completion get nothing, not a stub or a dead client.
  if nb.detached and nb.detached.blocked then return nil end
  local cl
  if nb.alias then cl = M.clients[nb.alias] else cl = M.client end
  if cl and cl.job then return cl end
  return nil
end

-- ControlMaster socket path for an alias. Multiplexed SSH: run
-- `:JupynvimConnect <alias>` once to authenticate interactively (password,
-- 2FA, etc); subsequent ssh commands reuse the socket and skip auth.
control_path = function(alias)
  if not alias or alias == "" then return nil end
  local dir = vim.fn.stdpath("cache") .. "/jupynvim"
  assert(require("jupynvim.backend.install")._make_dir(dir))
  return dir .. "/cm-" .. alias
end

-- Resolve a possibly-function spec field. Functions can read env, prompt
-- the user, etc. at spawn time: useful for dynamic slurm jobids, cloud
-- tokens, anything that varies between calls.
function M._resolve(field, spec)
  if type(field) == "function" then return field(spec) end
  return field
end

-- ssh options that make a hung/dead connection FAIL FAST instead of blocking
-- nvim forever. Without these, a timed-out compute node freezes the editor on
-- the blocking vim.fn.system ssh calls (master_alive, binary upload, etc).
-- ConnectTimeout caps the initial connect; ServerAlive* drops a silent-dead
-- session in ~15s. Inserted into every ssh invocation.
local SSH_TIMEOUT_OPTS = {
  "-o", "ConnectTimeout=10",
  "-o", "ServerAliveInterval=5",
  "-o", "ServerAliveCountMax=3",
}
ssh_base = function(cp, host)
  local c = { "ssh", "-T", "-o", "BatchMode=yes" }
  for _, o in ipairs(SSH_TIMEOUT_OPTS) do table.insert(c, o) end
  if cp then table.insert(c, "-o"); table.insert(c, "ControlPath=" .. cp) end
  if host then table.insert(c, host) end
  return c
end

-- The editor's token for a remote alias: the name of the file under the
-- remote state directory in which the wrapper of _build_ssh_cmd keeps the
-- record of the alias's session. One per editor process and alias, made at the
-- first use and kept (a :JupynvimUseJob on the alias starts its next session
-- under the same token, so it finds the record of the one before); two
-- editors on one alias have two tokens and read only their own records.
-- Hex digits only: it is a file name and a word of the remote command.
M._exit_tokens = {}
function M._exit_token(alias)
  alias = tostring(alias)
  local t = M._exit_tokens[alias]
  if not t then
    local ok, bytes = pcall(vim.uv.random, 8)
    if ok and type(bytes) == "string" and #bytes == 8 then
      t = bytes:gsub(".", function(ch) return ("%02x"):format(ch:byte()) end)
    else
      t = ("%x%x"):format(os.time(), vim.uv.hrtime() % 0x100000000)
    end
    M._exit_tokens[alias] = t
  end
  return t
end

-- The script of the remote wrapper (see _build_ssh_cmd).
local EXIT_WRAPPER = table.concat({
  'c=$JNV_CMD; r=$JNV_REC; unset JNV_CMD JNV_REC; u=$(uname -n 2>/dev/null); u=${u:-unknown}',
  'd=${XDG_STATE_HOME:-$HOME/.local/state}/jupynvim/exits; f=$d/$r',
  'oomk() { g=$(sed -n "s/^0:://p" /proc/self/cgroup 2>/dev/null) && sed -n "s/^oom_kill //p" "/sys/fs/cgroup${g%/*}/memory.events" 2>/dev/null; }',
  'if [ -n "$r" ] && [ -f "$f" ]; then read -r k p h o 2>/dev/null < "$f"; if [ "$k" = run ]; then if [ -z "$h" ] || [ "$h" = "$u" ]; then if kill -0 "$p" 2>/dev/null; then k=alive; else k=killed; n=$(oomk); if [ -n "$o" ] && [ -n "$n" ] && [ "$n" -gt "$o" ]; then k=oom; fi; fi; else k=elsewhere; fi; echo "jupynvim-prev-exit: $k $p" >&2; fi; fi',
  'if [ -n "$r" ] && mkdir -p "$d" 2>/dev/null; then find "$d" -type f -mtime +7 2>/dev/null | while IFS= read -r x; do h=; read -r k p h o 2>/dev/null < "$x"; if [ "$h" = "$u" ] && kill -0 "$p" 2>/dev/null; then :; else rm -f "$x" 2>/dev/null; fi; done; echo "run $$ $u $(oomk)" 2>/dev/null > "$f"; fi',
  'trap "g=1" HUP INT TERM; eval "$c"; s=$?',
  'if [ -n "$r" ]; then read -r x q y z 2>/dev/null < "$f"; if [ "$q" = "$$" ]; then rm -f "$f"; fi; fi; exit $s',
}, "; ")

-- Build an SSH command vector that spawns jupynvim-core on a remote host.
-- spec.host: "user@host" passed to ssh (or an alias from ~/.ssh/config).
-- spec.core_path: remote path to jupynvim-core
--   (default "~/.local/bin/jupynvim-core", where auto-upload deploys it).
--   One path, never a command line: it goes to the remote as one quoted
--   word, so an environment or a wrapper goes in setup_cmd or slurm.
-- spec.ssh_args: extra args appended after `ssh` (e.g. ProxyJump). Optional.
--   Can be a function returning the array.
-- spec.slurm: if set, prepended to the remote command. Typical:
--   slurm = "srun -p GPU-shared --gpus 1 -t 02:00:00"
-- Can be a function returning the string, useful for attaching to an
-- existing job whose ID isn't known until call time:
--   slurm = function()
--     local jid = vim.env.PSC_JOBID or vim.fn.input("Job ID: ")
--     return ("srun --jobid=%s --overlap --unbuffered"):format(jid)
--   end
function M._build_ssh_cmd(spec)
  -- -T raw stdio (msgpack), BatchMode no prompts, timeout opts fail fast,
  -- ControlPath reuses the :JupynvimConnect master (or makes a fresh conn).
  local cp = control_path(spec.label or spec.host)
  local cmd = ssh_base(cp, nil)  -- host appended after ssh_args
  local ssh_args = M._resolve(spec.ssh_args, spec) or {}
  for _, a in ipairs(ssh_args) do table.insert(cmd, a) end
  table.insert(cmd, spec.host)
  -- The path the deploy's probe found core_path to be there, single-quoted,
  -- so the spawn runs the file the deploy replaced and no login shell or
  -- compute node's environment reads it again. With no probe for it in
  -- this Neovim, the remote's sh resolves core_path as the probe does, then
  -- runs it. A core_path the deploy refuses goes as it is.
  local core = spec.core_path or "~/.local/bin/jupynvim-core"
  local r = spec.label and M._core_resolved[spec.label]
  local remote_cmd
  if r and r.host == spec.host and r.core_path == core and M._remote_literal_ok(r.path) then
    remote_cmd = M._sh_quote(r.path)
  else
    remote_cmd = inline_core_word(core) or core
  end
  -- Environment setup before the backend starts (runs INSIDE the slurm step
  -- when one is active, i.e. on the compute node). A login bash sources the
  -- cluster's profile so `module` exists; the backend then inherits the
  -- prepared PATH/env, which kernels, LSP servers, and terminals all reuse.
  -- Its word is quoted for the remote's login shell, whatever this
  -- Neovim's 'shell' is (M._sh_quote).
  --   remote = { psc = { setup_cmd = "module load anaconda3" } }
  local setup = M._resolve(spec.setup_cmd, spec)
  if type(setup) == "string" and setup ~= "" then
    remote_cmd = "bash -lc " .. M._sh_quote(setup .. " && exec " .. remote_cmd)
  end
  -- Slurm wrapping: only honor (a) the :JupynvimUseJob cache or (b) a
  -- static `slurm = "..."` string in the profile. Function-valued slurm
  -- fields are intentionally IGNORED here: calling them from inside the
  -- BufReadCmd that triggered the spawn would block on vim.fn.input with
  -- no visible prompt. For dynamic per-spawn slurm, use :JupynvimUseJob.
  local slurm
  if M._slurm_cache and spec.label and M._slurm_cache[spec.label] then
    slurm = M._slurm_cache[spec.label]
  elseif type(spec.slurm) == "string" and spec.slurm ~= "" then
    slurm = spec.slurm
  end
  if slurm then
    remote_cmd = slurm .. " " .. remote_cmd
  end
  -- The login shell replaces itself with a /bin/sh that runs the command as
  -- its child and exits with the child's status. Were the backend the ssh
  -- session's own process (a plain `exec <command>`), a signal that ends it
  -- (the OOM killer's SIGKILL) would reach the editor as 255: sshd reports
  -- the signal as `exit-signal`, and the OpenSSH client turns every such
  -- report into its own error status, the status of a dropped connection.
  -- Behind the waiting sh the session ends with a status, 128 + n for signal
  -- n (137 for SIGKILL), which the exit message names. `exit $s` keeps sh
  -- from replacing itself with the command.
  --
  -- sh gets the command in the variable JNV_CMD, unsets it (the backend and
  -- its kernels never see it) and evals it, so sh's own command line does
  -- not hold the backend's path: a kill that picks processes by name
  -- (`pkill -f jupynvim-core`) reaches the backend alone, where a signal that
  -- also ended the waiting sh would bring the 255 back. So /bin/sh parses the
  -- command (a `~` or `$HOME` expands there, a setup_cmd's quotes are POSIX),
  -- whichever shell the login shell is; `env` sets the variable in csh and
  -- fish too. The backend inherits sh's stdin, stdout and stderr, which are
  -- ssh's, so no frame is copied. When slurm is involved the child is srun,
  -- which by its documented return value exits 128 + n for a task signal n
  -- ended (and 253 for a step that ran out of memory), so the name holds
  -- there too.
  --
  -- A signal that ends the whole session (the OOM killer taking its cgroup,
  -- `kill -9 -- -<pgid>`) ends this sh as well, so the editor gets the 255 of
  -- a lost connection and the signal is lost with it. The sh therefore keeps
  -- a record of itself while it runs: M._exit_token's file under
  -- $XDG_STATE_HOME/jupynvim/exits ($HOME/.local/state when that is unset),
  -- `run <its pid> <its host's name> <the user slice's oom_kill count>`,
  -- removed when the sh ends by itself (its status then reaches the editor).
  -- The next sh of the same token finds a record that is still there and
  -- prints, on stderr, `jupynvim-prev-exit: <state> <pid>` (rpc.lua reads it,
  -- M._prev_exit names the exit by it): killed when that pid is gone, oom when
  -- the count of kills grew, alive when it still runs (the link dropped and
  -- the old session has not ended yet), elsewhere when the record is from
  -- another host (a cluster's login nodes share the home directory and a new
  -- connection may reach another one, where the old pid says nothing).
  -- Each start sweeps the records older than 7 days, except one of this host
  -- whose sh still runs (a session that has lasted that long keeps its
  -- record). Nothing here fails the start: a directory that cannot be
  -- written keeps no record. The sh traps HUP, INT and TERM with a command (an
  -- ignored signal would stay ignored in the backend and its kernels, and
  -- an ignored SIGINT breaks the kernel interrupt), so a signal to the group
  -- does not end the sh before the backend's own status is known. Only the
  -- sh's own record is removed at its end: a session that ends after a
  -- newer one of the token started (`:JupynvimUseJob` stops the old backend
  -- as the new one starts) leaves the newer one's.
  --
  -- The script is one line for /bin/sh inside the login shell's single
  -- quotes, so no `'`, `\` or `!` (csh and tcsh expand `!` even there, fish
  -- reads `\`) and no newline (csh); every character of it is printable
  -- ASCII (restart_guard2_spec G27 checks the set).
  table.insert(cmd, "exec env JNV_CMD=" .. M._sh_quote(remote_cmd)
    .. " JNV_REC=" .. M._exit_token(spec.label or spec.host) .. " /bin/sh -c '" .. EXIT_WRAPPER .. "'")
  -- and whether something runs in front of the backend (setup_cmd, slurm): the
  -- waiting sh exits with its child's status, so spawn_client still reads a
  -- bare spawn's 127 and 126 as they are
  return cmd, (type(setup) == "string" and setup ~= "") or slurm ~= nil
end

-- Get or spawn the client for an alias.
--   nil / "" / "local"  → the default local backend (M.client)
--   <other>             → looks up M.config.remote[<alias>], spawns via SSH
--                         (or profile.transport_cmd), caches in M.clients
-- Multiple remote aliases coexist: each gets its own subprocess + msgpack
-- session, routed to whichever buffer's `b:jupynvim_alias` matches.
-- The asynchronous verifies in flight (client_for_async), by alias: the
-- callbacks that wait for each.
local verifying = {}

function M.client_for(alias, on_registered)
  if alias == nil or alias == "" or alias == "local" then
    if M.client and M.client.job then return M.client end
    M.client = spawn_client({ locate_core() }, "local", nil, nil, on_registered)
    return M.client
  end
  local existing = M.clients[alias]
  if existing and existing.job then return existing end
  local profile = M.config.remote and M.config.remote[alias]
  if not profile then
    error("jupynvim: no remote profile '" .. alias .. "'")
  end
  -- An asynchronous verify of this alias in flight (a remote open's) is the
  -- one deploy: a synchronous caller (the explorer, a picker, a terminal)
  -- waits for it, as it would for a deploy of its own, then takes its
  -- backend. Two deploys at once would share the release download, the
  -- private copy it is checked from and the remote's upload. The verify's
  -- processes resume it from scheduled callbacks, which this wait runs.
  if verifying[alias] and not in_async() then
    local done = vim.wait(2147483647, function() return verifying[alias] == nil end, 10)
    if not done then error(("jupynvim: %s: interrupted while its backend was being checked"):format(alias), 0) end
    existing = M.clients[alias]
    if existing and existing.job then return existing end
  end
  -- A start made while :JupynvimConnect runs the one it leads to
  -- (connect_start) is that start: its deploy was asked for.
  local asked = M._connecting ~= nil and M._connecting.alias == alias
  if asked then M._connecting.started = true end
  -- Upload the signed release, or a build of your own by opt-in, if the
  -- remote copy is stale. Once per session per alias (cleared on
  -- disconnect). Synchronous so the spawn below uses the fresh binary.
  -- A backend that ended has left routing and had the rule of its exit
  -- applied the moment the exit was known (spawn_client's gone()), so
  -- whatever asks for the backend here, a failed call's callback included,
  -- finds the verify as that exit left it.
  M._binary_verified = M._binary_verified or {}
  if not M._binary_verified[alias] then
    local okp, trusted = guarded(ensure_remote_binary, alias, profile, asked)
    if not okp then
      -- A deploy that raised an error (a tool it runs that could not start,
      -- a bug) is said, in one line that fits, and kept like any deploy
      -- WARN, so a backend that then cannot start shows it again; the
      -- error goes to the log. The spawn goes on with whatever the remote
      -- has.
      local line = ("jupynvim: %s: the backend deploy failed; see the log"):format(alias)
      local short = "jupynvim: backend deploy failed"
      M._deploy_said[alias] = { level = vim.log.levels.WARN, line = line, short = short }
      notice(vim.log.levels.WARN, line, short, ("remote %s: the backend deploy failed: %s"):format(alias, tostring(trusted)))
    end
    -- set when this verify rests on the deploy record alone, with no probe
    M._record_trusted = M._record_trusted or {}
    M._record_trusted[alias] = (okp and trusted == true) and { spawns = {} } or nil
    M._binary_verified[alias] = true
  end
  -- A backend that started for this alias while the verify waited (another
  -- open, the explorer) is the one to use: a second one would take its
  -- place in M.clients and leave it running with nobody to stop it.
  existing = M.clients[alias]
  if existing and existing.job then return existing end
  -- Attach alias as `label` so build_ssh_cmd can find the cached slurm string.
  local spec = vim.tbl_extend("force", {}, profile, { label = alias })
  local cmd, wrapped = M._resolve(spec.transport_cmd, spec), true
  if not cmd then cmd, wrapped = M._build_ssh_cmd(spec) end
  return spawn_client(cmd, alias, M._record_trusted and M._record_trusted[alias], not wrapped, on_registered)
end

-- The backend of an alias, handed to cb(client) once it is there, or
-- cb(nil, err) with what client_for raises. A running backend answers at
-- once; otherwise the verify of the remote binary and the spawn run in a
-- coroutine over vim.system callbacks (M._async), the code client_for runs
-- with its processes waited for, so the editor never waits. Calls for one
-- alias while its verify runs share it: one verify, every cb after it.
-- A local alias spawns as client_for does (that is no wait on a network).
function M.client_for_async(alias, cb)
  local live = M.clients[alias]
  if alias ~= nil and alias ~= "" and alias ~= "local" and live and live.job then
    cb(live)
    return
  end
  local waiters = verifying[alias or "local"]
  if waiters then
    waiters[#waiters + 1] = cb
    return
  end
  waiters = { cb }
  verifying[alias or "local"] = waiters
  M._async(function() return M.client_for(alias) end, function(ok, res)
    verifying[alias or "local"] = nil
    for _, f in ipairs(waiters) do
      if ok then f(res) else f(nil, res) end
    end
  end)
end
M._verifying = verifying   -- exposed for tests

-- Make a remote alias the active session (the explorer, terminal and picker
-- keys follow it), as use_remote does, but without starting its backend:
-- an open of a notebook starts it itself, with no wait. Only a named
-- profile counts, as in use_remote.
function M._activate_remote(alias)
  if alias and M.config.remote and M.config.remote[alias] then M._set_active_alias(alias) end
end

-- Make a remote alias the active session (the explorer, terminal and picker
-- keys follow it) and return its backend, reusing the one :JupynvimConnect
-- started. Accepts either an alias string or a spec table (the latter must
-- include `label` or `host` for lookup). M.client stays the local backend: a
-- notebook goes to the backend its own alias names, never to the one used
-- last, so a remote open no longer sends later local opens to the remote.
function M.use_remote(alias_or_spec)
  local alias, spec
  if type(alias_or_spec) == "string" then
    alias = alias_or_spec
    spec = M.config.remote and M.config.remote[alias]
  else
    spec = alias_or_spec
    alias = spec.label or spec.host
  end
  assert(spec and spec.host, "use_remote: profile not found or missing host")
  -- Only treat named-profile aliases as the "active" explorer target
  -- (one-off user@host specs aren't in M.config.remote).
  if M.config.remote and M.config.remote[alias] then M._set_active_alias(alias) end
  return M.client_for(alias)  -- reuse existing alive client
end

-- Is the ControlMaster for this alias alive?
master_alive = function(alias, profile)
  local cp = control_path(alias)
  if not cp then return false end
  -- `ssh -O check` is local (queries the control socket), fast, no network.
  return sys({ "ssh", "-O", "check", "-o", "ControlPath=" .. cp, profile.host }).code == 0
end

-- Hosts declared in ~/.ssh/config (incl. Include files): the natural home of
-- AWS/GCP boxes (`gcloud compute config-ssh`, ProxyCommand/IAP entries, EC2
-- aliases). Wildcard patterns are skipped. Best-effort parse.
-- Parse ~/.ssh/config (incl. Include files) into { {name, hostname}, ... }.
-- hostname is the block's HostName when present (used for deduping aliases
-- that point at the same machine).
local function ssh_config_hosts_full()
  local entries, seen = {}, {}
  local function parse(path, depth)
    if depth > 3 then return end
    local f = io.open(path, "r")
    if not f then return end
    local block = {}  -- entries from the current Host line, awaiting HostName
    for line in f:lines() do
      local inc = line:match("^%s*[Ii]nclude%s+(.+)$")
      local hs = not inc and line:match("^%s*[Hh]ost%s+(.+)$") or nil
      local hn = not inc and not hs and line:match("^%s*[Hh]ost[Nn]ame%s+(%S+)") or nil
      if inc then
        for _, pat in ipairs(vim.split(inc, "%s+", { trimempty = true })) do
          if not pat:match("^[/~]") then pat = "~/.ssh/" .. pat end
          for _, p in ipairs(vim.fn.glob(vim.fn.expand(pat), true, true)) do
            parse(p, depth + 1)
          end
        end
      elseif hs then
        block = {}
        for _, h in ipairs(vim.split(hs, "%s+", { trimempty = true })) do
          if not h:match("[%*%?!]") and not seen[h] then
            seen[h] = true
            local e = { name = h, hostname = h }
            table.insert(entries, e)
            table.insert(block, e)
          end
        end
      elseif hn then
        for _, e in ipairs(block) do e.hostname = hn end
      end
    end
    f:close()
  end
  parse(vim.fn.expand("~/.ssh/config"), 0)
  table.sort(entries, function(a, b)
    if #a.name ~= #b.name then return #a.name < #b.name end  -- shortest alias first
    return a.name < b.name
  end)
  return entries
end

local function ssh_config_hosts()
  local names = {}
  for _, e in ipairs(ssh_config_hosts_full()) do table.insert(names, e.name) end
  table.sort(names)
  return names
end
M._ssh_config_hosts = ssh_config_hosts  -- exposed for the :JupynvimConnect completion

-- Hosts nobody means as a jupynvim target (git hosting etc) are hidden from the
-- chooser, still accepted if typed explicitly.
local SSH_HOST_NOISE = {
  ["github.com"] = true, ["ssh.github.com"] = true, ["gitlab.com"] = true,
  ["bitbucket.org"] = true, ["codeberg.org"] = true, ["aur.archlinux.org"] = true,
}

-- Interactive connection chooser: configured jupynvim profiles, then hosts
-- from ~/.ssh/config, then "new connection". So AWS + GCP + PSC (and any mix
-- of accounts) coexist: each is one entry; pick or type one on the fly.
-- Build the chooser entries. Profiles first, then ssh-config hosts with the
-- noise removed: git-hosting hosts hidden, aliases pointing at a machine a
-- profile already covers hidden, and multiple aliases for the SAME machine
-- (e.g. `gcp` + gcloud's generated `instance-...` entry) collapsed to the
-- shortest one. Keeps the list to one entry per real target.
-- Filtered, deduped connect targets: { {kind="profile"|"ssh", name=, host=} }.
-- Shared by the chooser AND the :JupynvimConnect tab-completion so both show
-- one entry per real machine.
function M._connect_targets()
  local out = {}
  local profile_hostnames = {}
  local function strip_user(h) return (tostring(h):gsub("^[^@]+@", "")) end
  local names = {}
  for name, _ in pairs(M.config.remote or {}) do table.insert(names, name) end
  table.sort(names)
  for _, name in ipairs(names) do
    local prof = M.config.remote[name]
    profile_hostnames[strip_user(prof.host or "")] = true
    table.insert(out, { kind = "profile", name = name, host = prof.host })
  end
  local seen_machine = {}
  for _, e in ipairs(ssh_config_hosts_full()) do  -- shortest-alias-first order
    local machine = e.hostname or e.name
    if not SSH_HOST_NOISE[e.name]
       and not (M.config.remote or {})[e.name]
       and not profile_hostnames[e.name]
       and not profile_hostnames[machine]
       and not seen_machine[machine] then
      seen_machine[machine] = true
      table.insert(out, { kind = "ssh", name = e.name })
    end
  end
  return out
end

function M._connect_items()
  local items = {}
  for _, t in ipairs(M._connect_targets()) do
    if t.kind == "profile" then
      table.insert(items, {
        label = t.name .. "  (" .. (t.host or "?") .. ")",
        run = function() M.connect(t.name) end,
      })
    else
      table.insert(items, {
        label = "ssh: " .. t.name .. "  (~/.ssh/config)",
        run = function() M.connect_adhoc(t.name) end,
      })
    end
  end
  table.insert(items, {
    label = "new connection (user@host) ...",
    run = function()
      vim.ui.input({ prompt = "user@host: " }, function(host)
        if host and host ~= "" then M.connect_adhoc(vim.trim(host)) end
      end)
    end,
  })
  return items
end

function M.connect_choose()
  local items = M._connect_items()
  vim.ui.select(items, {
    prompt = "jupynvim: connect to",
    format_item = function(it) return it.label end,
  }, function(choice)
    if choice then choice.run() end
  end)
end

-- A session-scoped profile for an arbitrary user@host with no pre-declared
-- profile (alias = sanitized host string) with the default core_path;
-- everything (auto binary upload, explorer, LSP, terminal) works the same.
-- Add it under config.remote to make it permanent. Returns the alias.
function M._adhoc_profile(host)
  local alias = host:gsub("[^%w]+", "_"):gsub("^_+", ""):gsub("_+$", "")
  if alias == "" then alias = "adhoc" end
  M.config.remote = M.config.remote or {}
  if not M.config.remote[alias] then
    M.config.remote[alias] = { host = host, core_path = "~/.local/bin/jupynvim-core" }
    local line = ("jupynvim: session profile %s -> %s; add it to config.remote to keep it"):format(alias, host)
    notice(vim.log.levels.INFO, line, { ("jupynvim: session profile %s"):format(alias), "jupynvim: session profile added" },
      ("session profile %s -> %s for this Neovim; add it to config.remote to keep it"):format(alias, host))
  end
  return alias
end

-- Connect to an arbitrary user@host through a session profile.
function M.connect_adhoc(host)
  M.connect(M._adhoc_profile(host))
end

-- A connection that is back lifts the stub recovery put in place of a backend
-- that could not be restarted (lua/jupynvim/backend/recover.lua): the
-- explorer, the remote language server and :JupynvimOpenRemote then start a
-- backend of their own. The stub is kept for :JupynvimRecover, which retires it
-- so a reference to it reaches the backend that restores the notebooks; those
-- notebooks, and the alias's crash history, stay as they are until then.
local function lift_blocked_stub(alias)
  local stub = M.clients[alias]
  if stub and stub.blocked then
    M._lifted_stubs = M._lifted_stubs or {}
    M._lifted_stubs[alias] = stub
    M.clients[alias] = nil
  end
end

-- Open an interactive SSH ControlMaster session in a terminal split. After
-- you authenticate (password, 2FA, key passphrase), the connection persists
-- as a multiplexed socket. Subsequent :JupynvimOpenRemote calls reuse it
-- without prompting. Similar to VSCode's "Connect to Host" flow.
--
-- Idempotent: if master is already alive, returns early. If a stale socket
-- file exists (master died but file remained), cleans up before reconnecting.
--
-- What :JupynvimConnect leads to once the master answers, at the command:
-- the explorer, and exactly one start of the backend, whose deploy was
-- asked for (it tries a release download that failed less than
-- RELEASE_RETRY_MS ago at once). The explorer's first listing makes that
-- start when it lists now, and says loading while the deploy runs; with
-- the explorer already listed nothing asks for a backend, so the command
-- makes the start itself, and a listing after it reuses that backend. The
-- start is the command's only while this runs (M._connecting): a start
-- that died at once is not made a second time, which would say every
-- notice twice, and no later deploy is taken for an asked one.
local function connect_start(alias)
  local mine = { alias = alias }
  M._connecting = mine
  local ok, err = pcall(M.remote_browse, alias)
  local ok2, err2 = true, nil
  if not mine.started then ok2, err2 = pcall(M.client_for, alias) end
  M._connecting = nil
  if not ok then error(err, 0) end
  if not ok2 then Log.warn(("remote %s: no backend at connect: %s"):format(alias, tostring(err2))) end
end

function M.connect(alias)
  local profile = M.config.remote and M.config.remote[alias]
  if not profile then
    notice(vim.log.levels.ERROR, "jupynvim: no remote profile '" .. tostring(alias) .. "'", "jupynvim: no such remote profile")
    return
  end
  -- Connect always spawns the backend on the login node (no slurm wrap).
  -- File ops, browsing, editing, search, terminal all happen on cheap CPU
  -- resources and don't need a compute allocation. Use :JupynvimUseJob
  -- separately when you want subsequent backend spawns to attach to a
  -- specific slurm job (for kernel execution on GPU/compute nodes).
  local cp = control_path(alias)
  if master_alive(alias, profile) then
    -- Already connected. Restart the backend so an explicit :JupynvimConnect
    -- always picks up a fresh binary: stop the (possibly stale) backend
    -- process and clear the per-session upload guard, so the start this
    -- command makes (connect_start) re-verifies/uploads and respawns. The
    -- ControlMaster (auth) stays up, so no re-auth. Without this, a backend
    -- started before a rebuild keeps serving old code ("unknown method
    -- 'run'"). A blocked stub (the recovery gave up on the alias) goes first,
    -- with its bookkeeping: the block below would drop it from M.clients
    -- without it.
    lift_blocked_stub(alias)
    local existing = M.clients[alias]
    if existing then pcall(function() existing:stop() end); M.clients[alias] = nil end
    if M._binary_verified then M._binary_verified[alias] = nil end
    -- and a home the old one could not say is asked of the new one
    M._remote_homes[alias] = nil
    M._deploy_said[alias] = nil
    connect_start(alias)
    return
  end
  -- Clean up stale socket file if any (master died without cleanup)
  vim.fn.system({ "rm", "-f", cp })

  -- -N: no remote command, just hold the connection open for multiplexing.
  -- ControlMaster=yes: create the socket. ControlPersist=4h: keep it for 4
  -- hours after the foreground exits (ssh detaches to background after auth).
  local args = { "ssh", "-N",
                 "-o", "ControlMaster=yes",
                 "-o", "ControlPath=" .. cp,
                 "-o", "ControlPersist=4h" }
  local ssh_args = M._resolve(profile.ssh_args, profile) or {}
  for _, a in ipairs(ssh_args) do table.insert(args, a) end
  table.insert(args, profile.host)
  local term_buf
  vim.cmd("botright 15split")
  vim.cmd("enew")
  term_buf = vim.api.nvim_get_current_buf()
  local auth_win = vim.api.nvim_get_current_win()
  vim.bo[term_buf].buflisted = false  -- keep the auth terminal out of the bufferline
  -- The split's own bar says what to do there: with 'showmode' (the
  -- default) the message line shows -- TERMINAL -- for as long as the split
  -- is in terminal mode, so a notice there is never seen. The split may be
  -- gone by the time its auth ends (closed by hand): then there is no bar.
  local function bar(long, short)
    pcall(function()
      -- the bar is a space and the text: the long form only when both fit
      local text = vim.fn.strdisplaywidth(" " .. long) <= vim.api.nvim_win_get_width(auth_win) and long or short
      vim.wo[auth_win].winbar = (" " .. text):gsub("%%", "%%%%")
    end)
  end
  bar(("jupynvim: authenticate %s here; press i if you clicked away"):format(alias),
    ("authenticate %s here; press i to type"):format(alias))
  -- termopen() was deprecated in 0.11. term=true is the same call underneath:
  -- same pty, same on_exit signature, same exit code. The pty matters here,
  -- the password and Duo prompts only appear on a real tty.
  vim.fn.jobstart(args, {
    term = true,
    on_exit = function(_, code)
      vim.schedule(function()
        -- Always close the auth terminal on clean exit (code 0). With
        -- ControlPersist, the ssh foreground exits as soon as the master
        -- forks to background, and that's the success signal. If auth
        -- actually failed, code != 0 and we leave the terminal up.
        if code == 0 then
          if term_buf and vim.api.nvim_buf_is_valid(term_buf) then
            -- Close the auth split's WINDOW first: deleting only the buffer
            -- leaves the window open on a fresh [No Name] buffer (the stray
            -- bottom strip after login).
            for _, w in ipairs(vim.api.nvim_list_wins()) do
              if vim.api.nvim_win_get_buf(w) == term_buf
                 and #vim.api.nvim_list_wins() > 1 then
                pcall(vim.api.nvim_win_close, w, true)
              end
            end
            pcall(vim.api.nvim_buf_delete, term_buf, { force = true })
          end
          -- Poll briefly for master to appear (FSEvent race after fork).
          local deadline
          local function check()
            if master_alive(alias, profile) then
              notice(vim.log.levels.INFO, "jupynvim: " .. alias .. " connected", "jupynvim: connected")
              lift_blocked_stub(alias)
              -- The same restart as on a live master: a backend that
              -- answered and then died with the old master left its
              -- verify standing, one started while the login waited set
              -- it, and one still running (a connection of its own) would
              -- serve on, so without this the deploy of this asked-for
              -- connect, and its retry of a failed download, would not
              -- come.
              local existing = M.clients[alias]
              if existing then pcall(function() existing:stop() end); M.clients[alias] = nil end
              if M._binary_verified then M._binary_verified[alias] = nil end
              -- and a home the old one could not say is asked of the new one
              M._remote_homes[alias] = nil
              connect_start(alias)
            elseif vim.uv.hrtime() < deadline then
              vim.defer_fn(check, 200)
            else
              notice(vim.log.levels.WARN, "jupynvim: " .. alias .. " auth exited 0 but master not detected",
                "jupynvim: no ssh master after the auth",
                ("remote %s: the auth terminal exited 0, but no ControlMaster answered at %s within 3 s"):format(
                  alias, tostring(cp)))
            end
          end
          -- The explorer, the deploy and their notices wait until the
          -- terminal mode the password was typed in has ended: leaving it
          -- clears the message line, which would wipe their notices. A
          -- timer goes ahead anyway should that mode change not come.
          local started = false
          local function start()
            if started then return end
            started = true
            deadline = vim.uv.hrtime() + 3e9  -- 3 seconds
            check()
          end
          if vim.api.nvim_get_mode().mode == "t" then
            vim.api.nvim_create_autocmd("ModeChanged", { pattern = "t:*", once = true,
              callback = function() vim.schedule(start) end })
            vim.defer_fn(start, 1000)
          else
            start()
          end
        else
          bar(("jupynvim: %s connect failed (code=%s); :q closes this split"):format(alias, tostring(code)),
            ("jupynvim: connect failed (code=%s)"):format(tostring(code)))
          notice(vim.log.levels.WARN, "jupynvim: " .. alias .. " connect failed (code=" .. code .. ")",
            "jupynvim: connect failed (code=" .. code .. ")")
        end
      end)
    end,
  })
  -- Drop straight into terminal-insert mode so the password prompt is
  -- immediately typeable. Without this the split is in NORMAL mode: keys do
  -- vim motions, nothing reaches ssh, and the prompt looks frozen.
  vim.cmd("startinsert")
  -- for :messages, and on the message line with 'noshowmode'
  notice(vim.log.levels.INFO, ("jupynvim: authenticate %s in the split below (press i to type)"):format(alias),
    { ("jupynvim: authenticate %s below"):format(alias), "jupynvim: authenticate below" })
end

-- How long :JupynvimUseJob waits for the backend it starts in the job to
-- answer before it opens the explorer anyway (the time an open gives a remote
-- backend's first answer). Read at each :JupynvimUseJob.
M._use_job_wait_ms = 30000

-- Runs on_up once cl, the backend :JupynvimUseJob started for alias, has
-- answered, or when M._use_job_wait_ms has passed with it still starting (the
-- explorer then waits for it). Nothing when it exits first, or when another
-- backend took its place: its exit said why it did not start
-- (lua/jupynvim/backend/recover.lua), and the explorer would only start
-- another through the same job. Never blocks, and never decides on the state
-- the backend is in when its start returns: srun through ssh can take seconds
-- to start a backend in a job or to refuse the job, longer than anything the
-- start waits for. on_wait, when given, runs at once when there is a wait (the
-- backend has neither answered nor exited yet), so the user hears something
-- while it lasts.
local function when_answered(alias, cl, on_up, on_wait)
  if type(cl) ~= "table" or cl.blocked then return on_up() end
  if cl.dead then return end
  if cl.heard then return on_up() end
  local timer = vim.uv.new_timer()
  if not timer then return on_up() end
  if on_wait then on_wait() end
  local deadline = vim.uv.hrtime() + math.max(0, tonumber(M._use_job_wait_ms) or 0) * 1e6
  timer:start(50, 50, function()
    if not (cl.heard or cl.dead or vim.uv.hrtime() >= deadline) then return end
    if not timer:is_closing() then timer:stop(); timer:close() end
    vim.schedule(function()
      if cl.dead or M.clients[alias] ~= cl then return end
      on_up()
    end)
  end)
end

-- Where the next backend of an alias runs after :JupynvimUseJob, as
-- _build_ssh_cmd wraps it: in the job; with no job id (the clear form, which
-- :JupynvimUseJob <alias> passes as "") under the profile's own `slurm`
-- command when it has one, else on the login node. Returns the end of the
-- line that says where the alias runs, the words for the line said while its
-- backend starts, and the short form of the first (the notice's narrower
-- forms).
local function job_place(profile, jobid)
  if jobid and jobid ~= "" then
    return "job " .. jobid, "in job " .. jobid, "job " .. jobid
  end
  if type(profile.slurm) == "string" and profile.slurm ~= "" then
    local desc = "the profile's slurm command (" .. profile.slurm .. ")"
    return desc, "with " .. desc, "the profile's slurm command"
  end
  return "login node (no slurm)", "on the login node", "login node"
end

-- Whether s is a job id Slurm takes: digits, with an array task (4096_7) or a
-- heterogeneous component (4096+1) after them.
function M._is_job_id(s)
  return type(s) == "string" and (s:match("^%d+$") ~= nil or s:match("^%d+_%d+$") ~= nil or s:match("^%d+%+%d+$") ~= nil)
end

-- Explicitly route future backend spawns for an alias through an existing
-- slurm job (so kernels land on the compute node you've already allocated).
-- Without this, backends spawn on the login node (or under the profile's own
-- `slurm` command).
--
--   :JupynvimUseJob psc 40962291  -- attach to running job
--   :JupynvimUseJob psc           -- clear; back to login node (or the profile's slurm)
--
-- From Lua, nil, false and "" clear the job the same way.
--
-- Takes effect on the NEXT backend spawn for that alias. If a backend is
-- already running, run :JupynvimReconnect <alias> (TODO) or restart nvim.
function M.use_job(alias, jobid)
  -- A number from a config or script is taken as its digits when it is a whole
  -- number below 2^53 (where a double stops being exact); any other number is
  -- refused below like any other word that is not a job id.
  if type(jobid) == "number" and jobid >= 0 and jobid < 2 ^ 53 and jobid == math.floor(jobid) then
    jobid = string.format("%d", jobid)
  end
  -- false is no job, as nil is (`use_job(alias, in_job and id)` outside a job):
  -- it clears the job like the released version did. true and a table stay
  -- refused below.
  if jobid == false then
    jobid = nil
  end
  -- A word that is not a Slurm job id is a usage error that touches nothing:
  -- the backend that runs stays, nothing starts, the cache is as it was. The
  -- remote /bin/sh evals the srun words, so what is not a job id (the
  -- placeholder of a hint typed as written, `1;2`) would be read as shell
  -- syntax there.
  if jobid ~= nil and jobid ~= "" and not M._is_job_id(jobid) then
    M._say_own(M._use_job_usage_text(jobid), vim.log.levels.ERROR)
    return
  end
  local profile = M.config.remote and M.config.remote[alias]
  if not profile then
    notice(vim.log.levels.ERROR, "jupynvim: no remote profile '" .. tostring(alias) .. "'", "jupynvim: no such remote profile")
    return
  end
  M._slurm_cache = M._slurm_cache or {}
  if not jobid or jobid == "" then
    M._slurm_cache[alias] = nil
  else
    -- --unbuffered is critical: without it srun block-buffers the task's
    -- stdout when it's a pipe (our case, no TTY), so the backend's
    -- length-prefixed msgpack response frames sit in srun's buffer and
    -- never reach the frontend → every RPC times out. --unbuffered
    -- forwards task output immediately. The id is one word for the remote
    -- shell, in single quotes (it has only digits, "_" and "+").
    M._slurm_cache[alias] = string.format("srun --jobid=%s --overlap --unbuffered", M._sh_quote(jobid))
  end
  local desc, place, brief = job_place(profile, jobid)
  -- the short forms: with the alias, then without it, the job id whole
  local now_on = { ("jupynvim: %s -> %s"):format(alias, brief), ("jupynvim: now on %s"):format(brief) }

  -- Tear down any existing backend for this alias so the new slurm wrap takes effect.
  -- The stub that stands in for a backend that could not be restarted (its job
  -- ended) is parked instead, for :JupynvimRecover to retire (lift_blocked_stub).
  local existing = M.clients[alias]
  if existing and existing.blocked then
    lift_blocked_stub(alias)
  elseif existing and existing.job then
    pcall(function() existing:stop() end)
    M.clients[alias] = nil
  end
  -- the next backend is asked its home again
  M._remote_homes[alias] = nil

  -- If there's no live SSH master, do a full connect (auth terminal + spawn);
  -- otherwise just spawn the backend through the existing master.
  if not master_alive(alias, profile) then
    -- this notice first: the connect's own, which says where to type the
    -- password, comes last (in :messages, and on the message line with
    -- 'noshowmode')
    local connecting = ("jupynvim: %s -> %s (connecting)"):format(alias, desc)
    notice(vim.log.levels.INFO, connecting, now_on, connecting)
    M.connect(alias)  -- async: prompts auth, opens browser when ready
    return
  end

  -- Master is alive: spawn backend and refresh browser
  local ok, cl = pcall(M.client_for, alias)
  if not ok then
    notice(vim.log.levels.WARN, "jupynvim: " .. alias .. " respawn failed; try :JupynvimConnect " .. alias,
      ("jupynvim: %s respawn failed"):format(alias),
      ("remote %s: the backend for %s did not start: %s"):format(alias, desc, tostring(cl)))
    return
  end
  -- The explorer, and the line that says the alias runs in the job, wait for
  -- the backend's first answer. One that does not start through this job (one
  -- that ended, a wrong id) says why and what to do instead.
  when_answered(alias, cl, function()
    -- New backend → the cached tree is stale; drop it and (re)open the explorer.
    require("jupynvim.remote.explorer").reset(alias)
    M._set_active_alias(alias)
    M.remote_browse(alias)
    local now = ("jupynvim: %s -> %s"):format(alias, desc)
    notice(vim.log.levels.INFO, now, now_on, now)
  end, function()
    -- said at once while it starts; it does not claim the alias runs there
    -- (a job that ended or a wrong id is refused only now)
    -- the last form keeps the job id whole at 50 columns; the whole line, which names the slurm command
    -- the short forms leave out, is in the log
    local starting = ("jupynvim: starting the %s backend %s"):format(alias, place)
    notice(vim.log.levels.INFO, starting,
      { ("jupynvim: starting the backend %s"):format(place), ("jupynvim: starting %s"):format(place) }, starting)
  end)
end

-- ---------- a remote file written over ssh ----------

-- The script of M._remote_save: one line for /bin/sh, inside the login shell's
-- single quotes like the wrapper of _build_ssh_cmd (so no ', no \, no ! and
-- no newline, and only printable ASCII). The path comes in the variable
-- JNV_P, never spliced into the script.
--
-- It prints the old file framed, `jupynvim-old <bytes>` and then the bytes
-- (`-1` and nothing when there is no regular readable file), so the editor can
-- read the file's own form; then it reads the new bytes, framed by their count
-- on a line of their own, from stdin to its end into a temporary file, and
-- replaces the file only when that file holds exactly the count: a link that
-- drops while the bytes are sent leaves the file whole. A file that a rename
-- would not give back as it is (a symbolic link, another name for it, another
-- owner's, a folder that cannot be written to, or a mode it cannot tell) is
-- written in place from the finished temporary file (made where mktemp makes
-- one, in $TMPDIR or the system's temp dir), as the backend writes it; any
-- other file is replaced by a rename of a temporary file made next to it,
-- which takes the old mode. A read-only file in a writable folder is
-- therefore replaced and keeps its mode; in a read-only folder it cannot be
-- written and the exit status is not 0. "/~" and "/~/x" are the home, spelled
-- out as the backend spells it ($HOME). The temporary file goes on every end.
local SAVE_SCRIPT = table.concat({
  't=; cl() { [ -z "$t" ] || rm -f -- "$t" 2>/dev/null; }; trap cl EXIT; trap "exit 1" HUP INT TERM',
  'p=$JNV_P; unset JNV_P; case $p in /~) p=$HOME;; /~/*) p=$HOME/${p#/~/};; esac',
  'r=$(realpath -- "$p" 2>/dev/null) && [ -n "$r" ] && p=$r',
  'd=$(dirname -- "$p")',
  'if [ -e "$p" ]; then [ -f "$p" ] || { echo "not a regular file: $p" >&2; exit 2; }; fi',
  'if [ -f "$p" ] && [ -r "$p" ]; then echo "jupynvim-old $(wc -c < "$p")"; cat -- "$p"; else echo "jupynvim-old -1"; fi',
  'IFS= read -r n && [ "$n" -ge 0 ] 2>/dev/null || exit 3',
  'm=; h=; if [ -f "$p" ]; then m=$(stat -c %a -- "$p" 2>/dev/null || stat -f %Lp -- "$p" 2>/dev/null); '
    .. 'h=$(stat -c %h -- "$p" 2>/dev/null || stat -f %l -- "$p" 2>/dev/null); fi',
  'k=1; [ -n "$m" ] || k=0; [ "$h" = 1 ] || k=0; [ -w "$d" ] || k=0; [ -L "$p" ] && k=0; '
    .. 'if [ -f "$p" ]; then [ -O "$p" ] || k=0; fi',
  'if [ "$k" = 1 ]; then t=$(mktemp "$d/.jupynvim-save.XXXXXX" 2>/dev/null); '
    .. 'else t=$(mktemp 2>/dev/null); fi; [ -n "$t" ] || exit 4',
  'cat > "$t" || exit 5',
  'c=$(wc -c < "$t"); c=${c##* }; [ "$c" = "$n" ] || exit 6',
  'if [ "$k" = 1 ]; then chmod "$m" "$t" && mv -f -- "$t" "$p" || exit 7; else cat "$t" > "$p" || exit 8; fi; exit 0',
}, "; ")
M._SAVE_SCRIPT = SAVE_SCRIPT   -- exposed for tests

-- How long a remote save may take in all (ssh's connect and handshake have
-- ConnectTimeout=10 of their own); read at each save.
M._remote_save_ms = 30000

-- The first line of s, at most 120 bytes.
local function first_line(s)
  return RPC.cut_utf8(tostring(s or ""):match("^[^\r\n]*"), 120)
end

-- Writes the file at `path` on the host of the remote profile `alias`, over
-- one ssh channel with no backend: ssh_base (BatchMode=yes: a host that wants
-- a password fails instead of asking, and never reaches the terminal), the
-- alias's control socket when a master is up (one is not needed), the
-- profile's ssh_args and its host, always the login host, never srun, even
-- when a Slurm job is cached. SAVE_SCRIPT prints the old file and
-- `encode(body)` makes the new bytes from it (body is the old file's bytes, or
-- nil when there is none), which are sent framed by their count. Waits (the
-- editor's loop keeps running) at most `ms` in all (M._remote_save_ms by
-- default); a process that is still running then is killed. Returns true, or
-- nil and why. Nothing is written unless every byte arrived.
function M._remote_save(alias, path, encode, ms)
  local profile = M.config.remote and M.config.remote[alias]
  if type(profile) ~= "table" or type(profile.host) ~= "string" or profile.host == "" then
    return nil, "no profile with a host"
  end
  -- a custom transport has no ssh channel to write through
  if profile.transport_cmd then return nil, "the profile's transport is not ssh" end
  ms = tonumber(ms) or M._remote_save_ms
  local cmd = ssh_base(control_path(alias), nil)
  local spec = vim.tbl_extend("force", {}, profile, { label = alias })
  local aok, args = pcall(M._resolve, spec.ssh_args, spec)
  for _, a in ipairs(aok and type(args) == "table" and args or {}) do cmd[#cmd + 1] = a end
  cmd[#cmd + 1] = profile.host
  cmd[#cmd + 1] = "exec env JNV_P=" .. M._sh_quote(path) .. " /bin/sh -c '" .. SAVE_SCRIPT .. "'"

  local deadline = vim.uv.hrtime() + ms * 1e6
  local function left() return math.max(0, (deadline - vim.uv.hrtime()) / 1e6) end
  local chunks, exited, code, stderr = {}, false, nil, ""
  local sok, obj = pcall(vim.system, cmd, {
    stdin = true,
    stdout = function(_, data) if data then chunks[#chunks + 1] = data end end,
  }, function(res)
    exited, code, stderr = true, res.code, res.stderr or ""
  end)
  if not sok or not obj then return nil, "ssh did not start: " .. first_line(obj) end
  local function kill()
    pcall(obj.kill, obj, 9)
    pcall(obj.wait, obj, 2000)
  end
  local function ended()
    local line = first_line(stderr)
    local how = code == 255 and "ssh could not reach the host" or ("exit status " .. tostring(code))
    return how .. (line ~= "" and (": " .. line) or "")
  end

  -- the old file, framed: a line `jupynvim-old <bytes>` and the bytes. What a
  -- shell startup file printed before it is skipped.
  local MARK = "jupynvim-old "
  local text = ""
  local answer
  local function parse()
    if #chunks > 0 then
      text = text .. table.concat(chunks)
      chunks = {}
    end
    local at = text:sub(1, #MARK) == MARK and 1 or (text:find("\n" .. MARK, 1, true) or -1) + 1
    if at < 1 then return nil end
    local nl = text:find("\n", at, true)
    if not nl then return nil end
    local n = tonumber(vim.trim(text:sub(at + #MARK, nl - 1)))
    if n == nil then return { bad = true } end
    if n < 0 then return { body = nil } end
    if #text - nl < n then return nil end
    return { body = text:sub(nl + 1, nl + n) }
  end
  vim.wait(left(), function()
    answer = answer or parse()
    return answer ~= nil or exited
  end, 5)
  answer = answer or parse()
  if not answer then
    local why = exited and ended() or ("no answer within " .. math.floor(ms / 1000) .. " s")
    kill()
    return nil, why
  end
  if answer.bad then
    kill()
    return nil, "the host's answer is not the save script's"
  end

  local eok, data = pcall(encode, answer.body)
  if not eok or type(data) ~= "string" then
    kill()
    return nil, "the notebook could not be encoded: " .. first_line(data)
  end
  pcall(obj.write, obj, #data .. "\n" .. data)
  pcall(obj.write, obj, nil)
  vim.wait(left(), function() return exited end, 5)
  if not exited then
    kill()
    return nil, "no end within " .. math.floor(ms / 1000) .. " s"
  end
  if code ~= 0 then return nil, ended() end
  return true
end

-- Tear down the ControlMaster socket for an alias, forcing the next
-- :JupynvimOpenRemote to re-authenticate.
function M.disconnect(alias)
  local profile = M.config.remote and M.config.remote[alias]
  -- ssh-config aliases (ad-hoc connects) have no declared profile, and the
  -- control master survives nvim restarts (ControlPersist), so disconnect
  -- must work without having connected THIS session: the alias itself is a
  -- valid ssh destination.
  if not profile then
    profile = { host = alias }
  end
  local cp = control_path(alias)
  if not cp then return end
  vim.fn.system({ "ssh", "-O", "exit", "-o", "ControlPath=" .. cp, profile.host })
  vim.fn.system({ "rm", "-f", cp })  -- always clean up file even if -O exit failed
  -- Drop the backend client + cached explorer tree; revert explorer to local.
  local cl = M.clients[alias]
  if cl then
    -- the notebooks on it wait for a connection; nothing starts it again
    cl.detach_only = M._disconnected_text(alias)
    pcall(function() cl:stop() end)
    M.clients[alias] = nil
  end
  pcall(function() require("jupynvim.remote.explorer").reset(alias) end)
  if M._active_alias == alias then M._set_active_alias(nil) end
  M._session_cwd[alias] = nil
  M._resolved_home[alias] = nil
  M._remote_homes[alias] = nil
  if M._binary_verified then M._binary_verified[alias] = nil end
  M._deploy_said[alias] = nil
  M._core_resolved[alias] = nil
  M._core_spawns[alias] = nil
  -- and the next connect checks the remote binary again
  pcall(M._deploy_record_clear, alias)
  notice(vim.log.levels.INFO, "jupynvim: " .. alias .. " control socket closed", "jupynvim: " .. alias .. " disconnected")
end

-- Open the tree-style remote file explorer (lua/jupynvim/remote_explorer.lua)
-- for `alias`, rooted at `subpath` (default remote $HOME). snacks/LazyVim-style
-- sidebar: icons + indented tree, <CR>/l expand-or-open, h collapse, a/d/r
-- create/delete/rename, R refresh, q close. Notebooks open via the notebook
-- flow; other files via the jupynvim:// URI scheme.
function M.remote_browse(alias, subpath, opts)
  local profile = M.config.remote and M.config.remote[alias]
  if not profile then
    notice(vim.log.levels.ERROR, "jupynvim: no remote profile '" .. tostring(alias or "?") .. "'",
      "jupynvim: no such remote profile")
    return
  end
  -- Custom transports (transport_cmd) don't use an SSH ControlMaster; the
  -- master check only applies to plain ssh profiles. A backend that runs for
  -- the alias is a working connection already (key login needs no master),
  -- so the check is only for when none runs.
  local live = M.clients[alias]
  if not profile.transport_cmd and not (live and live.job) and not master_alive(alias, profile) then
    notice(vim.log.levels.WARN, "jupynvim: " .. alias .. " not connected; run :JupynvimConnect " .. alias .. " first",
      "jupynvim: " .. alias .. " not connected")
    return
  end
  M._set_active_alias(alias)
  -- Pass nil (not "~") when no subpath: the explorer then KEEPS its current root
  -- across a close/reopen toggle (only a first-ever open with no state falls
  -- back to "~"). Passing "~" here reset a :JupynvimRemoteCd'd root every toggle.
  local subroot = (subpath ~= nil and subpath ~= "") and subpath or nil
  require("jupynvim.remote.explorer").open(alias, subroot, opts)
end
end

return Connect
