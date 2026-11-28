-- The remote save and the exit names of a remote backend against a real sshd
-- in a Linux container. Run by tests/container/remote/remote_container.sh,
-- which starts the container (tests/fixtures/remote_container/Dockerfile),
-- copies the backend and a key in, and hands this spec the container's name,
-- its port, the keys and a folder in JNV_RC_NAME, JNV_RC_PORT, JNV_RC_KEY,
-- JNV_RC_KEY_OTHER, JNV_RC_DIR and JNV_RC_SSH (the real ssh). It cannot run
-- without them, so it is no section of tests/run_all.sh (which only checks
-- that it parses).
--
-- The profile `ctr` is jnv@127.0.0.1 with the container's port and key, and
-- no ControlMaster. `ssh` first on PATH is a stand-in that logs its argv and
-- runs the real ssh, so each case can read the words the editor used. The
-- notebooks hold a 200 KiB PNG output and no kernel starts for them (a
-- language no kernelspec has), so only the ssh channel and the backend are
-- under test. Every signal reaches a process of the container by its pid
-- (`docker exec <name> kill -N <pid>...`, the session's members leader
-- first), never a group.
--
--   C1 a remote :w with only the backend gone (the guard tripped, the host
--      answering) writes the file over ssh: the editor's copy in the file's
--      own form with the mode 640 kept, within 2 s (P25), no copy under
--      recovered/, no ERROR, the argv has -o BatchMode=yes and the control
--      socket, and stdin is no terminal
--   C2 the container paused (unpaused again whatever happens): the write
--      fails within the bound, the local copy is made, the buffer stays
--      modified, the file is as it was
--   C3 the session's group SIGKILLed: the exit is a lost session or
--      connection, then SIGKILL once the next wrapper read the record; code=255
--      is shown nowhere
--   C4 the backend alone SIGKILLed: SIGKILL at once
--   C5 the group SIGTERMed: SIGTERM at once
--   C6 the container paused for 20 s (past the ServerAlive window of ssh),
--      unpaused, then :JupynvimRecover: the notebook is restored and nothing
--      is named SIGKILL since the pause
--   C7 a key the container does not accept: the save fails without a prompt
--      (BatchMode), within the bound, and the local copy is made
--   C8 a file of another owner (root's, writable by jnv's group) is written in
--      place: its owner, group and mode stay
--
-- JNV_RC_CASES (space-separated first words of case names, "C1 C7") runs
-- only those cases.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path

if vim.env.JNV_RC_CASES and vim.trim(vim.env.JNV_RC_CASES) ~= "" then vim.env.JNV_RESTART_CASES = vim.env.JNV_RC_CASES end
local G = require("lib.restart.restart_guard")
local H, J, NB, dir, chk, info, need, case = G.H, G.J, G.NB, G.dir, G.chk, G.info, G.need, G.case
local ERROR, WARN, notes, blocked, notice_of, T = G.ERROR, G.WARN, G.notes, G.blocked, G.notice_of, G.T
local reset_world, level_since, all_since, set_source, ms_since = G.reset_world, G.level_since, G.all_since, G.set_source, G.ms_since
local file_cell, src_of, decode_file, first_diff, model_bytes = G.file_cell, G.src_of, G.decode_file, G.first_diff, G.model_bytes
local expected_copy, wait_kernel, errors_settled = G.expected_copy, G.wait_kernel, G.errors_settled
local Ipynb = require("jupynvim.notebook.ipynb")

local NAME, PORT, KEY, KEY_OTHER = vim.env.JNV_RC_NAME, vim.env.JNV_RC_PORT, vim.env.JNV_RC_KEY, vim.env.JNV_RC_KEY_OTHER
local WORK, REAL_SSH = vim.env.JNV_RC_DIR, vim.env.JNV_RC_SSH
if not (NAME and PORT and KEY and KEY_OTHER and WORK and REAL_SSH) then
  io.write("remote_container_spec.lua runs under tests/container/remote/remote_container.sh, which starts the container\n")
  vim.cmd("cquit 2")
end

local LUALOG = require("jupynvim.log").path()
local function log_size()
  local st = vim.uv.fs_stat(LUALOG)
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
local function count_lines(text, needle)
  local n = 0
  for line in text:gmatch("[^\n]+") do
    if line:find(needle, 1, true) then n = n + 1 end
  end
  return n
end

-- ── the container ──────────────────────────────────────────────────────────

local function docker(args, stdin)
  local cmd = { "docker" }
  vim.list_extend(cmd, args)
  return vim.system(cmd, { text = false, stdin = stdin }):wait(120000)
end
-- a command in the container as jnv (as root with `root`)
local function dexec(args, stdin, root)
  local cmd = { "exec" }
  if stdin then cmd[#cmd + 1] = "-i" end
  vim.list_extend(cmd, { "-u", root and "root" or "jnv", NAME })
  vim.list_extend(cmd, args)
  return docker(cmd, stdin)
end
local function remote_read(path)
  local res = dexec({ "cat", path })
  return res.code == 0 and res.stdout or nil
end
local function remote_mode(path)
  local res = dexec({ "stat", "-c", "%a", path })
  return res.code == 0 and vim.trim(res.stdout) or nil
end
local function remote_write(path, bytes)
  return dexec({ "sh", "-c", 'cat > "$1"', "sh", path }, bytes).code == 0
end
-- the members of the process group `pgid` in the container, leader first
local function members(pgid)
  local pids = {}
  for l in (dexec({ "ps", "-eo", "pid=,pgid=" }).stdout or ""):gmatch("[^\n]+") do
    local pid, pg = l:match("^%s*(%d+)%s+(%d+)")
    if pid and tonumber(pg) == pgid then pids[#pids + 1] = tonumber(pid) end
  end
  table.sort(pids)
  return pids
end
local function pgid_of(pid)
  return tonumber(vim.trim(dexec({ "ps", "-o", "pgid=", "-p", tostring(pid) }).stdout or ""))
end
-- each pid gets the signal on its own, in the order given
local function signal(sig, pids)
  local args = { "kill", "-" .. sig }
  for _, p in ipairs(pids) do args[#args + 1] = tostring(p) end
  return dexec(args)
end

local paused = false
local function pause()
  paused = true
  return docker({ "pause", NAME })
end
local function unpause()
  paused = false
  return docker({ "unpause", NAME })
end

-- ── the profile, the ssh stand-in and the notebooks ───────────────────────

local shim = WORK .. "/shim"
local calls_log = WORK .. "/ssh-calls"
vim.fn.mkdir(shim, "p")
vim.fn.writefile({
  "#!/bin/sh",
  ([[{ printf 'CALL tty=%%s' "$([ -t 0 ] && echo yes || echo no)"; for a; do printf ' %%s' "$a"; done; printf '\n'; } >> '%s']]):format(calls_log),
  ([[exec '%s' "$@"]]):format(REAL_SSH),
}, shim .. "/ssh")
vim.fn.setfperm(shim .. "/ssh", "rwxr-xr-x")
local path0 = vim.env.PATH
vim.env.PATH = shim .. ":" .. path0

local function ssh_calls()
  local t = {}
  if vim.fn.filereadable(calls_log) == 1 then
    for _, l in ipairs(vim.fn.readfile(calls_log)) do t[#t + 1] = l end
  end
  return t
end
-- the calls that are saves (their command holds the save script's variable)
local function save_calls()
  return vim.tbl_filter(function(l) return l:find("JNV_P=", 1, true) ~= nil end, ssh_calls())
end

local function profile(key)
  J.config.remote = J.config.remote or {}
  J.config.remote.ctr = {
    host = "jnv@127.0.0.1",
    ssh_args = { "-p", PORT, "-i", key, "-o", "IdentitiesOnly=yes", "-o", "UserKnownHostsFile=" .. WORK .. "/kh",
      "-o", "StrictHostKeyChecking=accept-new", "-o", "LogLevel=ERROR" },
  }
  J._binary_verified = J._binary_verified or {}
  J._binary_verified.ctr = true
end

local PNG
local function big_notebook()
  local model = H.fixture_model()
  PNG = vim.base64.encode(require("png_fixture")(256, 201, 7))
  model.cells[4].outputs[1].data["image/png"] = PNG
  model.metadata.kernelspec = { display_name = "none", language = "rcnone", name = "rc-none" }
  model.metadata.language_info = { name = "rcnone" }
  -- not in the writer's own form (keys in the order Neovim's encoder gives
  -- them, one line), so the check that the file keeps its form can fail
  return vim.json.encode(H.file_form(model)) .. "\n"
end

local counter = 0
-- A notebook of the container on the alias ctr, the backend answered: { nb, buf, path, core, pgid, bytes }
local function open_remote(label, limit)
  reset_world()
  profile(KEY)
  J._crash_limit = limit or 1
  J._exit_tokens = {}
  J._last_exit = nil
  vim.fn.delete(calls_log)
  counter = counter + 1
  local path = ("/home/jnv/nb/%s-%d.ipynb"):format(label, counter)
  local bytes = big_notebook()
  need(label .. ": the notebook is in the container", remote_write(path, bytes))
  local n0 = #notes
  local buf = J.open(path, { alias = "ctr" })
  -- a remote open returns with its placeholder and fills it on the answer
  -- (v0.5.0 w2-fastopen)
  H.wait(30000, function() return buf ~= nil and NB.get(buf) ~= nil end)
  local nb = buf and NB.get(buf)
  need(label .. ": the notebook opens", nb ~= nil, all_since(n0))
  local cl = J.clients.ctr
  need(label .. ": the backend in the container answered", H.wait(30000, function()
    return cl ~= nil and cl.info ~= nil and tonumber(cl.info.pid) ~= nil
  end), "no backend_info")
  wait_kernel(nb)
  local core = tonumber(cl.info.pid)
  return { nb = nb, buf = buf, path = path, core = core, pgid = pgid_of(core), bytes = bytes, label = label }
end

local function edit(r)
  set_source(r.nb, "c2", "y = 2  # container edit")
  J._sync_model(r.nb)
end

local function recovered_files()
  local root = vim.fn.stdpath("state") .. "/jupynvim/recovered"
  local t = {}
  for _, p in ipairs(vim.fn.globpath(root, "**", true, true)) do
    if vim.fn.isdirectory(p) == 0 then t[#t + 1] = p end
  end
  return t
end

-- the session's members killed with `sig`, leader first (the wrapper's sh dies
-- before it can run another line, as when the whole session goes at once)
local function kill_session(r, sig)
  need(r.label .. ": the session has members", r.pgid ~= nil and #members(r.pgid) >= 2, tostring(r.pgid))
  return signal(sig, members(r.pgid))
end

local function notices_with(nb, what)
  local t = {}
  for _, l in ipairs(nb._notice_log or {}) do
    if l:find(what, 1, true) then t[#t + 1] = l end
  end
  return t
end
local function restored(nb) return nb.detached == nil and nb.notice ~= nil and nb.notice.kind ~= "restarting" end

-- A guard-tripped notebook: the session killed, the notebook blocked, the host still answering.
local function tripped(label)
  local r = open_remote(label, 1)
  kill_session(r, "KILL")
  need(label .. ": the notebook is blocked", H.wait(30000, function() return blocked(r.nb) end), notice_of(r.nb))
  edit(r)
  return r
end

-- ── C1, C2, C7: the write ──────────────────────────────────────────────────

case("C1 a remote :w with only the backend gone writes the file over ssh", function()
  local r = tripped("C1")
  need("C1 the file's mode is made 640", dexec({ "chmod", "640", r.path }).code == 0)
  local old = remote_read(r.path)
  local before = #recovered_files()
  local n1 = #notes
  local t0 = vim.uv.hrtime()
  local ok, err = pcall(vim.cmd, "write")
  local ms = ms_since(t0)
  H.wait(300)
  local got = remote_read(r.path)
  local want = Ipynb.encode(r.nb:to_model(), (Ipynb.read_tree(old)))
  chk("C1 the write ran", ok, tostring(err))
  chk("C1 the buffer is not modified", vim.bo[r.buf].modified == false)
  chk("C1 the file in the container is the editor's copy in the file's own form", got == want, first_diff(got, want))
  chk("C1 and that form is not the default one", got ~= Ipynb.encode(r.nb:to_model(), nil))
  chk("C1 the mode is the old one", remote_mode(r.path) == "640", tostring(remote_mode(r.path)))
  local doc = got and vim.json.decode(got) or nil
  chk("C1 the edit and the 200 KiB image are in it", doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # container edit" and
    file_cell(doc, "c3").outputs[1].data["image/png"] == PNG)
  chk("C1 no ERROR", #level_since(n1, ERROR) == 0, table.concat(level_since(n1, ERROR), " | "))
  chk("C1 nothing new under recovered/", #recovered_files() == before, table.concat(recovered_files(), " "))
  chk("C1 within 2 s (P25)", ms < 2000, tostring(ms))
  info(("C1 the write took %.0f ms"):format(ms))
  local saves = save_calls()
  chk("C1 one ssh channel", #saves == 1, tostring(#saves))
  local words = " " .. (saves[1] or "") .. " "
  chk("C1 its argv has -T and -o BatchMode=yes, the container's port and key, and stdin is no terminal",
    words:find(" tty=no ", 1, true) and words:find(" -T ", 1, true) and words:find(" -o BatchMode=yes ", 1, true) and
    words:find(" -p " .. PORT .. " ", 1, true) and words:find(" -i " .. KEY .. " ", 1, true) and
    words:find(" jnv@127.0.0.1 ", 1, true), words:sub(1, 400))
  chk("C1 its argv names the alias's control socket", words:find(" -o ControlPath=" .. vim.fn.stdpath("cache") .. "/jupynvim/cm-ctr ", 1, true), words:sub(1, 400))
end)

case("C2 the container paused: the write fails within the bound and the copy is made", function()
  local r = tripped("C2")
  local old = remote_read(r.path)
  local before = #recovered_files()
  local n1, l1 = #notes, log_size()
  pause()
  local ok, err, ms
  local pok, perr = pcall(function()
    local t0 = vim.uv.hrtime()
    ok, err = pcall(vim.cmd, "write")
    ms = ms_since(t0)
  end)
  unpause()
  need("C2 the case ran", pok, tostring(perr))
  local errs = errors_settled(n1, 10000)
  local copy = expected_copy(r.path):gsub("/recovered/fake/", "/recovered/ctr/")
  chk("C2 the write ran", ok, tostring(err))
  chk("C2 the buffer is still modified", vim.bo[r.buf].modified == true)
  chk("C2 the file in the container is as it was", remote_read(r.path) == old)
  chk("C2 one copy more under recovered/, the editor's copy", #recovered_files() == before + 1 and H.read(copy) == model_bytes(r.nb),
    table.concat(recovered_files(), " "))
  chk("C2 one ERROR, within the width", #errs == 1 and vim.api.nvim_strwidth(errs[1]) <= vim.v.echospace, table.concat(errs, " | "))
  chk("C2 the Lua log names the remote path", count_lines(log_from(l1), "ctr:" .. r.path) >= 1, log_from(l1):sub(-300))
  chk("C2 within 30 s (P25)", ms < 30000, tostring(ms))
  info(("C2 the write waited %.1f s"):format(ms / 1000))
end)

case("C7 a key the container does not accept: no prompt, the copy within the bound", function()
  local r = tripped("C7")
  local old = remote_read(r.path)
  local before = #recovered_files()
  local n1, l1 = #notes, log_size()
  profile(KEY_OTHER)
  local t0 = vim.uv.hrtime()
  local ok, err = pcall(vim.cmd, "write")
  local ms = ms_since(t0)
  local errs = errors_settled(n1, 10000)
  local copy = expected_copy(r.path):gsub("/recovered/fake/", "/recovered/ctr/")
  chk("C7 the write ran", ok, tostring(err))
  chk("C7 the buffer is still modified", vim.bo[r.buf].modified == true)
  chk("C7 the file in the container is as it was", remote_read(r.path) == old)
  chk("C7 one copy more under recovered/, the editor's copy", #recovered_files() == before + 1 and H.read(copy) == model_bytes(r.nb),
    table.concat(recovered_files(), " "))
  chk("C7 one ERROR", #errs == 1, table.concat(errs, " | "))
  chk("C7 the Lua log says the key was refused", count_lines(log_from(l1), "Permission denied") >= 1, log_from(l1):sub(-300))
  local saves = save_calls()
  chk("C7 one channel, with BatchMode=yes and no terminal", #saves == 1 and (" " .. saves[1] .. " "):find(" -o BatchMode=yes ", 1, true) and
    saves[1]:find("tty=no", 1, true), table.concat(saves, "\n"):sub(1, 400))
  chk("C7 within 30 s (P25), and without a wait for a prompt", ms < 30000, tostring(ms))
  info(("C7 the write took %.1f s"):format(ms / 1000))
end)

case("C8 a file of another owner is written in place and keeps its owner", function()
  local r = tripped("C8")
  need("C8 the file is root's, writable by the group of jnv",
    dexec({ "sh", "-c", 'chown root:jnv "$1" && chmod 664 "$1"', "sh", r.path }, nil, true).code == 0)
  local old = remote_read(r.path)
  local before = #recovered_files()
  local n1 = #notes
  local ok, err = pcall(vim.cmd, "write")
  H.wait(300)
  local got = remote_read(r.path)
  local want = Ipynb.encode(r.nb:to_model(), (Ipynb.read_tree(old)))
  chk("C8 the write ran", ok, tostring(err))
  chk("C8 the buffer is not modified", vim.bo[r.buf].modified == false)
  chk("C8 the file is the editor's copy in the file's own form", got == want, first_diff(got, want))
  local who = vim.trim(dexec({ "stat", "-c", "%U:%G %a", r.path }).stdout or "")
  chk("C8 the owner, the group and the mode are the old ones (a rename would have made the file jnv's)", who == "root:jnv 664", who)
  chk("C8 no ERROR, nothing new under recovered/", #level_since(n1, ERROR) == 0 and #recovered_files() == before,
    table.concat(level_since(n1, ERROR), " | "))
  chk("C8 no temporary file is left in the folder", vim.trim(dexec({ "sh", "-c", 'ls -A /home/jnv/nb | grep -c jupynvim-save || true' }).stdout or "") == "0")
end)

-- ── C3 to C6: the exit names ───────────────────────────────────────────────

-- the first notice's text after the exit, the notebook restored, the log since
local function exit_round(label, kill)
  local r = open_remote(label, 3)
  r.nb._notice_log = {}
  local n0, l0 = #notes, log_size()
  kill(r)
  need(label .. ": the editor noticed the exit", H.wait(30000, function() return #r.nb._notice_log >= 1 end), "no notice")
  return r, n0, l0
end
local function shows_255(r, n0, l0)
  local said = table.concat(r.nb._notice_log or {}, " | ") .. " | " .. all_since(n0) .. " | " .. log_from(l0)
  return said:find("code=255", 1, true) ~= nil
end

case("C3 the session group SIGKILLed is a lost session, then SIGKILL", function()
  local r, n0, l0 = exit_round("C3", function(x) kill_session(x, "KILL") end)
  chk("C3 the first notice reads a lost session or connection", r.nb._notice_log[1] == T("restarting", "session or connection lost"),
    vim.inspect(r.nb._notice_log[1]))
  need("C3 the notebook is restored", H.wait(60000, function() return restored(r.nb) end), notice_of(r.nb))
  H.wait(20000, function() return #notices_with(r.nb, T("restarting", "SIGKILL")) >= 1 end)
  chk("C3 the notice log then holds SIGKILL, once", #notices_with(r.nb, T("restarting", "SIGKILL")) == 1, table.concat(r.nb._notice_log, " | "))
  local ltext = log_from(l0)
  chk("C3 the Lua log has exited (SIGKILL) once and the lost session once",
    count_lines(ltext, "jupynvim-core (ctr) exited (SIGKILL)") == 1 and
    count_lines(ltext, "jupynvim-core (ctr) exited (session or connection lost)") == 1, ltext:sub(-400))
  chk("C3 code=255 is shown nowhere", not shows_255(r, n0, l0), table.concat(r.nb._notice_log, " | "))
end)

case("C4 the backend alone SIGKILLed is SIGKILL at once", function()
  local r, n0, l0 = exit_round("C4", function(x) signal("KILL", { x.core }) end)
  chk("C4 the first notice names SIGKILL", r.nb._notice_log[1] == T("restarting", "SIGKILL"), vim.inspect(r.nb._notice_log[1]))
  need("C4 the notebook is restored", H.wait(60000, function() return restored(r.nb) end), notice_of(r.nb))
  H.wait(2000)
  local ltext = log_from(l0)
  chk("C4 the Lua log names SIGKILL once and no refinement came",
    count_lines(ltext, "jupynvim-core (ctr) exited (SIGKILL)") == 1 and not ltext:find("jupynvim-prev-exit", 1, true), ltext:sub(-400))
  chk("C4 nothing says lost or code=255", not ltext:find("session or connection lost", 1, true) and not shows_255(r, n0, l0),
    table.concat(r.nb._notice_log, " | "))
end)

case("C5 the session group SIGTERMed is SIGTERM at once", function()
  local r, n0, l0 = exit_round("C5", function(x) kill_session(x, "TERM") end)
  chk("C5 the first notice names SIGTERM", r.nb._notice_log[1] == T("restarting", "SIGTERM"), vim.inspect(r.nb._notice_log[1]))
  need("C5 the notebook is restored", H.wait(60000, function() return restored(r.nb) end), notice_of(r.nb))
  H.wait(2000)
  local ltext = log_from(l0)
  chk("C5 the Lua log names SIGTERM once", count_lines(ltext, "jupynvim-core (ctr) exited (SIGTERM)") == 1, ltext:sub(-400))
  chk("C5 nothing says lost, SIGKILL or code=255", not ltext:find("session or connection lost", 1, true) and
    not ltext:find("(SIGKILL)", 1, true) and not shows_255(r, n0, l0), table.concat(r.nb._notice_log, " | "))
end)

case("C6 the container paused for 20 s, unpaused, then :JupynvimRecover restores the notebook", function()
  local r = open_remote("C6", 3)
  r.nb._notice_log = {}
  local l0 = log_size()
  pause()
  local pok, perr = pcall(function()
    -- past the ServerAlive window of ssh (5 s, three times): the client gives up
    H.wait(21000, function() return false end)
  end)
  unpause()
  need("C6 the pause ran", pok, tostring(perr))
  local after_pause = log_size()
  H.wait(30000, function() return restored(r.nb) or blocked(r.nb) end)
  pcall(vim.cmd, "JupynvimRecover")
  need("C6 the notebook is restored", H.wait(90000, function() return restored(r.nb) end), notice_of(r.nb) .. " / " .. table.concat(r.nb._notice_log, " | "))
  local ltext = log_from(l0)
  chk("C6 the editor saw the exit of the backend", count_lines(ltext, "jupynvim-core (ctr) exited") >= 1, ltext:sub(-400))
  chk("C6 nothing is named SIGKILL since the pause", not log_from(after_pause):find("(SIGKILL)", 1, true) and
    #notices_with(r.nb, "SIGKILL") == 0, table.concat(r.nb._notice_log, " | "))
end)

-- ── the end ────────────────────────────────────────────────────────────────

if paused then unpause() end
vim.env.PATH = path0
G.finish()
