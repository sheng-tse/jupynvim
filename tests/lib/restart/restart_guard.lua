-- Shared by tests/spec/restart/restart_guard_spec.lua (G1 to G23) and tests/spec/restart/restart_guard2_spec.lua
-- (G24 and on): the requires, the check and case functions, the captured
-- notifications, the backend setup, and the helpers both specs use. One file
-- held both once and took longer than its hang guard (an alarm) at a load of
-- 50; tests/run_all.sh now runs each of them in parts as well
-- (tests/lib/restart/restart_parts.sh).
--
-- JNV_RESTART_CASES (space-separated first words of case names, for example
-- "G33 G35") runs only those cases; unset, every case runs.
-- JNV_RESTART_FROM, JNV_RESTART_BEFORE and JNV_RESTART_LIST run one part of a
-- spec or list its cases (H.part() in tests/lib/restart/restart_helpers.lua).

local H = require("lib.restart.restart_helpers")
local J = require("jupynvim")
local RPC = require("jupynvim.rpc")
local NB = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
-- the editor's own .ipynb writer; the tree before the restart work has none
local _, Ipynb = pcall(require, "jupynvim.notebook.ipynb")
if type(Ipynb) ~= "table" then Ipynb = nil end

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
H.setup_env(dir)

local failures = {}
local function chk(name, ok, detail)
  io.write((ok and "  ok " or "FAIL ") .. name .. (not ok and detail and (" -- " .. detail) or "") .. "\n")
  if not ok then failures[#failures + 1] = name end
end
local function info(msg) io.write("  .. " .. msg .. "\n") end

-- A prerequisite: reported like a check, and the case stops when it fails (the
-- checks after it would only repeat the same missing piece).
local ABORT = {}
local function need(name, ok, detail)
  chk(name, ok, detail)
  if not ok then error(ABORT, 0) end
end

-- JNV_RESTART_CASES, space-separated first words of case names ("G33 G35"),
-- runs only those cases; unset, every case runs.
local only
if vim.env.JNV_RESTART_CASES and vim.trim(vim.env.JNV_RESTART_CASES) ~= "" then
  only = {}
  for w in vim.env.JNV_RESTART_CASES:gmatch("%S+") do only[w] = true end
end

local part = H.part()

local function case(name, fn)
  if not part.takes(name) then return end
  if only and not only[name:match("^%S+")] then return end
  local t0 = vim.uv.hrtime()
  local ok, err = xpcall(fn, function(e) if e == ABORT then return e end return debug.traceback(e) end)
  if not ok and err ~= ABORT then chk(name .. " completed", false, tostring(err)) end
  part.timed(name, t0)
end

local WARN, ERROR, INFO = vim.log.levels.WARN, vim.log.levels.ERROR, vim.log.levels.INFO

local notes, restore_notify = H.capture_notify()
local counter = H.spawn_counter(RPC)

local setup_ok, setup_err = pcall(J.setup,
  { core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, log_level = "warn" })
if not setup_ok then chk("setup", false, tostring(setup_err)) end
local CORE_CFG = J.config and J.config.core_path
local CORE = vim.env.JUPYNVIM_TEST_CORE
if not CORE then
  local ok, p = pcall(J._locate_core)
  CORE = ok and p or (vim.fn.getcwd() .. "/core/target/release/jupynvim-core")
end
-- an absolute path, so a case that changes the working directory still finds it
CORE = vim.fn.fnamemodify(CORE, ":p")
-- the stand-in for the ssh client (G27); absolute for the same reason
local FAKE_SSH = vim.fn.fnamemodify("tests/lib/remote/fake_ssh.py", ":p")

-- ── helpers ─────────────────────────────────────────────────────────────────

local function idx_of(nb, id)
  for i, c in ipairs(nb.cells) do if c.id == id then return i end end
end

local function alive(pid)
  return vim.trim(vim.fn.system({ "ps", "-o", "lstart=", "-p", tostring(pid) })) ~= ""
end

local function level_since(n0, level)
  local t = {}
  for i = n0 + 1, #notes do
    if notes[i].level == level then t[#t + 1] = notes[i].msg end
  end
  return t
end

-- WARN and ERROR notifies after the first `n0`, as one string ("" when none).
local function bad_since(n0)
  local t = {}
  for i = n0 + 1, #notes do
    local n = notes[i]
    if n.level == WARN or n.level == ERROR then t[#t + 1] = n.msg end
  end
  return table.concat(t, " | ")
end

local function all_since(n0)
  local t = {}
  for i = n0 + 1, #notes do t[#t + 1] = notes[i].msg end
  return table.concat(t, " | ")
end

-- A line of the editor's notice table, formatted ("" when the table is missing).
local function T(key, ...)
  local t = J._notice_text and J._notice_text[key]
  return t and t:format(...) or ""
end

local function done(nb)
  return nb.detached == nil and nb.notice ~= nil and nb.notice.kind == "restored"
end

local function blocked(nb)
  return nb.detached ~= nil and nb.detached.blocked == true
end

local function notice_of(nb) return nb.notice and nb.notice.text or "" end

local function winbar(win)
  return vim.api.nvim_get_option_value("winbar", { win = win, scope = "local" })
end

local function ex(cmd)
  local ok, err = pcall(vim.cmd, cmd)
  return ok, err
end

-- A client whose process has exited (the tree before the restart work sets no
-- `dead` flag, it only clears `job`).
local function gone(cl) return cl.dead == true or cl.job == nil end

local function stop_backends()
  local list, seen = {}, {}
  for _, cl in pairs(J.clients or {}) do
    if not seen[cl] then seen[cl] = true; list[#list + 1] = cl end
  end
  if J.client and not seen[J.client] then list[#list + 1] = J.client end
  for _, cl in ipairs(list) do
    if cl.handle and not gone(cl) and not cl.blocked then
      pcall(function() cl:stop() end)
      if not H.wait(3000, function() return gone(cl) end) then
        pcall(function() cl.handle:kill("sigkill") end)
        H.wait(1000, function() return gone(cl) end)
      end
    end
  end
end

-- the options that take cells from the message area, as the editor started: a
-- case that sets them (G26d, G38) is put back by reset_world
local ROOM0 = { showcmd = vim.o.showcmd, ruler = vim.o.ruler, laststatus = vim.o.laststatus }

local function reset_world()
  local bufs = {}
  for b in pairs(NB.all()) do bufs[#bufs + 1] = b end
  for _, b in ipairs(bufs) do pcall(vim.api.nvim_buf_delete, b, { force = true }) end
  pcall(vim.cmd, "silent! tabonly")
  pcall(vim.cmd, "silent! only")
  -- The window left keeps the window options of what it showed, and every
  -- window split from it copies them: an explorer or a terminal split of an
  -- earlier case (the explorer of a :JupynvimUseJob opens once its backend
  -- answered, under load after its case ended) leaves 'winfixwidth' on, and a
  -- split then keeps that window's width and takes the cells from the others.
  -- A case starts from a window of no fixed size, local and global value both.
  pcall(vim.cmd, "set nowinfixwidth nowinfixheight")
  -- the backends of an earlier case (the next one starts its own), and any
  -- stub that stands in for one
  stop_backends()
  for alias in pairs(J.clients or {}) do J.clients[alias] = nil end
  J.client = nil
  J._crash_log = {}
  J._start_failure_said = {}
  J._blocked = {}
  J._lifted_stubs = {}
  J._crash_limit = 3
  J._leaving = nil
  -- a check that compares a whole line needs a known message area: 200 columns
  -- is the screen harness's width (G1 sets 80 itself and G1b puts back what it found)
  vim.o.columns, vim.o.cmdheight = 200, 1
  vim.o.showcmd, vim.o.ruler, vim.o.laststatus = ROOM0.showcmd, ROOM0.ruler, ROOM0.laststatus
  J.config.core_path = CORE_CFG
  if J.config.remote then J.config.remote.fake = nil end
  counter.intercept = nil
end

local function open_nb(name, opts)
  local path = (opts and opts.dir or dir) .. "/" .. name .. ".ipynb"
  local model
  if opts and opts.forms then
    -- the forms notebook: the file's own form (key order, 1.0, image data);
    -- with opts.noids as an older Jupyter writes it, no cell ids; with
    -- opts.repeat_id its second cell repeats the first cell's id
    if opts.noids then
      H.copy_forms_noids(path)
    elseif opts.repeat_id then
      H.copy_forms_repeated_id(path)
    else
      H.copy_file(H.forms_path(), path)
    end
  else
    model = H.fixture(path, opts)
  end
  local n0 = #notes
  local buf = J.open(path, opts and opts.alias and { alias = opts.alias } or nil)
  -- a remote open returns with its placeholder and fills it on the answer
  -- (v0.5.0 w2-fastopen)
  if opts and opts.alias then H.wait(30000, function() return buf ~= nil and NB.get(buf) ~= nil end) end
  local nb = buf and NB.get(buf)
  if not nb then error("the notebook " .. name .. " did not open: " .. all_since(n0), 0) end
  return { path = path, buf = buf, nb = nb, win = vim.api.nvim_get_current_win(), model = model }
end

local function open_fake(name, sub)
  J.config.remote = J.config.remote or {}
  J.config.remote.fake = { host = "fake-host", transport_cmd = { CORE } }
  return open_nb(name, { alias = "fake", dir = sub })
end

-- Where the recovery copy of a remote notebook at `path` on the alias "fake"
-- must be: this spec's own copy of the naming rule (the code's rule is
-- checked against it, never used to compute it).
local function expected_copy(path)
  local ascii = function(str) return (str:gsub("[^0-9A-Za-z._-]", "_")) end
  return vim.fn.stdpath("state") .. "/jupynvim/recovered/fake/" .. vim.fn.sha256(path):sub(1, 16) .. "_" ..
    ascii(path):sub(-180)
end

local function wait_kernel(nb)
  H.wait(30000, function() return nb.kernel_started == true or nb.kernel_error ~= nil end)
  return nb.kernel_started == true
end

local orphans = {}
local function kernels_of(rec)
  for _, k in ipairs(rec.kernels) do orphans[#orphans + 1] = k end
end

-- Records a backend's kernels (for the cleanup), then signals it.
local function strike_client(cl, sig)
  local rec = { pid = cl.pid, kernels = H.kernel_pids(cl.pid) }
  rec.t0 = vim.uv.hrtime()
  vim.uv.kill(cl.pid, sig or "sigkill")
  kernels_of(rec)
  return rec
end
local function strike(sig) return strike_client(J.client, sig) end

local function ms_since(t0) return (vim.uv.hrtime() - t0) / 1e6 end

-- Replaces a cell's source in the buffer (an edit the backend has not seen).
local function set_source(nb, id, text)
  local r = CM.ranges(nb.buf)[idx_of(nb, id)]
  local was = vim.bo[nb.buf].modifiable
  vim.bo[nb.buf].modifiable = true
  vim.api.nvim_buf_set_lines(nb.buf, r.start, r.stop, false, vim.split(text, "\n", { plain = true }))
  vim.bo[nb.buf].modifiable = was
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = nb.buf })
end

local function out_text(c)
  local t = {}
  for _, out in ipairs(c.outputs or {}) do
    if out.output_type == "stream" then
      t[#t + 1] = type(out.text) == "table" and table.concat(out.text) or tostring(out.text)
    end
  end
  return table.concat(t)
end

local function decode_file(path)
  local s = H.read(path)
  if not s then return nil, "no file" end
  local ok, v = pcall(vim.json.decode, s)
  if not ok then return nil, tostring(v) end
  return v, s
end

local function file_cell(doc, id)
  for _, c in ipairs(doc and doc.cells or {}) do if c.id == id then return c end end
end

local function src_of(c)
  if not c then return nil end
  return type(c.source) == "table" and table.concat(c.source) or c.source
end

local function ftext(c)
  local t = {}
  for _, out in ipairs(c and c.outputs or {}) do
    if out.output_type == "stream" then
      t[#t + 1] = type(out.text) == "table" and table.concat(out.text) or tostring(out.text)
    end
  end
  return table.concat(t)
end

-- What the editor's writer makes of the notebook as it is now.
local function model_bytes(nb)
  if not Ipynb then return nil end
  local ok, res = pcall(function() return Ipynb.encode(nb:to_model()) end)
  return ok and res or nil
end

-- Where two strings first differ, with some text around it, for a failure line.
local function first_diff(a, b)
  a, b = a or "", b or ""
  local n = math.min(#a, #b)
  local i = 1
  while i <= n and a:byte(i) == b:byte(i) do i = i + 1 end
  local function around(s) return vim.inspect(s:sub(math.max(1, i - 40), i + 40)) end
  return ("first difference at byte %d (%d vs %d bytes): %s vs %s"):format(i, #a, #b, around(a), around(b))
end

-- Runs fn with the ssh and rm commands of :JupynvimDisconnect answered by the
-- spec (the alias is not a real host); everything else goes through.
local function without_ssh(fn)
  local orig = vim.fn.system
  vim.fn.system = function(cmd, ...)
    if type(cmd) == "table" and (cmd[1] == "ssh" or cmd[1] == "rm") then return "" end
    return orig(cmd, ...)
  end
  local ok, err = pcall(fn)
  vim.fn.system = orig
  if not ok then error(err, 0) end
end

-- The ERROR notifies since `n0`, once the first has arrived and a short while
-- has passed for any that follow (a fixed wait would count too early on a
-- loaded machine). Gives up on the first one after `ms` (default 10 s).
local function errors_settled(n0, ms)
  H.wait(ms or 10000, function() return #level_since(n0, ERROR) >= 1 end)
  H.wait(300)
  return level_since(n0, ERROR)
end

-- The WARN notifies since `n0`, once the first has arrived and a short while has
-- passed for any that follow. A command on a notebook whose backend is not
-- running shows the editor's own line once, at WARN (call_failed in init.lua),
-- so this is what such a command is read by; errors_settled is for the errors
-- that still keep their prefix at ERROR.
local function warns_settled(n0, ms)
  H.wait(ms or 10000, function() return #level_since(n0, WARN) >= 1 end)
  H.wait(300)
  return level_since(n0, WARN)
end

-- Runs fn with the ssh commands, the login and the backend's command line
-- answered by the spec (the alias is not a real host); G17 and G26 use it.
local function with_fake_ssh(master, fn, opts)
  local orig_system, orig_jobstart, orig_vsys = vim.fn.system, vim.fn.jobstart, vim.system
  local orig_build = J._build_ssh_cmd
  -- :JupynvimConnect deploys the remote's backend (connect.lua), which asks ssh for a probe script's answer
  -- (the OS and arch, jnv-path, jnv-sha). With auto_install off nothing is downloaded or uploaded, the
  -- backend at the path goes on, and the probe only has to answer
  local auto0 = J.config.auto_install
  J.config.auto_install = false
  -- the remote copy of the backend binary is "current" (the probe answers the
  -- sha of the profile's local_core), so nothing is built or uploaded
  local sha = (orig_system({ "shasum", "-a", "256", master.local_core }) or ""):match("^(%x+)")
  vim.fn.system = function(cmd, ...)
    if type(cmd) == "table" and cmd[1] == "ssh" then
      if cmd[2] == "-O" and cmd[3] == "check" then
        return orig_system({ master.up and "/usr/bin/true" or "/usr/bin/false" })
      end
      return ""
    end
    if type(cmd) == "table" and cmd[1] == "rm" then return "" end
    return orig_system(cmd, ...)
  end
  vim.system = function(cmd, opts, on_exit)
    if type(cmd) == "table" and cmd[1] == "ssh" then
      local probe = table.concat(cmd, " "):find("jnv-probe", 1, true) ~= nil
      local res = probe
          and { code = 0, stdout = "Linux x86_64\njnv-path /home/u/.local/bin/jupynvim-core\njnv-sha " .. tostring(sha) .. "\n",
            stderr = "" }
        or { code = 255, stdout = "", stderr = "" }
      -- the master check goes through vim.system too (v0.5.0 w2-fastopen:
      -- with no wait inside a remote open's verify)
      if cmd[2] == "-O" and cmd[3] == "check" then
        res = { code = master.up and 0 or 255, stdout = "", stderr = "" }
      end
      -- as a process's exit is told: in a fast event (the deploy waits with fast_only, which runs no scheduled call)
      if type(on_exit) == "function" then
        local t = vim.uv.new_timer()
        t:start(1, 0, function()
          t:close()
          on_exit(res)
        end)
      end
      return { wait = function() return res end, kill = function() end }
    end
    return orig_vsys(cmd, opts, on_exit)
  end
  -- the interactive login: it succeeds at once and leaves the master up
  vim.fn.jobstart = function(_, opts)
    master.logins = master.logins + 1
    master.up = true
    vim.schedule(function() opts.on_exit(1, 0, "exit") end)
    return 1
  end
  -- opts.keep_build leaves the command builder alone: the profile's own
  -- transport_cmd runs it (G26 wants the Slurm wrap it builds)
  if not (opts and opts.keep_build) then
    J._build_ssh_cmd = function() return { CORE } end
  end
  local ok, err = pcall(fn)
  vim.fn.system, vim.fn.jobstart, vim.system = orig_system, orig_jobstart, orig_vsys
  J._build_ssh_cmd = orig_build
  J.config.auto_install = auto0
  pcall(vim.cmd, "stopinsert")
  if not ok then error(err, 0) end
end

-- The spec's end: stops what the cases started, removes its directory and
-- exits with the verdict. G23's watchdog calls it too, from inside a call that
-- never returned.
local function finish()
  pcall(reset_world)
  pcall(stop_backends)
  pcall(H.stop_orphans, orphans)
  pcall(counter.restore)
  pcall(restore_notify)
  pcall(vim.fn.delete, dir, "rf")
  part.report(chk)
  if #failures > 0 then
    io.write(#failures .. " RESTART GUARD CHECKS FAILED\n")
    vim.cmd("cquit 1")
  else
    io.write("ALL RESTART GUARD CHECKS PASSED\n")
    vim.cmd("qa!")
  end
end

return {
  H = H, J = J, RPC = RPC, NB = NB, CM = CM, Ipynb = Ipynb,
  ROOM0 = ROOM0, dir = dir, failures = failures, chk = chk, info = info, ABORT = ABORT, need = need,
  case = case, WARN = WARN, ERROR = ERROR, INFO = INFO, notes = notes, restore_notify = restore_notify,
  counter = counter, CORE_CFG = CORE_CFG, CORE = CORE, FAKE_SSH = FAKE_SSH, idx_of = idx_of, alive = alive,
  level_since = level_since, bad_since = bad_since, all_since = all_since, T = T, done = done, blocked = blocked,
  notice_of = notice_of, winbar = winbar, ex = ex, gone = gone, stop_backends = stop_backends, reset_world = reset_world,
  open_nb = open_nb, open_fake = open_fake, expected_copy = expected_copy, wait_kernel = wait_kernel, orphans = orphans, kernels_of = kernels_of,
  strike_client = strike_client, strike = strike, ms_since = ms_since, set_source = set_source, out_text = out_text, decode_file = decode_file,
  file_cell = file_cell, src_of = src_of, ftext = ftext, model_bytes = model_bytes, first_diff = first_diff, without_ssh = without_ssh,
  errors_settled = errors_settled, warns_settled = warns_settled, with_fake_ssh = with_fake_ssh, finish = finish,
}
