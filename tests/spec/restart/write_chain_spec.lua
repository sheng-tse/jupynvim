-- A failed write of a notebook or of a jupynvim:// file stops the rest of the
-- typed command line or mapping, as a failed write of a plain file does, and
-- never stops the writes of other buffers in a write-all. A write that no typed
-- line or key drives (an autosave on another event, a timer) and a write while
-- Neovim starts interrupt nothing.
--
-- Run by tests/run_all.sh like the other restart specs (-c luafile); the spec
-- needs an editor that has entered (v:vim_did_enter is 1), and a script run
-- with -c is still starting up, so it runs itself again with `nvim -l` and
-- passes the output and the verdict on. A failing notebook is a remote notebook whose backend cannot come back
-- (the copy and the buffer left modified); a failing jupynvim:// file is one
-- whose alias answers fs_write with an error. Lines are typed through
-- nvim_feedkeys(..., "tx"), as a person types them.
--
--   W1  :w | lua ..., :w | q!, :silent w | q!: the rest does not run, the
--       buffer keeps its edits, one ERROR after the write, no "Error in
--       BufWriteCmd"; also the other places a write says its error (a save
--       the backend refuses, a notebook whose file could not be read)
--   W1q :confirm wqa on the failing buffer does not quit the editor
--   W2  the mapping :w<CR>:lua ...<CR> and :w<CR>:q!<CR>
--   W3  :wa | lua ... with a failing buffer first, in the middle, last, from a
--       plain buffer, with a live notebook before it: every other buffer is
--       written, the rest does not run
--   W4  writes that work (a live notebook, a live jupynvim:// buffer) go on
--   W5  the record of a write-all is cleared when the loop goes idle, and a
--       later working :w | lua runs its lua
--   W6  pcall(vim.cmd, "write") on the failing buffer, run by a typed line, is
--       false and the edits stay; run by nothing (a script, no key read since
--       the loop was idle) it raises nothing and says its ERROR
--   W7  :wq and W8 :x do not quit and keep the edits
--   W9  a nested autosave on FocusLost, BufLeave, InsertLeave, TextChanged and
--       CursorHold, also under a typed line: no interrupt reaches its code,
--       the event's other autocommands run
--   W10 a timer autosave (vim.defer_fn, vim.fn.timer_start, vim.schedule, a
--       job's on_exit, a timer a key armed) raises nothing
--   W12 <Cmd>w<CR><Cmd>...<CR>: the rest does not run
--   W13 a Lua callback mapping: vim.cmd.w() raises, what follows never runs
--   W15 a child nvim --headless <file> -c w -c "qa!" under an alarm reaches qa!
--   W16 a save mapping pressed in Insert, Replace or Command-line mode leaves
--       the editor in that mode: the rest of the mapping does not run, the
--       text typed after it goes in; Visual and Select mode stay too, and a
--       Lua callback mapping's vim.cmd.w() raises in Insert mode
--   W16b the keys run out right after a failed write in Insert mode
--       (nvim_feedkeys with "x", :normal): the editor goes on, the mapping's
--       last key is dropped
--   W17 the test of the last row: Neovim draws a line of its own over it in
--       Insert, Replace, Virtual Replace, Visual and Select mode, after CTRL-O
--       from Insert mode and while a register is recorded; not in Normal or
--       Command-line mode, with 'showmode' off, 'cmdheight' 0 or 2, or a UI
--       that draws messages itself
--   W18 what a key-driven write says at WARN or above, where that row is
--       covered, is said after the write with a newline at its end (Neovim
--       holds it under its prompt), for the notebook, a jupynvim:// file whose
--       write fails and one whose backend cannot answer (an ERROR, H0747);
--       not where the row is not covered (also when it no longer is as the
--       line is said), for a write no key drives, for a notifier in place of
--       vim.notify, or for a typed line in Normal mode; a WARN said on the way
--       is said at once where the row is not covered and kept with the
--       write's ERROR where it is; what one write kept is said at the highest
--       level kept
--
-- Requires a built backend (JUPYNVIM_TEST_CORE overrides its path) and a
-- python with ipykernel. JNV_RESTART_CASES (first words of case names) runs
-- only those cases; JNV_RESTART_FROM, JNV_RESTART_BEFORE and
-- JNV_RESTART_LIST=1 run a part or list the cases (H.part()). Exits 0 when
-- every check passes. Every process it starts is stopped by its own pid.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path

if vim.v.vim_did_enter ~= 1 then
  -- Started the way the runner of tests/lib/restart/restart_parts.sh starts a
  -- spec (-c luafile): the editor is still starting, and a write during
  -- startup interrupts nothing (D56), so nothing below could show the chain
  -- stopping. The spec runs again in an editor that has entered (nvim -l),
  -- under its own alarm, and its output and verdict are passed on.
  if vim.env.JNV_WRITE_CHAIN_CHILD == "1" then
    io.write("FAIL W0 the spec's own editor has not entered (v:vim_did_enter is " .. tostring(vim.v.vim_did_enter) .. ")\n")
    vim.cmd("cquit 1")
    return
  end
  local self = debug.getinfo(1, "S").source:gsub("^@", "")
  local res = vim.system({ "perl", "-e", "alarm 280; exec @ARGV", vim.v.progpath, "--headless", "-u", "NONE", "-l", self },
    { text = true, env = { JNV_WRITE_CHAIN_CHILD = "1" } }):wait()
  io.write(res.stdout or "")
  io.write(res.stderr or "")
  io.flush()
  if (res.signal or 0) ~= 0 then
    io.write("FAIL W0 the spec's own editor was stopped by signal " .. tostring(res.signal) .. "\n")
    vim.cmd("cquit 1")
  end
  vim.cmd(res.code == 0 and "qa!" or ("cquit " .. tostring(res.code)))
  return
end

local G = require("lib.restart.restart_guard")
local H, J, NB, dir, chk, info, need, case = G.H, G.J, G.NB, G.dir, G.chk, G.info, G.need, G.case
local ERROR, notes, CORE = G.ERROR, G.notes, G.CORE
local blocked, notice_of, level_since = G.blocked, G.notice_of, G.level_since
local open_nb, open_fake, set_source, strike_client, wait_kernel = G.open_nb, G.open_fake, G.set_source, G.strike_client, G.wait_kernel

-- Neovim's own notify, kept: the lines a write says reach the message area
-- (:messages) as they would for a person, and are counted too. The forwarder
-- is made from a chunk named as Neovim's function is, so the editor fits its
-- lines to the message area as it does for Neovim's own notify.
G.restore_notify()
local real_notify = vim.notify
do
  local src = debug.getinfo(real_notify, "S").source
  local make = load("return function(msg, level) return _G.__w_forward(msg, level) end", src)
  _G.__w_forward = function(msg, level)
    notes[#notes + 1] = { msg = tostring(msg), level = level }
    return real_notify(msg, level)
  end
  vim.notify = make()
end

local WGRP = vim.api.nvim_create_augroup("jnv_w_spec", { clear = true })

-- what the editor's Lua log gained after `offset` bytes
local LUALOG = require("jupynvim.log").path()
local function size_of(path)
  local st = type(path) == "string" and vim.uv.fs_stat(path) or nil
  return st and st.size or 0
end
local function log_from(offset)
  local f = io.open(LUALOG, "rb")
  if not f then return "" end
  f:seek("set", offset or 0)
  local s = f:read("*a")
  f:close()
  return s or ""
end

-- ── the world: plain buffers, a live notebook, a failing notebook ───────────
-- Buffer numbers decide the order a write-all writes in, so they are made in
-- the order the cases need: Pa, Pb (plain), L (a live notebook), F (the
-- failing notebook), Pc, Pd (plain), U (a jupynvim:// file whose write fails).
local WORLD

local function plain(name)
  local path = dir .. "/w-" .. name .. ".txt"
  vim.fn.writefile({ "old " .. name }, path)
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  vim.bo[buf].buflisted = true
  return { name = name, path = path, buf = buf }
end

local function uri_buffer(alias, name)
  local path = dir .. "/w-" .. name .. ".txt"
  vim.fn.writefile({ "old " .. name }, path)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, "jupynvim://" .. alias .. path)
  vim.bo[buf].buftype = "acwrite"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "old " .. name })
  vim.bo[buf].modified = false
  vim.b[buf].jupynvim_alias = alias
  vim.b[buf].jupynvim_remote_path = path
  return { name = name, path = path, buf = buf }
end

local function world_ok(w)
  if not w then return false end
  for _, k in ipairs({ "pa", "pb", "pc", "pd", "u" }) do
    if not vim.api.nvim_buf_is_valid(w[k].buf) then return false end
  end
  return vim.api.nvim_buf_is_valid(w.l.buf) and NB.get(w.l.buf) ~= nil and vim.api.nvim_buf_is_valid(w.f.buf)
    and NB.get(w.f.buf) ~= nil and blocked(w.f.nb)
end

local function world()
  if world_ok(WORLD) then return WORLD end
  G.reset_world()
  local w = {}
  w.pa, w.pb = plain("pa"), plain("pb")
  w.l = open_nb("w-live")
  w.f = open_fake("w-fail")
  need("W world: the failing notebook's kernel starts", wait_kernel(w.f.nb), tostring(w.f.nb.kernel_error))
  J.config.remote.fake.transport_cmd = { "/usr/bin/false" }
  strike_client(J.clients.fake)
  need("W world: the failing notebook is blocked", H.wait(15000, function() return blocked(w.f.nb) end), notice_of(w.f.nb))
  set_source(w.f.nb, "c2", "y = 2  # w edit")
  J._sync_model(w.f.nb)
  w.pc, w.pd = plain("pc"), plain("pd")
  w.u = uri_buffer("fake", "uri")
  WORLD = w
  return w
end

-- What answers for the alias of a jupynvim:// file while fn runs: fs_write
-- fails, as a link that dropped does.
local function with_failing_uri(fn)
  local orig = J.client_for
  J.client_for = function()
    return { call_sync = function(_, method)
      if method == "fs_write" then return "the link to fake is down" end
      return nil, {}
    end }
  end
  local ok, err = pcall(fn)
  J.client_for = orig
  if not ok then error(err, 0) end
end

-- ── helpers ─────────────────────────────────────────────────────────────────
local function keys(s) return vim.api.nvim_replace_termcodes(s, true, false, true) end

-- Types a line and Enter as a person does.
local function typed(line)
  vim.api.nvim_feedkeys(keys(line .. "<CR>"), "tx", false)
end

-- Presses keys (a mapping's lhs) as a person does.
local function press(lhs)
  vim.api.nvim_feedkeys(keys(lhs), "tx", false)
end

-- What the loop does when nothing is left to do. A typed line that was stopped
-- leaves the interrupt set: Neovim's own loop reads the next key and takes it
-- before it waits, and a script that is not the loop must do the same (the key
-- it reads, then a wait that the interrupt cuts short; without them the next
-- vim.wait ends the process). Then it reaches SafeState.
local function release()
  vim.api.nvim_feedkeys(keys("<Esc>"), "tx", false)
  vim.wait(1)
end
local function idle()
  release()
  vim.api.nvim_exec_autocmds("SafeState", {})
end

-- What Neovim printed while fn ran, headers of errors inside an autocommand
-- included (:messages keeps the text of a message, not that header).
local function captured(fn)
  vim.cmd("redir => g:jnv_w_out")
  local ok, err = pcall(fn)
  vim.cmd("redir END")
  local out = vim.g.jnv_w_out or ""
  if not ok then error(err, 0) end
  return out
end

-- The ERRORs said since n0, once the first has come and a short while has
-- passed for any that follow.
local function errors_after(n0)
  H.wait(8000, function() return #level_since(n0, ERROR) >= 1 end)
  H.wait(150)
  return level_since(n0, ERROR)
end

local function lines_of(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end

local function interrupt_at()
  local v = vim.g.jupynvim_interrupt_at
  return v == nil and 0 or v
end

-- A quit while a round runs is a failure, said before the editor is gone.
local function watch_quit(label)
  return vim.api.nvim_create_autocmd("VimLeavePre", { group = WGRP, callback = function()
    io.write("FAIL " .. label .. ": the editor quit\n")
    io.stdout:flush()
  end })
end

-- Two windows, the buffer in the first: a `q!` that runs closes one and the
-- editor goes on, so the round can say it ran.
local function two_windows(buf)
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(buf)
  local first = vim.api.nvim_get_current_win()
  vim.cmd("botright new")
  vim.api.nvim_set_current_win(first)
  return first
end

local function one_window()
  pcall(vim.cmd, "silent! only")
end

local function wins() return #vim.api.nvim_tabpage_list_wins(0) end

-- The two kinds of failing buffer: a notebook, a jupynvim:// file. Taken at
-- the start of a round, so a buffer an earlier round lost (a `q!` that ran
-- where it must not) is made again and the round says what it did.
local KINDS = { "notebook", "jupynvim:// file" }
local function kind(name)
  local w = world()
  if name == "notebook" then
    -- a failed write leaves the notebook modified; a round that changed the flag is undone
    vim.bo[w.f.buf].modified = true
    return { name = name, buf = w.f.buf, run = function(fn) fn() end, edit = function() end }
  end
  return { name = name, buf = w.u.buf, run = with_failing_uri,
    edit = function() vim.api.nvim_buf_set_lines(w.u.buf, 0, -1, false, { "edit " .. vim.uv.hrtime() }) end }
end

local function reset_state()
  _G.after = nil
  vim.g.jupynvim_interrupt_at = nil
  idle()
end

-- Runs fn (it types a line or presses keys) for the buffer kind k with
-- Neovim's output captured, and waits for the ERROR a failed write says after
-- it. Returns where the notes were before and what was printed.
local function round(k, fn)
  vim.cmd("messages clear")
  local n0 = #notes
  local out = captured(function()
    k.run(fn)
    idle()
    errors_after(n0)
  end)
  return n0, out
end

local function no_header(label, out)
  chk(label .. ": no \"Error in BufWriteCmd\" header", not out:find("Error in BufWriteCmd", 1, true), out:sub(-300))
end

-- The checks every stopped chain has: what the line did and did not do.
local function stopped(label, k, before, n0, out)
  chk(label .. ": the rest of the line did not run", _G.after == nil, tostring(_G.after))
  chk(label .. ": the buffer is still modified", vim.bo[k.buf].modified == true)
  chk(label .. ": the buffer keeps its edits", vim.deep_equal(lines_of(k.buf), before), vim.inspect(lines_of(k.buf)))
  local errs = level_since(n0, ERROR)
  chk(label .. ": one ERROR", #errs == 1, #errs .. " " .. table.concat(errs, " | "))
  no_header(label, out)
  chk(label .. ": nothing is kept for later", #J._said_in_write == 0, tostring(#J._said_in_write))
end

-- ── W1: a typed line ────────────────────────────────────────────────────────
case("W1 a failed write stops a typed line", function()
  -- the lines that only run a command first, the lines that quit last: a
  -- `q!` that runs loses the buffer, and the round says so
  local rounds = {}
  for _, line in ipairs({ "w | lua _G.after = 1", "w | q!", "silent w | q!" }) do
    for _, kname in ipairs(KINDS) do rounds[#rounds + 1] = { kname = kname, line = line } end
  end
  for _, r in ipairs(rounds) do
    do
      local k = kind(r.kname)
      local label = ("W1 %s, :%s"):format(k.name, r.line)
      reset_state()
      k.edit()
      local first = two_windows(k.buf)
      local before = lines_of(k.buf)
      local n0, out = round(k, function() typed(":" .. r.line) end)
      chk(label .. ": the editor runs, both windows are there", wins() == 2 and vim.api.nvim_win_is_valid(first), tostring(wins()))
      chk(label .. ": the first window shows the buffer", vim.api.nvim_win_is_valid(first) and vim.api.nvim_win_get_buf(first) == k.buf)
      stopped(label, k, before, n0, out)
      one_window()
    end
  end
end)

-- the other places a write says its error: a save the backend refuses, a
-- notebook whose file could not be read, a notebook the backend cannot reach
-- at all
case("W1b every place a write says its error stops the line", function()
  local w = world()
  local sub = dir .. "/w1b-gone"
  vim.fn.mkdir(sub, "p")
  local o = open_nb("w1b", { dir = sub })
  local rounds = {
    { name = "a save the backend refuses", setup = function() set_source(o.nb, "c2", "y = 3  # w1b"); vim.fn.delete(sub, "rf") end,
      undo = function() vim.fn.mkdir(sub, "p") end },
    { name = "a notebook whose file could not be read", setup = function() set_source(o.nb, "c2", "y = 4  # w1b"); o.nb.unread_file = true end,
      undo = function() o.nb.unread_file = nil end },
  }
  for _, r in ipairs(rounds) do
    local label = "W1b " .. r.name
    reset_state()
    vim.api.nvim_set_current_buf(o.buf)
    r.setup()
    local before = lines_of(o.buf)
    local n0, out = round({ run = function(fn) fn() end }, function() typed(":w | lua _G.after = 1") end)
    stopped(label, { buf = o.buf }, before, n0, out)
    r.undo()
  end
  pcall(vim.api.nvim_buf_delete, o.buf, { force = true })
  vim.api.nvim_set_current_buf(w.f.buf)
end)

-- ── W2: a mapping of typed keys ─────────────────────────────────────────────
case("W2 a failed write stops a mapping that types lines", function()
  for _, kname in ipairs(KINDS) do
    local k = kind(kname)
    for _, r in ipairs({
      { name = "lua", rhs = ":w<CR>:lua _G.after = 1<CR>" },
      { name = "q!", rhs = ":w<CR>:q!<CR>" },
    }) do
      local label = ("W2 %s, mapping :w<CR>:%s<CR>"):format(k.name, r.name)
      reset_state()
      k.edit()
      vim.keymap.set("n", "<F5>", r.rhs)
      local first = two_windows(k.buf)
      local before = lines_of(k.buf)
      local n0, out = round(k, function() press("<F5>") end)
      vim.keymap.del("n", "<F5>")
      chk(label .. ": the editor runs, both windows are there", wins() == 2 and vim.api.nvim_win_is_valid(first), tostring(wins()))
      stopped(label, k, before, n0, out)
      one_window()
    end
  end
end)

-- ── W3: a write-all ─────────────────────────────────────────────────────────
-- :wa | lua ... with `mod` the buffers that change (plain files get a new
-- text), `cur` the buffer that is current and `failing` the buffer whose write
-- fails. The buffers are written in the order of their numbers.
local function write_all(label, cur, mod, failing, run)
  local w = world()
  local tag = "wa " .. label .. " " .. vim.uv.hrtime()
  reset_state()
  for _, b in ipairs({ w.pa, w.pb, w.pc, w.pd }) do vim.bo[b.buf].modified = false end
  vim.bo[w.l.buf].modified = false
  vim.bo[w.u.buf].modified = false
  -- the failing notebook keeps its edit; it is written only when the round says so
  vim.bo[w.f.buf].modified = false
  local plains = {}
  for _, b in ipairs(mod) do
    if b == w.l then
      set_source(w.l.nb, "c2", "y = 8  # " .. tag)
    elseif b == w.f then
      vim.bo[w.f.buf].modified = true
    elseif b == w.u then
      vim.api.nvim_buf_set_lines(b.buf, 0, -1, false, { tag })
    else
      vim.api.nvim_buf_set_lines(b.buf, 0, -1, false, { tag })
      plains[#plains + 1] = b
    end
  end
  vim.api.nvim_set_current_buf(cur.buf)
  local ok, err, n0, out
  n0, out = round({ run = run or function(fn) fn() end }, function() typed(":wa | lua _G.after = 1") end)
  ok = true
  chk(label .. ": the rest of the line did not run", _G.after == nil, tostring(_G.after))
  for _, b in ipairs(plains) do
    chk(label .. ": " .. b.name .. " was written", H.read(b.path) == tag .. "\n", vim.inspect(H.read(b.path)))
    chk(label .. ": " .. b.name .. " is not modified", vim.bo[b.buf].modified == false)
  end
  for _, b in ipairs(mod) do
    if b == w.l then
      chk(label .. ": the live notebook was saved", not vim.bo[w.l.buf].modified and (H.read(w.l.path) or ""):find(tag, 1, true) ~= nil)
    end
  end
  chk(label .. ": the failing buffer is still modified", vim.bo[failing.buf].modified == true)
  local errs = level_since(n0, ERROR)
  chk(label .. ": one ERROR after the write", #errs == 1, #errs .. " " .. table.concat(errs, " | "))
  no_header(label, out)
  chk(label .. ": the record is 0 once the loop is idle", interrupt_at() == 0, tostring(interrupt_at()))
  chk(label .. ": nothing is kept for later", #J._said_in_write == 0, tostring(#J._said_in_write))
end

case("W3 a write-all stops the line and writes every other buffer", function()
  local w = world()
  write_all("W3 the failing notebook first", w.f, { w.f, w.pc, w.pd }, w.f)
  write_all("W3 the failing notebook in the middle", w.f, { w.pa, w.f, w.pc }, w.f)
  write_all("W3 the failing notebook last", w.f, { w.pa, w.pb, w.f }, w.f)
  write_all("W3 from a plain buffer", w.pa, { w.pa, w.f, w.pc }, w.f)
  write_all("W3 a live notebook before it", w.f, { w.l, w.f, w.pc }, w.f)
  write_all("W3 a live notebook before it, from a plain buffer", w.pd, { w.l, w.f, w.pd }, w.f)
  write_all("W3 the failing jupynvim:// file last", w.pa, { w.pa, w.pb, w.u }, w.u, with_failing_uri)
  write_all("W3 the failing jupynvim:// file last, from itself", w.u, { w.pa, w.pc, w.u }, w.u, with_failing_uri)
end)

-- ── W4: writes that work ────────────────────────────────────────────────────
-- :wq and :x of a buffer whose write works close the window, as for a plain
-- file: the buffer is in two windows, so the editor and the buffer stay
local function closes(label, buf, edit, line)
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(buf)
  vim.cmd("split")
  edit()
  local before = wins()
  local guard = watch_quit(label)
  typed(":" .. line)
  idle()
  vim.api.nvim_del_autocmd(guard)
  chk(label .. ": the window closed", wins() == before - 1, tostring(wins()))
  chk(label .. ": the buffer is written", not vim.bo[buf].modified)
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(buf)
end

case("W4 writes that work go on", function()
  local w = world()
  reset_state()
  -- a live notebook
  vim.api.nvim_set_current_buf(w.l.buf)
  set_source(w.l.nb, "c2", "y = 7  # w4")
  local n0 = #notes
  typed(":w | lua _G.after = 1")
  idle()
  chk("W4 a live notebook: the rest of the line ran", _G.after == 1, tostring(_G.after))
  chk("W4 a live notebook: saved", not vim.bo[w.l.buf].modified and (H.read(w.l.path) or ""):find("w4", 1, true) ~= nil)
  chk("W4 a live notebook: no ERROR", #level_since(n0, ERROR) == 0, table.concat(level_since(n0, ERROR), " | "))
  _G.after = nil
  for _, line in ipairs({ "wq", "x" }) do
    closes("W4 a live notebook, :" .. line, w.l.buf, function() set_source(w.l.nb, "c2", "y = 7  # w4 " .. line) end, line)
  end
  set_source(w.l.nb, "c2", "y = 7  # w4b")
  local ok, err = pcall(vim.cmd, "write")
  chk("W4 a live notebook: vim.cmd('write') raises nothing", ok, tostring(err))
  -- a live jupynvim:// buffer, on a backend that answers
  J.config.remote = J.config.remote or {}
  J.config.remote.fakeb = { host = "fakeb-host", transport_cmd = { CORE } }
  local path = dir .. "/w4-uri.txt"
  vim.fn.writefile({ "one" }, path)
  vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://fakeb" .. path))
  local ub = vim.api.nvim_get_current_buf()
  need("W4 the remote file is read", H.wait(20000, function() return lines_of(ub)[1] == "one" end), vim.inspect(lines_of(ub)))
  vim.api.nvim_buf_set_lines(ub, 0, -1, false, { "two" })
  n0 = #notes
  typed(":w | lua _G.after = 1")
  idle()
  chk("W4 a live jupynvim:// buffer: the rest of the line ran", _G.after == 1, tostring(_G.after))
  chk("W4 a live jupynvim:// buffer: written", not vim.bo[ub].modified and vim.fn.readfile(path)[1] == "two", vim.inspect(vim.fn.readfile(path)))
  chk("W4 a live jupynvim:// buffer: no ERROR", #level_since(n0, ERROR) == 0, table.concat(level_since(n0, ERROR), " | "))
  _G.after = nil
  for _, line in ipairs({ "wq", "x" }) do
    closes("W4 a live jupynvim:// buffer, :" .. line, ub, function() vim.api.nvim_buf_set_lines(ub, 0, -1, false, { "wq " .. line }) end, line)
    chk("W4 a live jupynvim:// buffer, :" .. line .. ": the file holds the text", vim.fn.readfile(path)[1] == "wq " .. line, vim.inspect(vim.fn.readfile(path)))
  end
  vim.api.nvim_buf_set_lines(ub, 0, -1, false, { "three" })
  ok, err = pcall(vim.cmd, "write")
  chk("W4 a live jupynvim:// buffer: vim.cmd('write') raises nothing", ok, tostring(err))
  -- a write-all with nothing failing runs the rest
  vim.api.nvim_buf_set_lines(ub, 0, -1, false, { "four" })
  vim.bo[w.f.buf].modified = false
  vim.bo[w.u.buf].modified = false
  set_source(w.l.nb, "c2", "y = 7  # w4c")
  vim.api.nvim_set_current_buf(w.l.buf)
  typed(":wa | lua _G.after = 1")
  idle()
  chk("W4 a write-all that works: the rest of the line ran", _G.after == 1, tostring(_G.after))
  chk("W4 a write-all that works: the record is 0", interrupt_at() == 0, tostring(interrupt_at()))
  _G.after = nil
  pcall(vim.api.nvim_buf_delete, ub, { force = true })
  J.config.remote.fakeb = nil
  vim.api.nvim_set_current_buf(w.f.buf)
end)

-- ── W5: the record of a write-all ───────────────────────────────────────────
-- Two failing buffers: the first leaves a record for the second, whose own
-- write fails and never consumes it. When the loop is idle it is cleared (and
-- so by the next typed line), and a later working write of that buffer runs its
-- line.
local function with_working_uri(fn)
  local orig = J.client_for
  J.client_for = function() return { call_sync = function() return nil, {} end } end
  local ok, err = pcall(fn)
  J.client_for = orig
  if not ok then error(err, 0) end
end

case("W5 the record of a write-all is cleared, a later working write goes on", function()
  local w = world()
  reset_state()
  -- both BufWriteCmd autocommands are Vimscript commands: `call interrupt()` in
  -- a Lua callback is no stop for the line
  for _, q in ipairs({ { "a notebook", { event = "BufWriteCmd", buffer = w.f.buf } },
                       { "a jupynvim:// file", { event = "BufWriteCmd", pattern = "jupynvim://*" } } }) do
    local acs = vim.api.nvim_get_autocmds(q[2])
    local all_cmd = #acs >= 1
    for _, a in ipairs(acs) do
      if a.callback ~= nil or not tostring(a.command):find("call interrupt()", 1, true) then all_cmd = false end
    end
    chk("W5 the BufWriteCmd of " .. q[1] .. " is a Vimscript command that calls interrupt()", all_cmd, vim.inspect(acs):sub(1, 300))
  end
  for _, b in ipairs({ w.pa, w.pb, w.pc, w.pd }) do vim.bo[b.buf].modified = false end
  vim.bo[w.l.buf].modified = false
  vim.bo[w.f.buf].modified = true
  vim.api.nvim_buf_set_lines(w.u.buf, 0, -1, false, { "w5 " .. vim.uv.hrtime() })
  vim.api.nvim_set_current_buf(w.f.buf)
  local n0 = #notes
  with_failing_uri(function() typed(":wa | lua _G.after = 1") end)
  chk("W5 two failing buffers: the rest of the line did not run", _G.after == nil, tostring(_G.after))
  chk("W5 the record names the second failing buffer until the loop is idle", interrupt_at() == w.u.buf, tostring(interrupt_at()))
  idle()
  chk("W5 once the loop is idle the record is 0 or unset", interrupt_at() == 0, tostring(interrupt_at()))
  errors_after(n0)
  -- that buffer's link answers now: its own :w | lua goes on
  vim.api.nvim_set_current_buf(w.u.buf)
  _G.after = nil
  with_working_uri(function() typed(":w | lua _G.after = 1") end)
  idle()
  chk("W5 a later working :w | lua runs its lua", _G.after == 1, tostring(_G.after))
  chk("W5 and the buffer is written", vim.bo[w.u.buf].modified == false)
  -- the record a write-all leaves lives until the next line is typed
  vim.bo[w.f.buf].modified = true
  vim.api.nvim_buf_set_lines(w.u.buf, 0, -1, false, { "w5b " .. vim.uv.hrtime() })
  vim.api.nvim_set_current_buf(w.f.buf)
  n0 = #notes
  with_failing_uri(function() typed(":wa | lua _G.after = 2") end)
  chk("W5 a second write-all leaves a record again", interrupt_at() == w.u.buf, tostring(interrupt_at()))
  release()
  typed(":lua _G.after = 3")
  chk("W5 the next typed line clears it", interrupt_at() == 0 and _G.after == 3, tostring(interrupt_at()) .. " " .. tostring(_G.after))
  idle()
  errors_after(n0)
  _G.after = nil
  vim.api.nvim_set_current_buf(w.f.buf)
end)

-- ── W6 ──────────────────────────────────────────────────────────────────────
case("W6 pcall(vim.cmd, 'write') on a failing buffer is false and the edits stay", function()
  for _, kname in ipairs(KINDS) do
    local k = kind(kname)
    local label = "W6 " .. k.name
    reset_state()
    k.edit()
    vim.api.nvim_set_current_buf(k.buf)
    local before = lines_of(k.buf)
    local n0 = #notes
    _G.w6 = nil
    -- a typed line runs the Lua that calls vim.cmd("write")
    k.run(function() typed(":lua _G.w6 = { pcall(vim.cmd, 'write') }") end)
    local ok, err = (_G.w6 or {})[1], (_G.w6 or {})[2]
    chk(label .. ": pcall is false", ok == false, tostring(ok))
    chk(label .. ": the error is the interrupt", tostring(err):lower():find("interrupt", 1, true) ~= nil, tostring(err))
    chk(label .. ": the buffer is modified and keeps its edits", vim.bo[k.buf].modified and vim.deep_equal(lines_of(k.buf), before))
    chk(label .. ": one ERROR", #errors_after(n0) == 1)
    idle()
    -- nothing runs it (a script: no key was read since the loop was idle): no
    -- line to stop, so it raises nothing; the ERROR is still said
    local label2 = "W6b " .. k.name .. " run by nothing"
    reset_state()
    n0 = #notes
    local ok2, err2
    k.run(function() ok2, err2 = pcall(vim.cmd, "write") end)
    chk(label2 .. ": pcall is true", ok2 == true, tostring(err2))
    chk(label2 .. ": the buffer is modified and keeps its edits", vim.bo[k.buf].modified and vim.deep_equal(lines_of(k.buf), before))
    chk(label2 .. ": one ERROR", #errors_after(n0) == 1)
    idle()
  end
end)

-- ── W7, W8: :wq and :x ──────────────────────────────────────────────────────
case("W7 :wq and W8 :x on a failing buffer do not quit", function()
  for _, kname in ipairs(KINDS) do
    local k = kind(kname)
    for _, line in ipairs({ "wq", "x" }) do
      local label = ("W%s %s, :%s"):format(line == "wq" and "7" or "8", k.name, line)
      reset_state()
      k.edit()
      one_window()
      vim.api.nvim_set_current_buf(k.buf)
      local before = lines_of(k.buf)
      local guard = watch_quit(label)
      local n0, out = round(k, function() typed(":" .. line) end)
      vim.api.nvim_del_autocmd(guard)
      chk(label .. ": the editor runs", true)
      chk(label .. ": the buffer is still there, modified, with its edits",
        vim.api.nvim_buf_is_valid(k.buf) and vim.bo[k.buf].modified and vim.deep_equal(lines_of(k.buf), before))
      local errs = level_since(n0, ERROR)
      chk(label .. ": one ERROR", #errs == 1, #errs .. " " .. table.concat(errs, " | "))
      no_header(label, out)
    end
  end
end)

-- ── W9: a nested autosave ───────────────────────────────────────────────────
case("W9 a nested autosave interrupts nothing", function()
  local w = world()
  reset_state()
  vim.bo[w.f.buf].modified = true
  vim.api.nvim_set_current_buf(w.f.buf)
  local rec = {}
  -- FocusLost: an autosave plugin's callback, with a second autocommand after it
  vim.api.nvim_create_autocmd("FocusLost", { group = WGRP, nested = true, callback = function()
    rec.ok, rec.err = pcall(vim.cmd, "silent! write")
    rec.mod = vim.bo[w.f.buf].modified
  end })
  vim.api.nvim_create_autocmd("FocusLost", { group = WGRP, callback = function() rec.other = true end })
  local n0 = #notes
  local ok, err = pcall(vim.api.nvim_exec_autocmds, "FocusLost", {})
  chk("W9 FocusLost: the event ran", ok, tostring(err))
  chk("W9 FocusLost: the autosave's callback got no error (no Keyboard interrupt)", rec.ok == true, tostring(rec.err))
  chk("W9 FocusLost: the event's other autocommand ran", rec.other == true)
  chk("W9 FocusLost: the buffer is still modified", rec.mod == true and vim.bo[w.f.buf].modified)
  local errs = errors_after(n0)
  chk("W9 FocusLost: one ERROR", #errs == 1, #errs .. " " .. table.concat(errs, " | "))
  chk("W9 FocusLost: no record is left", interrupt_at() == 0, tostring(interrupt_at()))
  vim.api.nvim_clear_autocmds({ group = WGRP, event = "FocusLost" })

  -- BufLeave of the failing buffer: the switch completes
  rec = {}
  local other = w.pa
  vim.api.nvim_create_autocmd("BufLeave", { group = WGRP, buffer = w.f.buf, nested = true, callback = function()
    rec.ok, rec.err = pcall(vim.cmd, "silent! write")
  end })
  vim.api.nvim_create_autocmd("BufLeave", { group = WGRP, buffer = w.f.buf, callback = function() rec.other = true end })
  n0 = #notes
  ok, err = pcall(vim.cmd, "buffer " .. other.buf)
  chk("W9 BufLeave: the switch ran", ok, tostring(err))
  chk("W9 BufLeave: the autosave's callback got no error", rec.ok == true, tostring(rec.err))
  chk("W9 BufLeave: the event's other autocommand ran", rec.other == true)
  chk("W9 BufLeave: the other buffer is current", vim.api.nvim_get_current_buf() == other.buf)
  chk("W9 BufLeave: the failing buffer is still modified", vim.bo[w.f.buf].modified == true)
  errs = errors_after(n0)
  chk("W9 BufLeave: one ERROR", #errs == 1, #errs .. " " .. table.concat(errs, " | "))
  vim.api.nvim_clear_autocmds({ group = WGRP, event = "BufLeave" })

  -- the same switch typed as a line: the autosave still interrupts nothing
  rec = {}
  vim.api.nvim_set_current_buf(w.f.buf)
  vim.api.nvim_create_autocmd("BufLeave", { group = WGRP, buffer = w.f.buf, nested = true, callback = function()
    rec.ok, rec.err = pcall(vim.cmd, "silent! write")
  end })
  n0 = #notes
  typed(":buffer " .. other.buf .. " | lua _G.after = 1")
  idle()
  chk("W9 BufLeave typed: the autosave's callback got no error", rec.ok == true, tostring(rec.err))
  chk("W9 BufLeave typed: the switch and the rest of the line ran", vim.api.nvim_get_current_buf() == other.buf and _G.after == 1,
    tostring(vim.api.nvim_get_current_buf()) .. " " .. tostring(_G.after))
  errors_after(n0)
  vim.api.nvim_clear_autocmds({ group = WGRP, event = "BufLeave" })

  -- the other events an autosave plugin listens on: its nested write runs
  -- inside the event's autocommand, typed line or not
  for _, ev in ipairs({ "InsertLeave", "TextChanged", "CursorHold", "BufHidden" }) do
    for _, via in ipairs({ "exec", "typed" }) do
      rec = {}
      vim.bo[w.f.buf].modified = true
      vim.api.nvim_set_current_buf(w.f.buf)
      vim.api.nvim_create_autocmd(ev, { group = WGRP, nested = true, callback = function()
        rec.ok, rec.err = pcall(vim.cmd, "silent! write")
        rec.n = (rec.n or 0) + 1
      end })
      vim.api.nvim_create_autocmd(ev, { group = WGRP, callback = function() rec.other = true end })
      n0 = #notes
      _G.after = nil
      if via == "exec" then
        pcall(vim.api.nvim_exec_autocmds, ev, {})
      else
        typed(":doautocmd " .. ev .. " | lua _G.after = 1")
      end
      local label = ("W9 %s (%s)"):format(ev, via)
      chk(label .. ": the autosave's callback got no error", rec.ok == true, tostring(rec.err))
      chk(label .. ": the event's other autocommand ran", rec.other == true)
      chk(label .. ": the buffer is still modified", vim.bo[w.f.buf].modified == true)
      if via == "typed" then chk(label .. ": the rest of the typed line ran", _G.after == 1, tostring(_G.after)) end
      local errs2 = errors_after(n0)
      chk(label .. ": one ERROR", #errs2 == 1, #errs2 .. " " .. table.concat(errs2, " | "))
      vim.api.nvim_clear_autocmds({ group = WGRP, event = ev })
      idle()
    end
  end
  _G.after = nil
  vim.api.nvim_set_current_buf(w.f.buf)
end)

-- ── W10: a timer autosave ───────────────────────────────────────────────────
case("W10 a timer autosave raises nothing", function()
  local w = world()
  reset_state()
  vim.bo[w.f.buf].modified = true
  vim.api.nvim_set_current_buf(w.f.buf)
  local rec
  local n0 = #notes
  vim.defer_fn(function()
    local ok, err = pcall(vim.cmd, "silent! write")
    rec = { ok = ok, err = err }
  end, 20)
  need("W10 the timer ran", H.wait(5000, function() return rec ~= nil end))
  chk("W10 the timer's write raised no Lua error", rec.ok == true, tostring(rec.err))
  chk("W10 the buffer is still modified", vim.bo[w.f.buf].modified == true)
  local errs = errors_after(n0)
  chk("W10 one ERROR", #errs == 1, #errs .. " " .. table.concat(errs, " | "))
  -- a timer from vim.fn.timer_start as well
  rec = nil
  n0 = #notes
  vim.fn.timer_start(20, function()
    local ok, err = pcall(vim.cmd, "silent! write")
    rec = { ok = ok, err = err }
  end)
  need("W10 the second timer ran", H.wait(5000, function() return rec ~= nil end))
  chk("W10 a vim.fn.timer_start write raised no Lua error", rec.ok == true, tostring(rec.err))
  errors_after(n0)
  -- the other ways a plugin gets a callback with nothing typed
  local forms = {
    { "vim.schedule", function(fn) vim.schedule(fn) end },
    { "a uv timer", function(fn)
      local t = vim.uv.new_timer()
      t:start(20, 0, vim.schedule_wrap(function() t:close(); fn() end))
    end },
    { "a job's on_exit", function(fn)
      vim.fn.jobstart({ "true" }, { on_exit = function() fn() end })
    end },
    { "a timer a key armed", function(fn)
      vim.keymap.set("n", "<F9>", function() vim.defer_fn(fn, 20) end)
      press("<F9>")
      vim.keymap.del("n", "<F9>")
      -- the loop goes idle before the timer fires
      idle()
    end },
  }
  -- a callback that comes while a key is being run (the loop was not idle
  -- since the key): a timer or a job, which the editor marks as a callback
  forms[#forms + 1] = { "vim.fn.timer_start after a key", function(fn) press("j"); vim.fn.timer_start(20, fn) end }
  forms[#forms + 1] = { "a job's on_exit after a key", function(fn)
    press("j")
    vim.fn.jobstart({ "true" }, { on_exit = function() fn() end })
  end }
  for _, f in ipairs(forms) do
    reset_state()
    vim.bo[w.f.buf].modified = true
    rec = nil
    n0 = #notes
    f[2](function()
      local ok, err = pcall(vim.cmd, "silent! write")
      rec = { ok = ok, err = err }
    end)
    need("W10 " .. f[1] .. ": the callback ran", H.wait(5000, function() return rec ~= nil end))
    chk("W10 " .. f[1] .. ": the write raised no Lua error", rec.ok == true, tostring(rec.err))
    chk("W10 " .. f[1] .. ": the buffer is still modified", vim.bo[w.f.buf].modified == true)
    local errs3 = errors_after(n0)
    chk("W10 " .. f[1] .. ": one ERROR", #errs3 == 1, #errs3 .. " " .. table.concat(errs3, " | "))
  end
  idle()
end)

-- ── W12: <Cmd> mappings ─────────────────────────────────────────────────────
case("W12 a failed write stops a <Cmd> mapping", function()
  for _, kname in ipairs(KINDS) do
    local k = kind(kname)
    for _, r in ipairs({
      { name = "lua", rhs = "<Cmd>w<CR><Cmd>lua _G.after = 1<CR>" },
      { name = "q!", rhs = "<Cmd>w<CR><Cmd>q!<CR>" },
    }) do
      local label = ("W12 %s, <Cmd>w<CR><Cmd>%s<CR>"):format(k.name, r.name)
      reset_state()
      k.edit()
      vim.keymap.set("n", "<F6>", r.rhs)
      local first = two_windows(k.buf)
      local before = lines_of(k.buf)
      local n0, out = round(k, function() press("<F6>") end)
      vim.keymap.del("n", "<F6>")
      chk(label .. ": the editor runs, both windows are there", wins() == 2 and vim.api.nvim_win_is_valid(first), tostring(wins()))
      stopped(label, k, before, n0, out)
      one_window()
    end
  end
end)

-- ── W13: a Lua callback mapping ─────────────────────────────────────────────
case("W13 a failed write raises in a Lua callback mapping", function()
  for _, kname in ipairs(KINDS) do
    local k = kind(kname)
    local label = "W13 " .. k.name
    reset_state()
    k.edit()
    local rec = {}
    vim.keymap.set("n", "<F7>", function()
      rec.ran = true
      rec.ok, rec.err = pcall(function()
        vim.cmd.w()
        vim.cmd("q!")
        rec.after_w = true
      end)
    end)
    local first = two_windows(k.buf)
    local before = lines_of(k.buf)
    local n0 = #notes
    k.run(function() press("<F7>") end)
    idle()
    vim.keymap.del("n", "<F7>")
    chk(label .. ": the callback ran", rec.ran == true)
    chk(label .. ": vim.cmd.w raised", rec.ok == false and tostring(rec.err):lower():find("interrupt", 1, true) ~= nil, tostring(rec.err))
    chk(label .. ": the q! after it never ran", rec.after_w == nil and wins() == 2 and vim.api.nvim_win_is_valid(first),
      tostring(rec.after_w) .. " " .. wins())
    chk(label .. ": the buffer keeps its edits", vim.bo[k.buf].modified and vim.deep_equal(lines_of(k.buf), before))
    chk(label .. ": one ERROR", #errors_after(n0) == 1)
    one_window()
  end
end)

-- ── W16: the mode the write was asked in ────────────────────────────────────
-- A failed write leaves the editor in the mode it was asked in, as a failed
-- write of a plain file does. A save mapping pressed in Insert mode
-- (<Cmd>w<CR>, <C-o>:w<CR>), in Replace mode or in Command-line mode leaves
-- the editor in that mode, the rest of the mapping does not run and the text
-- typed after it goes in; Visual and Select mode stay too, and a Lua callback
-- mapping's vim.cmd.w() raises and the editor stays in Insert mode. Each
-- round's keys are typed in one go, as a person types them: the mapping
-- (<F6>), a key that says the mode (<F5>), then text.
local CM = require("jupynvim.notebook.cellmode")
-- The line a round types on, the cursor at its start: the notebook's edited
-- line, in the cell's edit mode, or the jupynvim:// file's only line.
local function type_line(k)
  local row = 1
  if k.name == "notebook" then
    for i, l in ipairs(lines_of(k.buf)) do
      if l:find("# w edit", 1, true) then row = i break end
    end
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    if CM.is_command(k.buf) then CM.enter_edit(k.buf) end
  end
  vim.api.nvim_win_set_cursor(0, { row, 0 })
  return row
end
case("W16 a failed write leaves the editor in the mode it was asked in", function()
  local rec = {}
  local function say_mode() rec.mode = vim.fn.mode(1) end
  local INSERT = "A xyz<F6><F5>abc<Esc>"
  local rounds = {
    { name = "Insert mode, <Cmd>w<CR>", mode = "i", rhs = "<Cmd>w<CR>", keys = INSERT, want = "i", typed = "xyzabc" },
    { name = "Insert mode, <C-o>:w<CR>", mode = "i", rhs = "<C-o>:w<CR>", keys = INSERT, want = "i", typed = "xyzabc" },
    { name = "Insert mode, <Cmd>w<CR><Cmd>q!<CR>", mode = "i", rhs = "<Cmd>w<CR><Cmd>q!<CR>", keys = INSERT, want = "i", typed = "xyzabc" },
    { name = "Insert mode, <Cmd>w<CR><Cmd>lua<CR>", mode = "i", rhs = "<Cmd>w<CR><Cmd>lua _G.after = 1<CR>", keys = INSERT, want = "i", typed = "xyzabc" },
    { name = "Insert mode, <C-o>:w<CR><C-o>:lua<CR>", mode = "i", rhs = "<C-o>:w<CR><C-o>:lua _G.after = 1<CR>", keys = INSERT, want = "i", typed = "xyzabc" },
    { name = "Insert mode, <Cmd>w<CR><Esc>", mode = "i", rhs = "<Cmd>w<CR><Esc>", keys = INSERT, want = "i", typed = "xyzabc" },
    { name = "Replace mode, <Cmd>w<CR>", mode = "i", rhs = "<Cmd>w<CR>", keys = "RXY<F6><F5>abc<Esc>", want = "R", typed = "XYabc" },
    { name = "Replace mode, <C-o>:w<CR>", mode = "i", rhs = "<C-o>:w<CR>", keys = "RXY<F6><F5>abc<Esc>", want = "R", typed = "XYabc" },
    { name = "Virtual Replace mode, <Cmd>w<CR>", mode = "i", rhs = "<Cmd>w<CR>", keys = "gRXY<F6><F5>abc<Esc>", want = "Rv", typed = "XYabc" },
    { name = "Command-line mode, <Cmd>w<CR>", mode = "c", rhs = "<Cmd>w<CR>", keys = ":lua _G.cl = 1<F6><F5><CR>", want = "c", cl = true },
    { name = "Visual mode, <Cmd>w<CR>", mode = "x", rhs = "<Cmd>w<CR>", keys = "V<F6>", later = "<F5><Esc>", want = "V" },
    { name = "Select mode, <Cmd>w<CR>", mode = "s", rhs = "<Cmd>w<CR>", keys = "gh<F6>", later = "<F5><Esc>", want = "s" },
    { name = "Insert mode, a Lua callback", mode = "i", keys = INSERT, want = "i", typed = "xyzabc", raises = true,
      rhs = function() rec.ok, rec.err = pcall(function() vim.cmd.w(); rec.after_w = true end) end },
  }
  for _, kname in ipairs(KINDS) do
    for _, r in ipairs(rounds) do
      local k = kind(kname)
      local label = ("W16 %s, %s"):format(k.name, r.name)
      reset_state()
      _G.cl = nil
      rec = {}
      k.edit()
      local first = two_windows(k.buf)
      local row = type_line(k)
      vim.keymap.set(r.mode, "<F6>", r.rhs)
      vim.keymap.set({ "n", "i", "c", "x", "s" }, "<F5>", say_mode)
      local n0, out = round(k, function()
        press(r.keys)
        if r.later then
          -- In Visual and Select mode the stop is an interrupt, which Neovim's
          -- Normal mode loop takes back, with the keys typed ahead, before it
          -- reads the next key; a script that is not that loop takes it back
          -- the same way, then presses the keys that come later.
          vim.api.nvim_feedkeys(keys("<Ignore>"), "n", false)
          vim.wait(1)
          press(r.later)
        end
      end)
      pcall(vim.keymap.del, r.mode, "<F6>")
      pcall(vim.keymap.del, { "n", "i", "c", "x", "s" }, "<F5>")
      chk(label .. ": the mode right after the failed write is " .. r.want, rec.mode == r.want, tostring(rec.mode))
      if r.typed then
        local line = vim.api.nvim_buf_is_valid(k.buf) and lines_of(k.buf)[row] or ""
        chk(label .. ": the text typed after it went in", line:find(r.typed, 1, true) ~= nil, line)
      end
      if r.cl then
        chk(label .. ": the command line was kept and ran when Enter was typed", _G.cl == 1, tostring(_G.cl))
      end
      if r.raises then
        chk(label .. ": vim.cmd.w raised", rec.ok == false and tostring(rec.err):lower():find("interrupt", 1, true) ~= nil, tostring(rec.err))
        chk(label .. ": what follows it in the callback never ran", rec.after_w == nil)
      end
      chk(label .. ": the rest of the mapping did not run", _G.after == nil, tostring(_G.after))
      chk(label .. ": the editor runs, both windows are there", wins() == 2 and vim.api.nvim_win_is_valid(first), tostring(wins()))
      chk(label .. ": the buffer is still modified", vim.api.nvim_buf_is_valid(k.buf) and vim.bo[k.buf].modified == true)
      local errs = level_since(n0, ERROR)
      chk(label .. ": one ERROR", #errs == 1, #errs .. " " .. table.concat(errs, " | "))
      no_header(label, out)
      pcall(vim.cmd, "stopinsert")
      one_window()
    end
  end
end)

-- The keys run out right after a failed write in Insert mode: nvim_feedkeys
-- with "x" and :normal end Insert mode with an <Esc> of their own when no key
-- is left, which the drop of the mapping's keys must not take, or the editor
-- would wait in Insert mode for ever; the mapping's own last key is still
-- dropped. A child editor (nvim -l, so it has entered) with a failing
-- jupynvim:// file runs the keys under an alarm and reaches its last line.
case("W16b the keys run out right after a failed write in Insert mode: the editor goes on", function()
  local repo = vim.fn.getcwd()
  local path = dir .. "/w16b.txt"
  local child = dir .. "/w16b-child.lua"
  vim.fn.writefile({
    "package.path = '" .. repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;' .. package.path",
    "vim.opt.runtimepath:prepend('" .. repo .. "')",
    "local J = require('jupynvim')",
    "J.setup({ core_path = '" .. CORE .. "', auto_install = false, log_level = 'warn' })",
    "J.client_for = function() return { call_sync = function(_, m) if m == 'fs_write' then return 'the link to fake is down' end return nil, {} end } end",
    "local buf = vim.api.nvim_create_buf(true, false)",
    "vim.api.nvim_buf_set_name(buf, 'jupynvim://fake" .. path .. "')",
    "vim.bo[buf].buftype = 'acwrite'",
    "vim.b[buf].jupynvim_alias = 'fake'",
    "vim.b[buf].jupynvim_remote_path = '" .. path .. "'",
    "vim.api.nvim_set_current_buf(buf)",
    "vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'one' })",
    "local function k(s) return vim.api.nvim_replace_termcodes(s, true, false, true) end",
    "vim.keymap.set('i', '<F6>', vim.env.W16B_RHS)",
    "vim.keymap.set('n', '<F7>', '<Cmd>normal A xyz' .. k('<F6>') .. '<CR>')",
    "vim.api.nvim_feedkeys(k(vim.env.W16B_KEYS), 'tx', false)",
    "io.write('W16B line=' .. vim.api.nvim_get_current_line() .. ' modified=' .. tostring(vim.bo.modified) .. '\\n')",
    "vim.cmd('qa!')",
  }, child)
  for _, r in ipairs({
    { name = "nvim_feedkeys, <Cmd>w<CR>", rhs = "<Cmd>w<CR>", keys = "A xyz<F6>" },
    { name = "nvim_feedkeys, <Cmd>w<CR><Esc>", rhs = "<Cmd>w<CR><Esc>", keys = "A xyz<F6>" },
    { name = ":normal, <Cmd>w<CR>", rhs = "<Cmd>w<CR>", keys = "<F7>" },
    -- the mapping's last key is the last key there is: it is dropped too
    { name = "nvim_feedkeys, <Cmd>w<CR>Q", rhs = "<Cmd>w<CR>Q", keys = "A xyz<F6>" },
    -- the key that ends the drop is taken by the line itself (inputsave()
    -- empties the typeahead): the drop ends when no key is left
    { name = "nvim_feedkeys, <Cmd>w|call inputsave()<CR>", rhs = "<Cmd>w<Bar>call inputsave()<CR>", keys = "A xyz<F6>" },
  }) do
    local label = "W16b " .. r.name
    local t0 = vim.uv.hrtime()
    local res = vim.system({ "perl", "-e", "alarm 20; exec @ARGV", vim.v.progpath, "--headless", "-u", "NONE", "-l", child },
      { text = true, env = { W16B_RHS = r.rhs, W16B_KEYS = r.keys } }):wait()
    local secs = (vim.uv.hrtime() - t0) / 1e9
    local said = (res.stdout or "") .. (res.stderr or "")
    chk(label .. ": the child reached its last line (exit 0, no alarm)", res.code == 0 and (res.signal or 0) == 0,
      ("rc %s signal %s, %.1f s: %s"):format(tostring(res.code), tostring(res.signal), secs, said:sub(-200)))
    chk(label .. ": the text was typed and the buffer is still modified", said:find("W16B line=one xyz modified=true", 1, true) ~= nil, said:sub(-200))
  end
end)

-- ── W17, W18: what a failed write says stays readable ───────────────────────
-- In Insert, Replace, Visual and Select mode Neovim draws its mode line
-- ("-- INSERT --") on the last row, over a line said there, a second after an
-- error and at once after a warning; while a register is recorded it draws
-- "recording @q" there. J._mode_line_covers is the editor's test of that row.
-- Each round presses keys in the state, and <F5>, mapped in every mode the
-- rounds reach, asks the test there.
case("W17 where Neovim's mode line owns the last row", function()
  one_window()
  local buf = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "one two" })
  vim.api.nvim_set_current_buf(buf)
  local rec = {}
  vim.keymap.set({ "n", "i", "c", "x", "s" }, "<F5>", function()
    rec.ok, rec.cov = pcall(J._mode_line_covers)
    rec.mode = vim.fn.mode(1)
    rec.reg = vim.fn.reg_recording()
  end)
  local list_uis = vim.api.nvim_list_uis
  local function showmode_off() vim.o.showmode = false end
  local rounds = {
    { name = "Insert mode", keys = "A<F5><Esc>", mode = "i", want = true },
    { name = "Replace mode", keys = "R<F5><Esc>", mode = "R", want = true },
    { name = "Virtual Replace mode", keys = "gR<F5><Esc>", mode = "Rv", want = true },
    { name = "Visual mode", keys = "v<F5><Esc>", mode = "v", want = true },
    { name = "Visual line mode", keys = "V<F5><Esc>", mode = "V", want = true },
    { name = "Visual block mode", keys = "<C-v><F5><Esc>", mode = "\22", want = true },
    { name = "Select mode", keys = "gh<F5><Esc>", mode = "s", want = true },
    { name = "CTRL-O from Insert mode", keys = "A<C-o><F5><Esc>", mode = "niI", want = true },
    { name = "a register being recorded", keys = "qq<F5>q", mode = "n", reg = "q", want = true },
    { name = "a register being recorded, 'showmode' off", keys = "qq<F5>q", mode = "n", reg = "q", want = true, set = showmode_off },
    { name = "Normal mode", keys = "<F5>", mode = "n", want = false },
    { name = "Command-line mode", keys = ":<F5><Esc>", mode = "c", want = false },
    { name = "Insert mode, 'showmode' off", keys = "A<F5><Esc>", mode = "i", want = false, set = showmode_off },
    { name = "Insert mode, 'cmdheight' 2", keys = "A<F5><Esc>", mode = "i", want = false, set = function() vim.o.cmdheight = 2 end },
    { name = "Insert mode, 'cmdheight' 0", keys = "A<F5><Esc>", mode = "i", want = false, set = function() vim.o.cmdheight = 0 end },
    { name = "Insert mode, a UI with ext_messages", keys = "A<F5><Esc>", mode = "i", want = false,
      set = function() vim.api.nvim_list_uis = function() return { { ext_messages = true } } end end },
  }
  for _, r in ipairs(rounds) do
    local label = "W17 " .. r.name
    reset_state()
    local showmode, cmdheight = vim.o.showmode, vim.o.cmdheight
    local regq = vim.fn.getreginfo("q")
    rec = {}
    if r.set then r.set() end
    local ok, err = pcall(press, r.keys)
    vim.o.showmode, vim.o.cmdheight = showmode, cmdheight
    vim.api.nvim_list_uis = list_uis
    vim.fn.setreg("q", regq)
    pcall(vim.cmd, "stopinsert")
    chk(label .. ": the keys ran", ok, tostring(err))
    chk(label .. ": <F5> was pressed in that state", rec.mode == r.mode and (r.reg == nil or rec.reg == r.reg),
      vim.inspect(rec.mode) .. " " .. vim.inspect(rec.reg))
    chk(label .. ": the last row is " .. (r.want and "covered" or "not covered"), rec.ok == true and rec.cov == r.want,
      tostring(rec.ok) .. " " .. tostring(rec.cov))
  end
  chk("W17 the options and the UI list are as they were", vim.o.showmode and vim.o.cmdheight == 1 and vim.api.nvim_list_uis == list_uis)
  pcall(vim.keymap.del, { "n", "i", "c", "x", "s" }, "<F5>")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

-- A key-driven write whose line would be covered says it after the write with
-- a newline at its end: Neovim holds such a message under "Press ENTER or type
-- command to continue", as it holds a plain file's failed write. covers(v, fn)
-- puts the answer of the test for fn. The keys type in Insert mode, <F6>
-- (<Cmd>w<CR>) writes, <F5> takes how many lines were said by then.
local DOWN_LINE = "jupynvim: the fake backend could not be started; :JupynvimConnect fake"
-- What answers for the alias of a jupynvim:// file while fn runs: fs_write
-- answers with a line of the editor's own, as when its backend cannot start.
-- That line is why the write failed: an ERROR (H0747). With `exit_warn` the
-- call first says a WARN of the editor's own, as the exit of a backend that
-- dies while the write waits does (recover.lua's say_exit).
local EXIT_WARN = "jupynvim-core (fake) exited (session or connection lost)"
local function with_down_uri(fn, exit_warn)
  local orig = J.client_for
  J.client_for = function()
    return { call_sync = function(_, method)
      if method == "fs_write" then
        if exit_warn then J._say_own(EXIT_WARN, G.WARN) end
        return DOWN_LINE
      end
      return nil, {}
    end }
  end
  local ok, err = pcall(fn)
  J.client_for = orig
  if not ok then error(err, 0) end
end
case("W18 what a key-driven write says waits where the mode line covers it", function()
  local real = J._mode_line_covers
  local function covers(v, fn)
    J._mode_line_covers = type(v) == "function" and v or function() return v end
    local ok, err = pcall(fn)
    J._mode_line_covers = real
    if not ok then error(err, 0) end
  end
  local WARN = G.WARN
  -- the notes at WARN or above after n0 (up to `upto`)
  local function said(n0, upto)
    local t = {}
    for i = n0 + 1, upto or #notes do
      if (notes[i].level or 0) >= WARN then t[#t + 1] = notes[i] end
    end
    return t
  end
  local function settle(n0)
    H.wait(8000, function() return #said(n0) >= 1 end)
    H.wait(200)
  end
  local function newline_at_end(m) return m:sub(-1) == "\n" end
  local function bufs()
    local nbk = kind("notebook")
    nbk.level = ERROR
    local u = kind("jupynvim:// file")
    u.level = ERROR
    local d = kind("jupynvim:// file")
    d.name, d.run, d.level = "jupynvim:// file whose backend cannot answer", with_down_uri, ERROR
    return { nbk, u, d }
  end
  -- Insert mode, <F6> writes: returns n0 and how many notes there were when the write was over
  local function key_write(k, v, rhs)
    reset_state()
    k.edit()
    one_window()
    vim.api.nvim_set_current_buf(k.buf)
    type_line(k)
    local at = {}
    vim.keymap.set("i", "<F6>", rhs or "<Cmd>w<CR>")
    vim.keymap.set("i", "<F5>", function() at.n = #notes end)
    local n0 = #notes
    covers(v, function()
      k.run(function() press("A xyz<F6><F5><Esc>") end)
      idle()
      settle(n0)
    end)
    pcall(vim.keymap.del, "i", "<F6>")
    pcall(vim.keymap.del, "i", "<F5>")
    pcall(vim.cmd, "stopinsert")
    return n0, at.n or #notes
  end

  local plain = {}
  -- b: the row is not covered: one line, no newline; a WARN is said inside the write
  for _, k in ipairs(bufs()) do
    local label = "W18 b " .. k.name
    local n0, upto = key_write(k, false)
    local all = said(n0)
    chk(label .. ": one line at WARN or above", #all == 1, vim.inspect(all))
    local n = all[1] or { msg = "" }
    chk(label .. ": no newline at its end", not newline_at_end(n.msg), vim.inspect(n.msg))
    chk(label .. ": said at its level", n.level == k.level, tostring(n.level))
    if k.level == WARN then
      chk(label .. ": the WARN is said inside the write", #said(n0, upto) == 1, vim.inspect(said(n0, upto)))
    end
    plain[k.name] = n.msg
  end
  -- b2: the row is not covered: a WARN the write says on its way (a backend's
  -- exit) is said inside the write, and the write's own line, an ERROR, after it
  do
    local k = bufs()[3]
    k.run = function(fn) with_down_uri(fn, true) end
    local label = "W18 b2 a WARN on the way, then the write's line"
    local n0, upto = key_write(k, false)
    H.wait(3000, function() return #said(n0) >= 2 end)
    local inside, all = said(n0, upto), said(n0)
    chk(label .. ": the WARN is said inside the write", #inside == 1 and inside[1].level == WARN and inside[1].msg == EXIT_WARN,
      vim.inspect(inside))
    chk(label .. ": the write's line after it, at ERROR", #all == 2 and all[2].level == ERROR
      and all[2].msg == J._fit_said({ DOWN_LINE }) and not newline_at_end(all[2].msg), vim.inspect(all))
  end
  -- a: the row is covered: nothing by the end of the write, then the line with one newline
  for _, k in ipairs(bufs()) do
    local label = "W18 a " .. k.name
    local n0, upto = key_write(k, true)
    chk(label .. ": nothing at WARN or above inside the write", #said(n0, upto) == 0, vim.inspect(said(n0, upto)))
    local all = said(n0)
    chk(label .. ": one line at WARN or above after the write", #all == 1, vim.inspect(all))
    local n = all[1] or { msg = "" }
    chk(label .. ": it ends in one newline", newline_at_end(n.msg) and n.msg:sub(-2, -2) ~= "\n", vim.inspect(n.msg))
    chk(label .. ": it is the line the uncovered row gets", n.msg:sub(1, -2) == plain[k.name],
      vim.inspect(n.msg) .. " vs " .. vim.inspect(plain[k.name]))
    chk(label .. ": said at its level", n.level == k.level, tostring(n.level))
    chk(label .. ": nothing is kept and the write holds nothing", #J._said_in_write == 0 and J._write_holds == nil,
      tostring(#J._said_in_write) .. " " .. tostring(J._write_holds))
  end

  -- c: writes no key drives, the row covered: an autosave timer, an autosave on
  -- InsertLeave (typed and run as an event)
  local function no_newline_since(label, n0)
    settle(n0)
    local all = said(n0)
    chk(label .. ": a line was said", #all >= 1, vim.inspect(all))
    local nl = vim.tbl_filter(function(n) return newline_at_end(n.msg) end, all)
    chk(label .. ": no line ends in a newline", #nl == 0, vim.inspect(all))
  end
  local function unattended(k, how)
    reset_state()
    k.edit()
    one_window()
    vim.api.nvim_set_current_buf(k.buf)
    local n0 = #notes
    covers(true, function()
      k.run(function()
        if how == "timer" then
          local done
          vim.defer_fn(function() pcall(vim.cmd, "silent! write"); done = true end, 20)
          H.wait(5000, function() return done end)
        else
          type_line(k)
          local au = vim.api.nvim_create_autocmd("InsertLeave", { group = WGRP, nested = true, callback = function()
            pcall(vim.cmd, "silent! write")
          end })
          if how == "typed" then press("A xyz<Esc>") else pcall(vim.api.nvim_exec_autocmds, "InsertLeave", {}) end
          pcall(vim.api.nvim_del_autocmd, au)
        end
      end)
      idle()
      settle(n0)
    end)
    return n0
  end
  local three = bufs()
  for _, k in ipairs({ three[1], three[2] }) do
    for _, how in ipairs({ "timer", "typed", "event" }) do
      local label = ("W18 c %s, %s"):format(k.name, how == "timer" and "a vim.defer_fn autosave"
        or how == "typed" and "an InsertLeave autosave, keys typed" or "an InsertLeave autosave, the event run")
      no_newline_since(label, unattended(k, how))
    end
  end

  -- d: a notifier in place of vim.notify gets the whole line, no newline
  do
    local k = kind("notebook")
    local label = "W18 d a notifier in place of vim.notify"
    local keep = vim.notify
    vim.notify = function(msg, level) notes[#notes + 1] = { msg = tostring(msg), level = level } end
    local own = J._own_notify()
    local l0 = size_of(LUALOG)
    local n0 = key_write(k, true)
    vim.notify = keep
    chk(label .. ": the editor takes it for a notifier of another kind", own == false, tostring(own))
    local all = said(n0)
    chk(label .. ": one line", #all == 1, vim.inspect(all))
    local n = all[1] or { msg = "" }
    chk(label .. ": no newline at its end", not newline_at_end(n.msg), vim.inspect(n.msg))
    chk(label .. ": the whole line, as the log has it", n.msg ~= "" and log_from(l0):find(n.msg, 1, true) ~= nil, vim.inspect(n.msg))
  end

  -- e: the real test, a line typed in Normal mode
  do
    local k = kind("notebook")
    local label = "W18 e :w | lua typed in Normal mode"
    reset_state()
    one_window()
    vim.api.nvim_set_current_buf(k.buf)
    local n0 = #notes
    typed(":w | lua _G.after = 1")
    idle()
    no_newline_since(label, n0)
    chk(label .. ": the rest of the line did not run", _G.after == nil, tostring(_G.after))
  end

  -- f: the mark goes with the lines it was set for
  do
    local k = kind("notebook")
    local n0 = key_write(k, true)
    chk("W18 f the key-driven write first: its line ends in a newline", #said(n0) == 1 and newline_at_end(said(n0)[1].msg),
      vim.inspect(said(n0)))
    no_newline_since("W18 f then an autosave timer on the same buffer", unattended(k, "timer"))
  end

  -- g: the editor's own test, the row covered while the write runs (Insert
  -- mode) and not when its line is said (the keys ended Insert mode before the
  -- loop's next turn): the WARN the write says on its way is kept with its
  -- ERROR, and they are said as one line with no newline
  do
    local k = bufs()[3]
    k.run = function(fn) with_down_uri(fn, true) end
    local label = "W18 g Insert mode left before the line is said"
    local n0, upto = key_write(k, real)
    chk(label .. ": the WARN was kept for the end of the write", #said(n0, upto) == 0, vim.inspect(said(n0, upto)))
    local all = said(n0)
    chk(label .. ": one line after the write", #all == 1, vim.inspect(all))
    chk(label .. ": no newline at its end", all[1] ~= nil and not newline_at_end(all[1].msg), vim.inspect(all))
  end

  -- h: a WARN and an ERROR one write kept are said as one line at the highest level
  do
    local label = "W18 h a WARN then an ERROR kept by one write"
    reset_state()
    local n0 = #notes
    covers(false, function()
      J._write_enter()
      J._write_holds = true
      J._say_own("jupynvim: w18 h, a warning first", WARN)
      J._say_own("jupynvim: w18 h, then an error", ERROR)
      J._write_holds = nil
      J._write_leave()
      settle(n0)
    end)
    local all = said(n0)
    chk(label .. ": one line", #all == 1, vim.inspect(all))
    chk(label .. ": at ERROR", all[1] ~= nil and all[1].level == ERROR, vim.inspect(all))
  end
  chk("W18 the test of the row is the editor's own again", J._mode_line_covers == real)
end)

-- ── W15: a write while Neovim starts ────────────────────────────────────────
-- nvim --headless <notebook> -c w -c "qa!", the notebook's folder gone so the
-- write fails: the line after the write runs and the editor exits, under an
-- alarm (an interrupt during startup drops every later -c and the editor
-- never exits).
case("W15 a failed write during startup interrupts nothing", function()
  local sub = dir .. "/w15"
  vim.fn.mkdir(sub, "p")
  local path = sub .. "/w15.ipynb"
  H.fixture(path)
  local marker = dir .. "/w15-marker"
  vim.fn.delete(marker)
  local init = dir .. "/w15-init.lua"
  local repo = vim.fn.getcwd()
  vim.fn.writefile({
    "package.path = '" .. repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;' .. package.path",
    "vim.opt.runtimepath:prepend('" .. repo .. "')",
    "require('jupynvim').setup({ core_path = '" .. CORE .. "', auto_install = false, log_level = 'warn' })",
  }, init)
  -- the editor opens the notebook, an edit is made and the folder goes
  local prep = table.concat({
    "lua vim.wait(20000, function() return require('jupynvim.notebook').get(vim.api.nvim_get_current_buf()) ~= nil end)",
    "vim.bo.modified = true",
    "vim.fn.delete('" .. sub .. "', 'rf')",
  }, "; ")
  local l0 = size_of(LUALOG)
  local t0 = vim.uv.hrtime()
  local res = vim.system({
    "perl", "-e", "alarm 30; exec @ARGV", vim.v.progpath, "--headless", "-u", init, path,
    "-c", prep, "-c", "w",
    "-c", "lua io.open('" .. marker .. "', 'w'):close()", "-c", "qa!",
  }, { text = true }):wait()
  local secs = (vim.uv.hrtime() - t0) / 1e9
  chk("W15 the editor reached qa! (exit 0, no alarm)", res.code == 0 and (res.signal or 0) == 0,
    "rc " .. tostring(res.code) .. " signal " .. tostring(res.signal))
  chk("W15 within 10 s of the start", secs < 10 + 0, ("%.1f s"):format(secs))
  chk("W15 the command after the failed write ran", vim.uv.fs_stat(marker) ~= nil)
  local said = (res.stdout or "") .. (res.stderr or "") .. log_from(l0)
  chk("W15 the write really failed (the editor said so, on screen or in its log)", said:find("save failed", 1, true) ~= nil, said:sub(-300))
end)

-- ── W1q: the lines that would quit the editor ──────────────────────────────
-- Last: a write-all that quits goes on to quit when its writes all worked, so
-- a line that is not stopped can end the editor; the check is then a FAIL line
-- said as it goes. Only the failing buffer is changed.
case("W1q a write-all that quits does not, and stops the line", function()
  for _, kname in ipairs(KINDS) do
    for _, cmd in ipairs({ "confirm wqa", "wqa", "xa" }) do
      local w = world()
      local k = kind(kname)
      local label = ("W1q %s, :%s | lua"):format(k.name, cmd)
      reset_state()
      for _, b in ipairs({ w.pa, w.pb, w.pc, w.pd }) do vim.bo[b.buf].modified = false end
      vim.bo[w.l.buf].modified = false
      vim.bo[kname == "notebook" and w.u.buf or w.f.buf].modified = false
      k.edit()
      one_window()
      vim.api.nvim_set_current_buf(k.buf)
      local before = lines_of(k.buf)
      local guard = watch_quit(label)
      local n0, out = round(k, function() typed(":" .. cmd .. " | lua _G.after = 1") end)
      vim.api.nvim_del_autocmd(guard)
      chk(label .. ": the editor runs", true)
      stopped(label, k, before, n0, out)
    end
  end
end)

G.finish()
