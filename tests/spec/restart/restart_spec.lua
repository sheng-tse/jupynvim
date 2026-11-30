-- Backend restart recovery, end to end: the backend dies (a signal, or an
-- intentional stop), a new one starts at once, every notebook it held is
-- restored from the editor's own copy, its kernel is started again, and the
-- user gets one notice line per notebook.
--
--   A  the pure rule for the calls in flight (J._dispositions): an execute or
--      an interrupt fails with the kernel_lost line, a stop with kernel_stopped
--   B  a backend with no notebook, killed by SIGKILL, SIGTERM and SIGHUP: one
--      warning that names the signal, the Lua log says it once and never "code=",
--      core.log says a handled signal was received, no respawn
--   B2 the same three signals with a notebook open: its first notice, the logs
--      and the final notice name the signal and never a code
--   C  two notebooks, SIGKILL: the notice, the winbar and its color, the times,
--      every notebook detached within 1000 ms of on_exit, of the kill and of
--      the process exit, a new backend and the editor's cells and restore
--      payload as before the crash, one restore_session per notebook,
--      counted by notebook and on the wire, edits and
--      outputs kept, a widget model kept, :w through the new backend, a
--      second crash and a byte-identical file
--   D  SIGTERM from outside; the kernel restarts with the kernelspec the first
--      start chose; the exit handler is the module's own again after C
--      wrapped it
--   E  a cell run in the same turn as the kill runs once, on the new kernel
--   F  a crash inside a running cell leaves it idle and failed, output kept
--   G  a second crash during the restore
--   H  a call in flight is sent again after the restore
--   I  an intentional stop: no crash counted, the notice says so
--   I2 a stop during a restart holds: made in the turn of the exit, or while
--      the restart's kernel starts, it leaves the kernel stopped and the notice
--      says restored; a plain stop and start leaves the kernel started
--   K2 the kernel flag after every way a kernel comes to run or stops (a
--      restart, also after a death, a stop and a failed start; a recovery's
--      restart; a start; the picker; a stop; a death): after a way that runs a
--      kernel the flag is true and a plain start leaves it alone (same process,
--      its variables kept), after a way that stops it the flag is false and a
--      plain start starts one; every row ends with a run that finishes
--   Q1 a stop on purpose gives no exit warning, an exit nobody asked for does:
--      (a) cl:stop() with no notebook, (b) :JupynvimUseJob with no notebook,
--      (c) a child editor's :qa (with a notebook open; c2: with no notebook),
--      (d) SIGKILL warns once, (e) :JupynvimReset,
--      (f) :JupynvimDisconnect with a remote notebook, (j) :JupynvimUseJob
--      with a job id and a notebook open
--   I3 to I3h (eight cases, one per round, each its own restart: I3 a stop
--      and a start, I3b the picker, I3c a slow stop, I3d a stop, a start and a
--      run, I3e a stop and a run, I3f a stop, a start and a stop, I3g a kernel
--      restart and a run, I3h a late stop with no restart)
--      a stop and a start made while the restart's kernel starts (by hand, or
--      the kernel picker's) go out in that order, each once the one before it
--      is answered (a slow stop too): the kernel asked for last runs, the
--      notebook counts as starting until it is up; a run made after them runs
--      on that kernel, one made after a stop alone (or after a stop, a start
--      and a second stop, which leave the kernel stopped) is refused, one made
--      after a kernel restart runs on the restarted kernel, and every such
--      cell ends idle; with no restart a stop answered after the start leaves
--      it started
--   I3i to I3s, stall, stall-two, KW (one case per round, each its own restart,
--      a real ipykernel and a slow cell, print(1), sleep 8 s, print(2)): in the
--      same window an interrupt takes back every run made before it that has
--      not gone to the backend and is not sent (I3i a run, I3j a run in the
--      same turn, I3k two runs, I3l a run, an interrupt and a run: only the
--      last runs, I3m an interrupt and a run: the run runs, I3n Run all, I3o
--      Run above, I3p Run below), a plain start leaves the restart's kernel
--      alone (I3q a start alone, I3r a run and a start: the run finishes on
--      that kernel, one kernel; I3s Run all and an interrupt in one turn); the wait
--      for the restart's kernel is bounded (stall: a backend that stops
--      answering after it got the start, one notice, one line, the late kernel
--      stopped, :JupynvimRecover replaces it; stall-two: a second notebook on
--      that backend is restored by it too; KW: the bound is longer than the
--      backend's own start timeout)
--   J  :w in the same turn as the kill saves through the new backend; the file
--      is the editor's model as the writer serializes it, byte for byte
--   J2 :w while the notebook is detached waits for the restore
--   J3 :w on a backend that is alive and does not answer writes the file from
--      the editor's copy, and the next :w goes through the backend
--   L  a crash while the kernel is starting
--   N  the notice line: winbar, percent signs, the previous winbar, the autocmd,
--      the group's link to the palette's warn token (and only while it is the
--      default link and 'termguicolors' is on, again after a colorscheme)
--   O  an explicit kernelspec is asked for again after the crash
--   Q  a call made during the respawn reaches the new backend
--   P  a 5 MB notebook is restored in time
--   S  the file keeps its own form after a recovery (key order, 1.0, image data)
--   S2 the same for a notebook without cell ids after cells were deleted,
--      added and moved: each cell keeps the place it had in the file
--   W  an error after the kernel started (in what the editor does with the
--      reply) still releases the kernel calls held for the restore
--   U  every output kind in the editor's model equals the backend's (an Image
--      with a width, JSON, display_data, a display update, an error with stderr,
--      clear_output(wait=True)), and so do the saves before and after a recovery
--      and the editor's own writer, byte for byte
--   V  a widget model is dead from the exit on: a change or a custom message
--      made before the restore answers warns not connected and sends nothing
--   Y  Run all, Run above and Run below each clear the restored notice
--   Z  an exit whose release of cells failed still restores the notebook, and
--      so does one whose release inside detach (the redraw) fails
--   X  the runs in flight at a crash are released and the next run is normal:
--      a running cell and the cells queued behind it are idle within 1000 ms
--      of the process exit (P18), a stopwatch stopped, and runs made in the
--      turn of the crash, held and then sent to the new backend, are released
--      by the next crash although they went through the first backend
--      X2: the two runs made in the crash turn, x1 and x2, reach the new
--      backend in the order they were made (x1 busy, x2 queued)
--   X3 runs made while the kernel starts keep their order: 16 runs in one turn
--      on a healthy backend, and three rounds of four dependent cells 300 ms
--      apart during a kernel start slowed by 1.5 s
--   X4 the release redraws a notebook that changed once and an idle one not at
--      all (P18, on the detach path)
--   H2 calls in flight at a death are sent to the new backend in the order
--      they were made
--   H3 a stop in the crash turn says the kernel is stopped, at WARN
--   E2 an execute in flight at the death says the kernel was lost, at WARN
--   E3 several calls unanswered at one death show the line once, and the next
--      death shows it again
--   E4 a widget message in flight at the death shows the line as it is, with
--      no second prefix
--   BD a notebook whose buffer is not loaded (closed with :bdelete, or
--      unloaded by 'nohidden') stays closed through a recovery: nothing reads
--      or writes that buffer, it is restored with its kernel on the live
--      backend, no open is sent, the window does not move, a refresh draws
--      nothing, and :edit of its file gives a notebook that runs a cell
--   BD2 the same for a notebook closed while blocked, restored by
--      :JupynvimRecover
--   BD3 a widget view of a closed notebook is queued once, applied never, and
--      leaves the buffer unloaded and not modified
--   BD4 a cell that goes on printing into a closed notebook reaches its model
--      and leaves its buffer unloaded and not modified, so :qa has nothing to
--      ask about, and its busy ticker stops
--   BD5 a cell action answered after its notebook closed reaches the model and
--      draws nothing: no selection, and the action's callback does not run
--   BD6 a notebook no window shows reopens where it was: the quit and a :wa
--      save where it left its last window ('hidden' on, another tab page, a
--      reply that took its cell, a picker's preview float that showed it, in
--      the order Snacks shows a buffer too), a notebook closed with :bdelete
--      or 'nohidden' saves its place as it unloads, a notebook still shown
--      saves the place of the current window, of this tab page's, or of a
--      float the cursor went into (and has left), and a :e! keeps the cursor
--      where it was; a notebook opened by an :edit typed in a zen-shaped float
--      the cursor is in, or read again there with :e!, reopens where it was
--      left there (fopen-stay, fopen-left, fopen-w, float-reread)
--   BD7 :JupynvimReset leaves a notebook closed with :bdelete closed (it never
--      takes a window), and brings back one 'nohidden' unloaded, which is still
--      on the buffer list, and one shown but taken off the list
--   R49 cell undo and redo across a restore, five rounds with a SIGKILL each: dd
--      on cell 2 (u brings it back, <C-r> deletes it again, u once more and
--      :w: the file holds the three cells in their order with their sources),
--      an add, a delete, a move and a paste (four u and four <C-r>), two
--      operations taken back before the crash and done again after it, a dd in
--      flight at the kill, and a delete before the crash with an add after it
--   R50 the image members an open left in the backend (stand-ins) come back
--      from the file after a crash: the 40 plots of image_measure.py nb-open
--      in a 20 row window, :w after a restore, after a fetch from the
--      restored session, through the writer when the guard tripped (and a
--      fetch that failed then arrives after :JupynvimRecover), and a 4.4
--      copy with no ids and a cell inserted; R50e the same on a remote alias,
--      the writer writing the remote file; R50f every member of an image type
--      that is no image; R50g an Output widget's images and metadata images
--      on a real kernel
--   K  Neovim leaving: nothing is restarted and nothing is said (runs last)
--
-- Requires a built backend (JUPYNVIM_TEST_CORE overrides its path) and a
-- python with ipykernel. JNV_RESTART_CASES (space-separated first words of
-- case names, for example "C D") runs only those cases; tests/lib/restart/
-- restart_before_after.sh runs C and D on a tree from before the feature and on
-- this one. JNV_RESTART_FROM and JNV_RESTART_BEFORE (first words of case
-- names) run one part of the spec: the cases from the first one named FROM up
-- to, not including, the first one after it named BEFORE; JNV_RESTART_LIST=1
-- prints the cases it would run and runs none (H.part() in
-- tests/lib/restart/restart_helpers.lua; tests/run_all.sh runs this spec in
-- the parts tests/lib/restart/restart_parts.sh names). With a part,
-- JNV_RESTART_CASES picks among that part's cases. Exits 0 when every check
-- passes. Every process it
-- starts is stopped by its own pid; the kernels an old backend leaves behind
-- are stopped by pid and start time.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path

local H = require("lib.restart.restart_helpers")
local J = require("jupynvim")
local RPC = require("jupynvim.rpc")
local NB = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
local Render = require("jupynvim.notebook.render")

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
H.setup_env(dir)

local failures = {}
-- Every line is flushed at once: a run ended by a time cap keeps what it said.
local function chk(name, ok, detail)
  io.write((ok and "  ok " or "FAIL ") .. name .. (not ok and detail and (" -- " .. detail) or "") .. "\n")
  io.stdout:flush()
  if not ok then failures[#failures + 1] = name end
end
local function info(msg)
  io.write("  .. " .. msg .. "\n")
  io.stdout:flush()
end

-- JNV_RESTART_CASES, space-separated first words of case names ("C D"), runs
-- only those cases; unset, every case runs.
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
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then chk(name .. " completed", false, err) end
  part.timed(name, t0)
end

local WARN, ERROR = vim.log.levels.WARN, vim.log.levels.ERROR

local notes, restore_notify = H.capture_notify()
local counter = H.spawn_counter(RPC)

local setup_ok, setup_err = pcall(J.setup,
  { core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, log_level = "warn" })
if not setup_ok then chk("setup", false, tostring(setup_err)) end
-- as in the supported terminals: the notice takes the palette's warn token, a
-- gui color, only with 'termguicolors' on (N checks it off)
vim.o.termguicolors = true

-- ── helpers ─────────────────────────────────────────────────────────────────

local function idx_of(nb, id)
  for i, c in ipairs(nb.cells) do if c.id == id then return i end end
end

local function alive(pid)
  return vim.trim(vim.fn.system({ "ps", "-o", "lstart=", "-p", tostring(pid) })) ~= ""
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

-- ERROR notifies after the first `n0`, as one string ("" when none).
local function errors_since(n0)
  local t = {}
  for i = n0 + 1, #notes do
    if notes[i].level == ERROR then t[#t + 1] = notes[i].msg end
  end
  return table.concat(t, " | ")
end

-- The restored notice with its kernel: a notebook in this state is whole again.
local function done(nb)
  return nb.detached == nil and nb.notice ~= nil and nb.notice.kind == "restored"
end

local function notice_of(nb) return nb.notice and nb.notice.text or "" end

local function winbar(win)
  return vim.api.nvim_get_option_value("winbar", { win = win, scope = "local" })
end

-- The module's own exit handler, taken at load. Case C wraps J._backend_exited
-- to time its first call; real_exited holds the original while the wrapper is
-- set, and reset_world() puts it back, so a case that fails between the wrap
-- and its own restore cannot leave the wrapper for the cases after it (D checks
-- that the handler is the module's own).
local EXITED0 = J._backend_exited
local real_exited

local function reset_world()
  if real_exited ~= nil then
    J._backend_exited = real_exited
    real_exited = nil
  end
  local bufs = {}
  for b in pairs(NB.all()) do bufs[#bufs + 1] = b end
  for _, b in ipairs(bufs) do pcall(vim.api.nvim_buf_delete, b, { force = true }) end
  pcall(vim.cmd, "silent! only")
  J._crash_log = {}
  J._leaving = nil
  -- a check that compares a whole line needs a known message area: 200 columns
  -- is the screen harness's width
  vim.o.columns, vim.o.cmdheight = 200, 1
end

-- Opens a copy of the fixture as a notebook in the current window and waits for
-- its kernel. With opts.forms the file is a copy of the forms notebook (the
-- file's own form: key order, 1.0, image data) and the model is nil. Returns
-- { path, buf, nb, win, model }.
local function open_nb(name, opts)
  local path = dir .. "/" .. name .. ".ipynb"
  local model
  if opts and opts.model then
    -- with opts.model the file is that model's file form
    model = opts.model
    local f = assert(io.open(path, "wb"))
    f:write(H.json_sorted(H.file_form(model)))
    f:close()
  elseif opts and opts.forms then
    -- with opts.noids as an older Jupyter writes it, no cell ids
    if opts.noids then H.copy_forms_noids(path) else H.copy_file(H.forms_path(), path) end
  else
    model = H.fixture(path, opts)
  end
  local n0 = #notes
  local buf = J.open(path)
  local nb = buf and NB.get(buf)
  if not nb then error("the notebook " .. name .. " did not open: " .. all_since(n0), 0) end
  local win = vim.api.nvim_get_current_win()
  return { path = path, buf = buf, nb = nb, win = win, model = model }
end

local function wait_kernel(nb)
  H.wait(30000, function() return nb.kernel_started == true or nb.kernel_error ~= nil end)
  return nb.kernel_started == true
end

-- Records a backend's kernels (for the cleanup), then signals it.
local function strike(sig)
  local cl = J.client
  local rec = { pid = cl.pid, kernels = H.kernel_pids(cl.pid) }
  rec.t0 = vim.uv.hrtime()
  vim.uv.kill(cl.pid, sig or "sigkill")
  return rec
end

local function ms_since(t0) return (vim.uv.hrtime() - t0) / 1e6 end

-- Puts wrap(params, cb), which returns the callback to send, around every
-- start_kernel a client sends, by call, call_checked (a plain start) or call_now:
-- the restart's own start goes out with call_now, past the hold that keeps the
-- user's starts and stops behind it.
local function wrap_start_kernel(client, wrap)
  for _, name in ipairs({ "call", "call_now", "call_checked" }) do
    local inner_call = client[name]
    client[name] = function(self, method, params, cb, ...)
      if method == "start_kernel" then cb = wrap(params, cb) end
      return inner_call(self, method, params, cb, ...)
    end
  end
end

-- The Lua log (where every exit is written) and helpers to read what a log
-- gained since a mark. A missing file or path counts as empty.
local LUALOG = require("jupynvim.log").path()

local function size_of(path)
  if type(path) ~= "string" then return 0 end
  local st = vim.uv.fs_stat(path)
  return st and st.size or 0
end

local function text_from(path, offset)
  if type(path) ~= "string" then return "" end
  local f = io.open(path, "rb")
  if not f then return "" end
  f:seek("set", offset or 0)
  local s = f:read("*a")
  f:close()
  return s or ""
end

-- A backend's own log file, from the first frame it sent (nil when it sent none).
local function core_log_of(cl)
  local i = cl and cl.info
  return type(i) == "table" and type(i.log) == "string" and i.log or nil
end

-- How many lines of text hold needle.
local function count_lines(text, needle)
  local n = 0
  for line in text:gmatch("[^\n]+") do
    if line:find(needle, 1, true) then n = n + 1 end
  end
  return n
end

-- A copy of the editor's model for nb as the exit handler would take it now
-- (nil when the build has no way to take it).
local function model_of(nb)
  local ok, m = pcall(function()
    J._sync_model(nb)
    return vim.deepcopy(nb:to_model())
  end)
  return ok and m or nil
end

-- Copies of what the user sees of each cell: id, type, source, outputs.
local function cells_of(nb)
  local t = {}
  for i, c in ipairs(nb.cells) do
    t[i] = vim.deepcopy({ id = c.id, cell_type = c.cell_type, source = c.source, outputs = c.outputs })
  end
  return t
end

-- The int_patches of a payload in a fixed order (the order pairs() walks a
-- table in is not part of the contract).
local function patches_sorted(list)
  if type(list) ~= "table" then return list end
  local out = vim.deepcopy(list)
  table.sort(out, function(a, b)
    return table.concat(vim.tbl_map(tostring, a[1] or {}), "\0") < table.concat(vim.tbl_map(tostring, b[1] or {}), "\0")
  end)
  return out
end

-- Replaces a cell's source in the buffer (an edit the backend has not seen).
local function set_source(nb, id, text)
  local r = CM.ranges(nb.buf)[idx_of(nb, id)]
  local was = vim.bo[nb.buf].modifiable
  vim.bo[nb.buf].modifiable = true
  vim.api.nvim_buf_set_lines(nb.buf, r.start, r.stop, false, vim.split(text, "\n", { plain = true }))
  vim.bo[nb.buf].modifiable = was
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = nb.buf })
end

local function run_cell(o, id, ms)
  vim.api.nvim_set_current_win(o.win)
  return H.run(J, o.buf, idx_of(o.nb, id), ms)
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
  for _, c in ipairs(doc.cells or {}) do if c.id == id then return c end end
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

-- Where two strings first differ, with some text around it, for a failure line.
local function first_diff(a, b)
  a, b = a or "", b or ""
  local n = math.min(#a, #b)
  local i = 1
  while i <= n and a:byte(i) == b:byte(i) do i = i + 1 end
  local function around(s) return vim.inspect(s:sub(math.max(1, i - 40), i + 40)) end
  return ("first difference at byte %d (%d vs %d bytes): %s vs %s"):format(i, #a, #b, around(a), around(b))
end

local orphans = {}
local function kernels_of(rec)
  for _, k in ipairs(rec.kernels) do orphans[#orphans + 1] = k end
end

local function stop_backends()
  local list, seen = {}, {}
  for _, cl in pairs(J.clients or {}) do
    if not seen[cl] then seen[cl] = true; list[#list + 1] = cl end
  end
  if J.client and not seen[J.client] then list[#list + 1] = J.client end
  for _, cl in ipairs(list) do
    if cl.handle and not cl.dead and not cl.blocked then
      pcall(function() cl:stop() end)
      if not H.wait(3000, function() return cl.dead == true end) then
        pcall(function() cl.handle:kill("sigkill") end)
        H.wait(1000, function() return cl.dead == true end)
      end
    end
  end
end

-- Runs fn with every backend it starts at log level info: the spec's own level
-- is warn, which leaves "received SIGTERM" out of core.log. Backends running
-- before and after are stopped, so each starts at the level its case set.
local function with_core_log_info(fn)
  stop_backends()
  local level = J.config.log_level
  J.config.log_level = "info"
  local ok, err = pcall(fn)
  J.config.log_level = level
  stop_backends()
  if not ok then error(err, 0) end
end

-- ── A: the rule for the calls in flight ─────────────────────────────────────
case("A dispositions", function()
  if type(J._dispositions) ~= "function" then
    chk("A J._dispositions exists", false, "no such function")
    return
  end
  local lost = J._notice_text.kernel_lost:format("SIGKILL")
  local pending = {
    [1] = { method = "update_cell_source", params = { session_id = "S" } },
    [2] = { method = "insert_cell", params = { session_id = "S" } },
    [3] = { method = "execute", params = { session_id = "S" } },
    [4] = { method = "start_kernel", params = { session_id = "S" } },
    [5] = { method = "fs_list", params = { path = "/" } },
    [6] = { method = "update_cell_source", params = { session_id = "OTHER" } },
    [7] = { method = "stop_kernel", params = { session_id = "S" } },
    [8] = { method = "interrupt_kernel", params = { session_id = "S" } },
  }
  local stopped = (J._notice_text.kernel_stopped or "no kernel_stopped text %s"):format("SIGKILL")
  local d = J._dispositions(pending, { S = true }, "SIGKILL")
  chk("A update_cell_source of a recovering session is sent again", d[1] == true, tostring(d[1]))
  chk("A insert_cell of a recovering session is sent again", d[2] == true, tostring(d[2]))
  chk("A execute fails with the kernel_lost text", d[3] == lost, tostring(d[3]))
  chk("A start_kernel fails with the kernel_lost text", d[4] == lost, tostring(d[4]))
  chk("A a call with no session id is not listed", d[5] == nil, tostring(d[5]))
  chk("A a call of another session is not listed", d[6] == nil, tostring(d[6]))
  chk("A kernel_lost names the reason and no dash",
    lost:find("(SIGKILL)", 1, true) ~= nil and not lost:find("\u{2013}") and not lost:find("\u{2014}"), lost)
  -- a stop that was in flight leaves no kernel to restart: it says the kernel
  -- is stopped; an interrupt (and any other call that touches the kernel) says
  -- the kernel was lost
  chk("A stop_kernel fails with the kernel_stopped text", d[7] == stopped and J._notice_text.kernel_stopped ~= nil,
    tostring(d[7]))
  chk("A interrupt_kernel fails with the kernel_lost text", d[8] == lost, tostring(d[8]))
  chk("A kernel_stopped names the reason, says stopped, never restarting, and no dash",
    stopped:find("(SIGKILL)", 1, true) ~= nil and stopped:find("the kernel is stopped", 1, true) ~= nil
      and not stopped:find("restarting", 1, true) and not stopped:find("\u{2013}") and not stopped:find("\u{2014}"),
    stopped)
end)

-- ── B: a backend with no notebook ───────────────────────────────────────────
-- Each signal that ends a backend is named in the one warning and in
-- the Lua log, never as "code=0"; a handled SIGTERM or SIGHUP says so in core.log.
local SIGS = { { "sigkill", "SIGKILL" }, { "sigterm", "SIGTERM" }, { "sighup", "SIGHUP" } }

-- Lines of the Lua log text that report a backend exit.
local function exit_lines(text)
  local t = {}
  for line in text:gmatch("[^\n]+") do
    if line:find("jupynvim-core (", 1, true) and line:find(") exited (", 1, true) then t[#t + 1] = line end
  end
  return t
end

-- Lines of a log text that hold needle.
local function lines_with(text, needle)
  local t = {}
  for line in text:gmatch("[^\n]+") do
    if line:find(needle, 1, true) then t[#t + 1] = line end
  end
  return t
end

-- Lines of a log text that hold "code=" (what a failing check shows).
local function code_lines(text) return lines_with(text, "code=") end

-- What no notice, no message and no Lua log line may say about an exit a
-- signal caused: a code. luv hands a signal death over as code 0, and rpc.lua's
-- own line ("jupynvim-core exited (SIGKILL), signal 9", or "(SIGTERM), exit
-- status 143" for a handled signal) gives the number behind the reason in
-- words, so no "code=" is written anywhere for such an exit.
local function says_code(text) return text:find("code=", 1, true) ~= nil end

-- One signal at a time: spawns a backend with no notebook, sends the signal
-- and checks what the editor and the logs say.
local function b_one(sig, name)
  local n0 = #notes
  local cl = J._ensure_client()
  local up = cl ~= nil and H.wait(5000, function() return cl.heard == true end)
  chk(("B %s: a backend starts"):format(name), up)
  if not up then return end
  local spawns = counter.n
  local pid = cl.pid
  local l0 = size_of(LUALOG)
  local clog = core_log_of(cl)
  local c0 = size_of(clog)
  vim.uv.kill(pid, sig)
  H.wait(5000, function() return cl.dead == true end)
  H.wait(600)
  local warns = {}
  for i = n0 + 1, #notes do
    if notes[i].level == WARN then warns[#warns + 1] = notes[i].msg end
  end
  local want_line = ("jupynvim-core (local) exited (%s)"):format(name)
  chk(("B %s: exactly one warning, %s"):format(name, want_line),
    #warns == 1 and warns[1] == want_line, table.concat(warns, " | "))
  local ltext = text_from(LUALOG, l0)
  info(("B %s Lua log: %s"):format(name, table.concat(lines_with(ltext, "jupynvim-core"), " | ")))
  chk(("B %s: the Lua log has that line once and no code="):format(name),
    count_lines(ltext, want_line) == 1 and not says_code(ltext),
    ("%d lines of %s; exit lines: %s; lines saying code=: %s"):format(count_lines(ltext, want_line),
      want_line, vim.inspect(exit_lines(ltext)), vim.inspect(code_lines(ltext))))
  if name ~= "SIGKILL" then
    local ctext = text_from(clog, c0)
    chk(("B %s: core.log says received %s"):format(name, name),
      clog ~= nil and ctext:find("received " .. name, 1, true) ~= nil,
      ("core.log %s, %d new bytes"):format(tostring(clog), #ctext))
  end
  chk(("B %s: no client is left registered"):format(name), J.client == nil, tostring(J.client))
  chk(("B %s: no backend is started again"):format(name), counter.n == spawns,
    ("%d -> %d"):format(spawns, counter.n))
  chk(("B %s: the dead backend is gone"):format(name), not alive(pid))
  if not cl.dead then stop_backends() end   -- a build that did not end on the signal
end

case("B no notebook, each signal", function()
  reset_world()
  with_core_log_info(function()
    for _, sg in ipairs(SIGS) do
      reset_world()
      b_one(sg[1], sg[2])
    end
  end)
end)

-- ── B2: the same signals with a notebook open ───────────────────────────────
-- The notebook's first notice names the signal, the logs say it once and
-- nothing says "code=".
case("B2 each signal is named for a notebook", function()
  reset_world()
  with_core_log_info(function()
    for _, sg in ipairs(SIGS) do
      local sig, name = sg[1], sg[2]
      reset_world()
      -- a build whose backend is gone fails the checks below, one by one
      local opened, o = pcall(open_nb, "b2" .. sig)
      chk(("B2 %s: the notebook opens"):format(name), opened, tostring(o))
      local nb = opened and o.nb or nil
      chk(("B2 %s: the kernel starts"):format(name), nb ~= nil and wait_kernel(nb),
        nb and tostring(nb.kernel_error) or "no notebook")
      local cl = J.client
      local clog = core_log_of(cl)
      local l0, c0 = size_of(LUALOG), size_of(clog)
      local n0 = #notes
      local rec = cl and cl.pid and nb and strike(sig) or nil
      if rec then kernels_of(rec) end
      local restored = rec ~= nil and H.wait(20000, function() return done(nb) end)
      local shown = nb and notice_of(nb) or ""
      chk(("B2 %s: the notebook is restored"):format(name), restored, shown)
      local want_line = ("jupynvim-core (local) exited (%s)"):format(name)
      local first = nb and nb._notice_log and nb._notice_log[1]
      local okt, expect = pcall(function() return J._notice_text.restarting:format(name) end)
      chk(("B2 %s: the first notice is the exit line"):format(name), okt and first ~= nil and first == expect,
        ("%s vs %s"):format(vim.inspect(first), vim.inspect(okt and expect or nil)))
      local ltext = text_from(LUALOG, l0)
      info(("B2 %s Lua log: %s"):format(name, table.concat(lines_with(ltext, "jupynvim-core"), " | ")))
      chk(("B2 %s: the Lua log has %s once"):format(name, want_line), count_lines(ltext, want_line) == 1,
        ("%d lines; exit lines: %s"):format(count_lines(ltext, want_line), vim.inspect(exit_lines(ltext))))
      -- the signal is named somewhere, and nothing that names it says a code
      local said = table.concat(nb and nb._notice_log or {}, " | ") .. " | " .. all_since(n0)
      chk(("B2 %s: nothing says code="):format(name),
        said:find(name, 1, true) ~= nil and not says_code(said) and not says_code(ltext),
        said .. " | Lua log lines saying code=: " .. vim.inspect(code_lines(ltext)))
      if name ~= "SIGKILL" then
        local ctext = text_from(clog, c0)
        chk(("B2 %s: core.log says received %s"):format(name, name),
          clog ~= nil and ctext:find("received " .. name, 1, true) ~= nil,
          ("core.log %s, %d new bytes"):format(tostring(clog), #ctext))
      end
      local okf, final = pcall(function() return J._notice_text.restored_kernel end)
      chk(("B2 %s: the final notice is the restored text with the kernel"):format(name),
        okf and final ~= nil and shown == final, shown)
      chk(("B2 %s: no warning or error through the recovery"):format(name), restored and bad_since(n0) == "",
        bad_since(n0))
      if rec then H.stop_orphans(rec.kernels) end
    end
    reset_world()
  end)
end)

-- ── C: two notebooks, SIGKILL ───────────────────────────────────────────────
case("C two notebooks, SIGKILL", function()
  reset_world()
  local o1 = open_nb("nb1", { widget = true })
  -- a second window on an empty buffer: the editor closes a duplicate window
  -- on the same notebook, so the second notebook opens there
  vim.cmd("vsplit | enew")
  local small = dir .. "/nb2.ipynb"
  do
    local f = assert(io.open(small, "w"))
    f:write(vim.json.encode({
      cells = {
        { cell_type = "code", id = "s1", metadata = vim.empty_dict(), source = "print('nb2')",
          execution_count = vim.NIL, outputs = {} },
        { cell_type = "code", id = "s2", metadata = vim.empty_dict(), source = "z = 5",
          execution_count = vim.NIL, outputs = {} },
      },
      metadata = { kernelspec = { name = "python3", display_name = "Python 3", language = "python" } },
      nbformat = 4, nbformat_minor = 5,
    }))
    f:close()
  end
  local buf2 = J.open(small)
  local o2 = { path = small, buf = buf2, nb = NB.get(buf2), win = vim.api.nvim_get_current_win() }
  local nb1, nb2 = o1.nb, o2.nb
  chk("C both kernels start", wait_kernel(nb1) and wait_kernel(nb2),
    tostring(nb1.kernel_error) .. " / " .. tostring(nb2.kernel_error))
  chk("C the notebooks are in two windows", o1.win ~= o2.win)

  chk("C c1 runs", run_cell(o1, "c1"))
  chk("C probe runs", run_cell(o1, "probe"))
  chk("C probe prints True before the crash", out_text(nb1:get_cell("probe")) == "True\n",
    out_text(nb1:get_cell("probe")))
  vim.api.nvim_set_current_win(o1.win)
  vim.cmd("write")
  local R1 = decode_file(o1.path)
  chk("C the first save wrote the file", R1 ~= nil and not vim.bo[o1.buf].modified)
  local W = "application/vnd.jupyter.widget-state+json"
  local w_r1 = R1 and R1.metadata and R1.metadata.widgets and R1.metadata.widgets[W]
  chk("C the saved widget model is in the first file", w_r1 and w_r1.state.w1.state.value == 7)

  chk("C c3 runs", run_cell(o1, "c3"))
  chk("C c3 printed third", out_text(nb1:get_cell("c3")) == "third\n", out_text(nb1:get_cell("c3")))

  -- P1: editing costs the backend nothing. 20 changes, none reaches the pipe.
  H.wait(500)
  local before = vim.deepcopy(RPC.stats.out)
  for i = 1, 19 do set_source(nb1, "c2", "y = 2  # t" .. i) end
  set_source(nb1, "c2", "y = 2  # edited")
  H.wait(400)
  local moved = {}
  for k, v in pairs(RPC.stats.out) do
    if not k:match("^kitty_") and v ~= before[k] then moved[#moved + 1] = k .. "=" .. v end
  end
  chk("C P1: 20 buffer changes send nothing to the backend", #moved == 0, table.concat(moved, " "))

  local sid1, sid2 = nb1.session_id, nb2.session_id
  local n0 = #notes
  local spawns = counter.n
  local old_client = J.client
  -- The notebooks bound to the backend (a notebook of a build with one
  -- backend for all has no client of its own)
  local bound = {}
  for b, n in pairs(NB.all()) do
    if (n.client or J.client) == old_client then bound[#bound + 1] = b end
  end
  table.sort(bound)
  chk("C two notebooks are bound to the backend", #bound == 2, vim.inspect(bound))
  -- c2 open for editing when the backend dies (the runs above leave command
  -- mode on, where the buffer is read-only whatever the recovery does)
  vim.api.nvim_set_current_win(o1.win)
  CM.goto_cell(nb1.buf, idx_of(nb1, "c2"))
  CM.enter_edit(nb1.buf)
  local m0, mode0 = vim.bo[nb1.buf].modifiable, CM.mode(nb1.buf)
  chk("C c2 is open for editing before the crash", m0 == true and mode0 == "edit",
    tostring(m0) .. " / " .. mode0)
  -- the editor's copy of each notebook, taken the moment before the strike
  local want1, want2 = model_of(nb1), model_of(nb2)
  local before1, before2 = cells_of(nb1), cells_of(nb2)
  -- what the notebooks show at the moment the new backend is spawned, and
  -- every restore_session the new backend is sent (by the notebook's path)
  local at_spawn
  local sent = {}
  counter.intercept = function(client)
    at_spawn = at_spawn or {
      k1 = nb1.notice and nb1.notice.kind, k2 = nb2.notice and nb2.notice.kind,
      d1 = nb1.detached ~= nil, d2 = nb2.detached ~= nil,
    }
    local inner_call = client.call
    client.call = function(self, method, params, cb)
      if method == "restore_session" and type(params) == "table" then
        sent[params.path] = sent[params.path] or {}
        table.insert(sent[params.path], vim.deepcopy(params))
      end
      return inner_call(self, method, params, cb)
    end
  end
  -- when the editor's exit handler is first called (on_exit, in the loop)
  local t_exit
  if type(J._backend_exited) == "function" then
    local inner = J._backend_exited
    real_exited = inner
    J._backend_exited = function(...)
      t_exit = t_exit or vim.uv.hrtime()
      return inner(...)
    end
  end
  local stats0 = vim.deepcopy(RPC.stats.out)
  local rec = strike("sigkill")
  kernels_of(rec)

  -- Both notebooks are detached and noticed in the loop turn that sees the
  -- exit. Polled every millisecond with no key typed; each notebook is marked
  -- with the time from on_exit (the strike for a build with no exit hook) to
  -- the first look that finds it detached, and with the time from the kill
  -- itself (a SIGKILL ends the process at once), so a delay anywhere between
  -- the process exit and the editor's handler counts too.
  -- The third mark is from the process exit itself: client.exit.t_ns, taken
  -- in the exit callback before anything is held back or scheduled.
  local marks, from_kill, from_exit = {}, {}, {}
  local function poll()
    local now = vim.uv.hrtime()
    local n_marked = 0
    local exit_ns = old_client.exit and old_client.exit.t_ns
    for _, b in ipairs(bound) do
      local n = NB.get(b)
      if marks[b] == nil and n and n.detached ~= nil then
        marks[b] = (now - (t_exit or rec.t0)) / 1e6
        from_kill[b] = (now - rec.t0) / 1e6
        from_exit[b] = exit_ns and (now - exit_ns) / 1e6 or nil
      end
      if marks[b] ~= nil then n_marked = n_marked + 1 end
    end
    return #bound > 0 and n_marked == #bound
  end
  local seen_detached = vim.wait(3000, poll, 1)
  local worst, worst_kill, worst_exit, parts, kparts, eparts = 0, 0, 0, {}, {}, {}
  for _, b in ipairs(bound) do
    parts[#parts + 1] = ("buf %d %s"):format(b, marks[b] and ("%.1f ms"):format(marks[b]) or "never")
    kparts[#kparts + 1] = ("buf %d %s"):format(b, from_kill[b] and ("%.1f ms"):format(from_kill[b]) or "never")
    eparts[#eparts + 1] = ("buf %d %s"):format(b, from_exit[b] and ("%.1f ms"):format(from_exit[b]) or "never")
    worst = math.max(worst, marks[b] or math.huge)
    worst_kill = math.max(worst_kill, from_kill[b] or math.huge)
    worst_exit = math.max(worst_exit, from_exit[b] or math.huge)
  end
  info("detached after on_exit: " .. table.concat(parts, ", "))
  info("detached after the kill: " .. table.concat(kparts, ", "))
  info("P16 detached after the process exit (client.exit.t_ns, at most 1000 ms): " .. table.concat(eparts, ", "))
  chk("C the notebooks are marked detached at once", seen_detached)
  chk("C every bound notebook is detached within 1000 ms of on_exit, polled with no input",
    seen_detached and #bound == 2 and worst <= 1000, table.concat(parts, ", "))
  chk("C every bound notebook is detached within 1000 ms of the kill, polled with no input",
    seen_detached and #bound == 2 and worst_kill <= 1000, table.concat(kparts, ", "))
  chk("C every bound notebook is detached within 1000 ms of the process exit (client.exit.t_ns)",
    seen_detached and #bound == 2 and worst_exit <= 1000, table.concat(eparts, ", "))
  local session_back = H.wait(5000, function() return nb1.detached == nil and nb2.detached == nil end)
  local t_session = ms_since(rec.t0)
  local all_back = H.wait(20000, function() return done(nb1) and done(nb2) end)
  local t_all = ms_since(rec.t0)
  counter.intercept = nil
  if real_exited ~= nil then
    J._backend_exited = real_exited
    real_exited = nil
  end
  chk("C both notebooks restored with their kernels within 5000 ms", all_back and t_all <= 5000,
    ("%.0f ms"):format(t_all))
  chk("C P2: both notebooks are detached and noticed before the new backend starts",
    at_spawn ~= nil and at_spawn.k1 == "restarting" and at_spawn.k2 == "restarting"
      and at_spawn.d1 and at_spawn.d2, vim.inspect(at_spawn))
  chk("C both notebooks are attached again", session_back and all_back,
    ("session_back=%s all_back=%s n1=%s n2=%s"):format(
      tostring(session_back), tostring(all_back), notice_of(nb1), notice_of(nb2)))
  info(("P3 exit to restored session %.0f ms, to kernel restarted %.0f ms, restore_session round trip %s ms"):format(
    t_session, t_all, J._last_restore_ms and ("%.1f"):format(J._last_restore_ms) or "n/a"))
  chk("C P3: exit to restored session under 2000 ms", session_back and t_session < 2000,
    ("%.0f ms"):format(t_session))

  local want = "jupynvim: backend restarted after a crash; kernel restarted, outputs kept"
  chk("C the notice text is the literal restored text",
    J._notice_text ~= nil and J._notice_text.restored_kernel == want, tostring(J._notice_text))
  chk("C nb1 shows exactly that notice", notice_of(nb1) == want, notice_of(nb1))
  chk("C nb2 shows exactly that notice", notice_of(nb2) == want, notice_of(nb2))
  chk("C exactly one backend was started", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
  chk("C the old backend is gone", not alive(rec.pid))
  chk("C the new backend runs", J.client ~= nil and J.client ~= old_client and alive(J.client.pid))
  chk("C both notebooks use the new backend", nb1.client == J.client and nb2.client == J.client)
  -- A new backend serves both notebooks (no key typed so far), the
  -- editor's cells are as they were, and the backend was sent the editor's model
  chk("C a new backend pid serves both notebooks with no key typed",
    J.client ~= nil and J.client.pid ~= nil and J.client.pid ~= rec.pid and alive(J.client.pid)
      and nb1.client == J.client and nb2.client == J.client,
    ("old pid %s, new pid %s"):format(tostring(rec.pid), tostring(J.client and J.client.pid)))
  local cells_now = { cells_of(nb1), cells_of(nb2) }
  -- what the new backend holds of a notebook: id, type, source and stream text
  local function backend_cells(nb)
    local got, err, fin
    local ok, e = pcall(function()
      (nb.client or J.client):call("snapshot", { session_id = nb.session_id }, function(er, res)
        err, got, fin = er, res, true
      end)
    end)
    if not ok then return nil, tostring(e) end
    H.wait(3000, function() return fin end)
    if type(got) ~= "table" then return nil, tostring(err) end
    local t = {}
    for i, c in ipairs(got.cells or {}) do
      t[i] = { id = c.id, cell_type = c.cell_type, source = c.source, text = out_text(c) }
    end
    return t
  end
  local function as_backend(cells)
    local t = {}
    for i, c in ipairs(cells) do
      t[i] = { id = c.id, cell_type = c.cell_type, source = c.source, text = out_text(c) }
    end
    return t
  end
  -- the backend holds the editor's model (a markdown cell's pasted image is
  -- its data URI there, not the editor's placeholder), so it is compared with
  -- the model taken before the strike
  for i, pair in ipairs({ { nb1, before1, want1 }, { nb2, before2, want2 } }) do
    local nb, before, model = pair[1], pair[2], pair[3]
    local on_backend, why = backend_cells(nb)
    local editor_same = vim.deep_equal(cells_now[i], before)
    local backend_same = on_backend ~= nil and model ~= nil and vim.deep_equal(on_backend, as_backend(model.cells))
    chk(("C nb%d's cells (ids, types, sources, outputs) are as before the crash"):format(i),
      editor_same and backend_same,
      editor_same and (on_backend == nil and ("no snapshot from the new backend: " .. tostring(why))
        or "the new backend holds " .. first_diff(vim.inspect(model and as_backend(model.cells)),
          vim.inspect(on_backend)))
        or "the editor's " .. first_diff(vim.inspect(before), vim.inspect(cells_now[i])))
  end
  local okI, Ipynb = pcall(require, "jupynvim.notebook.ipynb")
  for i, pair in ipairs({ { nb1, want1 }, { nb2, want2 } }) do
    local nb, want = pair[1], pair[2]
    local payload = sent[nb.path] and sent[nb.path][1]
    local body = payload and vim.deepcopy(payload)
    if body then body.int_patches = nil end
    chk(("C nb%d's restore_session payload is the editor's model"):format(i),
      want ~= nil and body ~= nil and vim.deep_equal(body, want),
      want == nil and "no model taken before the kill" or body == nil and "no restore_session was sent"
        or first_diff(vim.inspect(want), vim.inspect(body)))
    local want_patches = okI and want and Ipynb.int_patches(want) or nil
    chk(("C nb%d's restore_session int_patches are the model's"):format(i),
      payload ~= nil and okI and want ~= nil
        and vim.deep_equal(patches_sorted(payload.int_patches), patches_sorted(want_patches)),
      vim.inspect(payload and payload.int_patches) .. " vs " .. vim.inspect(want_patches))
  end
  -- The model crossed the pipe once per notebook, on the recovery only.
  -- Counted twice: by notebook through the new client's call, and on the wire
  -- (RPC.stats counts every request when it is written, whichever path sent
  -- it), so a second restore sent any other way is seen too.
  local n_sent1, n_sent2 = #(sent[nb1.path] or {}), #(sent[nb2.path] or {})
  local wire0, wire1 = stats0.restore_session or 0, RPC.stats.out.restore_session or 0
  info(("restore_session sent: nb1 %d, nb2 %d, RPC.stats.out.restore_session %d -> %d"):format(
    n_sent1, n_sent2, wire0, wire1))
  chk("C exactly one restore_session per notebook", n_sent1 == 1 and n_sent2 == 1,
    ("nb1 %d, nb2 %d"):format(n_sent1, n_sent2))
  chk("C the wire carried one restore_session per bound notebook and no other",
    #bound == 2 and wire1 - wire0 == #bound,
    ("RPC.stats.out.restore_session %d -> %d for %d bound notebooks"):format(wire0, wire1, #bound))
  chk("C the session ids changed", nb1.session_id ~= sid1 and nb2.session_id ~= sid2)
  -- the text starts at the third cell, as in the reference render
  local bar = "%#JupynvimRestartNotice#  " .. want .. "%<%*"
  chk("C nb1's window winbar is the notice", winbar(o1.win) == bar, winbar(o1.win))
  chk("C nb2's window winbar is the notice", winbar(o2.win) == bar, winbar(o2.win))
  -- the palette's warn token takes the group over once the library has derived
  -- the palette (the suite builds it); WarningMsg stays until then
  local hl
  chk("C the notice group links to the palette's warn token", H.wait(3000, function()
    hl = vim.api.nvim_get_hl(0, { name = "JupynvimRestartNotice" })
    return hl.link == "JupynvimPal_warn"
  end), vim.inspect(hl))
  chk("C no warning or error since the kill", bad_since(n0) == "", bad_since(n0))
  chk("C the first notice names the signal",
    (nb1._notice_log and nb1._notice_log[1] or ""):find("(SIGKILL)", 1, true) ~= nil,
    vim.inspect(nb1._notice_log))
  H.stop_orphans(rec.kernels)

  -- the buffer is as editable as before the crash, and typed keys land in the
  -- cell (set_source below sets modifiable itself, so it cannot show this)
  chk("C the buffer is as editable as before the crash",
    vim.bo[nb1.buf].modifiable == m0 and CM.mode(nb1.buf) == mode0,
    ("modifiable %s -> %s, mode %s -> %s"):format(tostring(m0), tostring(vim.bo[nb1.buf].modifiable),
      mode0, CM.mode(nb1.buf)))
  vim.api.nvim_set_current_win(o1.win)
  CM.enter_command(nb1.buf)
  CM.goto_cell(nb1.buf, idx_of(nb1, "c2"))
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "mx", false)
  chk("C Enter opens c2 for editing", CM.mode(nb1.buf) == "edit" and vim.bo[nb1.buf].modifiable,
    CM.mode(nb1.buf) .. " / " .. tostring(vim.bo[nb1.buf].modifiable))
  vim.api.nvim_feedkeys("A  # k" .. vim.keycode("<Esc><Esc>"), "mx", false)
  J._sync_model(nb1)
  chk("C typed keys land in c2", nb1:get_cell("c2").source == "y = 2  # edited  # k", nb1:get_cell("c2").source)

  -- the buffer is editable and the edit lands in the cell
  vim.api.nvim_set_current_win(o1.win)
  set_source(nb1, "c2", "y = 2  # edited\nz = 3  # after")
  J._sync_model(nb1)
  chk("C an edit after the recovery lands in c2",
    nb1:get_cell("c2").source == "y = 2  # edited\nz = 3  # after", nb1:get_cell("c2").source)

  -- the kernel restarted, so its variables are gone; running clears the notice
  chk("C probe runs on the new kernel", run_cell(o1, "probe"), "messages: " .. all_since(n0))
  chk("C probe prints False: the kernel restarted", out_text(nb1:get_cell("probe")) == "False\n",
    out_text(nb1:get_cell("probe")))
  chk("C running a cell clears the notice", nb1.notice == nil and winbar(o1.win) == "",
    notice_of(nb1) .. " / " .. winbar(o1.win))
  chk("C the other notebook keeps its notice", notice_of(nb2) == want)

  -- :w goes through the new backend and the file has everything
  vim.api.nvim_set_current_win(o1.win)
  vim.cmd("write")
  local R2, raw2 = decode_file(o1.path)
  chk("C :w after the recovery wrote the file", R2 ~= nil and not vim.bo[o1.buf].modified,
    "messages: " .. all_since(n0))
  if R2 then
    chk("C c2 has both edits", src_of(file_cell(R2, "c2")) == "y = 2  # edited\nz = 3  # after",
      tostring(src_of(file_cell(R2, "c2"))))
    chk("C c3 keeps its output from before the crash", ftext(file_cell(R2, "c3")) == "third\n",
      ftext(file_cell(R2, "c3")))
    chk("C probe has the output of the new kernel", ftext(file_cell(R2, "probe")) == "False\n",
      ftext(file_cell(R2, "probe")))
    chk("C c1 keeps ran 41", ftext(file_cell(R2, "c1")) == "ran 41\n", ftext(file_cell(R2, "c1")))
    local ex = file_cell(R2, "c1") and file_cell(R2, "c1").metadata and file_cell(R2, "c1").metadata.execution
    chk("C c1 keeps its execution stamps",
      type(ex) == "table" and type(ex["iopub.execute_input"]) == "string"
        and type(ex["shell.execute_reply"]) == "string", vim.inspect(ex))
    chk("C c1 is the same cell as before the crash",
      R1 ~= nil and vim.deep_equal(file_cell(R1, "c1"), file_cell(R2, "c1")),
      vim.inspect(file_cell(R1, "c1")) .. " vs " .. vim.inspect(file_cell(R2, "c1")))
    local md1, md2 = R1 and file_cell(R1, "md"), file_cell(R2, "md")
    chk("C the markdown cell keeps its data URI and attachments",
      md1 ~= nil and vim.deep_equal(md1, md2) and src_of(md2):find("data:image/png;base64,", 1, true) ~= nil
        and md2.attachments ~= nil)
    chk("C the raw cell is unchanged", R1 ~= nil and vim.deep_equal(file_cell(R1, "r1"), file_cell(R2, "r1")))
    chk("C custom metadata equals the first save's (numbers the encoder breaks included)",
      R1 ~= nil and vim.deep_equal(R1.metadata.custom, R2.metadata.custom)
        and R2.metadata.custom.n.big == -4294967297 and R2.metadata.custom.n.small == -129,
      vim.inspect(R2.metadata.custom))
    chk("C all metadata equals the first save's", R1 ~= nil and vim.deep_equal(R1.metadata, R2.metadata),
      vim.inspect(R2.metadata))
    local w2 = R2.metadata.widgets and R2.metadata.widgets[W]
    chk("C the saved widget state survives: w1 value 7",
      w2 and w2.state.w1 and w2.state.w1.state.value == 7, vim.inspect(w2))
    local c2o = file_cell(R2, "c2") and file_cell(R2, "c2").outputs or {}
    local view = c2o[1] and c2o[1].data and c2o[1].data["application/vnd.jupyter.widget-view+json"]
    chk("C c2 still shows the w1 view", view ~= nil and view.model_id == "w1", vim.inspect(c2o))
    chk("C nbformat_minor is kept", R2.nbformat_minor == 4 and R1.nbformat_minor == 4,
      tostring(R2.nbformat_minor))
  end

  -- A second :w with nothing changed writes the same bytes. Then two more
  -- crashes: the file written after each restore is the same bytes as before
  -- it. A restore keeps the file's own form (key order, 1.0, image data) for
  -- every value that did not change, so a session that did not restore and one
  -- that did write the same bytes; the output probe made after the first
  -- recovery came from the kernel, whose keys the backend writes in the order
  -- it built them, and the next restore keeps that order.
  vim.api.nvim_set_current_win(o1.win)
  vim.cmd("write")
  local R3 = H.read(o1.path)
  chk("C a second :w writes the same bytes", R3 == raw2, first_diff(raw2, R3))

  local n1 = #notes
  local rec2 = strike("sigkill")
  kernels_of(rec2)
  local again = H.wait(20000, function() return done(nb1) and done(nb2) end)
  chk("C the second crash is recovered too", again, notice_of(nb1) .. " / " .. notice_of(nb2))
  chk("C no warning or error after the second crash", bad_since(n1) == "", bad_since(n1))
  H.stop_orphans(rec2.kernels)
  vim.api.nvim_set_current_win(o1.win)
  vim.cmd("write")
  local R5, raw5 = decode_file(o1.path)
  chk("C after the second recovery the file has the same content", R5 ~= nil and vim.deep_equal(R2, R5),
    R5 and first_diff(vim.inspect(R2), vim.inspect(R5)) or "no file")
  chk("C the file after the second recovery is the same bytes as before it", raw5 == raw2, first_diff(raw2, raw5))

  J._crash_log = {}   -- three crashes in a minute would stop the restarts; this test is about the bytes
  local n2 = #notes
  local rec3 = strike("sigkill")
  kernels_of(rec3)
  local third = H.wait(20000, function() return done(nb1) and done(nb2) end)
  chk("C the third crash is recovered too", third, notice_of(nb1) .. " / " .. notice_of(nb2))
  chk("C no warning or error after the third crash", bad_since(n2) == "", bad_since(n2))
  H.stop_orphans(rec3.kernels)
  vim.api.nvim_set_current_win(o1.win)
  vim.cmd("write")
  local R4 = H.read(o1.path)
  chk("C the file after yet another recovery is the same bytes", R4 == raw5, first_diff(raw5, R4))
end)

-- ── D: SIGTERM from outside ─────────────────────────────────────────────────
-- Like C (SIGKILL): the notebook is restored, a cell runs on the new kernel
-- and :w writes the file with an edit made before the signal.
case("D SIGTERM", function()
  reset_world()
  chk("D the exit handler is the module's own", J._backend_exited == EXITED0,
    "J._backend_exited is " .. tostring(J._backend_exited) .. ", the module's was " .. tostring(EXITED0))
  -- The kernelspec the first start picked by itself (no name was asked
  -- for), read from the reply of the backend that runs the notebook
  local first_kernel
  local okc, cl0 = pcall(J._ensure_client)
  if okc and type(cl0) == "table" then
    -- a plain start (no name) goes out with call_checked
    for _, name in ipairs({ "call", "call_checked" }) do
      local real_call = cl0[name]
      cl0[name] = function(self, method, params, cb, ...)
        if method == "start_kernel" then
          local inner = cb
          cb = function(e, res)
            first_kernel = first_kernel or (res and res.kernel_name)
            if inner then inner(e, res) end
          end
        end
        return real_call(self, method, params, cb, ...)
      end
    end
  end
  local o = open_nb("d1")
  chk("D the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  if okc and type(cl0) == "table" then cl0.call, cl0.call_checked = nil, nil end
  -- The open carries its start (v0.5.0 w2-fastopen): no start_kernel request
  -- goes out, and the backend's result comes with kernel_start_done, which the
  -- notebook keeps as the spec of the kernel that started.
  first_kernel = first_kernel or (o.nb.kernel_spec and o.nb.kernel_spec.name)
  set_source(o.nb, "c2", "y = 2  # edited before the SIGTERM")
  J._sync_model(o.nb)
  local n0 = #notes
  -- the kernelspec the restart asks the new backend for, from its reply
  local got_kernel
  counter.intercept = function(client)
    wrap_start_kernel(client, function(_, inner)
      return function(e, res)
        got_kernel = got_kernel or (res and res.kernel_name)
        if inner then inner(e, res) end
      end
    end)
  end
  local rec = strike("sigterm")
  kernels_of(rec)
  local ok = H.wait(20000, function() return done(o.nb) end)
  counter.intercept = nil
  chk("D the kernel restarted with the same kernelspec (automatic choice)",
    first_kernel ~= nil and got_kernel == first_kernel,
    ("first start %s, restart %s"):format(tostring(first_kernel), tostring(got_kernel)))
  chk("D the notebook is restored", ok, notice_of(o.nb))
  chk("D the exit is named SIGTERM", J._last_exit ~= nil and J._last_exit.reason == "SIGTERM",
    vim.inspect(J._last_exit))
  chk("D the first notice names it",
    (o.nb._notice_log and o.nb._notice_log[1] or ""):find("(SIGTERM)", 1, true) ~= nil,
    vim.inspect(o.nb._notice_log))
  chk("D the final notice is the restored text with the kernel",
    J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored_kernel, notice_of(o.nb))
  chk("D no warning or error", bad_since(n0) == "", bad_since(n0))
  -- a cell runs on the new kernel (its variables are gone), and :w saves
  chk("D the probe cell runs", run_cell(o, "probe"), "messages: " .. all_since(n0))
  chk("D the probe prints False: the kernel restarted", out_text(o.nb:get_cell("probe")) == "False\n",
    out_text(o.nb:get_cell("probe")))
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  local doc = decode_file(o.path)
  chk("D :w wrote the file", doc ~= nil and not vim.bo[o.buf].modified, "messages: " .. all_since(n0))
  chk("D the file has the edit made before the SIGTERM",
    doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # edited before the SIGTERM",
    tostring(doc and src_of(file_cell(doc, "c2"))))
  chk("D the file has the probe's output of the new kernel",
    doc ~= nil and ftext(file_cell(doc, "probe")) == "False\n", tostring(doc and ftext(file_cell(doc, "probe"))))
  chk("D no warning or error after the run and the save", bad_since(n0) == "", bad_since(n0))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── E: a cell run in the same turn as the kill ──────────────────────────────
case("E run right after the crash", function()
  reset_world()
  local o = open_nb("e1")
  chk("E the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local probe = o.nb:get_cell("probe")
  vim.api.nvim_set_current_win(o.win)
  vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
  local n0 = #notes
  local ex0 = RPC.stats.out.execute or 0
  local rec = { pid = J.client.pid, kernels = H.kernel_pids(J.client.pid) }
  kernels_of(rec)
  -- one turn: the signal, then the run key
  vim.uv.kill(rec.pid, "sigkill")
  J.run_cell(o.buf)
  local ran = H.wait(30000, function()
    local st = o.nb.cell_state["probe"]
    return #probe.outputs > 0 and st ~= nil and st.exec_state == "idle"
  end)
  H.wait(300)
  chk("E the cell ran", ran)
  chk("E it printed False (the new kernel)", out_text(probe) == "False\n", out_text(probe))
  chk("E it ran once: execution_count 1", tonumber(probe.execution_count) == 1, tostring(probe.execution_count))
  chk("E execute was sent exactly once", (RPC.stats.out.execute or 0) - ex0 == 1,
    tostring((RPC.stats.out.execute or 0) - ex0))
  chk("E no warning or error", bad_since(n0) == "", bad_since(n0))
  H.wait(20000, function() return done(o.nb) end)
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── E2: an execute in flight at the death ──────────────────────────────────
-- The execute went out and the backend died before it answered. It may have
-- reached the old kernel, so it is not sent again; the editor says the kernel
-- was lost, as the line of its own it is (a bare WARN), not as an error of an
-- action behind a prefix (`execute: jupynvim: ...` at ERROR).
case("E2 an execute in flight at the death says so at WARN", function()
  reset_world()
  local o = open_nb("e2")
  chk("E2 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  vim.api.nvim_set_current_win(o.win)
  local cl = J.client
  local pid = cl.pid
  local rec = { pid = pid, kernels = H.kernel_pids(pid) }
  kernels_of(rec)
  -- the execute kills the backend as it goes out
  local real_call = cl.call
  cl.call = function(self, method, params, cb)
    if method == "execute" then vim.uv.kill(pid, "sigkill") end
    return real_call(self, method, params, cb)
  end
  local n0 = #notes
  local ex0 = RPC.stats.out.execute or 0
  local function body()
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
    J.run_cell(o.buf)
    H.wait(5000, function() return o.nb.detached ~= nil end)
    H.wait(30000, function() return done(o.nb) end)
    H.wait(300)
  end
  local ok, err = pcall(body)
  cl.call = nil
  local want = (J._notice_text.kernel_lost or ""):format(J._last_exit and J._last_exit.reason or "")
  chk("E2 one WARN, the kernel_lost line as it is, and no ERROR", ok and want ~= "" and bad_since(n0) == want,
    tostring(err) .. " / " .. bad_since(n0))
  chk("E2 the execute was sent once and not sent again",
    (RPC.stats.out.execute or 0) - ex0 == 1 and out_text(o.nb:get_cell("probe")) == "",
    tostring((RPC.stats.out.execute or 0) - ex0) .. " / " .. out_text(o.nb:get_cell("probe")))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── E3: several kernel calls unanswered at one death ───────────────────────
-- A backend that stalled before it died leaves every key pressed in the stall
-- unanswered. Each call fails, and one line says it for all of them.
case("E3 several calls unanswered at one death show the line once", function()
  reset_world()
  local o = open_nb("e3")
  chk("E3 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local function lost()
    return (J._notice_text.kernel_lost or ""):format(J._last_exit and J._last_exit.reason or "")
  end
  local n0 = #notes
  local i0 = RPC.stats.out.interrupt_kernel or 0
  local rec = strike("sigkill")
  kernels_of(rec)
  J.interrupt_kernel(o.buf)
  J.interrupt_kernel(o.buf)
  J.interrupt_kernel(o.buf)
  local ok = H.wait(30000, function() return done(o.nb) end)
  H.wait(300)
  chk("E3 the notebook is restored", ok, notice_of(o.nb))
  chk("E3 the three interrupts went out", (RPC.stats.out.interrupt_kernel or 0) - i0 == 3,
    tostring((RPC.stats.out.interrupt_kernel or 0) - i0))
  chk("E3 one WARN, the kernel_lost line, and no ERROR", lost() ~= "" and bad_since(n0) == lost(), bad_since(n0))
  H.stop_orphans(rec.kernels)
  -- the next death is news again
  chk("E3 the kernel is back", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local n1 = #notes
  local rec2 = strike("sigkill")
  kernels_of(rec2)
  J.interrupt_kernel(o.buf)
  H.wait(5000, function() return o.nb.detached ~= nil end)
  local ok2 = H.wait(30000, function() return done(o.nb) end)
  H.wait(300)
  chk("E3 the second death is recovered", ok2, notice_of(o.nb))
  chk("E3 the second death shows the line again", lost() ~= "" and bad_since(n1) == lost(), bad_since(n1))
  H.stop_orphans(rec2.kernels)
  reset_world()
end)

-- ── E4: a widget message in flight at the death ────────────────────────────
-- A widget message goes to the kernel, so it is not sent again; what the user
-- reads is the line of the editor's own, as it is, once for both messages.
case("E4 a widget message in flight at the death says so as it is", function()
  reset_world()
  local Wd = require("jupynvim.notebook.widgets")
  local o = open_nb("e4", { widget = true })
  local nb = o.nb
  chk("E4 the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  -- the widget c2 shows, as a kernel that made it would have it: live
  local list = Wd.export(nb.session_id)
  for _, m in ipairs(list) do m.live = true end
  Wd.load(nb.session_id, list)
  chk("E4 the model is live before the exit", (Wd.get(nb.session_id, "w1") or {}).live == true)
  -- an error of the backend keeps the message's own words
  local n1 = #notes
  local real_nb_client = J._nb_client
  J._nb_client = function()
    return { call = function(_, _, _, cb) cb("no such comm", nil) end }
  end
  local okc, errc = pcall(Wd.set, nb, "w1", { value = 7 })
  J._nb_client = real_nb_client
  chk("E4 an error of the backend keeps the message's words, at WARN",
    okc and bad_since(n1) == "jupynvim: widget message failed: no such comm", tostring(errc) .. " / " .. bad_since(n1))
  local n0 = #notes
  local sent = { RPC.stats.out.widget_update or 0, RPC.stats.out.widget_custom or 0 }
  local rec = strike("sigkill")
  kernels_of(rec)
  chk("E4 the change is made", Wd.set(nb, "w1", { value = 8 }) ~= false)
  chk("E4 the custom message is made", Wd.custom(nb, "w1", { event = "click" }) ~= false)
  local ok = H.wait(30000, function() return done(nb) end)
  H.wait(300)
  local want = (J._notice_text.kernel_lost or ""):format(J._last_exit and J._last_exit.reason or "")
  chk("E4 the notebook is restored", ok, notice_of(nb))
  chk("E4 both went out once and were not sent again",
    (RPC.stats.out.widget_update or 0) - sent[1] == 1 and (RPC.stats.out.widget_custom or 0) - sent[2] == 1,
    vim.inspect(RPC.stats.out))
  chk("E4 one WARN, the kernel_lost line as it is, and no ERROR", want ~= "" and bad_since(n0) == want, bad_since(n0))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── F: a crash inside a running cell ────────────────────────────────────────
case("F crash in a running cell", function()
  reset_world()
  local o = open_nb("f1")
  chk("F the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local slow = o.nb:get_cell("slow")
  vim.api.nvim_set_current_win(o.win)
  vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "slow")].start + 1, 0 })
  J.run_cell(o.buf)
  local busy = H.wait(30000, function()
    local st = o.nb.cell_state["slow"]
    return st ~= nil and st.exec_state == "busy" and out_text(slow):find("a", 1, true) ~= nil
  end)
  chk("F the cell is busy and printed a", busy, out_text(slow))
  local n0 = #notes
  local rec = strike("sigkill")
  kernels_of(rec)
  local ok = H.wait(20000, function() return done(o.nb) end)
  chk("F the notebook is restored", ok, notice_of(o.nb))
  chk("F no warning or error", bad_since(n0) == "", bad_since(n0))
  local st = o.nb.cell_state["slow"] or {}
  chk("F the cell is idle", st.exec_state == "idle", tostring(st.exec_state))
  chk("F the cell is failed", st.failed == true, vim.inspect(st))
  chk("F its output still holds a", out_text(slow):find("a", 1, true) ~= nil, out_text(slow))
  local chunks = Render._exec_status_chunks(slow, st)
  chk("F the status bar shows the failed mark", chunks[2] ~= nil and chunks[2][1]:find("\u{2717}", 1, true) ~= nil,
    vim.inspect(chunks))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── G: a second crash during the restore ────────────────────────────────────
case("G crash during the restore", function()
  reset_world()
  local o = open_nb("g1")
  chk("G the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local n0 = #notes
  local spawns = counter.n
  local armed = counter.n + 1
  local struck = nil
  counter.intercept = function(client, n)
    if n ~= armed then return end
    -- the client kills its own process right before it sends restore_session
    local real = client.call
    client.call = function(self, method, params, cb)
      if method == "restore_session" and not struck then
        struck = self.pid
        self.handle:kill("sigkill")
      end
      return real(self, method, params, cb)
    end
  end
  local rec = strike("sigkill")
  kernels_of(rec)
  local ok = H.wait(30000, function() return done(o.nb) end)
  counter.intercept = nil
  chk("G the second backend was killed before the restore", struck ~= nil)
  chk("G the notebook is restored in the end", ok, notice_of(o.nb))
  chk("G two backends were started", counter.n == spawns + 2, ("%d -> %d"):format(spawns, counter.n))
  chk("G two crashes are on record", #(J._crash_log["local"] or {}) == 2, vim.inspect(J._crash_log))
  chk("G the final notice has the kernel",
    J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored_kernel, notice_of(o.nb))
  chk("G no warning or error", bad_since(n0) == "", bad_since(n0))
  chk("G the last backend runs", J.client ~= nil and alive(J.client.pid) and o.nb.client == J.client)
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── H: a call in flight is sent again ───────────────────────────────────────
case("H call in flight", function()
  reset_world()
  local o = open_nb("h1")
  chk("H the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local got
  J.client:call("run", { argv = { "sleep", "1" }, session_id = o.nb.session_id }, function(err, res)
    got = { err = err, res = res }
  end)
  H.wait(150)
  local rec = strike("sigkill")
  kernels_of(rec)
  local replied = H.wait(30000, function() return got ~= nil end)
  chk("H the call was answered", replied)
  chk("H it was sent again and finished: no error, code 0",
    got ~= nil and got.err == nil and type(got.res) == "table" and got.res.code == 0, vim.inspect(got))
  H.wait(20000, function() return done(o.nb) end)
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── H3: a stop in the turn of the crash ────────────────────────────────────
-- The stop was asked for and its reply was out at the death. No kernel is
-- restarted for it: the user stopped that kernel, so the line says it is
-- stopped, and the restored notebook has none running.
case("H3 a stop in the crash turn says the kernel is stopped", function()
  reset_world()
  local o = open_nb("h3")
  chk("H3 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local n0 = #notes
  local rec = strike("sigkill")
  kernels_of(rec)
  J.stop_kernel(o.buf)
  local ok = H.wait(30000, function() return done(o.nb) end)
  H.wait(300)
  local want = (J._notice_text.kernel_stopped or ""):format(J._last_exit and J._last_exit.reason or "")
  chk("H3 the notebook is restored", ok, notice_of(o.nb))
  chk("H3 one WARN, the kernel_stopped line, and no ERROR", want ~= "" and bad_since(n0) == want, bad_since(n0))
  chk("H3 nothing says restarting", not all_since(n0):find("restarting", 1, true), all_since(n0))
  chk("H3 the notice is restored, with no kernel restarted",
    J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored, notice_of(o.nb))
  chk("H3 the kernel is not started", o.nb.kernel_started == false, tostring(o.nb.kernel_started))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── I: an intentional stop ──────────────────────────────────────────────────
case("I intentional stop", function()
  reset_world()
  local o = open_nb("i1")
  chk("I the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local n0 = #notes
  local old = J.client
  old:stop()
  local ok = H.wait(30000, function() return done(o.nb) end)
  chk("I the notebook is restored", ok, notice_of(o.nb))
  chk("I the notice says restarted, not crashed",
    J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored_stop_kernel, notice_of(o.nb))
  chk("I the first notice is the intentional one",
    J._notice_text ~= nil and (o.nb._notice_log or {})[1] == J._notice_text.restarting_stop,
    vim.inspect(o.nb._notice_log))
  chk("I no crash is counted", next(J._crash_log["local"] or {}) == nil, vim.inspect(J._crash_log))
  chk("I no warning", bad_since(n0) == "", bad_since(n0))
  chk("I the notebook uses a new backend", J.client ~= old and o.nb.client == J.client)
  reset_world()
end)

-- ── I2: a stop during a restart holds ──────────────────────────────────────
-- The user stops the kernel while the backend is being replaced, in either
-- window of the restart: in the turn of the exit (the notebook is detached, its
-- restore not asked for yet) and while the kernel the restore starts is coming
-- up. The kernel stays stopped, the notice says the notebook is restored with
-- no kernel restarted, and a later start works. A plain stop and start, with
-- no recovery, leaves the kernel started.
case("I2 a stop during a restart holds", function()
  local site = dir .. "/i2-site"
  vim.fn.mkdir(site, "p")
  local f = assert(io.open(site .. "/sitecustomize.py", "w"))
  f:write("import time\ntime.sleep(1.5)\n")
  f:close()
  local path0 = vim.env.PYTHONPATH
  local function settled(tag, o, n0, rec)
    local ok = H.wait(30000, function() return done(o.nb) end)
    -- the stop, held behind the kernel's start, goes out when that start is
    -- answered, and its reply (after the kernel is gone) clears the flag the
    -- start's answer set; then a moment more, for a kernel that starts late
    H.wait(15000, function() return o.nb.kernel_started == false and #H.kernel_pids(J.client.pid) == 0 end)
    H.wait(1500)
    chk(tag .. " the notebook is restored", ok, notice_of(o.nb))
    chk(tag .. " the notice says restored, with no kernel restarted",
      J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored, notice_of(o.nb))
    chk(tag .. " the kernel is stopped", o.nb.kernel_started == false, tostring(o.nb.kernel_started))
    chk(tag .. " no kernel runs under the new backend", #H.kernel_pids(J.client.pid) == 0,
      tostring(#H.kernel_pids(J.client.pid)))
    chk(tag .. " the notebook no longer counts as having had a kernel", o.nb.had_kernel == nil,
      tostring(o.nb.had_kernel))
    chk(tag .. " no warning or error", bad_since(n0) == "", bad_since(n0))
    J.start_kernel(o.buf)
    chk(tag .. " a later start starts a kernel", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    H.stop_orphans(rec.kernels)
  end
  local function body()
    -- round 1: the stop is made in the turn of the exit
    reset_world()
    local o = open_nb("i2-exit")
    chk("I2 exit turn: the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    local n0 = #notes
    local inner = J._backend_exited
    real_exited = inner
    local detached
    J._backend_exited = function(...)
      local disp = inner(...)
      detached = o.nb.detached ~= nil
      J.stop_kernel(o.buf)
      return disp
    end
    local rec = strike("sigkill")
    kernels_of(rec)
    settled("I2 exit turn:", o, n0, rec)
    J._backend_exited = inner
    real_exited = nil
    chk("I2 exit turn: the stop was made while the notebook was detached", detached == true, tostring(detached))

    -- round 2: the stop is made while the restart's kernel starts (slowed by
    -- 1.5 s, so the window is wide)
    reset_world()
    local o2 = open_nb("i2-start")
    chk("I2 kernel start: the kernel starts", wait_kernel(o2.nb), tostring(o2.nb.kernel_error))
    vim.env.PYTHONPATH = site
    local n1 = #notes
    local rec2 = strike("sigkill")
    kernels_of(rec2)
    local window = H.wait(15000, function() return o2.nb.notice ~= nil and o2.nb.notice.kind == "kernel" end, 10)
    chk("I2 kernel start: the restart's kernel is starting", window and o2.nb.had_kernel == true,
      notice_of(o2.nb) .. " / " .. tostring(o2.nb.had_kernel))
    J.stop_kernel(o2.buf)
    settled("I2 kernel start:", o2, n1, rec2)
    vim.env.PYTHONPATH = path0

    -- a plain stop and start, with no recovery in between: the start's answer
    -- is not undone by the stop's
    reset_world()
    local o3 = open_nb("i2-plain")
    chk("I2 plain: the kernel starts", wait_kernel(o3.nb), tostring(o3.nb.kernel_error))
    J.stop_kernel(o3.buf)
    chk("I2 plain: the kernel stops", H.wait(10000, function() return #H.kernel_pids(J.client.pid) == 0 end))
    J.start_kernel(o3.buf)
    chk("I2 plain: the kernel starts again", wait_kernel(o3.nb), tostring(o3.nb.kernel_error))
    H.wait(500)
    chk("I2 plain: it stays started", o3.nb.kernel_started == true, tostring(o3.nb.kernel_started))
  end
  local ok, err = pcall(body)
  vim.env.PYTHONPATH = path0
  reset_world()
  if not ok then error(err, 0) end
end)

-- WARN notifies after the first `n0`, as a list.
local function warns_since(n0)
  local t = {}
  for i = n0 + 1, #notes do
    if notes[i].level == WARN then t[#t + 1] = notes[i].msg end
  end
  return t
end

-- ── K2: the kernel flag after every way a kernel comes to run or stops ─────
-- nb.kernel_started says the notebook has a kernel, and the plain start (the
-- start key) skips a notebook that has one: a start that finds the flag false
-- while a kernel runs starts a second one, which replaces the first and loses
-- its variables. The rule: after every way a kernel comes to run, the flag is
-- true, the error of an earlier failed start is gone, and a later plain start
-- leaves that kernel alone (the same process, z = 5 still defined); after every
-- way it stops, the flag is false and the plain start starts a kernel. Every
-- row ends with a run that finishes. The ways: a restart, a restart after the
-- kernel died, after a stop and after a failed start, a recovery's restart
-- (also after a restart that followed a death), a start, a stop, a death and
-- the kernel picker's named start.
case("K2 the kernel flag after every way a kernel comes to run or stops", function()
  local died_line = "jupynvim: the kernel died; :JupynvimRestart starts a new one"
  local function pids_of() return H.kernel_pids(J.client.pid) end
  local function pid_text(list)
    local t = {}
    for _, k in ipairs(list) do t[#t + 1] = k.pid .. "@" .. k.lstart end
    return "[" .. table.concat(t, ", ") .. "]"
  end
  local function wait_restarted(tag, n0)
    chk(tag .. " the restart says so", H.wait(60000, function()
      return all_since(n0):find("jupynvim: kernel restarted", 1, true) ~= nil
    end), all_since(n0))
    -- the new kernel is up under the backend (a moment more, for one that starts late)
    H.wait(15000, function() return #pids_of() == 1 end)
  end
  local function kill_kernel(tag, o)
    local n0 = #notes
    local ks = pids_of()
    chk(tag .. " one kernel runs to be killed", #ks == 1, pid_text(ks))
    for _, k in ipairs(ks) do vim.uv.kill(k.pid, "sigkill") end
    H.wait(30000, function() return o.nb.kernel_started == false end)
    H.wait(500)
    local warns = warns_since(n0)
    chk(tag .. " the death is said once, at WARN", #warns == 1 and warns[1] == died_line, table.concat(warns, " | "))
    chk(tag .. " the flag is false after the death", o.nb.kernel_started == false, tostring(o.nb.kernel_started))
  end
  local function stop(tag, o)
    J.stop_kernel(o.buf)
    chk(tag .. " the kernel stops", H.wait(15000, function() return #pids_of() == 0 end), pid_text(pids_of()))
    H.wait(500)   -- the stop's answer comes in this time and must not flip the flag
    chk(tag .. " the flag is false after the stop", o.nb.kernel_started == false, tostring(o.nb.kernel_started))
  end

  -- a kernelspec whose program does not exist: a start of it fails at once
  -- (the backends of the rows start after this, so they see it)
  local jpath0 = vim.env.JUPYTER_PATH
  local jp = dir .. "/k2-jupyter"
  vim.fn.mkdir(jp .. "/kernels/k2bad", "p")
  vim.fn.writefile({ vim.json.encode({
    argv = { "/nonexistent/jupynvim-k2-kernel", "-f", "{connection_file}" },
    display_name = "K2 bad", language = "python",
  }) }, jp .. "/kernels/k2bad/kernel.json")
  vim.env.JUPYTER_PATH = jp .. ((jpath0 and jpath0 ~= "") and (":" .. jpath0) or "")

  -- each row: runs says the way leaves a kernel running; way(tag, o) does it
  local rows = {
    { name = "restart", runs = true, way = function(tag, o)
      local n0 = #notes
      J.restart_kernel(o.buf)
      wait_restarted(tag, n0)
    end },
    { name = "restart after a death", runs = true, way = function(tag, o)
      kill_kernel(tag, o)
      local n0 = #notes
      J.restart_kernel(o.buf)
      wait_restarted(tag, n0)
    end },
    { name = "restart after a stop", runs = true, way = function(tag, o)
      stop(tag, o)
      local n0 = #notes
      J.restart_kernel(o.buf)
      wait_restarted(tag, n0)
    end },
    { name = "restart after a failed start", runs = true, way = function(tag, o)
      stop(tag, o)
      -- a start that fails leaves its error with the notebook; a restart that
      -- then succeeds leaves no error behind
      local err
      J.start_kernel(o.buf, "k2bad", { quiet = true, on_done = function(e) err = e or "none" end })
      chk(tag .. " the start of a kernel whose program is missing fails", H.wait(30000, function() return err ~= nil end)
        and err ~= "none", tostring(err))
      chk(tag .. " the failed start left its error", o.nb.kernel_error ~= nil, tostring(o.nb.kernel_error))
      local n0 = #notes
      J.restart_kernel(o.buf)
      wait_restarted(tag, n0)
    end },
    { name = "a recovery's restart", runs = true, way = function(tag, o)
      local rec = strike("sigkill")
      kernels_of(rec)
      chk(tag .. " the notebook is restored", H.wait(60000, function() return done(o.nb) end), notice_of(o.nb))
      chk(tag .. " the notice says the kernel was restarted",
        J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored_kernel, notice_of(o.nb))
      H.wait(15000, function() return #pids_of() == 1 end)
    end },
    { name = "a recovery's restart after a restart that followed a death", runs = true, way = function(tag, o)
      kill_kernel(tag, o)
      local n0 = #notes
      J.restart_kernel(o.buf)
      wait_restarted(tag, n0)
      -- the notebook had a kernel again, so the recovery starts one again
      local rec = strike("sigkill")
      kernels_of(rec)
      chk(tag .. " the notebook is restored", H.wait(60000, function() return done(o.nb) end), notice_of(o.nb))
      chk(tag .. " the notice says the kernel was restarted",
        J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored_kernel, notice_of(o.nb))
      H.wait(15000, function() return #pids_of() == 1 end)
    end },
    { name = "start", runs = true, way = function(tag, o)
      stop(tag, o)
      J.start_kernel(o.buf)
      chk(tag .. " the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
      H.wait(15000, function() return #pids_of() == 1 end)
    end },
    { name = "the picker", runs = true, way = function(tag, o)
      local select0 = vim.ui.select
      local picked
      vim.ui.select = function(items, _, on_choice)
        for _, k in ipairs(items) do if k.name == "python3" then picked = k end end
        picked = picked or items[1]
        on_choice(picked)
      end
      local ok, err = pcall(function()
        J.kernel_picker(o.buf)
        H.wait(15000, function() return picked ~= nil end)
        -- the pick stops the kernel at once and starts the named one 200 ms later
        H.wait(30000, function() return o.nb.kernel_started == true and #pids_of() == 1 end)
      end)
      vim.ui.select = select0
      chk(tag .. " the picker ran", ok and picked ~= nil, tostring(err))
    end },
    { name = "stop", runs = false, way = function(tag, o) stop(tag, o) end },
    { name = "death", runs = false, way = function(tag, o) kill_kernel(tag, o) end },
  }

  local function run_row(row)
    local tag = "K2 " .. row.name .. ":"
    reset_world()
    stop_backends()
    local o = open_nb("k2")
    chk(tag .. " the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    H.wait(15000, function() return #pids_of() == 1 end)
    row.way(tag, o)
    if row.runs then
      chk(tag .. " the flag is true", o.nb.kernel_started == true, tostring(o.nb.kernel_started))
      chk(tag .. " no error of an earlier start is left", o.nb.kernel_error == nil, tostring(o.nb.kernel_error))
      local before = pids_of()
      chk(tag .. " one kernel runs", #before == 1, pid_text(before))
      set_source(o.nb, "c2", "z = 5")
      chk(tag .. " z = 5 runs", run_cell(o, "c2", 30000))
      -- the start key on a kernel that runs
      J.start_kernel(o.buf)
      H.wait(1000)
      local after = pids_of()
      chk(tag .. " a plain start leaves the kernel alone, the same process",
        #after == 1 and #before == 1 and after[1].pid == before[1].pid and after[1].lstart == before[1].lstart,
        pid_text(before) .. " -> " .. pid_text(after))
      set_source(o.nb, "probe", "print(z)")
      chk(tag .. " print(z) finishes", run_cell(o, "probe", 30000))
      chk(tag .. " z is still 5", out_text(o.nb:get_cell("probe")) == "5\n", vim.inspect(out_text(o.nb:get_cell("probe"))))
    else
      chk(tag .. " the flag is false", o.nb.kernel_started == false, tostring(o.nb.kernel_started))
      chk(tag .. " no kernel runs", #pids_of() == 0, pid_text(pids_of()))
      -- the start key on a stopped notebook
      J.start_kernel(o.buf)
      chk(tag .. " a plain start starts a kernel", wait_kernel(o.nb), tostring(o.nb.kernel_error))
      H.wait(15000, function() return #pids_of() == 1 end)
      chk(tag .. " one kernel runs", #pids_of() == 1, pid_text(pids_of()))
      chk(tag .. " the flag is true", o.nb.kernel_started == true, tostring(o.nb.kernel_started))
      chk(tag .. " a cell runs and finishes", run_cell(o, "c1", 30000))
      chk(tag .. " the run's output is there", out_text(o.nb:get_cell("c1")) == "ran 41\n",
        vim.inspect(out_text(o.nb:get_cell("c1"))))
    end
  end
  for _, row in ipairs(rows) do
    local ok, err = pcall(run_row, row)
    if not ok then chk("K2 " .. row.name .. ": the row completed", false, tostring(err)) end
  end
  vim.env.JUPYTER_PATH = jpath0
  reset_world()
  stop_backends()
  -- the kernels of the backends a row killed (a recovery's rows)
  H.stop_orphans(orphans)
  orphans = {}
end)

-- ── Q1: a stop that stays quiet ─────────────────────────────────────────────
-- A backend the editor stops on purpose (a notebook stopped it, :JupynvimUseJob
-- replaced it, Neovim is quitting) gives no exit warning anywhere, in a
-- headless run or a terminal; one that ends by itself or by a signal always
-- does. (a) cl:stop() with no notebook, (b) :JupynvimUseJob with no notebook, (c) a
-- child editor's :qa with a notebook open (c2: with a backend and no notebook;
-- the child waits in VimLeave until the exit was handled, so a warning the
-- quitting editor would give is not lost to its leaving), (d) the control:
-- SIGKILL warns once,
-- (e) :JupynvimReset with a notebook open, (f) :JupynvimDisconnect with a
-- remote notebook, (j) :JupynvimUseJob with a job id replacing a running remote
-- backend with a notebook open.
-- the backend binary as an absolute path (the suite sets no JUPYNVIM_TEST_CORE: the plugin finds it)
local CORE_Q1 = vim.env.JUPYNVIM_TEST_CORE
if not CORE_Q1 or CORE_Q1 == "" then
  local located, path = pcall(J._locate_core)
  CORE_Q1 = located and path or (vim.fn.getcwd() .. "/core/target/release/jupynvim-core")
end
CORE_Q1 = vim.fn.fnamemodify(CORE_Q1, ":p")

-- Runs fn with the alias "fake" standing in for a remote host: its backend is
-- a local process of the editor's own backend, and the ssh and rm commands the
-- editor makes for it, the interactive login and the version probe are answered
-- here (the guard specs' with_fake_ssh does the same).
local function with_fake_remote(fn)
  local orig_system, orig_jobstart, orig_vsys = vim.fn.system, vim.fn.jobstart, vim.system
  local orig_build, cache0 = J._build_ssh_cmd, J._slurm_cache
  local fake0 = J.config.remote and J.config.remote.fake
  local verified0 = J._binary_verified and J._binary_verified.fake
  local sha = (orig_system({ "shasum", "-a", "256", CORE_Q1 }) or ""):match("^(%x+)")
  vim.fn.system = function(cmd, ...)
    if type(cmd) == "table" and cmd[1] == "ssh" then
      if cmd[2] == "-O" and cmd[3] == "check" then return orig_system({ "/usr/bin/true" }) end
      return ""
    end
    if type(cmd) == "table" and cmd[1] == "rm" then return "" end
    return orig_system(cmd, ...)
  end
  -- ssh through vim.system: the master check (since v0.5.0 w2-fastopen the
  -- check runs through vim.system, with no wait inside a remote open's
  -- verify) and the probe answer, anything else fails; a caller that gives a
  -- callback (the verify of a remote open) is answered through it
  vim.system = function(cmd, opts, on_exit)
    if type(cmd) == "table" and cmd[1] == "ssh" then
      local line = table.concat(cmd, " ")
      local res
      if cmd[2] == "-O" and cmd[3] == "check" then
        res = { code = 0, stdout = "", stderr = "" }
      elseif line:find("uname -m", 1, true) then
        res = { code = 0, stdout = "x86_64\n" .. tostring(sha), stderr = "" }
      else
        res = { code = 255, stdout = "", stderr = "" }
      end
      if on_exit then vim.schedule(function() on_exit(res) end) end
      return { wait = function() return res end, kill = function() end, is_closing = function() return true end }
    end
    return orig_vsys(cmd, opts, on_exit)
  end
  vim.fn.jobstart = function(_, opts)
    vim.schedule(function() opts.on_exit(1, 0, "exit") end)
    return 1
  end
  J._build_ssh_cmd = function() return { CORE_Q1 } end
  J.config.remote = J.config.remote or {}
  J.config.remote.fake = { host = "fake-host", core_path = CORE_Q1 }
  J._binary_verified = J._binary_verified or {}
  J._binary_verified.fake = true
  J._slurm_cache = {}
  local ok, err = pcall(fn)
  vim.fn.system, vim.fn.jobstart, vim.system = orig_system, orig_jobstart, orig_vsys
  J._build_ssh_cmd, J._slurm_cache = orig_build, cache0
  J._binary_verified.fake = verified0
  J.config.remote.fake = fake0
  pcall(function() require("jupynvim.remote.explorer").reset("fake") end)
  if not ok then error(err, 0) end
end

-- The notebook q1<name> opened on the remote "fake" (inside with_fake_remote).
local function open_fake_nb(name)
  local path = dir .. "/" .. name .. ".ipynb"
  H.fixture(path)
  local n0 = #notes
  local buf = J.open(path, { alias = "fake" })
  -- a remote open returns with its placeholder and fills it on the answer
  -- (v0.5.0 w2-fastopen)
  H.wait(30000, function() return buf ~= nil and NB.get(buf) ~= nil end)
  local nb = buf and NB.get(buf)
  if not nb then error("the remote notebook " .. name .. " did not open: " .. all_since(n0), 0) end
  return { path = path, buf = buf, nb = nb, win = vim.api.nvim_get_current_win() }
end

case("Q1 a stop on purpose gives no exit warning, an exit nobody asked for does", function()
  -- (a) a backend with no notebook, stopped by cl:stop()
  reset_world()
  stop_backends()
  local n0, spawns = #notes, counter.n
  local cl = J._ensure_client()
  local up = cl ~= nil and H.wait(10000, function() return cl.heard == true end)
  chk("Q1a a backend with no notebook starts", up)
  if up then
    local pid = cl.pid
    cl:stop()
    chk("Q1a the backend ends", H.wait(10000, function() return cl.dead == true end) and not alive(pid))
    H.wait(1000)
    chk("Q1a no WARN or ERROR in 1 s after the stop", bad_since(n0) == "", bad_since(n0))
    chk("Q1a nothing says the backend exited", all_since(n0):find("exited", 1, true) == nil, all_since(n0))
    chk("Q1a no backend is started again", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
  end

  -- (d) the control: the same backend ended by SIGKILL warns once, naming it
  reset_world()
  stop_backends()
  n0, spawns = #notes, counter.n
  cl = J._ensure_client()
  up = cl ~= nil and H.wait(10000, function() return cl.heard == true end)
  chk("Q1d a backend with no notebook starts", up)
  if up then
    vim.uv.kill(cl.pid, "sigkill")
    H.wait(10000, function() return cl.dead == true end)
    H.wait(1000)
    local warns = warns_since(n0)
    chk("Q1d SIGKILL gives exactly one WARN, naming SIGKILL",
      #warns == 1 and warns[1] == "jupynvim-core (local) exited (SIGKILL)", table.concat(warns, " | "))
    chk("Q1d no ERROR", errors_since(n0) == "", errors_since(n0))
  end

  -- (b) :JupynvimUseJob with a running remote and no notebook
  reset_world()
  stop_backends()
  with_fake_remote(function()
    local rcl = J.client_for("fake")
    chk("Q1b a remote backend runs", H.wait(15000, function() return rcl.heard == true end))
    local n1, pid0 = #notes, rcl.pid
    local rok, rerr = pcall(vim.cmd, "JupynvimUseJob fake")
    chk("Q1b the command ran", rok, tostring(rerr))
    chk("Q1b a new backend serves the alias", H.wait(20000, function()
      return all_since(n1):find("jupynvim: fake -> ", 1, true) ~= nil and J.clients.fake ~= nil and J.clients.fake ~= rcl
        and J.clients.fake.heard == true
    end), all_since(n1))
    H.wait(1000)
    chk("Q1b the old backend is gone", H.wait(5000, function() return rcl.dead == true end) and not alive(pid0))
    chk("Q1b no WARN or ERROR", bad_since(n1) == "", bad_since(n1))
    chk("Q1b no line says a backend exited", all_since(n1):find("exited", 1, true) == nil, all_since(n1))
    stop_backends()
    for alias in pairs(J.clients or {}) do J.clients[alias] = nil end
  end)

  -- (c) a child editor quits with :qa, once with a notebook open and a kernel
  -- running and once with a backend and no notebook (tests/lib/restart/
  -- quit_child.lua: it waits in VimLeave until the backend's exit was handled)
  reset_world()
  stop_backends()
  local cpath = dir .. "/q1c.ipynb"
  H.fixture(cpath)
  for _, mode in ipairs({
    { tag = "Q1c", what = "with a notebook open", env = { QUIT_CHILD_PATH = cpath } },
    { tag = "Q1c2", what = "with a backend and no notebook", env = {} },
  }) do
    local state = dir .. "/" .. mode.tag .. "-state"
    vim.fn.mkdir(state, "p")
    local env = vim.tbl_extend("force", { XDG_STATE_HOME = state }, mode.env)
    local res = vim.system({ "perl", "-e", "alarm 120; exec @ARGV", vim.v.progpath, "--headless", "-u", "NONE",
      "-c", "luafile tests/lib/restart/quit_child.lua" }, { env = env, text = true }):wait(130000)
    local out = (res.stdout or "") .. (res.stderr or "")
    local line = out:match("QUIT_CHILD [^\n]*") or ""
    chk(mode.tag .. " the child quit with :qa " .. mode.what .. ", its backend ended, none was started to replace it",
      line == "QUIT_CHILD kernel=true gone=true spawns=1 notice=none" and res.code == 0,
      ("code %s: %s"):format(tostring(res.code), out:sub(-300)))
    chk(mode.tag .. " no output of the child says a backend exited", out:find("exited", 1, true) == nil, out:sub(-300))
  end

  -- (e) :JupynvimReset with a notebook open
  reset_world()
  stop_backends()
  local o = open_nb("q1e")
  chk("Q1e the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local n2 = #notes
  local rok, rerr = pcall(vim.cmd, "JupynvimReset")
  chk("Q1e the command ran", rok, tostring(rerr))
  local function reopened()
    for _, nb in pairs(NB.all()) do
      if nb ~= o.nb and nb.kernel_started == true then return nb end
    end
  end
  chk("Q1e the notebook comes back from its file with a kernel", H.wait(30000, function() return reopened() ~= nil end),
    all_since(n2))
  H.wait(1000)
  chk("Q1e no WARN or ERROR", bad_since(n2) == "", bad_since(n2))
  chk("Q1e no line says a backend exited", all_since(n2):find("exited", 1, true) == nil, all_since(n2))

  -- (f) :JupynvimDisconnect with a remote notebook
  reset_world()
  stop_backends()
  with_fake_remote(function()
    local of = open_fake_nb("q1f")
    chk("Q1f the kernel starts", wait_kernel(of.nb), tostring(of.nb.kernel_error))
    local n3, spawns3 = #notes, counter.n
    local c1 = J.clients.fake
    local dok, derr = pcall(vim.cmd, "JupynvimDisconnect fake")
    chk("Q1f the command ran", dok, tostring(derr))
    chk("Q1f the notebook is blocked", H.wait(10000, function()
      return of.nb.detached ~= nil and of.nb.detached.blocked == true
    end), notice_of(of.nb))
    H.wait(1200)
    chk("Q1f the notice is the disconnected line", J._notice_text ~= nil and
      notice_of(of.nb) == J._notice_text.disconnected:format("fake", "fake"), notice_of(of.nb))
    chk("Q1f no WARN or ERROR", bad_since(n3) == "", bad_since(n3))
    chk("Q1f no line says a backend exited", all_since(n3):find("exited", 1, true) == nil, all_since(n3))
    chk("Q1f the old backend is gone and none was started", c1.dead == true and counter.n == spawns3,
      ("%s %d -> %d"):format(tostring(c1.dead), spawns3, counter.n))
    for alias in pairs(J.clients or {}) do J.clients[alias] = nil end
  end)

  -- (j) :JupynvimUseJob with a job id replaces a running remote backend that holds a notebook
  reset_world()
  stop_backends()
  with_fake_remote(function()
    local oj = open_fake_nb("q1j")
    chk("Q1j the kernel starts", wait_kernel(oj.nb), tostring(oj.nb.kernel_error))
    local n4, spawns4 = #notes, counter.n
    local old = J.clients.fake
    local old_pid = old.pid
    local jok, jerr = pcall(vim.cmd, "JupynvimUseJob fake 123")
    chk("Q1j the command ran", jok, tostring(jerr))
    chk("Q1j the notebook is restored by a new backend", H.wait(60000, function()
      return done(oj.nb) and J.clients.fake ~= nil and J.clients.fake ~= old and oj.nb.client == J.clients.fake
    end), notice_of(oj.nb) .. " / " .. all_since(n4))
    H.wait(1500)
    chk("Q1j no WARN or ERROR", bad_since(n4) == "", bad_since(n4))
    chk("Q1j no line says a backend exited", all_since(n4):find("exited", 1, true) == nil, all_since(n4))
    chk("Q1j the old backend is gone", H.wait(5000, function() return old.dead == true end) and not alive(old_pid))
    chk("Q1j the notebook is served by the new backend, which answers", J.clients.fake ~= nil and
      oj.nb.client == J.clients.fake and alive(J.clients.fake.pid) and J.clients.fake.heard == true)
    info(("Q1j backends started: %d"):format(counter.n - spawns4))
    chk("Q1j a cell runs on it", run_cell(oj, "probe", 60000), all_since(n4))
    stop_backends()
    for alias in pairs(J.clients or {}) do J.clients[alias] = nil end
  end)
  reset_world()
  stop_backends()
end)

-- ── I3: a stop, a start and a run during a restart keep their order ───────
-- While the kernel the restore starts is coming up (slowed by 3 s, so the
-- picker's list, its stop and its start fit in the window), the user
-- stops it and starts one: by hand (a stop, and a start 300 ms later), or with
-- the kernel picker, which stops the kernel and starts the one picked 200 ms
-- later. Both wait behind the restart's own start, and when it is answered
-- they go out in the order they were made, each kernel stop or start once the
-- one before it is answered: the backend runs each in a task of its own, so a
-- call written right behind a stop can reach the kernel being stopped. The
-- restart's kernel is stopped and the kernel asked for last runs, one of it.
-- Until the user's start is answered the notebook counts as starting a kernel.
-- A round answers the stop 1.5 s late, and the start still waits for it.
-- A cell run in the window after the stop and the start runs on the user's
-- kernel; one run after a stop alone is refused with the line a stopped
-- kernel gives, and so is one run after a stop, a start and a second stop,
-- which leave the kernel stopped (a later start with no name starts one). One
-- run after a kernel restart runs on the restarted kernel. Each way the cell
-- ends idle with no run pending, and a later run of it finishes. With no
-- restart (the stop and a start 300 ms later go
-- out at once) a slow kill answers the stop after the start, and that late
-- answer leaves the started kernel started.
local function i3_cases()
  local site = dir .. "/i3-site"
  local path0 = vim.env.PYTHONPATH
  local select0 = vim.ui.select
  -- what every I3 case starts with: the path and the picker the spec had
  local plain_path, plain_select = path0, select0
  local function state_of(o, id)
    local st = o.nb.cell_state[id] or {}
    return st, ("exec_state=%s pending=%s"):format(tostring(st.exec_state), tostring(st.pending))
  end
  -- J.run_cell on a cell, with no wait: a run made in the window is held
  local function submit(o, id)
    vim.api.nvim_set_current_win(o.win)
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, id)].start + 1, 0 })
    J.run_cell(o.buf)
  end
  -- The client's kernel stops, starts, restarts and runs as they are written
  -- and as their answers reach the editor; with late_ms the stop's answer is
  -- kept that long.
  local function trace(cl, late_ms, extra)
    local wire = {}
    local send0 = cl._send
    cl._send = function(self, method, params, cb)
      if method == "start_kernel" or method == "stop_kernel" or method == "restart_kernel"
        or method == "execute" or (extra ~= nil and extra[method] == true) then
        wire[#wire + 1] = method
        local real = cb
        cb = function(e, r)
          local function answer()
            wire[#wire + 1] = "answer " .. method
            real(e, r)
          end
          if late_ms and method == "stop_kernel" then vim.defer_fn(answer, late_ms) else answer() end
        end
      end
      return send0(self, method, params, cb)
    end
    return wire
  end
  local function crash(tag, name)
    reset_world()
    local o = open_nb(name)
    chk(tag .. " the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    -- every case writes the 3 s delay first (one), so a part that starts at
    -- a later I3 case has it too: without it the restart's kernel is up before
    -- the round acts, and the round would pass without testing its window
    assert(vim.fn.filereadable(site .. "/sitecustomize.py") == 1, "the 3 s start delay is missing: " .. site)
    vim.env.PYTHONPATH = site
    local n0 = #notes
    local rec = strike("sigkill")
    kernels_of(rec)
    local window = H.wait(15000, function() return o.nb.notice ~= nil and o.nb.notice.kind == "kernel" end, 10)
    chk(tag .. " the restart's kernel is starting", window and o.nb.had_kernel == true,
      notice_of(o.nb) .. " / " .. tostring(o.nb.had_kernel))
    return o, n0, rec
  end
  -- opts.late_ms keeps the stop's answer; opts.run says act ran cell c1 last
  local function round(tag, name, act, opts)
    opts = opts or {}
    local o, n0, rec = crash(tag, name)
    local cl = J.client
    local wire = trace(cl, opts.late_ms)
    local before = (o.nb.cell_state.c1 or {}).started_ns
    act(o)
    local restored = H.wait(30000, function() return done(o.nb) end)
    local starting = o.nb.kernel_starting
    -- the user's start goes out when the stop is answered, and comes up 3 s or
    -- more after that; then a moment more, for a kernel that starts late
    H.wait(30000, function()
      return o.nb.kernel_started == true and o.nb.kernel_starting == nil and #H.kernel_pids(J.client.pid) == 1
    end)
    if opts.run then
      H.wait(20000, function()
        local st = state_of(o, "c1")
        return st.exec_state == "idle" and st.started_ns ~= nil and st.started_ns ~= before
      end)
    end
    H.wait(1500)
    cl._send = nil
    local pids = #H.kernel_pids(J.client.pid)
    local got = table.concat(wire, " | ")
    local want = "stop_kernel | answer stop_kernel | start_kernel | answer start_kernel"
      .. (opts.run and " | execute | answer execute" or "")
    chk(tag .. " the notebook is restored", restored, notice_of(o.nb))
    chk(tag .. " the notice says restored, with no kernel restarted (the user's start says its own line)",
      J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored, notice_of(o.nb))
    chk(tag .. " while the user's start is out the notebook is starting a kernel", starting == true,
      tostring(starting))
    chk(tag .. " each call goes out in the order made, once the stop or start before it is answered",
      got == want, got)
    chk(tag .. " the kernel asked for last runs", o.nb.kernel_started == true, tostring(o.nb.kernel_started))
    chk(tag .. " one kernel runs under the new backend", pids == 1, tostring(pids))
    chk(tag .. " the start says so", all_since(n0):find("kernel '[^']+' started") ~= nil, all_since(n0))
    chk(tag .. " no warning or error", bad_since(n0) == "", bad_since(n0))
    if opts.run then
      local st, desc = state_of(o, "c1")
      chk(tag .. " the run made in the window ran on that kernel and left the cell idle, nothing pending",
        st.exec_state == "idle" and (st.pending or 0) == 0 and st.started_ns ~= nil and st.started_ns ~= before, desc)
    end
    chk(tag .. " a cell runs on it", run_cell(o, "c1"), all_since(n0))
    local st, desc = state_of(o, "c1")
    chk(tag .. " the cell is idle after it, nothing pending", st.exec_state == "idle" and (st.pending or 0) == 0, desc)
    H.stop_orphans(rec.kernels)
  end
  -- a stop alone and a run after it, in the window
  local function stop_run(tag, name)
    local o, n0, rec = crash(tag, name)
    local cl = J.client
    local wire = trace(cl)
    J.stop_kernel(o.buf)
    H.wait(300)
    submit(o, "c1")
    local restored = H.wait(30000, function() return done(o.nb) end)
    H.wait(15000, function()
      local st = state_of(o, "c1")
      return st.exec_state ~= "queued" and (st.pending or 0) == 0 and #H.kernel_pids(J.client.pid) == 0
    end)
    H.wait(1500)
    cl._send = nil
    local got = table.concat(wire, " | ")
    local st, desc = state_of(o, "c1")
    chk(tag .. " the notebook is restored", restored, notice_of(o.nb))
    chk(tag .. " the notice says restored, with no kernel restarted",
      J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored, notice_of(o.nb))
    chk(tag .. " the run goes out once the stop is answered",
      got == "stop_kernel | answer stop_kernel | execute | answer execute", got)
    chk(tag .. " the run is refused with the line a stopped kernel gives",
      bad_since(n0) == "execute: kernel not started", bad_since(n0))
    chk(tag .. " the cell is released: idle, nothing pending", st.exec_state == "idle" and (st.pending or 0) == 0, desc)
    chk(tag .. " the kernel is stopped", o.nb.kernel_started == false and #H.kernel_pids(J.client.pid) == 0,
      tostring(o.nb.kernel_started) .. " / " .. #H.kernel_pids(J.client.pid))
    J.start_kernel(o.buf)
    chk(tag .. " a later start starts a kernel", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    chk(tag .. " a later run of the cell finishes", run_cell(o, "c1"), all_since(n0))
    st, desc = state_of(o, "c1")
    chk(tag .. " the cell is idle after it, nothing pending", st.exec_state == "idle" and (st.pending or 0) == 0, desc)
    H.stop_orphans(rec.kernels)
  end
  -- A stop, a start and a second stop, then a run, in the window: the three
  -- go out one at a time, so the second stop is answered after the start it
  -- came behind, whose answer set the notebook's kernel started. That stop
  -- was made after the start, so its answer leaves the kernel stopped: a
  -- notebook that counted a kernel here would skip a later start with no
  -- name and refuse every run.
  local function stop_start_stop(tag, name)
    local o, n0, rec = crash(tag, name)
    local cl = J.client
    local wire = trace(cl)
    J.stop_kernel(o.buf)
    H.wait(300)
    J.start_kernel(o.buf)
    H.wait(300)
    J.stop_kernel(o.buf)
    H.wait(100)
    submit(o, "c1")
    local restored = H.wait(30000, function() return done(o.nb) end)
    H.wait(30000, function() return #wire >= 8 end)
    H.wait(15000, function()
      local st = state_of(o, "c1")
      return st.exec_state ~= "queued" and (st.pending or 0) == 0 and #H.kernel_pids(J.client.pid) == 0
    end)
    H.wait(1500)
    cl._send = nil
    local got = table.concat(wire, " | ")
    local st, desc = state_of(o, "c1")
    chk(tag .. " the notebook is restored", restored, notice_of(o.nb))
    chk(tag .. " the notice says restored, with no kernel restarted",
      J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored, notice_of(o.nb))
    chk(tag .. " each call goes out once the stop or start before it is answered",
      got == "stop_kernel | answer stop_kernel | start_kernel | answer start_kernel"
        .. " | stop_kernel | answer stop_kernel | execute | answer execute", got)
    chk(tag .. " the kernel is stopped", o.nb.kernel_started == false and #H.kernel_pids(J.client.pid) == 0,
      tostring(o.nb.kernel_started) .. " / " .. #H.kernel_pids(J.client.pid))
    chk(tag .. " the run is refused with the line a stopped kernel gives",
      bad_since(n0) == "execute: kernel not started", bad_since(n0))
    chk(tag .. " the cell is released: idle, nothing pending", st.exec_state == "idle" and (st.pending or 0) == 0, desc)
    -- a start with no name, as :JupynvimStartKernel makes it
    J.start_kernel(o.buf)
    local up = wait_kernel(o.nb)
    chk(tag .. " a later start with no name starts a kernel", up and #H.kernel_pids(J.client.pid) == 1,
      tostring(o.nb.kernel_error) .. " / " .. #H.kernel_pids(J.client.pid))
    chk(tag .. " a later run of the cell finishes", run_cell(o, "c1"), all_since(n0))
    st, desc = state_of(o, "c1")
    chk(tag .. " the cell is idle after it, nothing pending", st.exec_state == "idle" and (st.pending or 0) == 0, desc)
    H.stop_orphans(rec.kernels)
  end
  -- A kernel restart and a run in the window: the run goes out once the
  -- restart is answered and runs on the restarted kernel.
  local function restart_run(tag, name)
    local o, n0, rec = crash(tag, name)
    local cl = J.client
    local wire = trace(cl)
    local before = (o.nb.cell_state.c1 or {}).started_ns
    J.restart_kernel(o.buf)
    H.wait(100)
    submit(o, "c1")
    local restored = H.wait(30000, function() return done(o.nb) end)
    H.wait(30000, function()
      local st = state_of(o, "c1")
      return st.exec_state == "idle" and (st.pending or 0) == 0 and st.started_ns ~= nil and st.started_ns ~= before
    end)
    H.wait(1500)
    cl._send = nil
    local got = table.concat(wire, " | ")
    local st, desc = state_of(o, "c1")
    local pids = #H.kernel_pids(J.client.pid)
    chk(tag .. " the notebook is restored", restored, notice_of(o.nb))
    chk(tag .. " the run goes out once the restart is answered",
      got == "restart_kernel | answer restart_kernel | execute | answer execute", got)
    chk(tag .. " the run made in the window ran and left the cell idle, nothing pending",
      st.exec_state == "idle" and (st.pending or 0) == 0 and st.started_ns ~= nil and st.started_ns ~= before, desc)
    chk(tag .. " the kernel runs, one of it", o.nb.kernel_started == true and pids == 1,
      tostring(o.nb.kernel_started) .. " / " .. pids)
    chk(tag .. " no warning or error", bad_since(n0) == "", bad_since(n0))
    chk(tag .. " a later run of the cell finishes", run_cell(o, "c1"), all_since(n0))
    st, desc = state_of(o, "c1")
    chk(tag .. " the cell is idle after it, nothing pending", st.exec_state == "idle" and (st.pending or 0) == 0, desc)
    H.stop_orphans(rec.kernels)
  end
  -- no restart: the stop's answer is kept until the start after it is answered
  local function plain_late(tag, name)
    reset_world()
    vim.env.PYTHONPATH = path0
    local o = open_nb(name)
    chk(tag .. " the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    local n0 = #notes
    local cl = J.client
    local wire, held, started = {}, nil, false
    local send0 = cl._send
    cl._send = function(self, method, params, cb)
      if method == "start_kernel" or method == "stop_kernel" then
        wire[#wire + 1] = method
        local real = cb
        if method == "stop_kernel" then
          cb = function(e, r)
            held = function() wire[#wire + 1] = "answer stop_kernel"; real(e, r) end
            if started then held(); held = nil end
          end
        else
          cb = function(e, r)
            wire[#wire + 1] = "answer start_kernel"
            real(e, r)
            started = true
            if held then held(); held = nil end
          end
        end
      end
      return send0(self, method, params, cb)
    end
    J.stop_kernel(o.buf)
    H.wait(300)
    J.start_kernel(o.buf)
    H.wait(30000, function()
      return #wire == 4 and o.nb.kernel_started == true and o.nb.kernel_starting == nil
        and #H.kernel_pids(cl.pid) == 1
    end)
    H.wait(1500)
    cl._send = nil
    local got = table.concat(wire, " | ")
    chk(tag .. " the stop is answered after the start",
      got == "stop_kernel | start_kernel | answer start_kernel | answer stop_kernel", got)
    chk(tag .. " the kernel asked for last runs", o.nb.kernel_started == true, tostring(o.nb.kernel_started))
    chk(tag .. " one kernel runs", #H.kernel_pids(cl.pid) == 1, tostring(#H.kernel_pids(cl.pid)))
    chk(tag .. " no warning or error", bad_since(n0) == "", bad_since(n0))
    chk(tag .. " a cell runs on it", run_cell(o, "c1"), all_since(n0))
  end
  -- Each round is a case of its own: a round restarts a backend and starts
  -- kernels behind a 3 s delay, and a part of this spec ends between cases.
  local function one(name, fn)
    case(name, function()
      -- the case before this one put PYTHONPATH (its rounds leave the 3 s
      -- delay's) and vim.ui.select back, whether its round passed or raised
      assert(vim.env.PYTHONPATH == plain_path and vim.ui.select == plain_select,
        ("an earlier case left PYTHONPATH %s and %s vim.ui.select"):format(tostring(vim.env.PYTHONPATH),
          vim.ui.select == plain_select and "the spec's" or "another"))
      vim.fn.mkdir(site, "p")
      local f = assert(io.open(site .. "/sitecustomize.py", "w"))
      f:write("import time\ntime.sleep(3)\n")
      f:close()
      path0, select0 = vim.env.PYTHONPATH, vim.ui.select
      local ok, err = pcall(fn)
      vim.ui.select = select0
      vim.env.PYTHONPATH = path0
      reset_world()
      if not ok then error(err, 0) end
    end)
  end
  one("I3 a stop, a start and a run during a restart keep their order", function()
    round("I3 stop, start:", "i3-hand", function(o)
      J.stop_kernel(o.buf)
      H.wait(300)
      J.start_kernel(o.buf)
    end)
  end)
  -- the picker: its list comes from the new backend, and the kernel picked
  -- is the notebook's own
  one("I3b the picker during a restart", function()
    local picked
    round("I3 picker:", "i3-pick", function(o)
      vim.ui.select = function(items, _, on_choice)
        for _, k in ipairs(items) do
          if k.name == "python3" then picked = k.name; return on_choice(k) end
        end
        picked = items[1] and items[1].name
        on_choice(items[1])
      end
      J.kernel_picker(o.buf)
      -- the picker's start is made 200 ms after its stop
      H.wait(3000, function() return picked ~= nil end)
      H.wait(400)
      vim.ui.select = select0
    end)
    chk("I3 picker: a kernel was picked", picked ~= nil, tostring(picked))
  end)
  one("I3c a stop answered slowly during a restart", function()
    round("I3 stop answered slowly:", "i3-slow", function(o)
      J.stop_kernel(o.buf)
      H.wait(300)
      J.start_kernel(o.buf)
    end, { late_ms = 1500 })
  end)
  one("I3d a stop, a start and a run during a restart", function()
    round("I3 stop, start, run:", "i3-run", function(o)
      J.stop_kernel(o.buf)
      H.wait(300)
      J.start_kernel(o.buf)
      H.wait(100)
      submit(o, "c1")
    end, { run = true })
  end)
  one("I3e a stop and a run during a restart", function() stop_run("I3 stop, run:", "i3-stoprun") end)
  one("I3f a stop, a start and a stop during a restart", function() stop_start_stop("I3 stop, start, stop:", "i3-sss") end)
  one("I3g a kernel restart and a run during a restart", function() restart_run("I3 restart, run:", "i3-restartrun") end)
  one("I3h a stop answered late, no restart", function() plain_late("I3 stop answered late, no restart:", "i3-late") end)

  -- ── The restart's window, rules A, B and D (D50, D51, D52) ───────────────
  -- The same window (the restart's kernel starts, slowed by 3 s), with a real
  -- ipykernel and a slow cell in c1: print(1), sleep 8 s, print(2).
  --   A an interrupt made while the notebook's kernel calls are held takes
  --     back every run made before it that has not gone to the backend, ends
  --     their badges with no line, and is not sent; a run made after it runs
  --   B a plain start never replaces a running kernel, decided when the call
  --     goes out: a start made in the window is skipped when the restart's
  --     kernel is up by then
  --   D the restart's kernel start is bounded: a start that gets no answer
  --     blocks the notebook with its own notice and fails the held calls,
  --     the late answer's kernel is stopped, :JupynvimRecover replaces the
  --     backend that does not answer, for every notebook bound to it
  local SLOW = "import time\nprint(1, flush=True)\ntime.sleep(8)\nprint(2, flush=True)"
  local Notice = require("jupynvim.notebook.notice")
  local function kernel_count(cl) return #H.kernel_pids(cl.pid) end
  -- the round's window: the restart's kernel is starting, c1 holds the slow
  -- cell and c2 a quick one; every call that reaches the backend is traced
  local function window(tag, name)
    local o, n0, rec = crash(tag, name)
    local cl = J.client
    local wire = trace(cl, nil, { interrupt_kernel = true })
    set_source(o.nb, "c1", SLOW)
    set_source(o.nb, "c2", "print('c2 ran')")
    return o, n0, rec, cl, wire
  end
  local function queued(o, id) return (o.nb.cell_state[id] or {}).exec_state == "queued" end
  -- a cell that is neither waiting nor running, with nothing pending
  local function released(o, id)
    local st, desc = state_of(o, id)
    return st.exec_state ~= "queued" and st.exec_state ~= "busy" and (st.pending or 0) == 0, desc
  end
  -- the cell never ran: what it showed before the window is what it shows now
  local function never_ran(o, id, before, out0)
    local st = o.nb.cell_state[id] or {}
    return st.started_ns == before and out_text(H.cell(o.nb, id)) == out0
  end
  -- the end of a round: the notebook is whole again with its kernel, the calls
  -- that reached the backend are the ones named, one kernel runs, nothing was
  -- said, and a later run finishes
  -- `after` runs once the notebook is whole and before the later run
  local function ends(tag, o, n0, rec, cl, wire, want_wire, after)
    local restored = H.wait(40000, function() return done(o.nb) end)
    H.wait(2000)
    cl._send = nil
    local got = table.concat(wire, " | ")
    local pids = kernel_count(J.client)
    chk(tag .. " the notebook is restored with its kernel",
      restored and notice_of(o.nb) == J._notice_text.restored_kernel, notice_of(o.nb))
    chk(tag .. " the calls that reached the backend", got == want_wire, got .. " / want " .. want_wire)
    chk(tag .. " the kernel runs, one of it, nothing is starting",
      o.nb.kernel_started == true and o.nb.kernel_starting == nil and pids == 1,
      ("%s / %s / %d"):format(tostring(o.nb.kernel_started), tostring(o.nb.kernel_starting), pids))
    chk(tag .. " no warning or error", bad_since(n0) == "", bad_since(n0))
    if after then after() end
    chk(tag .. " a later run of a cell finishes", run_cell(o, "c3", 25000), all_since(n0))
    local st, desc = state_of(o, "c3")
    chk(tag .. " that cell is idle after it, nothing pending", st.exec_state == "idle" and (st.pending or 0) == 0, desc)
    H.stop_orphans(rec.kernels)
  end

  -- A run and an interrupt: the run is taken back, the interrupt is not sent
  local function run_interrupt(tag, name)
    local o, n0, rec, cl, wire = window(tag, name)
    local before = (o.nb.cell_state.c1 or {}).started_ns
    local out0 = out_text(H.cell(o.nb, "c1"))
    submit(o, "c1")
    H.wait(5000, function() return queued(o, "c1") end)
    H.wait(300)
    chk(tag .. " the run is queued while the kernel starts", queued(o, "c1"), select(2, state_of(o, "c1")))
    J.interrupt_kernel(o.buf)
    H.wait(500)
    local ok, desc = released(o, "c1")
    chk(tag .. " the interrupt takes the run back at once: no badge left queued while the kernel still starts",
      ok and o.nb.notice ~= nil and o.nb.notice.kind == "kernel", desc .. " / " .. notice_of(o.nb))
    ends(tag, o, n0, rec, cl, wire, "", function()
      chk(tag .. " the taken back run never ran, no line of it in the cell", never_ran(o, "c1", before, out0),
        out_text(H.cell(o.nb, "c1")))
    end)
  end
  -- A run and an interrupt in one turn: the run's update is still on its way
  -- to the backend, so its execute is not made yet
  local function run_interrupt_turn(tag, name)
    local o, n0, rec, cl, wire = window(tag, name)
    local before = (o.nb.cell_state.c1 or {}).started_ns
    local out0 = out_text(H.cell(o.nb, "c1"))
    submit(o, "c1")
    J.interrupt_kernel(o.buf)
    H.wait(700)
    local ok, desc = released(o, "c1")
    chk(tag .. " the run is not queued after the interrupt, the window is still open",
      ok and o.nb.notice ~= nil and o.nb.notice.kind == "kernel", desc .. " / " .. notice_of(o.nb))
    ends(tag, o, n0, rec, cl, wire, "", function()
      chk(tag .. " the run never ran", never_ran(o, "c1", before, out0), out_text(H.cell(o.nb, "c1")))
    end)
  end
  -- Two runs and an interrupt: both are taken back
  local function run_run_interrupt(tag, name)
    local o, n0, rec, cl, wire = window(tag, name)
    local b1, b2 = (o.nb.cell_state.c1 or {}).started_ns, (o.nb.cell_state.c2 or {}).started_ns
    local o1, o2 = out_text(H.cell(o.nb, "c1")), out_text(H.cell(o.nb, "c2"))
    submit(o, "c1")
    submit(o, "c2")
    H.wait(5000, function() return queued(o, "c1") and queued(o, "c2") end)
    H.wait(300)
    chk(tag .. " both runs are queued while the kernel starts", queued(o, "c1") and queued(o, "c2"),
      select(2, state_of(o, "c1")) .. " / " .. select(2, state_of(o, "c2")))
    J.interrupt_kernel(o.buf)
    H.wait(500)
    local ok1, d1 = released(o, "c1")
    local ok2, d2 = released(o, "c2")
    chk(tag .. " the interrupt takes both back at once", ok1 and ok2 and o.nb.notice ~= nil and o.nb.notice.kind == "kernel",
      d1 .. " / " .. d2 .. " / " .. notice_of(o.nb))
    ends(tag, o, n0, rec, cl, wire, "", function()
      chk(tag .. " neither run ran", never_ran(o, "c1", b1, o1) and never_ran(o, "c2", b2, o2),
        out_text(H.cell(o.nb, "c1")) .. " / " .. out_text(H.cell(o.nb, "c2")))
    end)
  end
  -- A run, an interrupt and a run: only the last runs
  local function run_interrupt_run(tag, name)
    local o, n0, rec, cl, wire = window(tag, name)
    local b1, b2 = (o.nb.cell_state.c1 or {}).started_ns, (o.nb.cell_state.c2 or {}).started_ns
    local o1 = out_text(H.cell(o.nb, "c1"))
    submit(o, "c1")
    H.wait(5000, function() return queued(o, "c1") end)
    H.wait(300)
    J.interrupt_kernel(o.buf)
    H.wait(300)
    submit(o, "c2")
    H.wait(5000, function() return queued(o, "c2") end)
    chk(tag .. " the first run is released and the second is queued",
      released(o, "c1") and queued(o, "c2"), select(2, state_of(o, "c1")) .. " / " .. select(2, state_of(o, "c2")))
    H.wait(30000, function()
      local st = o.nb.cell_state.c2 or {}
      return st.exec_state == "idle" and st.started_ns ~= nil and st.started_ns ~= b2
    end)
    local st2, d2 = state_of(o, "c2")
    chk(tag .. " the run made after the interrupt ran and left its cell idle, nothing pending",
      st2.exec_state == "idle" and (st2.pending or 0) == 0 and st2.started_ns ~= nil and st2.started_ns ~= b2, d2)
    chk(tag .. " the run made after the interrupt printed", out_text(H.cell(o.nb, "c2")):find("c2 ran", 1, true) ~= nil,
      out_text(H.cell(o.nb, "c2")))
    ends(tag, o, n0, rec, cl, wire, "execute | answer execute", function()
      chk(tag .. " the run made before the interrupt never ran", never_ran(o, "c1", b1, o1), out_text(H.cell(o.nb, "c1")))
    end)
  end
  -- An interrupt and a run: the run runs (the interrupt has nothing to take back)
  local function interrupt_run(tag, name)
    local o, n0, rec, cl, wire = window(tag, name)
    local b2 = (o.nb.cell_state.c2 or {}).started_ns
    J.interrupt_kernel(o.buf)
    H.wait(300)
    submit(o, "c2")
    H.wait(30000, function()
      local st = o.nb.cell_state.c2 or {}
      return st.exec_state == "idle" and st.started_ns ~= nil and st.started_ns ~= b2
    end)
    local st2, d2 = state_of(o, "c2")
    chk(tag .. " the run made after the interrupt ran and left its cell idle, nothing pending",
      st2.exec_state == "idle" and (st2.pending or 0) == 0 and st2.started_ns ~= nil and st2.started_ns ~= b2, d2)
    chk(tag .. " the run printed", out_text(H.cell(o.nb, "c2")):find("c2 ran", 1, true) ~= nil, out_text(H.cell(o.nb, "c2")))
    -- the interrupt is not asserted off the wire here: it passes with it sent too, which is the
    -- state of the code before the take-back (the run's own execute is what this round asserts)
    H.wait(1500)
    cl._send = nil
    local sent_n, answered_n = 0, 0
    for _, w in ipairs(wire) do
      if w == "execute" then sent_n = sent_n + 1 elseif w == "answer execute" then answered_n = answered_n + 1 end
    end
    chk(tag .. " the run's execute was written once and answered once", sent_n == 1 and answered_n == 1,
      table.concat(wire, " | "))
    local restored = H.wait(40000, function() return done(o.nb) end)
    chk(tag .. " the notebook is restored with its kernel",
      restored and notice_of(o.nb) == J._notice_text.restored_kernel, notice_of(o.nb))
    chk(tag .. " the kernel runs, one of it", o.nb.kernel_started == true and kernel_count(J.client) == 1,
      tostring(o.nb.kernel_started) .. " / " .. kernel_count(J.client))
    chk(tag .. " no warning or error", bad_since(n0) == "", bad_since(n0))
    chk(tag .. " a later run of a cell finishes", run_cell(o, "c3", 25000), all_since(n0))
    local st, desc = state_of(o, "c3")
    chk(tag .. " that cell is idle after it, nothing pending", st.exec_state == "idle" and (st.pending or 0) == 0, desc)
    H.stop_orphans(rec.kernels)
  end
  -- Run all, Run above or Run below and an interrupt: every cell of the chain is
  -- released, none runs. `how` is the entry point, which picks the cells; the
  -- cursor stands on `at` for the two that read it.
  local function run_chain_interrupt(tag, name, how, at, ids)
    local o, n0, rec, cl, wire = window(tag, name)
    local before, out0 = {}, {}
    for _, id in ipairs(ids) do
      before[id] = (o.nb.cell_state[id] or {}).started_ns
      out0[id] = out_text(H.cell(o.nb, id))
    end
    vim.api.nvim_set_current_win(o.win)
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, at)].start + 1, 0 })
    J[how](o.buf)
    H.wait(5000, function()
      for _, id in ipairs(ids) do if not queued(o, id) then return false end end
      return true
    end)
    H.wait(300)
    local all_queued = true
    for _, id in ipairs(ids) do all_queued = all_queued and queued(o, id) end
    chk(tag .. " every code cell of the chain is queued while the kernel starts", all_queued,
      select(2, state_of(o, ids[1])) .. " / " .. select(2, state_of(o, ids[#ids])))
    J.interrupt_kernel(o.buf)
    H.wait(500)
    local freed, why = true, {}
    for _, id in ipairs(ids) do
      local ok, desc = released(o, id)
      freed = freed and ok
      why[#why + 1] = id .. ": " .. desc
    end
    chk(tag .. " the interrupt releases every cell of the chain at once", freed and o.nb.notice ~= nil
      and o.nb.notice.kind == "kernel", table.concat(why, "; "))
    ends(tag, o, n0, rec, cl, wire, "", function()
      local none = true
      for _, id in ipairs(ids) do none = none and never_ran(o, id, before[id], out0[id]) end
      chk(tag .. " no cell of the chain ran", none, out_text(H.cell(o.nb, ids[1])) .. " / " .. out_text(H.cell(o.nb, ids[#ids])))
    end)
  end
  -- Run all and an interrupt in one turn: the first cell's update is still on its
  -- way to the backend, so no execute of the chain is made yet
  local function run_all_interrupt_turn(tag, name)
    local o, n0, rec, cl, wire = window(tag, name)
    local ids = { "c1", "c2", "c3", "probe", "slow" }
    local before, out0 = {}, {}
    for _, id in ipairs(ids) do
      before[id] = (o.nb.cell_state[id] or {}).started_ns
      out0[id] = out_text(H.cell(o.nb, id))
    end
    vim.api.nvim_set_current_win(o.win)
    J.run_all(o.buf)
    J.interrupt_kernel(o.buf)
    H.wait(700)
    local freed, why = true, {}
    for _, id in ipairs(ids) do
      local ok, desc = released(o, id)
      freed = freed and ok
      why[#why + 1] = id .. ": " .. desc
    end
    chk(tag .. " no cell of the chain is queued after the interrupt, the window is still open",
      freed and o.nb.notice ~= nil and o.nb.notice.kind == "kernel", table.concat(why, "; ") .. " / " .. notice_of(o.nb))
    ends(tag, o, n0, rec, cl, wire, "", function()
      local none = true
      for _, id in ipairs(ids) do none = none and never_ran(o, id, before[id], out0[id]) end
      chk(tag .. " no cell of the chain ran", none, out_text(H.cell(o.nb, "c1")) .. " / " .. out_text(H.cell(o.nb, "slow")))
    end)
  end
  -- A start alone: the restart's kernel stays, one kernel start since the crash
  local function start_alone(tag, name)
    local o, n0, rec, cl, wire = window(tag, name)
    H.wait(15000, function() return kernel_count(cl) == 1 end)
    local first = H.kernel_pids(cl.pid)[1]
    J.start_kernel(o.buf)
    local restored = H.wait(40000, function() return done(o.nb) end)
    H.wait(3000)
    local left = H.kernel_pids(cl.pid)
    chk(tag .. " the restart's kernel stays: the same process, alone, not replaced",
      first ~= nil and #left == 1 and first.pid == left[1].pid and first.lstart == left[1].lstart,
      vim.inspect(first) .. " / " .. vim.inspect(left))
    chk(tag .. " the start made in the window says nothing: no kernel started line",
      all_since(n0):find("kernel '[^']+' started") == nil, all_since(n0))
    ends(tag, o, n0, rec, cl, wire, "")
    chk(tag .. " the restore finished", restored, notice_of(o.nb))
  end
  -- A run and a start: the run finishes on the restart's kernel, which stays
  local function run_start(tag, name)
    local o, n0, rec, cl, wire = window(tag, name)
    set_source(o.nb, "c2", "import os\nprint('pid', os.getpid())")
    local b2 = (o.nb.cell_state.c2 or {}).started_ns
    H.wait(15000, function() return kernel_count(cl) == 1 end)
    local first = H.kernel_pids(cl.pid)[1]
    submit(o, "c2")
    H.wait(5000, function() return queued(o, "c2") end)
    H.wait(300)
    J.start_kernel(o.buf)
    H.wait(30000, function()
      local st = o.nb.cell_state.c2 or {}
      return st.exec_state == "idle" and st.started_ns ~= nil and st.started_ns ~= b2
    end)
    local st2, d2 = state_of(o, "c2")
    chk(tag .. " the run made in the window finished and left its cell idle, nothing pending",
      st2.exec_state == "idle" and (st2.pending or 0) == 0 and st2.started_ns ~= nil and st2.started_ns ~= b2, d2)
    local printed = out_text(H.cell(o.nb, "c2")):match("pid (%d+)")
    local restored = H.wait(40000, function() return done(o.nb) end)
    H.wait(3000)
    local left = H.kernel_pids(cl.pid)
    chk(tag .. " the run ran on the restart's kernel, which is the one left running, alone",
      first ~= nil and #left == 1 and printed == tostring(first.pid) and first.pid == left[1].pid,
      tostring(printed) .. " / " .. vim.inspect(first) .. " / " .. vim.inspect(left))
    ends(tag, o, n0, rec, cl, wire, "execute | answer execute")
    chk(tag .. " the restore finished", restored, notice_of(o.nb))
  end
  one("I3i a run and an interrupt during a restart", function() run_interrupt("I3 run, interrupt:", "i3-ri") end)
  one("I3j a run and an interrupt in one turn during a restart", function()
    run_interrupt_turn("I3 run, interrupt in one turn:", "i3-rit")
  end)
  one("I3k two runs and an interrupt during a restart", function() run_run_interrupt("I3 run, run, interrupt:", "i3-rri") end)
  one("I3l a run, an interrupt and a run during a restart", function()
    run_interrupt_run("I3 run, interrupt, run:", "i3-rir")
  end)
  one("I3m an interrupt and a run during a restart", function() interrupt_run("I3 interrupt, run:", "i3-ir") end)
  one("I3n Run all and an interrupt during a restart", function()
    run_chain_interrupt("I3 Run all, interrupt:", "i3-rai", "run_all", "c1", { "c1", "c2", "c3", "probe", "slow" })
  end)
  one("I3o Run above and an interrupt during a restart", function()
    run_chain_interrupt("I3 Run above, interrupt:", "i3-rabi", "run_above", "probe", { "c1", "c2", "c3" })
  end)
  one("I3p Run below and an interrupt during a restart", function()
    run_chain_interrupt("I3 Run below, interrupt:", "i3-rbei", "run_below", "c3", { "c3", "probe", "slow" })
  end)
  one("I3q a start alone during a restart", function() start_alone("I3 start alone:", "i3-start") end)
  one("I3r a run and a start during a restart", function() run_start("I3 run, start:", "i3-runstart") end)
  one("I3s Run all and an interrupt in one turn during a restart", function()
    run_all_interrupt_turn("I3 Run all, interrupt in one turn:", "i3-raiit")
  end)

  -- Rule D: the respawned backend stops answering right after the restart's
  -- kernel start was written to it. Recover._kernel_wait_ms is 3 s here (the
  -- bound is 330 s, KW). A run made in the window waits for the kernel (its
  -- badge is queued); at the bound the notebook is blocked: the badge is
  -- released, the held run fails with the line that says the backend does not
  -- answer (once, fitted), the winbar says the kernel start got no answer.
  -- When the backend goes on, its late kernel is stopped and nothing is
  -- written for the run. :JupynvimRecover stops that backend (no exit warning)
  -- and restores the notebook, and every notebook that was restored on it,
  -- on a new one.
  local function stall_round(tag, name, two)
    reset_world()
    local o = open_nb(name)
    chk(tag .. " the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    local b
    if two then
      vim.cmd("vsplit | enew")
      b = open_nb(name .. "-b")
      chk(tag .. " the second notebook's kernel starts", wait_kernel(b.nb), tostring(b.nb.kernel_error))
      J.stop_kernel(b.buf)
      -- answered: a stop still in flight at the crash would say the kernel is stopped, at WARN
      chk(tag .. " the second notebook's kernel is stopped",
        H.wait(20000, function() return kernel_count(J.client) == 1 and next(J.client.pending) == nil end),
        tostring(kernel_count(J.client)))
      vim.api.nvim_set_current_win(o.win)
    end
    assert(vim.fn.filereadable(site .. "/sitecustomize.py") == 1, "the 3 s start delay is missing: " .. site)
    vim.env.PYTHONPATH = site
    J._kernel_wait_ms = 3000
    local first = J.client   -- the backend the crash takes
    local armed = counter.n + 1
    local sent = false
    local stalled   -- the backend that comes up after it, and stops answering
    counter.intercept = function(client, n)
      if n ~= armed then return end
      local real = client.call_now
      client.call_now = function(self, method, params, cb)
        if method == "start_kernel" then sent = true end
        return real(self, method, params, cb)
      end
    end
    local n0, l0 = #notes, size_of(LUALOG)
    local rec = strike("sigkill")
    kernels_of(rec)
    local function finally()
      counter.intercept = nil
      J._kernel_wait_ms = nil
      if stalled and stalled.pid and not stalled.dead then pcall(vim.uv.kill, stalled.pid, "sigcont") end
      if J.client and J.client.pid then pcall(vim.uv.kill, J.client.pid, "sigcont") end
    end
    local ok, err = pcall(function()
      local window = H.wait(15000, function() return o.nb.notice ~= nil and o.nb.notice.kind == "kernel" end, 10)
      chk(tag .. " the restart's kernel is starting", window and sent and o.nb.had_kernel == true,
        notice_of(o.nb) .. " / " .. tostring(sent))
      local cl = J.client
      stalled = cl
      chk(tag .. " the backend that comes up after the crash is a new one", cl ~= first and cl ~= nil)
      local wire = trace(cl, nil, { interrupt_kernel = true })
      if two then
        chk(tag .. " the second notebook is restored on the same backend, with no kernel",
          H.wait(15000, function() return done(b.nb) end) and b.nb.client == cl, notice_of(b.nb))
        set_source(b.nb, "c2", "print('b edited')")
      end
      set_source(o.nb, "c1", SLOW)
      local before = (o.nb.cell_state.c1 or {}).started_ns
      submit(o, "c1")
      chk(tag .. " the run is queued", H.wait(8000, function() return queued(o, "c1") end), select(2, state_of(o, "c1")))
      -- the backend stops answering: the kernel start written to it is never answered
      H.sigstop(cl.pid)
      local whole = J._notice_text.kernel_timeout and J._notice_text.kernel_timeout:format(3)
        or "(there is no kernel_timeout text)"
      local blocked = H.wait(20000, function() return o.nb.notice ~= nil and o.nb.notice.kind == "blocked" end, 10)
      chk(tag .. " after the bound the notice says the kernel start got no answer",
        blocked and notice_of(o.nb) == whole, notice_of(o.nb))
      H.wait(500)
      -- the whole line in a window of the full width; two notebooks side by
      -- side give each half of it, and the form that fits keeps the way back
      local bar = winbar(o.win)
      chk(tag .. " the winbar shows it", (two and bar:find(":JupynvimRecover", 1, true) ~= nil)
        or (not two and bar == Notice.winbar(whole)), bar)
      local freed, desc = released(o, "c1")
      chk(tag .. " the badge is released", freed, desc)
      local stalled_line = J._notice_text.blocked_call_stalled or "(there is no blocked_call_stalled text)"
      chk(tag .. " the held run failed with the line that says the backend does not answer, said once, fitted",
        bad_since(n0) == stalled_line, bad_since(n0))
      chk(tag .. " the line is whole in the Lua log", count_lines(text_from(LUALOG, l0), stalled_line) >= 1, text_from(LUALOG, l0):sub(-300))
      local late = kernel_count(cl)
      -- the backend goes on: its late kernel is stopped, nothing is written for the run
      vim.uv.kill(cl.pid, "sigcont")
      local seen, gone = late >= 1, false
      H.wait(40000, function()
        local n = kernel_count(cl)
        if n >= 1 then seen = true end
        gone = seen and n == 0
        return gone
      end)
      chk(tag .. " the late kernel is stopped: no kernel under that backend", gone, tostring(kernel_count(cl)))
      H.wait(1000)
      local wrote = table.concat(wire, " | ")
      chk(tag .. " no execute was written for the run", not wrote:find("execute", 1, true), wrote)
      chk(tag .. " the winbar and the notice did not change", notice_of(o.nb) == whole and winbar(o.win) == bar,
        notice_of(o.nb))
      chk(tag .. " nothing more was said", bad_since(n0) == stalled_line, bad_since(n0))
      chk(tag .. " the run never ran", never_ran(o, "c1", before, out_text(H.cell(o.nb, "c1"))), out_text(H.cell(o.nb, "c1")))
      -- :JupynvimRecover
      local n1 = #notes
      local armed2 = counter.n + 1
      local restores = 0
      counter.intercept = function(client, n)
        if n ~= armed2 then return end
        local send0 = client._send
        client._send = function(self, method, params, cb)
          if method == "restore_session" then restores = restores + 1 end
          return send0(self, method, params, cb)
        end
      end
      -- the new backend's kernel takes 3 s to start here, which is longer than the
      -- short bound the round gave the first: the bound is the real one again
      J._kernel_wait_ms = nil
      J.recover()
      local back = H.wait(60000, function() return done(o.nb) end)
      chk(tag .. " :JupynvimRecover restores the notebook, its kernel restarted",
        back and notice_of(o.nb) == J._notice_text.restored_kernel, notice_of(o.nb))
      chk(tag .. " the stalled backend was stopped, by the editor, and is gone",
        cl.stopping == true and H.wait(10000, function() return cl.dead == true end), tostring(cl.stopping))
      chk(tag .. " the new backend is not the stalled one", J.client ~= cl and J.client ~= nil and not J.client.dead)
      H.wait(1500)
      chk(tag .. " the stop of the stalled backend gives no exit warning or error", bad_since(n1) == "", bad_since(n1))
      chk(tag .. " the kernel runs under the new backend, one of it", o.nb.kernel_started == true
        and kernel_count(J.client) == (two and 1 or 1), tostring(kernel_count(J.client)))
      chk(tag .. " " .. (two and "two restore_session calls were sent" or "one restore_session was sent"),
        restores == (two and 2 or 1), tostring(restores))
      chk(tag .. " a run finishes", run_cell(o, "c3", 25000), all_since(n1))
      if two then
        chk(tag .. " the second notebook is restored on the new backend too, with the notice of a restart that asked for no kernel",
          b.nb.client == J.client and J.client ~= cl and b.nb.detached == nil and notice_of(b.nb) == J._notice_text.restored_stop,
          notice_of(b.nb))
        J.start_kernel(b.buf)
        chk(tag .. " the second notebook starts a kernel", wait_kernel(b.nb), tostring(b.nb.kernel_error))
        chk(tag .. " its edit made while the backend did not answer ran", run_cell(b, "c2", 25000) and
          out_text(H.cell(b.nb, "c2")):find("b edited", 1, true) ~= nil, out_text(H.cell(b.nb, "c2")))
      end
    end)
    finally()
    chk(tag .. " the round ran", ok, tostring(err))
    H.stop_orphans(rec.kernels)
    if not ok then error(err, 0) end
  end
  one("stall the restart's kernel start gets no answer", function() stall_round("stall:", "stall-one", false) end)
  one("stall-two a second notebook on the backend that does not answer", function()
    stall_round("stall-two:", "stall-two", true)
  end)
  -- the bound is longer than the backend's own start timeout
  one("KW the wait for the restart's kernel is longer than the backend's start timeout", function()
    local src = H.read("core/src/kernel/mod.rs")
    local secs = src and tonumber(src:match("const START_TIMEOUT: Duration = Duration::from_secs%((%d+)%)"))
    chk("KW START_TIMEOUT is read from the backend's source", secs ~= nil and secs > 0, tostring(secs))
    chk("KW the wait is the start timeout and 30 s at least",
      secs ~= nil and type(J.KERNEL_WAIT_MS) == "number" and J.KERNEL_WAIT_MS >= secs * 1000 + 30000,
      tostring(J.KERNEL_WAIT_MS) .. " / " .. tostring(secs))
  end)
end
i3_cases()

-- ── J: :w in the same turn as the kill ──────────────────────────────────────
case("J write right after the kill", function()
  reset_world()
  local o = open_nb("j1")
  chk("J the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  set_source(o.nb, "c2", "y = 2  # saved after the kill")
  local n0 = #notes
  local before = H.read(o.path)
  local rec = { pid = J.client.pid, kernels = H.kernel_pids(J.client.pid) }
  kernels_of(rec)
  vim.api.nvim_set_current_win(o.win)
  vim.uv.kill(rec.pid, "sigkill")
  local wok, werr = pcall(vim.cmd, "write")
  local werrs = {}
  for i = n0 + 1, #notes do
    if notes[i].level == ERROR then werrs[#werrs + 1] = notes[i].msg end
  end
  chk("J :w returns without an error", wok and #werrs == 0,
    tostring(werr) .. " | " .. table.concat(werrs, " | "))
  -- The file is the editor's model as the writer serializes it, in the
  -- form of the file it replaced
  local after = H.read(o.path)
  local eok, expect = pcall(function()
    local Ipynb = require("jupynvim.notebook.ipynb")
    return Ipynb.encode(o.nb:to_model(), Ipynb.read_tree(before))
  end)
  chk("J the file is the editor's model as the writer serializes it, byte for byte",
    eok and after == expect, eok and first_diff(after, expect) or tostring(expect))
  local doc = decode_file(o.path)
  chk("J the file has the latest edit", doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # saved after the kill",
    tostring(doc and src_of(file_cell(doc, "c2"))))
  chk("J the buffer is not modified", not vim.bo[o.buf].modified)
  local errors = {}
  for i = n0 + 1, #notes do
    if notes[i].level == ERROR then errors[#errors + 1] = notes[i].msg end
  end
  chk("J no error", #errors == 0, table.concat(errors, " | "))
  H.wait(20000, function() return done(o.nb) end)
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── J2: :w while the notebook is detached ──────────────────────────────────
case("J2 write while detached", function()
  reset_world()
  local o = open_nb("j2")
  chk("J2 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  set_source(o.nb, "c2", "y = 2  # saved while detached")
  local n0 = #notes
  local rec = strike("sigkill")
  kernels_of(rec)
  -- the loop turn that sees the exit detaches the notebook; its restore answers later
  H.wait(5000, function() return o.nb.detached ~= nil or done(o.nb) end)
  local was_detached = o.nb.detached ~= nil
  chk("J2 the notebook is detached when :w starts", was_detached)
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  local doc = decode_file(o.path)
  chk("J2 the file has the edit", doc ~= nil and src_of(file_cell(doc, "c2")) == "y = 2  # saved while detached",
    tostring(doc and src_of(file_cell(doc, "c2"))) .. " / " .. all_since(n0))
  chk("J2 the buffer is not modified", not vim.bo[o.buf].modified)
  chk("J2 the notebook is attached again", o.nb.detached == nil)
  chk("J2 no error", bad_since(n0) == "", bad_since(n0))
  H.wait(20000, function() return done(o.nb) end)
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── J3: :w on a backend that does not answer ───────────────────────────────
-- The backend is alive and answers nothing for longer than a save waits (here
-- it is stopped with SIGSTOP; a thrashing machine does the same). That is not a
-- lost session, but :w never refuses: the file is written from the editor's
-- copy, within the time a save waits and the writer takes (P24), with no error,
-- and the backend that answers again takes the next :w.
case("J3 :w on a backend that does not answer", function()
  reset_world()
  local o = open_nb("j3")
  chk("J3 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local cl = J.client
  local pid = cl.pid
  local rec = { pid = pid, kernels = H.kernel_pids(pid) }
  kernels_of(rec)
  vim.api.nvim_set_current_win(o.win)
  set_source(o.nb, "c2", "stalled = 1")
  local n0 = #notes
  local wok, werr, ms
  -- SIGCONT goes out whatever happens in between
  local pok, perr = pcall(function()
    -- (stopped whole before the write: on Linux the thread a request wakes runs on until the kill's thread stops it)
    if not H.sigstop(pid) then error("the backend was not stopped within 5 s") end
    local t0 = vim.uv.hrtime()
    wok, werr = pcall(vim.cmd, "write")
    ms = ms_since(t0)
  end)
  vim.uv.kill(pid, "sigcont")
  chk("J3 the stall ran", pok, tostring(perr))
  chk("J3 :w raises nothing", wok == true, tostring(werr))
  chk("J3 :w returns within 6000 ms (P24)", ms ~= nil and ms <= 6000, tostring(ms))
  H.wait(500)
  chk("J3 no ERROR", errors_since(n0) == "", errors_since(n0))
  chk("J3 the buffer is not modified", not vim.bo[o.buf].modified)
  local doc = decode_file(o.path)
  chk("J3 the file has the edit", doc ~= nil and src_of(file_cell(doc, "c2")) == "stalled = 1",
    tostring(doc and src_of(file_cell(doc, "c2"))) .. " / " .. all_since(n0))
  chk("J3 the notebook is not detached", o.nb.detached == nil)
  -- the backend answers again: the next edit and :w go through it
  H.wait(1000, function() return alive(pid) end)
  local n1 = #notes
  local saves = RPC.stats.out.save or 0
  set_source(o.nb, "c2", "again = 2")
  local w2ok, w2err = pcall(vim.cmd, "write")
  chk("J3 the next :w raises nothing", w2ok, tostring(w2err))
  chk("J3 the next :w goes through the backend", (RPC.stats.out.save or 0) == saves + 1,
    ("save %d -> %d"):format(saves, RPC.stats.out.save or 0))
  local doc2 = decode_file(o.path)
  chk("J3 the file has the next edit", doc2 ~= nil and src_of(file_cell(doc2, "c2")) == "again = 2",
    tostring(doc2 and src_of(file_cell(doc2, "c2"))))
  chk("J3 the next :w says nothing", bad_since(n1) == "", bad_since(n1))
  chk("J3 the buffer is not modified again", not vim.bo[o.buf].modified)
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── L: a crash while the kernel is starting ─────────────────────────────────
case("L crash while the kernel starts", function()
  reset_world()
  local path = dir .. "/l1.ipynb"
  H.fixture(path)
  local buf = J.open(path)
  local nb = NB.get(buf)
  local win = vim.api.nvim_get_current_win()
  local starting = H.wait(5000, function() return nb.kernel_starting == true end)
  chk("L the open's own kernel start is in flight", starting)
  local n0 = #notes
  local rec = strike("sigkill")
  kernels_of(rec)
  local ok = H.wait(30000, function() return done(nb) end)
  local t_l = ms_since(rec.t0)
  chk("L the notebook is restored with its kernel", ok, notice_of(nb))
  chk("L restored with its kernel within 15000 ms", ok and t_l <= 15000, ("%.0f ms"):format(t_l))
  chk("L the notice has the kernel",
    J._notice_text ~= nil and notice_of(nb) == J._notice_text.restored_kernel, notice_of(nb))
  chk("L the kernel is started", nb.kernel_started == true and nb.kernel_error == nil,
    tostring(nb.kernel_started) .. " / " .. tostring(nb.kernel_error))
  chk("L no warning or error (the start the crash cut short is not reported)", bad_since(n0) == "", bad_since(n0))
  local o = { buf = buf, nb = nb, win = win }
  chk("L probe runs", run_cell(o, "probe"))
  chk("L probe prints False", out_text(nb:get_cell("probe")) == "False\n", out_text(nb:get_cell("probe")))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── N: the notice line itself ───────────────────────────────────────────────
case("N notice winbar", function()
  reset_world()
  local Notice = require("jupynvim.notebook.notice")
  local o = open_nb("n1")
  local function group_exists()
    local ok, list = pcall(vim.api.nvim_get_autocmds, { group = "jupynvim_notice" })
    return ok and #list > 0
  end
  vim.api.nvim_set_option_value("winbar", "PREV", { win = o.win, scope = "local" })
  Notice.set(o.nb, "restored", "100% done")
  chk("N the winbar is the notice, a percent sign doubled",
    winbar(o.win) == "%#JupynvimRestartNotice#  100%% done%<%*", winbar(o.win))
  chk("N Notice.winbar builds the same string", Notice.winbar("100% done") == winbar(o.win))
  chk("N the autocmd group exists while a notice does", group_exists())
  Notice.clear(o.nb, "kernel")
  chk("N clearing another kind leaves the notice", o.nb.notice ~= nil and winbar(o.win) ~= "PREV")
  -- another buffer in the window: the notice leaves, the old winbar comes back
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("enew")
  chk("N another buffer in the window gets its old winbar back", winbar(o.win) == "PREV", winbar(o.win))
  vim.cmd("buffer " .. o.buf)
  chk("N the notebook shown again has the notice again",
    winbar(vim.api.nvim_get_current_win()) == "%#JupynvimRestartNotice#  100%% done%<%*",
    winbar(vim.api.nvim_get_current_win()))
  Notice.clear(o.nb)
  chk("N clearing puts the previous winbar back", winbar(vim.api.nvim_get_current_win()) == "PREV",
    winbar(vim.api.nvim_get_current_win()))
  chk("N the autocmd group stays after the last notice (a notice can end while its notebook is hidden)",
    group_exists())
  -- a notice cleared while the notebook is hidden does not come back with it
  Notice.set(o.nb, "restored", "again")
  vim.cmd("enew")
  Notice.clear(o.nb)
  vim.cmd("buffer " .. o.buf)
  chk("N a notice cleared while the notebook was hidden does not come back",
    winbar(vim.api.nvim_get_current_win()) == "PREV", winbar(vim.api.nvim_get_current_win()))

  -- a window made while the notice shows (a :split, a :tab split) starts from
  -- a copy of the notice, so the winbar it had is the one of the window it
  -- came from, not the empty one
  reset_world()
  local s = open_nb("n2")
  local MINE = "%#Title#mine"
  vim.api.nvim_set_option_value("winbar", MINE, { win = s.win, scope = "local" })
  Notice.set(s.nb, "restored", "split notice")
  local bar = Notice.winbar("split notice")
  vim.api.nvim_set_current_win(s.win)
  vim.cmd("split")
  local w_split = vim.api.nvim_get_current_win()
  vim.cmd("tab split")
  local w_tab = vim.api.nvim_get_current_win()
  local wins = vim.fn.win_findbuf(s.buf)
  local all_notice = #wins == 3
  for _, w in ipairs(wins) do all_notice = all_notice and winbar(w) == bar end
  chk("N the three windows show the notice", all_notice, vim.inspect(vim.tbl_map(winbar, wins)))
  Notice.clear(s.nb)
  chk("N a split made during the notice gets the window's own winbar back",
    winbar(s.win) == MINE and winbar(w_split) == MINE and winbar(w_tab) == MINE,
    vim.inspect({ orig = winbar(s.win), split = winbar(w_split), tab = winbar(w_tab) }))

  -- the group takes the palette's warn token, and only while it is the default
  -- link: no palette leaves it, and a group the user set stays theirs
  local function hl_of() return vim.api.nvim_get_hl(0, { name = Notice.HL }) end
  -- the first notice asked for the palette, and its answer links the group
  chk("N the first notice's ask links the group to the palette's warn token", H.wait(5000, function()
    return hl_of().link == "JupynvimPal_warn"
  end), vim.inspect(hl_of()))
  -- (a `hi clear` gives a group its default link back, and no turn of the loop
  -- passes between a call below and its check, so a palette that answers
  -- meanwhile cannot change what the check reads)
  vim.cmd("hi clear")
  chk("N a hi clear alone gives the group WarningMsg back (its default stays WarningMsg)",
    hl_of().link == "WarningMsg", vim.inspect(hl_of()))
  Notice.setup_highlights()
  chk("N a group set to its default links to WarningMsg", hl_of().link == "WarningMsg", vim.inspect(hl_of()))
  chk("N no palette (nil tokens) leaves the link", pcall(Notice._link_token, nil) and hl_of().link == "WarningMsg",
    vim.inspect(hl_of()))
  vim.api.nvim_set_hl(0, Notice.HL, { fg = "#123456" })
  pcall(Notice._link_token, {})
  chk("N a group the user set stays theirs", hl_of().link == nil and hl_of().fg == 0x123456, vim.inspect(hl_of()))
  -- a link the user set is theirs too, even to WarningMsg (only the plugin's
  -- own link is a default one)
  vim.api.nvim_set_hl(0, Notice.HL, { link = "WarningMsg" })
  pcall(Notice._link_token, {})
  chk("N a link to WarningMsg the user set stays theirs", hl_of().link == "WarningMsg" and not hl_of().default,
    vim.inspect(hl_of()))
  -- with 'termguicolors' off the token, a gui color, would paint nothing: the
  -- group is on WarningMsg (its cterm color shows) until it is on again
  vim.cmd("hi clear")
  Notice.setup_highlights()
  pcall(Notice._link_token, {})
  local on_tgc = hl_of()
  vim.o.termguicolors = false
  pcall(Notice._link_token, {})
  local off_tgc = hl_of()
  vim.o.termguicolors = true
  pcall(Notice._link_token, {})
  chk("N with termguicolors on the group links to the token", on_tgc.link == "JupynvimPal_warn", vim.inspect(on_tgc))
  chk("N with termguicolors off the group links to WarningMsg, its default link again",
    off_tgc.link == "WarningMsg" and off_tgc.default == true, vim.inspect(off_tgc))
  chk("N termguicolors on again gives the token back", hl_of().link == "JupynvimPal_warn", vim.inspect(hl_of()))
  -- a colorscheme's `hi clear` gives the group its default link back; the next
  -- setup_highlights (the plugin's ColorScheme handler) takes the token again
  vim.cmd("hi clear")
  Notice.setup_highlights()
  chk("N a colorscheme's hi clear and setup_highlights bring the token back", H.wait(3000, function()
    return hl_of().link == "JupynvimPal_warn"
  end), vim.inspect(hl_of()))
  -- leave the world as a colorscheme leaves it: the plugin's own groups again
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  -- without the library there is no palette: the group stays on WarningMsg
  -- (a Neovim of its own, with the library turned off)
  local res = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-c", "luafile tests/lib/restart/notice_nolib_child.lua",
    "-c", "qa!" }, { env = { JUPYNVIM_NATIVE = "off" }, text = true }):wait(30000)
  local out = (res.stdout or "") .. (res.stderr or "")
  chk("N without the library the group stays on WarningMsg", out:find("NOTICE_NOLIB link=WarningMsg", 1, true) ~= nil,
    ("code %s: %s"):format(tostring(res.code), out:sub(-300)))
  reset_world()
end)

-- ── O: an explicit kernelspec is asked for again ────────────────────────────
case("O explicit kernelspec", function()
  reset_world()
  stop_backends()   -- the next backend must start with the changed environment
  -- a second kernelspec, a copy of the run's python3 one, in this spec's own
  -- directory (nothing is added to the run's shared Jupyter path)
  local old_jp = vim.env.JUPYTER_PATH
  local spec = vim.json.decode(table.concat(vim.fn.readfile(old_jp .. "/kernels/python3/kernel.json"), "\n"))
  spec.display_name = "Python alt"
  vim.fn.mkdir(dir .. "/jp/kernels/pyalt", "p")
  vim.fn.writefile({ vim.json.encode(spec) }, dir .. "/jp/kernels/pyalt/kernel.json")
  vim.env.JUPYTER_PATH = dir .. "/jp:" .. old_jp
  local rec
  local ok, err = pcall(function()
    local o = open_nb("o1")
    chk("O the first kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    local first_name
    local answered = false
    local cl = J.client
    local real = cl.call
    cl.call = function(self, method, params, cb)
      if method == "start_kernel" then
        local inner = cb
        cb = function(e, res)
          first_name = res and res.kernel_name
          inner(e, res)
          answered = true
        end
      end
      return real(self, method, params, cb)
    end
    J.start_kernel(o.buf, "pyalt")
    H.wait(30000, function() return answered end)
    cl.call = nil
    chk("O the explicit kernel started", first_name == "pyalt", tostring(first_name))
    chk("O the request is remembered", o.nb._kernel_req ~= nil and o.nb._kernel_req.name == "pyalt",
      vim.inspect(o.nb._kernel_req))

    local asked, got
    local n0 = #notes
    counter.intercept = function(client)
      wrap_start_kernel(client, function(params, inner)
        asked = params.kernel_name or "(auto)"
        return function(e, res)
          got = res and res.kernel_name or ("error: " .. tostring(e))
          inner(e, res)
        end
      end)
    end
    rec = strike("sigkill")
    kernels_of(rec)
    local restored = H.wait(20000, function() return done(o.nb) end)
    counter.intercept = nil
    chk("O restored", restored, notice_of(o.nb))
    chk("O the recovery asked for pyalt", asked == "pyalt", tostring(asked))
    chk("O the restarted kernel is pyalt", got == "pyalt", tostring(got))
    chk("O no warning or error", bad_since(n0) == "", bad_since(n0))
  end)
  counter.intercept = nil
  if not ok then chk("O completed", false, tostring(err)) end
  if rec then H.stop_orphans(rec.kernels) end
  vim.env.JUPYTER_PATH = old_jp
  reset_world()
  stop_backends()
end)

-- ── Q: a call during the respawn reaches the new backend ────────────────────
case("Q a call during the respawn reaches the new backend", function()
  reset_world()
  local o = open_nb("q1")
  chk("Q the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local spawns = counter.n
  local n0 = #notes
  local seen
  local old_sid = o.nb.session_id
  local late
  -- the scheduled function runs inside the respawn's wait for the backend's
  -- first answer (Image.attach), the window the early registration closes
  counter.intercept = function(client)
    vim.schedule(function()
      local c = J._ensure_client()
      seen = { same = (c == client), during = (J._respawning["local"] == true), n = counter.n }
      -- a timer-driven call (the deferred kernel start of an open is one) finds
      -- the new client afresh and still names the session the old backend
      -- knew: the hold made when the client was registered keeps it until the
      -- session is restored
      J._nb_client(o.nb):call("snapshot", { session_id = old_sid }, function(err, snap)
        late = { err = err, id = type(snap) == "table" and snap.id or nil }
      end)
    end)
  end
  local rec = strike("sigkill")
  kernels_of(rec)
  local ok = H.wait(20000, function() return done(o.nb) end)
  counter.intercept = nil
  chk("Q the notebook is restored", ok, notice_of(o.nb))
  chk("Q the callback ran during the respawn", seen ~= nil and seen.during == true, vim.inspect(seen))
  chk("Q it got the new client", seen ~= nil and seen.same == true, vim.inspect(seen))
  H.wait(5000, function() return late ~= nil end)
  chk("Q the session-bound call made there got the restored session's answer",
    late ~= nil and late.err == nil and late.id == o.nb.session_id and late.id ~= old_sid,
    vim.inspect(late) .. " vs " .. tostring(o.nb.session_id))
  chk("Q one respawn", counter.n == spawns + 1, ("%d -> %d"):format(spawns, counter.n))
  chk("Q no warning or error", bad_since(n0) == "", bad_since(n0))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── P: a 5 MB notebook ──────────────────────────────────────────────────────
case("P a 5 MB notebook", function()
  reset_world()
  local o = open_nb("p1")
  chk("P the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  o.nb:get_cell("c2").outputs = {
    { output_type = "display_data",
      data = { ["image/png"] = H.png_b64(1155, 1155, 2), ["text/plain"] = "big" },
      metadata = vim.empty_dict() },
  }
  local size = #vim.mpack.encode(o.nb:to_model())
  chk("P the model is at least 5 MB", size >= 5e6, tostring(size))
  local n0 = #notes
  local rec = strike("sigkill")
  kernels_of(rec)
  -- first the exit is seen (the notebook is detached), then the session is back
  chk("P the notebook is marked detached at once", H.wait(3000, function() return o.nb.detached ~= nil or done(o.nb) end))
  local back = H.wait(5000, function() return o.nb.detached == nil end)
  local t = ms_since(rec.t0)
  info(("P3 a %.1f MB model: exit to restored session %.0f ms (target 500 ms, asserted 3000 ms)"):format(size / 1e6, t))
  chk("P restored within 3000 ms", back and t <= 3000, ("%.0f ms"):format(t))
  local ok = H.wait(20000, function() return done(o.nb) end)
  chk("P the kernel is back", ok, notice_of(o.nb))
  chk("P no warning or error", bad_since(n0) == "", bad_since(n0))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── S: the file keeps its form after a recovery ─────────────────────────────
-- Two copies of the forms notebook (keys out of sorted order, 2.0, a png ending
-- in a newline, a jpeg in two pieces, empty arrays and objects) are opened and
-- saved, and the same cell is edited in both. Q is written before the crash
-- (the control: a backend that never crashed), P after the recovery, from the
-- restored session. The two files are the same bytes.
case("S the file keeps its form after a recovery", function()
  reset_world()
  local o = open_nb("s1", { forms = true })
  vim.cmd("vsplit | enew")
  local oq = open_nb("s2", { forms = true })
  chk("S both kernels start", wait_kernel(o.nb) and wait_kernel(oq.nb),
    tostring(o.nb.kernel_error) .. " / " .. tostring(oq.nb.kernel_error))
  local P, Q = o.path, oq.path
  for _, x in ipairs({ o, oq }) do
    vim.api.nvim_set_current_win(x.win)
    vim.cmd("write")
  end
  local saved = H.read(P)
  chk("S both copies are saved in the backend's form", saved ~= nil and saved == H.read(Q)
    and saved:find('"w": 2.0', 1, true) ~= nil, first_diff(saved, H.read(Q)))
  chk("S the editor's save kept the forms of the file (2.0, a png newline)",
    saved ~= nil and saved:find('\\n"', 1, true) ~= nil and saved:find('"tiny": 1e-7', 1, true) ~= nil)

  for _, x in ipairs({ o, oq }) do
    set_source(x.nb, "f5", "y = 3")
    J._sync_model(x.nb)
  end
  chk("S f5 is edited in both and unsaved", o.nb:get_cell("f5").source == "y = 3" and vim.bo[o.buf].modified
    and vim.bo[oq.buf].modified)
  -- the control: Q is written by a backend that never crashed
  vim.api.nvim_set_current_win(oq.win)
  vim.cmd("write")
  local QB = H.read(Q)
  chk("S the control wrote f5", QB ~= nil and QB ~= saved and QB:find('"y = 3"', 1, true) ~= nil)

  local n0 = #notes
  local rec = strike("sigkill")
  kernels_of(rec)
  local ok = H.wait(20000, function() return done(o.nb) and done(oq.nb) end)
  chk("S both notebooks are restored", ok, notice_of(o.nb) .. " / " .. notice_of(oq.nb))
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  local PB = H.read(P)
  chk("S :w after the recovery wrote the file", PB ~= nil and not vim.bo[o.buf].modified, "messages: " .. all_since(n0))
  chk("S the file written after the recovery equals the control's", PB == QB, first_diff(QB, PB))
  chk("S no warning or error since the kill", bad_since(n0) == "", bad_since(n0))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- S2: an older Jupyter or Colab notebook has no cell ids. The editor's cells
-- carry the place they had in the file through the user's deletes, inserts and
-- moves, so the restore after a crash still gives every cell nobody touched
-- the file's form. Q is written by a backend that never crashed (the
-- control); the two files differ only in the ids each backend made up.
case("S2 a notebook without cell ids keeps its form after cells moved and a recovery", function()
  reset_world()
  local o = open_nb("s3", { forms = true, noids = true })
  vim.cmd("vsplit | enew")
  local oq = open_nb("s4", { forms = true, noids = true })
  chk("S2 both kernels start", wait_kernel(o.nb) and wait_kernel(oq.nb),
    tostring(o.nb.kernel_error) .. " / " .. tostring(oq.nb.kernel_error))
  local P, Q = o.path, oq.path
  local original = H.read(P)
  chk("S2 the files have no cell ids", original ~= nil and not original:find('"id"', 1, true))
  local function edit(x)
    vim.api.nvim_set_current_win(x.win)
    local nb, n = x.nb, #x.nb.cells
    CM.goto_cell(x.buf, 1)
    J.delete_cell(x.buf)
    H.wait(5000, function() return #nb.cells == n - 1 end)
    CM.goto_cell(x.buf, 1)
    J.add_cell(x.buf, "above")
    H.wait(5000, function() return #nb.cells == n end)
    local third = nb.cells[3].id
    CM.goto_cell(x.buf, 3)
    J.move_cell(x.buf, -1)
    local moved = H.wait(5000, function() return nb.cells[2].id == third end)
    set_source(nb, nb.cells[#nb.cells].id, "y = 3")
    J._sync_model(nb)
    return #nb.cells == n and moved
  end
  chk("S2 the edits are made in both", edit(o) and edit(oq))
  vim.api.nvim_set_current_win(oq.win)
  vim.cmd("write")
  local QB = H.read(Q)
  chk("S2 the control wrote the edits with the file's form kept", QB ~= nil and QB ~= original
    and QB:find('"y = 3"', 1, true) ~= nil and QB:find('"w": 2.0', 1, true) ~= nil
    and QB:find('"start_time"', 1, true) < QB:find('"end_time"', 1, true))

  local n0 = #notes
  local rec = strike("sigkill")
  kernels_of(rec)
  local ok = H.wait(20000, function() return done(o.nb) and done(oq.nb) end)
  chk("S2 both notebooks are restored", ok, notice_of(o.nb) .. " / " .. notice_of(oq.nb))
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  local PB = H.read(P)
  chk("S2 :w after the recovery wrote the file", PB ~= nil and PB ~= original and not vim.bo[o.buf].modified,
    "messages: " .. all_since(n0))
  local function masked(t) return t and (t:gsub('"id": "[^"]*"', '"id": "X"')) end
  chk("S2 the file written after the recovery equals the control's, ids apart",
    masked(PB) == masked(QB), first_diff(masked(QB), masked(PB)))
  chk("S2 no warning or error since the kill", bad_since(n0) == "", bad_since(n0))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- U: the event for each kind of output carries what the backend stores in it,
-- so the editor's copy of a notebook that ran equals the backend's cell by
-- cell, and a save from either gives the same bytes. An execute_result keeps
-- the kernel's metadata (Image(width=...), JSON(...), a retina figure); the
-- editor's copy of it was {}, so a recovery and every :w from that copy lost it.
case("U each output kind in the model equals the backend's", function()
  reset_world()
  local PNG = H.PNG4
  local ids = { "u1", "u2", "u3", "u4", "u5", "u6", "u7" }
  local src = {
    u1 = 'import base64\nfrom IPython.display import Image, JSON, display, clear_output\n'
      .. 'PNG = base64.b64decode("' .. PNG .. '")\nImage(data=PNG, width=7)',
    u2 = 'JSON({"a": 1})',
    u3 = 'display(Image(data=PNG, height=5))\nprint("out")\n1 + 1',
    u4 = 'h = display(Image(data=PNG, width=3), display_id=True)',
    u5 = 'h.update(Image(data=PNG, width=9))',
    u6 = 'import sys\nprint("e", file=sys.stderr)\nraise ValueError("boom")',
    u7 = 'print("a")\nclear_output(wait=True)\nprint("b")',
  }
  local cells = {}
  for _, id in ipairs(ids) do
    cells[#cells + 1] = {
      cell_type = "code", id = id, source = src[id], execution_count = vim.NIL,
      outputs = {}, metadata = vim.empty_dict(),
    }
  end
  local model = {
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = "Python 3", language = "python", name = "python3" } },
    cells = cells,
  }
  local o = open_nb("u1", { model = model })
  chk("U the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local nb = o.nb
  local ran = true
  for _, id in ipairs(ids) do
    if not run_cell(o, id, 20000) then
      ran = false
      info("U " .. id .. " did not finish")
    end
  end
  chk("U the seven cells ran, one after the other", ran)

  -- an output with its data cut to the type of each entry, for a failure line
  local function brief(out)
    if out == nil then return "nil" end
    local x = vim.deepcopy(out)
    if type(x.data) == "table" then
      for k, v in pairs(x.data) do x.data[k] = "<" .. type(v) .. ">" end
    end
    return vim.inspect(x, { newline = " ", indent = "" })
  end
  -- Why a cell of the model differs from the backend's cell ("" when it does
  -- not): the execution count, the number of outputs, or the first output.
  local function cell_diff(mc, sc)
    if sc == nil then return "the backend has no such cell" end
    if mc.execution_count ~= sc.execution_count then
      return ("execution_count %s against %s"):format(vim.inspect(mc.execution_count), vim.inspect(sc.execution_count))
    end
    local so = vim.deepcopy(sc.outputs or {})
    for _, out in ipairs(so) do NB.normalize_output_data(out.data) end
    -- the model leaves the editor in the file's form (to_model ends with
    -- Image.file_form: an image the editor holds as bytes is base64 again), so
    -- the backend's outputs, as the editor takes them, are compared in it too
    so = require("jupynvim.notebook.image").file_form(so)
    local mo = mc.outputs or {}
    if #mo ~= #so then return ("%d outputs against the backend's %d"):format(#mo, #so) end
    for j = 1, #mo do
      if not vim.deep_equal(mo[j], so[j]) then
        return ("output %d: model %s, backend %s"):format(j, brief(mo[j]), brief(so[j]))
      end
    end
    return ""
  end
  local function compare()
    J._sync_model(nb)
    local m = nb:to_model()
    local err, snap = J._nb_client(nb):call_sync("snapshot", { session_id = nb.session_id }, 5000)
    local byid = {}
    for _, c in ipairs(snap and snap.cells or {}) do byid[c.id] = c end
    local diffs = {}
    for _, c in ipairs(m.cells) do
      if c.cell_type == "code" then diffs[c.id] = cell_diff(c, byid[c.id]) end
    end
    return m, diffs, err
  end

  local m, diffs, serr = compare()
  chk("U the snapshot is read", serr == nil, tostring(serr))
  for _, id in ipairs(ids) do
    chk("U " .. id .. ": outputs and execution_count in the model equal the backend's",
      diffs[id] == "", diffs[id])
  end
  local u1
  for _, c in ipairs(m.cells) do if c.id == "u1" then u1 = c end end
  local u1r = u1 and u1.outputs and u1.outputs[1]
  chk("U u1's execute_result metadata is {\"image/png\": {\"width\": 7}}",
    u1r ~= nil and u1r.output_type == "execute_result"
      and vim.deep_equal(u1r.metadata, { ["image/png"] = { width = 7 } }),
    brief(u1r))

  local n0 = #notes
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  local F1 = H.read(o.path)
  chk("U :w wrote the file with no warning or error", F1 ~= nil and bad_since(n0) == "", bad_since(n0))
  chk("U the file holds u1's metadata", F1 ~= nil and F1:find('"width": 7', 1, true) ~= nil)

  local rec = strike("sigkill")
  kernels_of(rec)
  local ok = H.wait(20000, function() return done(nb) end)
  chk("U the notebook is restored", ok, notice_of(nb))
  vim.api.nvim_set_current_win(o.win)
  vim.cmd("write")
  local F2 = H.read(o.path)
  chk("U the save after the recovery equals the save before, byte for byte",
    F2 == F1, first_diff(F1, F2))
  local wrote = J._save_from_model(nb)
  local F3 = H.read(o.path)
  chk("U the editor's writer gives the same bytes", wrote == true and F3 == F1,
    wrote == true and first_diff(F1, F3) or "the editor's writer wrote nothing")
  chk("U no warning or error since the first save", bad_since(n0) == "", bad_since(n0))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── W: an error after the kernel started ────────────────────────────────────
-- The kernel calls of a restored session wait for its kernel (kernel_ready),
-- which the recovery gives when the kernel start is done. An error in what the
-- editor does with the start's reply (here the render of the notebook throws)
-- must not keep them waiting for ever: the kernel is up, so the run queued at
-- the crash goes out, and the notice is the one of a whole notebook.
case("W an error after the kernel started still releases the kernel calls", function()
  reset_world()
  local o = open_nb("w1")
  chk("W the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  set_source(o.nb, "probe", "print('w-ran')")
  J._sync_model(o.nb)
  local probe = o.nb:get_cell("probe")
  vim.api.nvim_set_current_win(o.win)
  vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
  local injected, escaped = 0, nil
  -- the render throws while the new backend's start_kernel reply is handled
  counter.intercept = function(client)
    wrap_start_kernel(client, function(_, inner)
      return function(e, res)
        local real = Render.refresh
        Render.refresh = function() injected = injected + 1; error("w: refresh failed", 0) end
        local ok, err = pcall(inner, e, res)
        Render.refresh = real
        if not ok then escaped = tostring(err) end
      end
    end)
  end
  local n0, log0 = #notes, size_of(LUALOG)
  local rec = strike("sigkill")
  kernels_of(rec)
  -- one turn: the signal, then the run key; the run waits for the new kernel
  J.run_cell(o.buf)
  local ran = H.wait(20000, function() return out_text(probe):find("w-ran", 1, true) ~= nil end)
  local noticed = H.wait(20000, function() return done(o.nb) end)
  counter.intercept = nil
  chk("W the fault reached the kernel start's reply", injected >= 1, tostring(injected))
  chk("W the error stays inside the reply handler", escaped == nil, tostring(escaped))
  chk("W the run queued at the crash ran: w-ran is printed", ran, out_text(probe))
  chk("W the notice is restored_kernel",
    noticed and J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored_kernel, notice_of(o.nb))
  chk("W the error is in the Lua log", text_from(LUALOG, log0):find("w: refresh failed", 1, true) ~= nil)
  chk("W no warning or error shown", bad_since(n0) == "", bad_since(n0))
  H.stop_orphans(rec.kernels)
  reset_world()
end)


-- ── V: the widgets between the exit and the restore ─────────────────────────
case("V a widget between the exit and the restore", function()
  reset_world()
  local Wd = require("jupynvim.notebook.widgets")
  local o = open_nb("v1", { widget = true })
  local nb = o.nb
  chk("V the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  -- the widget c2 shows, as a kernel that made it would have it: live
  local list = Wd.export(nb.session_id)
  for _, m in ipairs(list) do m.live = true end
  Wd.load(nb.session_id, list)
  chk("V the model is live before the exit", (Wd.get(nb.session_id, "w1") or {}).live == true)
  local n0 = #notes
  local sent = { RPC.stats.out.widget_update or 0, RPC.stats.out.widget_custom or 0 }
  -- in the exit's own turn: the notebook is detached, its restore not answered
  local detached, set_r, custom_r
  local inner = J._backend_exited
  real_exited = inner
  J._backend_exited = function(...)
    local disp = inner(...)
    detached = nb.detached ~= nil
    set_r = Wd.set(nb, "w1", { value = 8 })
    custom_r = Wd.custom(nb, "w1", { event = "click" })
    return disp
  end
  kernels_of(strike())
  chk("V the notebook is restored", H.wait(30000, function() return done(nb) end), notice_of(nb))
  J._backend_exited = inner
  real_exited = nil
  chk("V the change and the message were made while detached", detached == true)
  chk("V the change is refused", set_r == false, tostring(set_r))
  chk("V the message is refused", custom_r == false, tostring(custom_r))
  local warned = 0
  for i = n0 + 1, #notes do
    if notes[i].msg == "jupynvim: this widget is not connected to a kernel" and notes[i].level == WARN then
      warned = warned + 1
    end
  end
  chk("V each warns not connected", warned == 2, "messages: " .. all_since(n0))
  H.wait(300)
  chk("V nothing is sent, even after the restore",
    (RPC.stats.out.widget_update or 0) == sent[1] and (RPC.stats.out.widget_custom or 0) == sent[2],
    vim.inspect(RPC.stats.out))
  local entry = Wd.get(nb.session_id, "w1")
  chk("V the model follows the notebook, dead, with its last value",
    entry ~= nil and entry.live == false and entry.state.value == 7, vim.inspect(entry))
  reset_world()
end)

-- ── Y: every way of running clears the notice ───────────────────────────────
case("Y each run clears the restored notice", function()
  reset_world()
  local Notice = require("jupynvim.notebook.notice")
  -- without the fixture's cell that sleeps
  local model = H.fixture_model()
  model.cells = vim.tbl_filter(function(c) return c.id ~= "slow" end, model.cells)
  local o = open_nb("y1", { model = model })
  local nb = o.nb
  chk("Y the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  kernels_of(strike())
  chk("Y the notebook is restored", H.wait(30000, function() return done(nb) end), notice_of(nb))
  local function settled()
    return H.wait(20000, function()
      for _, st in pairs(nb.cell_state) do
        if st.exec_state == "busy" or st.exec_state == "queued" then return false end
      end
      return true
    end)
  end
  -- the last code cell, so each of the three has a cell to run
  local last
  for i, c in ipairs(nb.cells) do if c.cell_type == "code" then last = i end end
  for _, r in ipairs({ { "Run all", J.run_all }, { "Run above", J.run_above }, { "Run below", J.run_below } }) do
    vim.api.nvim_set_current_win(o.win)
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[last].start + 1, 0 })
    if not nb.notice then Notice.set(nb, "restored", J._notice_text.restored_kernel) end
    chk("Y " .. r[1] .. " starts with the notice on the first row", winbar(o.win) ~= "", notice_of(nb))
    r[2](o.buf)
    chk("Y " .. r[1] .. " clears the notice", nb.notice == nil and winbar(o.win) == "",
      notice_of(nb) .. " / " .. winbar(o.win))
    chk("Y " .. r[1] .. " ends", settled())
  end
  reset_world()
end)

-- ── Z: the release of cells failed ──────────────────────────────────────────
case("Z an exit whose release of cells failed still restores the notebook", function()
  reset_world()
  local o = open_nb("z1")
  chk("Z the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local release = J._release_client_cells
  J._release_client_cells = function() error("the release failed") end
  kernels_of(strike())
  local ok = H.wait(30000, function() return done(o.nb) end)
  J._release_client_cells = release
  chk("Z the notebook is restored, its walk made by the exit handler", ok, notice_of(o.nb))
  reset_world()
end)

-- ── X: the runs in flight at a crash ───────────────────────────────────────
-- A backend's death takes its kernels and every run with them, and no idle
-- will come. Every run of every notebook bound to it is released within 1000
-- ms of the process exit (P18): the running cell finished as failed with its
-- stopwatch stopped, the cells queued behind it idle with nothing pending.
-- The release goes by the notebook, not by the client object its runs went
-- through: a run made in the turn of the crash records the old backend, then
-- runs on the new one, and the next crash must release it too.
local function x_model()
  local function code(id, src)
    return { cell_type = "code", id = id, source = src, execution_count = vim.NIL, outputs = {},
      metadata = vim.empty_dict() }
  end
  return {
    nbformat = 4, nbformat_minor = 5,
    metadata = {
      kernelspec = { display_name = "Python 3", language = "python", name = "python3" },
      language_info = { name = "python" },
    },
    cells = {
      code("x1", "import time; time.sleep(30)"),
      code("x2", 'print("x2")'),
      code("x3", 'print("x3")'),
    },
  }
end

-- Polls every millisecond, with no input, until every cell in `want` (id ->
-- predicate on its state) holds, and returns for each id the time from the
-- process exit of `dead` (client.exit.t_ns, taken in the exit callback) to the
-- first look that found it so. A nil mark is a cell never released in time.
local function released_marks(nb, dead, want, ms)
  local marks = {}
  local function look()
    local now = vim.uv.hrtime()
    local exit_ns = dead.exit and dead.exit.t_ns
    local n = 0
    for id, pred in pairs(want) do
      if marks[id] == nil and pred(nb.cell_state[id] or {}) and exit_ns then
        marks[id] = (now - exit_ns) / 1e6
      end
      if marks[id] ~= nil then n = n + 1 end
    end
    return n == vim.tbl_count(want)
  end
  vim.wait(ms or 3000, look, 1)
  return marks
end

local function marks_text(marks, ids)
  local t = {}
  for _, id in ipairs(ids) do
    t[#t + 1] = ("%s %s"):format(id, marks[id] and ("%.1f ms"):format(marks[id]) or "never")
  end
  return table.concat(t, ", ")
end

local function worst_of(marks, ids)
  local w = 0
  for _, id in ipairs(ids) do w = math.max(w, marks[id] or math.huge) end
  return w
end

case("X runs in flight at a crash are released and the next run is normal", function()
  reset_world()
  local ids = { "x1", "x2", "x3" }
  -- part 1: Run all, x1 running and x2 and x3 queued behind it, then SIGKILL
  local o = open_nb("x1", { model = x_model() })
  local nb = o.nb
  chk("X the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local function st(id) return nb.cell_state[id] or {} end
  vim.api.nvim_set_current_win(o.win)
  J.run_all(o.buf)
  local queued = H.wait(20000, function()
    return st("x1").exec_state == "busy" and st("x2").exec_state == "queued" and st("x3").exec_state == "queued"
  end)
  chk("X x1 runs and x2 and x3 wait behind it", queued,
    tostring(st("x1").exec_state) .. " " .. tostring(st("x2").exec_state) .. " " .. tostring(st("x3").exec_state))
  -- each execute answers on submission: give all three time to reach the kernel
  H.wait(300)
  local n0 = #notes
  local old_client = J.client
  local rec = strike("sigkill")
  kernels_of(rec)
  local marks = released_marks(nb, old_client, {
    x1 = function(s) return s.exec_state == "idle" and s.failed == true and s.duration_ns ~= nil end,
    x2 = function(s) return s.exec_state == "idle" and (s.pending or 0) == 0 end,
    x3 = function(s) return s.exec_state == "idle" and (s.pending or 0) == 0 end,
  })
  info("P18 every run released after the process exit (client.exit.t_ns, at most 1000 ms): "
    .. marks_text(marks, ids))
  chk("X every run is released within 1000 ms of the exit",
    worst_of(marks, ids) <= 1000, marks_text(marks, ids))
  local d1 = st("x1").duration_ns
  H.wait(500)
  chk("X x1's stopwatch stopped", d1 ~= nil and st("x1").duration_ns == d1,
    tostring(d1) .. " / " .. tostring(st("x1").duration_ns))
  chk("X x2 and x3 have nothing pending", (st("x2").pending or 0) == 0 and (st("x3").pending or 0) == 0
    and st("x2").exec_state == "idle" and st("x3").exec_state == "idle",
    vim.inspect({ st("x2"), st("x3") }))
  local ok = H.wait(20000, function() return done(nb) end)
  chk("X the notice is restored_kernel", ok and J._notice_text ~= nil
    and notice_of(nb) == J._notice_text.restored_kernel, notice_of(nb))
  chk("X no ERROR", errors_since(n0) == "", errors_since(n0))
  local ran = run_cell(o, "x2", 20000)
  local c2 = nb:get_cell("x2")
  chk("X the run after the recovery prints x2", ran and out_text(c2) == "x2\n", out_text(c2))
  chk("X the run after the recovery ends idle with its count",
    st("x2").exec_state == "idle" and not st("x2").failed and tonumber(c2.execution_count) ~= nil,
    vim.inspect(st("x2")) .. " / " .. tostring(c2.execution_count))
  H.stop_orphans(rec.kernels)

  -- part 2: two runs made in the turn of the crash (held, then sent to the new
  -- backend, though they went through the first one), then the new backend
  -- dies. The calls of a session keep the order they were made in (the
  -- backend's run line), so x1, the first run, is the one on the kernel and
  -- x2 waits behind it.
  reset_world()
  local o2 = open_nb("x2", { model = x_model() })
  local nb2 = o2.nb
  local function st2(id) return nb2.cell_state[id] or {} end
  chk("X2 the kernel starts", wait_kernel(nb2), tostring(nb2.kernel_error))
  vim.api.nvim_set_current_win(o2.win)
  local r = CM.ranges(o2.buf)
  vim.api.nvim_win_set_cursor(0, { r[idx_of(nb2, "x1")].start + 1, 0 })
  local first = J.client
  local rec1 = strike("sigkill")
  kernels_of(rec1)
  J.run_cell(o2.buf)
  vim.api.nvim_win_set_cursor(0, { r[idx_of(nb2, "x2")].start + 1, 0 })
  J.run_cell(o2.buf)
  local function x1_runs_x2_waits()
    return st2("x1").exec_state == "busy" and st2("x2").exec_state == "queued"
  end
  local running = H.wait(30000, function() return done(nb2) and x1_runs_x2_waits() end)
  chk("X2 after the restore x1 runs on the new kernel and x2 waits", running,
    notice_of(nb2) .. " / " .. tostring(st2("x1").exec_state) .. " " .. tostring(st2("x2").exec_state))
  chk("X2 the runs went to a new backend", J.client ~= nil and J.client ~= first and nb2.client == J.client)
  H.wait(300)
  local second = J.client
  local rec2 = strike("sigkill")
  kernels_of(rec2)
  local both = { "x1", "x2" }
  local marks2 = released_marks(nb2, second, {
    x1 = function(s) return s.exec_state == "idle" and (s.pending or 0) == 0 end,
    x2 = function(s) return s.exec_state == "idle" and (s.pending or 0) == 0 end,
  })
  info("P18 the two runs of the crash turn released after the second exit: " .. marks_text(marks2, both))
  chk("X2 both runs made in the crash turn are released within 1000 ms of the second exit",
    worst_of(marks2, both) <= 1000, marks_text(marks2, both))
  chk("X2 x1 is failed", st2("x1").failed == true, vim.inspect(st2("x1")))
  local ok2 = H.wait(30000, function() return done(nb2) end)
  chk("X2 the second recovery restores the notebook", ok2 and J._notice_text ~= nil
    and notice_of(nb2) == J._notice_text.restored_kernel, notice_of(nb2))
  local ran3 = run_cell(o2, "x3", 20000)
  local c3 = nb2:get_cell("x3")
  chk("X2 a run after it is normal", ran3 and out_text(c3) == "x3\n" and st2("x3").exec_state == "idle"
    and not st2("x3").failed, out_text(c3) .. " / " .. vim.inspect(st2("x3")))
  H.stop_orphans(rec1.kernels)
  H.stop_orphans(rec2.kernels)
  reset_world()
end)

-- The release inside detach (M._release_pending) redraws the notebook; when
-- that fails the notebook is still detached, noticed and restored.
case("Z2 a release that fails inside detach still restores the notebook", function()
  reset_world()
  local o = open_nb("z2")
  chk("Z2 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local release = J._release_pending
  J._release_pending = function() error("the release failed") end
  local rec = strike()
  kernels_of(rec)
  local ok = H.wait(30000, function() return done(o.nb) end)
  J._release_pending = release
  chk("Z2 the notebook is restored", ok, notice_of(o.nb))
  chk("Z2 the notice is restored_kernel", J._notice_text ~= nil and notice_of(o.nb) == J._notice_text.restored_kernel,
    notice_of(o.nb))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- X3: runs made while the restored notebook's kernel starts keep their order.
-- Each cell uses what the one before it defined. The backend answers each
-- request in its own task, so calls written one after the other, which is
-- what the hold for a kernel start does when the kernel is ready, reached the
-- kernel in any order before the session's lines.
local function x3_model()
  local function code(id, src)
    return { cell_type = "code", id = id, source = src, execution_count = vim.NIL, outputs = {},
      metadata = vim.empty_dict() }
  end
  return {
    nbformat = 4, nbformat_minor = 5,
    metadata = {
      kernelspec = { display_name = "Python 3", language = "python", name = "python3" },
      language_info = { name = "python" },
    },
    cells = {
      code("o1", "a = 1"), code("o2", "b = a + 1"), code("o3", "c = b + 1"), code("o4", "print(c + 1)"),
    },
  }
end

case("X3 runs made while the kernel starts keep their order", function()
  local site = dir .. "/x3-site"
  vim.fn.mkdir(site, "p")
  local f = assert(io.open(site .. "/sitecustomize.py", "w"))
  f:write("import time\ntime.sleep(1.5)\n")
  f:close()
  local path0 = vim.env.PYTHONPATH
  local ids = { "o1", "o2", "o3", "o4" }
  local function body()
    -- a healthy backend, every run made in one turn of the loop
    reset_world()
    local m = x3_model()
    m.cells = {}
    local many = {}
    for i = 1, 16 do
      many[i] = "h" .. i
      m.cells[i] = { cell_type = "code", id = many[i], source = "v = " .. i, execution_count = vim.NIL,
        outputs = {}, metadata = vim.empty_dict() }
    end
    local o = open_nb("x3-healthy", { model = m })
    local nb = o.nb
    chk("X3 healthy the kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
    vim.api.nvim_set_current_win(o.win)
    local r = CM.ranges(o.buf)
    for _, id in ipairs(many) do
      vim.api.nvim_win_set_cursor(0, { r[idx_of(nb, id)].start + 1, 0 })
      J.run_cell(o.buf)
    end
    local fin = H.wait(30000, function()
      for _, id in ipairs(many) do
        if tonumber(nb:get_cell(id).execution_count) == nil or (nb.cell_state[id] or {}).exec_state ~= "idle" then
          return false
        end
      end
      return true
    end)
    local counts, sorted = {}, true
    for i, id in ipairs(many) do
      counts[i] = tostring(nb:get_cell(id).execution_count)
      if counts[i] ~= tostring(i) then sorted = false end
    end
    chk("X3 healthy runs of one turn keep their order", fin and sorted, table.concat(counts, " "))
    -- three rounds of four dependent cells 300 ms apart during a kernel start
    -- slowed by 1.5 s: the runs are held, then written together
    for round = 1, 3 do
      reset_world()
      local o2 = open_nb("x3-" .. round, { model = x3_model() })
      local nb2 = o2.nb
      chk("X3 the kernel starts", wait_kernel(nb2), tostring(nb2.kernel_error))
      vim.env.PYTHONPATH = site
      vim.api.nvim_set_current_win(o2.win)
      local r2 = CM.ranges(o2.buf)
      local n0 = #notes
      local rec = strike("sigkill")
      kernels_of(rec)
      H.wait(5000, function() return nb2.detached ~= nil end)
      for i, id in ipairs(ids) do
        if i > 1 then H.wait(300) end
        vim.api.nvim_win_set_cursor(0, { r2[idx_of(nb2, id)].start + 1, 0 })
        J.run_cell(o2.buf)
      end
      local fin2 = H.wait(30000, function()
        for _, id in ipairs(ids) do
          local s = nb2.cell_state[id] or {}
          if tonumber(nb2:get_cell(id).execution_count) == nil or s.exec_state ~= "idle" then return false end
        end
        return done(nb2)
      end)
      local got = {}
      for _, id in ipairs(ids) do got[#got + 1] = tostring(nb2:get_cell(id).execution_count) end
      chk("X3 round " .. round .. " the cells ran in the order they were run",
        fin2 and table.concat(got, " ") == "1 2 3 4", table.concat(got, " "))
      chk("X3 round " .. round .. " the last cell prints 4", out_text(nb2:get_cell("o4")) == "4\n",
        out_text(nb2:get_cell("o4")))
      chk("X3 round " .. round .. " no ERROR", errors_since(n0) == "", errors_since(n0))
      vim.env.PYTHONPATH = path0
      H.stop_orphans(rec.kernels)
    end
  end
  local ok, err = pcall(body)
  vim.env.PYTHONPATH = path0
  reset_world()
  if not ok then error(err, 0) end
end)

-- H2: the calls in flight at a backend's death are sent to the new backend in
-- the order they were made. pairs over message ids is not that order.
case("H2 calls in flight are sent again in the order they were made", function()
  reset_world()
  local o = open_nb("h2")
  chk("H2 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  local seen = {}
  local real_spawn = RPC.spawn
  local function body()
    RPC.spawn = function(opts)
      local c = real_spawn(opts)
      local real_send = c._send
      c._send = function(self, method, params, cb)
        if method == "update_cell_source" then seen[#seen + 1] = params.source end
        return real_send(self, method, params, cb)
      end
      return c
    end
    local cl = J.client
    local sid = o.nb.session_id
    local id = o.nb.cells[2].id
    local rec = strike("sigkill")
    kernels_of(rec)
    -- ids that pairs does not give in order: a run of low ids can sit in the
    -- table's array part, which it walks in order
    local function scrambled(base)
      local pend, disp, got = {}, {}, {}
      for i = 0, 7 do pend[base + i] = true end
      for k in pairs(pend) do disp[k] = true end
      for k in pairs(disp) do got[#got + 1] = k end
      for i = 2, #got do
        if got[i] < got[i - 1] then return true end
      end
      return false
    end
    local base = 5000
    while not scrambled(base) do base = base + 1000 end
    cl.next_id = base
    local want = {}
    for i = 1, 8 do
      want[i] = "made " .. i
      cl:call("update_cell_source", { session_id = sid, cell_id = id, source = want[i] }, function() end)
    end
    H.wait(30000, function() return done(o.nb) end)
    chk("H2 the new backend got them in that order", table.concat(seen, ",") == table.concat(want, ","),
      table.concat(seen, ","))
    H.stop_orphans(rec.kernels)
  end
  local ok, err = pcall(body)
  RPC.spawn = real_spawn
  reset_world()
  if not ok then error(err, 0) end
end)

-- X4: P18 on the detach path. When a backend dies, the release that detach
-- makes (M._release_pending) redraws a notebook that had a run to release
-- once, and a notebook that had nothing to release not at all. The exit
-- handler's own release goes by the client the runs went through; with none
-- recorded for notebook a, the one inside detach is the one that acts.
case("X4 the release redraws a notebook that changed once and an idle one not at all", function()
  reset_world()
  local a = open_nb("x4a", { model = x_model() })
  -- a second window on an empty buffer: the second notebook opens there
  vim.cmd("vsplit | enew")
  local b = open_nb("x4b")
  chk("X4 both kernels start", wait_kernel(a.nb) and wait_kernel(b.nb),
    tostring(a.nb.kernel_error) .. " / " .. tostring(b.nb.kernel_error))
  vim.api.nvim_set_current_win(a.win)
  vim.api.nvim_win_set_cursor(0, { CM.ranges(a.buf)[idx_of(a.nb, "x1")].start + 1, 0 })
  J.run_cell(a.buf)
  local busy = H.wait(20000, function() return (a.nb.cell_state.x1 or {}).exec_state == "busy" end)
  chk("X4 a's x1 is running", busy, vim.inspect(a.nb.cell_state.x1))
  H.wait(300)
  a.nb.exec_clients = {}
  local counts, inside = { [a.nb] = 0, [b.nb] = 0 }, nil
  local real_release, real_refresh = J._release_pending, Render.refresh
  local rec
  local function body()
    J._release_pending = function(nb, retire)
      local was = inside
      inside = nb
      local ok, err = pcall(real_release, nb, retire)
      inside = was
      if not ok then error(err, 0) end
    end
    Render.refresh = function(nb, ...)
      if inside ~= nil and nb == inside then counts[nb] = (counts[nb] or 0) + 1 end
      return real_refresh(nb, ...)
    end
    rec = strike("sigkill")
    kernels_of(rec)
    H.wait(30000, function() return done(a.nb) and done(b.nb) end)
  end
  local ok, err = pcall(body)
  J._release_pending = real_release
  Render.refresh = real_refresh
  if not ok then error(err, 0) end
  info(("P18 redraws made by the release: the notebook with a run %d, the idle one %d"):format(counts[a.nb], counts[b.nb]))
  chk("X4 a's release redraws it once", counts[a.nb] == 1, tostring(counts[a.nb]))
  chk("X4 b's release, with nothing to release, does not redraw it", counts[b.nb] == 0, tostring(counts[b.nb]))
  local st = a.nb.cell_state.x1 or {}
  chk("X4 a's x1 is released and failed", st.exec_state == "idle" and st.failed == true, vim.inspect(st))
  chk("X4 both notebooks are restored", done(a.nb) and done(b.nb), notice_of(a.nb) .. " / " .. notice_of(b.nb))
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── BD: a notebook whose buffer is not loaded ───────────────────────────────
-- A notebook closed with :bdelete, or unloaded because 'hidden' is off and
-- another buffer took its window, stays in the editor's list with its model:
-- its buffer is empty and not loaded. For such a notebook the model is the
-- truth, and nothing reads or writes that buffer. A write loads it, which
-- reads the file again and replaces the notebook; the editor's test that the
-- buffer still holds the notebook said a closed notebook's cells were merged
-- or split. A closed notebook is restored with its kernel all the same, and
-- :edit of its file brings it back.

-- Id, type and source of each cell, as a copy.
local function sources_of(nb)
  local t = {}
  for i, c in ipairs(nb.cells) do t[i] = { id = c.id, cell_type = c.cell_type, source = c.source } end
  return t
end

local function listed(buf) return vim.fn.buflisted(buf) == 1 end

-- What a closed notebook keeps through a recovery. `a` is the closed one, `b`
-- the one the window shows; `before` is what the case took of `a` before the kill.
local function closed_kept(tag, a, b, before, n0)
  chk(tag .. " no warning or error", bad_since(n0) == "", bad_since(n0))
  chk(tag .. " the notebook is kept", NB.get(a.buf) == a.nb)
  chk(tag .. " its buffer stays unloaded", not vim.api.nvim_buf_is_loaded(a.buf))
  chk(tag .. " its listed state is as it was", listed(a.buf) == before.listed,
    tostring(listed(a.buf)) .. " / " .. tostring(before.listed))
  chk(tag .. " no open was sent", (RPC.stats.out.open or 0) == before.opens,
    ("%d -> %d"):format(before.opens, RPC.stats.out.open or 0))
  chk(tag .. " the window still shows the other notebook", vim.api.nvim_get_current_buf() == b.buf)
  chk(tag .. " it is restored on the live backend", a.nb.detached == nil and a.nb.client == J.client,
    tostring(a.nb.detached) .. " / " .. tostring(a.nb.client == J.client))
  chk(tag .. " its cells are as they were", vim.deep_equal(sources_of(a.nb), before.sources))
  local r0 = Render._render_n or 0
  Render.refresh_sync(a.nb, -1)
  chk(tag .. " a refresh draws nothing", (Render._render_n or 0) == r0, ("%d -> %d"):format(r0, Render._render_n or 0))
  chk(tag .. " and leaves the buffer unloaded", not vim.api.nvim_buf_is_loaded(a.buf))
  -- the timers an open leaves behind and an attach ask for the code regions
  local get_parser, asked = vim.treesitter.get_parser, 0
  vim.treesitter.get_parser = function(...)
    asked = asked + 1
    return get_parser(...)
  end
  pcall(J._sync_treesitter_ranges, a.nb)
  vim.treesitter.get_parser = get_parser
  chk(tag .. " its code regions are not asked for", asked == 0, tostring(asked))
end

-- :edit of the closed notebook's file gives a live notebook that runs a cell.
local function closed_edit(tag, a)
  vim.cmd("edit " .. vim.fn.fnameescape(a.path))
  H.wait(10000, function()
    local n = NB.get(a.buf)
    return n ~= nil and n ~= a.nb
  end)
  local nb = NB.get(a.buf)
  chk(tag .. " :edit gives a notebook", nb ~= nil and nb ~= a.nb, tostring(nb))
  if not nb then return end
  chk(tag .. " its kernel starts", wait_kernel(nb), tostring(nb.kernel_error))
  local o = { buf = a.buf, nb = nb, win = vim.api.nvim_get_current_win() }
  chk(tag .. " a cell runs", run_cell(o, "probe", 30000), vim.inspect(nb.cell_state.probe))
  chk(tag .. " and prints", out_text(nb:get_cell("probe")):find("False", 1, true) ~= nil,
    out_text(nb:get_cell("probe")))
end

case("BD a crash with a notebook whose buffer is not loaded leaves it closed", function()
  local hidden0 = vim.o.hidden
  for _, round in ipairs({ "bdelete", "nohidden" }) do
    reset_world()
    local tag = "BD " .. round
    local pok, perr = pcall(function()
      local a = open_nb("bd_a_" .. round)
      local b = open_nb("bd_b_" .. round)
      chk(tag .. " both kernels start", wait_kernel(a.nb) and wait_kernel(b.nb),
        tostring(a.nb.kernel_error) .. " / " .. tostring(b.nb.kernel_error))
      vim.bo[a.buf].modified = false
      vim.bo[b.buf].modified = false
      if round == "bdelete" then
        vim.api.nvim_set_current_buf(b.buf)
        vim.cmd("bdelete " .. a.buf)
      else
        -- no hidden buffers: leaving a, which is not modified, unloads it
        vim.api.nvim_set_current_buf(a.buf)
        vim.o.hidden = false
        vim.cmd("buffer " .. b.buf)
      end
      if not vim.api.nvim_buf_is_loaded(a.buf) and vim.api.nvim_buf_is_loaded(b.buf)
          and vim.api.nvim_get_current_buf() == b.buf then
        chk(tag .. " the notebook is closed and the other one shows", true)
      else
        error(tag .. " the setup did not close the notebook", 0)
      end
      local before = { listed = listed(a.buf), opens = RPC.stats.out.open or 0, sources = sources_of(a.nb) }
      chk(tag .. " the buffer is " .. (round == "bdelete" and "not listed" or "still listed"),
        before.listed == (round ~= "bdelete"), tostring(before.listed))
      local n0 = #notes
      kernels_of(strike())
      chk(tag .. " both notebooks are restored", H.wait(30000, function() return done(a.nb) and done(b.nb) end),
        notice_of(a.nb) .. " / " .. notice_of(b.nb))
      H.wait(500)
      closed_kept(tag, a, b, before, n0)
      -- the buffer is the editor's again only through :edit
      vim.o.hidden = hidden0
      closed_edit(tag, a)
    end)
    vim.o.hidden = hidden0
    chk(tag .. " ran", pok, tostring(perr))
    reset_world()
  end
end)

case("BD2 :JupynvimRecover with a notebook closed while blocked", function()
  reset_world()
  local limit0 = J._crash_limit
  local pok, perr = pcall(function()
    J._crash_limit = 1
    local a = open_nb("bd2_a")
    local b = open_nb("bd2_b")
    chk("BD2 both kernels start", wait_kernel(a.nb) and wait_kernel(b.nb),
      tostring(a.nb.kernel_error) .. " / " .. tostring(b.nb.kernel_error))
    vim.bo[a.buf].modified = false
    kernels_of(strike())
    local function is_blocked(nb) return nb.detached ~= nil and nb.detached.blocked == true end
    if not H.wait(10000, function() return is_blocked(a.nb) and is_blocked(b.nb) end) then
      error("BD2 the notebooks were not blocked: " .. notice_of(a.nb) .. " / " .. notice_of(b.nb), 0)
    end
    vim.api.nvim_set_current_buf(b.buf)
    vim.cmd("bdelete " .. a.buf)
    if vim.api.nvim_buf_is_loaded(a.buf) then error("BD2 the blocked notebook was not closed", 0) end
    local before = { listed = listed(a.buf), opens = RPC.stats.out.open or 0, sources = sources_of(a.nb) }
    J._crash_limit = limit0
    -- the guard's own warning came before this
    local n0 = #notes
    vim.cmd("JupynvimRecover")
    chk("BD2 both notebooks are restored", H.wait(30000, function() return done(a.nb) and done(b.nb) end),
      notice_of(a.nb) .. " / " .. notice_of(b.nb))
    H.wait(500)
    closed_kept("BD2", a, b, before, n0)
  end)
  J._crash_limit = limit0
  chk("BD2 ran", pok, tostring(perr))
  reset_world()
end)

case("BD3 a widget view of a closed notebook is not drawn", function()
  reset_world()
  local Wd = require("jupynvim.notebook.widgets")
  local rq, ra = J._queue_output_sync, J._apply_output_sync
  local pok, perr = pcall(function()
    local keep = open_nb("bd3_keep")
    local o = open_nb("bd3", { widget = true })
    chk("BD3 both kernels start", wait_kernel(keep.nb) and wait_kernel(o.nb),
      tostring(keep.nb.kernel_error) .. " / " .. tostring(o.nb.kernel_error))
    -- the widget c2 shows, as a kernel that made it would have it: live
    local list = Wd.export(o.nb.session_id)
    for _, m in ipairs(list) do m.live = true end
    Wd.load(o.nb.session_id, list)
    H.wait(400)
    vim.api.nvim_set_current_buf(keep.buf)
    vim.bo[o.buf].modified = false
    vim.cmd("bdelete " .. o.buf)
    if vim.api.nvim_buf_is_loaded(o.buf) then error("BD3 the notebook was not closed", 0) end
    local queued, applied = 0, 0
    J._queue_output_sync = function(buf, ...)
      if buf == o.buf then queued = queued + 1 end
      return rq(buf, ...)
    end
    J._apply_output_sync = function(nb, ...)
      if nb == o.nb then applied = applied + 1 end
      return ra(nb, ...)
    end
    kernels_of(strike())
    chk("BD3 the notebook is restored", H.wait(30000, function() return done(o.nb) end), notice_of(o.nb))
    H.wait(600)
    chk("BD3 the widget's redraw was asked for once", queued == 1, tostring(queued))
    chk("BD3 and not applied to the closed notebook", applied == 0, tostring(applied))
    chk("BD3 its buffer stays unloaded", not vim.api.nvim_buf_is_loaded(o.buf))
    chk("BD3 and is not modified", not vim.bo[o.buf].modified)
  end)
  J._queue_output_sync, J._apply_output_sync = rq, ra
  chk("BD3 ran", pok, tostring(perr))
  reset_world()
end)

-- A cell keeps printing after its notebook is closed. The buffer of a notebook
-- that holds nothing is not "modified": marked so, :qa stopped at E37 and
-- E162 for a notebook the user closed, and opened it again from disk.
case("BD4 a cell that prints into a closed notebook leaves its buffer alone", function()
  reset_world()
  local pok, perr = pcall(function()
    local keep = open_nb("bd4_keep")
    local o = open_nb("bd4")
    chk("BD4 both kernels start", wait_kernel(keep.nb) and wait_kernel(o.nb),
      tostring(keep.nb.kernel_error) .. " / " .. tostring(o.nb.kernel_error))
    set_source(o.nb, "probe", "import time\nfor i in range(16):\n    print(i, flush=True)\n    time.sleep(0.25)")
    vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[idx_of(o.nb, "probe")].start + 1, 0 })
    J.run_cell(o.buf)
    local cell = o.nb:get_cell("probe")
    local function busy()
      local st = o.nb.cell_state.probe
      return st ~= nil and st.exec_state == "busy"
    end
    if not H.wait(10000, function() return out_text(cell) ~= "" end) then
      error("BD4 the cell printed nothing: " .. vim.inspect(o.nb.cell_state.probe), 0)
    end
    chk("BD4 the busy ticker runs while the notebook shows",
      H.wait(2000, function() return o.nb._tick_timer ~= nil end))
    -- saved, then closed, and the cell goes on
    vim.api.nvim_set_current_buf(keep.buf)
    vim.bo[o.buf].modified = false
    vim.bo[keep.buf].modified = false
    vim.cmd("bdelete! " .. o.buf)
    if vim.api.nvim_buf_is_loaded(o.buf) then error("BD4 the notebook was not closed", 0) end
    local n0, printed = #notes, out_text(cell)
    H.wait(1500)
    chk("BD4 the cell is still running", busy(), vim.inspect(o.nb.cell_state.probe))
    chk("BD4 the busy ticker stopped with the notebook closed", o.nb._tick_timer == nil)
    chk("BD4 the cell ends", H.wait(15000, function() return not busy() end), vim.inspect(o.nb.cell_state.probe))
    H.wait(400)
    chk("BD4 the model took what it went on printing", #out_text(cell) > #printed,
      ("%d -> %d"):format(#printed, #out_text(cell)))
    chk("BD4 the notebook is kept", NB.get(o.buf) == o.nb)
    chk("BD4 its buffer stays unloaded", not vim.api.nvim_buf_is_loaded(o.buf))
    chk("BD4 and is not modified", not vim.bo[o.buf].modified)
    local waiting = {}
    for _, i in ipairs(vim.fn.getbufinfo({ bufmodified = 1 })) do waiting[#waiting + 1] = i.name end
    chk("BD4 :qa finds no buffer to ask about", #waiting == 0, table.concat(waiting, " | "))
    chk("BD4 no warning or error", bad_since(n0) == "", bad_since(n0))
  end)
  chk("BD4 ran", pok, tostring(perr))
  reset_world()
end)

-- A cell action's reply can come after the notebook closed: it waited for a
-- backend being replaced, or for a slow remote. The model takes it, and a
-- write to the buffer would load it and read the file over the notebook.
case("BD5 a cell action answered after its notebook closed draws nothing", function()
  local function one_cell()
    local m = x_model()
    while #m.cells > 1 do table.remove(m.cells) end
    return m
  end
  local rounds = {
    { name = "add", method = "insert_cell", reply = { cell_id = "bd5_new" }, act = function(o) J.add_cell(o.buf, "below") end,
      cells = function(n) return n + 1 end },
    -- as the paste does it: the callback writes the new cell
    { name = "add with a callback", method = "insert_cell", reply = { cell_id = "bd5_new" },
      act = function(o, ran)
        J.add_cell(o.buf, "below", function(i)
          ran()
          J.set_cell_content(o.buf, i, { "pasted" })
        end)
      end,
      cells = function(n) return n + 1 end },
    { name = "delete", method = "delete_cell", reply = {}, act = function(o) J.delete_cell(o.buf) end,
      cells = function(n) return n - 1 end },
    { name = "delete the last", model = one_cell, method = "delete_cell", reply = {},
      then_method = "insert_cell", then_reply = { cell_id = "bd5_new" },
      act = function(o) J.delete_cell(o.buf) end, cells = function(n) return n end },
    { name = "move", method = "move_cell", reply = {}, act = function(o) J.move_cell(o.buf, 1) end,
      cells = function(n) return n end },
  }
  local real = J._nb_client
  for _, r in ipairs(rounds) do
    reset_world()
    local tag = "BD5 " .. r.name
    local pok, perr = pcall(function()
      local keep = open_nb("bd5_keep")
      local o = open_nb("bd5_" .. r.name:gsub(" ", "_"), r.model and { model = r.model() } or nil)
      chk(tag .. " the kernels start", wait_kernel(keep.nb) and wait_kernel(o.nb))
      vim.api.nvim_win_set_cursor(0, { CM.ranges(o.buf)[1].start + 1, 0 })
      local n_cells, held, ran = #o.nb.cells, {}, 0
      J._nb_client = function(nb)
        local inner = real(nb)
        if nb ~= o.nb then return inner end
        return setmetatable({
          call = function(_, method, params, cb)
            if method == r.method or method == r.then_method then held[method] = cb
            else inner:call(method, params, cb) end
          end,
        }, { __index = inner })
      end
      r.act(o, function() ran = ran + 1 end)
      if not held[r.method] then error(tag .. " the call was not made", 0) end
      vim.api.nvim_set_current_buf(keep.buf)
      vim.bo[o.buf].modified = false
      vim.cmd("bdelete! " .. o.buf)
      if vim.api.nvim_buf_is_loaded(o.buf) then error(tag .. " the notebook was not closed", 0) end
      local n0, opens = #notes, RPC.stats.out.open or 0
      -- moving the selection reads the closed buffer
      local goto_cell, moved = CM.goto_cell, 0
      CM.goto_cell = function(...)
        moved = moved + 1
        return goto_cell(...)
      end
      local rok, rerr = pcall(function()
        held[r.method](nil, r.reply)
        if r.then_method then
          if not held[r.then_method] then error(tag .. " the second call was not made", 0) end
          held[r.then_method](nil, r.then_reply)
        end
      end)
      CM.goto_cell = goto_cell
      if not rok then error(rerr, 0) end
      H.wait(300)
      chk(tag .. " the model took it", #o.nb.cells == r.cells(n_cells), ("%d -> %d"):format(n_cells, #o.nb.cells))
      chk(tag .. " the notebook is kept", NB.get(o.buf) == o.nb)
      chk(tag .. " its buffer stays unloaded", not vim.api.nvim_buf_is_loaded(o.buf))
      chk(tag .. " the window still shows the other notebook", vim.api.nvim_get_current_buf() == keep.buf)
      chk(tag .. " no open was sent", (RPC.stats.out.open or 0) == opens, ("%d -> %d"):format(opens, RPC.stats.out.open or 0))
      chk(tag .. " the selection does not move", moved == 0, tostring(moved))
      chk(tag .. " the action's callback is not run", ran == 0, tostring(ran))
      chk(tag .. " no warning or error", bad_since(n0) == "", bad_since(n0))
    end)
    J._nb_client = real
    chk(tag .. " ran", pok, tostring(perr))
    reset_world()
  end
end)

-- The quit saves the place of every notebook, and so does each write. The place
-- is the cursor of the window the notebook is in: the current one, else one in
-- this tab page, else one in another, of the windows that are not floating,
-- else a float the cursor went into with it (current or left, the plugin set
-- up from inside it too), never a picker's preview float: one opened on the
-- notebook without the cursor, or one that nvim_win_set_buf shows it in, which
-- fires its BufEnter with the float current but no WinEnter. One that no
-- window shows is where it left its last window: in the background ('hidden'
-- on), in another tab page, written by a :wa from another notebook (in the
-- window Neovim lends the write, whose cursor is on line 1), shown for a
-- moment in a preview float, or with the cells after it taken by a reply that
-- came after it left (on the last cell, as a window showing it would be). A
-- notebook closed with :bdelete or unloaded by a 'nohidden' switch saves its
-- place as it unloads, written or not, and the quit leaves that. One with no
-- place known keeps what its last save wrote. A :e! keeps the cursor where it
-- was, not where the last save left it. Written over, each reopened on its
-- first cell. A notebook opened in a float the cursor is in (a zen window over
-- the whole editor) by an :edit typed there, or read again there with :e!, has
-- that float for its window from the open on, though no BufEnter follows the
-- attach in a buffer that is current already: the fopen rounds (the float
-- current at the quit, the cursor back below it, a :w in it first) and
-- float-reread reopen at the line and column it was left on, as they did
-- before the plugin watched which window the cursor entered.
case("BD6 a notebook no window shows reopens where it was", function()
  local hidden0, store0, clients0, real = vim.o.hidden, vim.env.JUPYNVIM_CURSOR_STORE, J.clients, J._nb_client
  local CP = require("jupynvim.notebook.cursor_persist")
  local the_quit
  for _, au in ipairs(vim.api.nvim_get_autocmds({ event = "VimLeavePre" })) do
    if type(au.callback) == "function"
        and debug.getinfo(au.callback, "S").source:find("backend/commands.lua", 1, true) then
      the_quit = au.callback
    end
  end
  if not the_quit then error("BD6 the quit's autocmd was not found", 0) end
  local function flat(v) return (vim.inspect(v):gsub("%s+", " ")) end
  -- the place at line `line` (from 0) and column `col` of cell i of buf
  local function place(buf, i, line, col)
    local r = CM.ranges(buf)[i]
    return { idx = i, line = line or 0, col = col or 0,
      fp = vim.api.nvim_buf_get_lines(buf, r.start, r.start + 1, false)[1] }
  end
  -- The reply of `method` for nb comes when the returned function is called.
  local function later(nb, method)
    local reply
    J._nb_client = function(n)
      local inner = real(n)
      if n ~= nb then return inner end
      return setmetatable({
        call = function(_, m, params, cb)
          if m ~= method then return inner:call(m, params, cb) end
          return inner:call(m, params, function(...)
            local args = { n = select("#", ...), ... }
            reply = function() cb(unpack(args, 1, args.n)) end
          end)
        end,
      }, { __index = inner })
    end
    return function()
      H.wait(10000, function() return reply ~= nil end)
      J._nb_client = real
      if not reply then error("the reply of " .. method .. " did not come", 0) end
      reply()
    end
  end
  local function float_of(buf, enter)
    return vim.api.nvim_open_win(buf, enter, { relative = "editor", row = 2, col = 2, width = 80, height = 12 })
  end
  -- closed: closed before the quit; shown: still shown at the quit, so its
  -- reopen would read the place again at the :bdelete before it
  local rounds = {
    "bdelete", "nohidden", "never", "hidden", "tab", "tabs", "split", "zen", "float", "peek",
    "picker", "float-left", "late", "write-all", "gone", "unseen", "reread",
  }
  for _, round in ipairs(rounds) do
    reset_world()
    local tag = "BD6 " .. round
    local closed = round == "bdelete" or round == "nohidden" or round == "never"
    local shown = round == "tabs" or round == "split" or round == "zen" or round == "float-left"
    -- the notebook opened in a float the cursor goes into
    local in_float = round == "float" or round == "float-left" or round == "late"
    vim.env.JUPYNVIM_CURSOR_STORE = dir .. "/bd6_" .. round .. ".json"
    local fw
    local pok, perr = pcall(function()
      local a = open_nb("bd6_a_" .. round)
      local b = open_nb("bd6_b_" .. round)
      local key, other = vim.api.nvim_buf_get_name(a.buf), vim.api.nvim_buf_get_name(b.buf)
      vim.api.nvim_set_current_buf(a.buf)
      -- the cursor of the current window to line `line` (from 0), column `col` of cell i
      local function at_cell(i, line, col)
        vim.api.nvim_win_set_cursor(0, { CM.ranges(a.buf)[i].start + 1 + (line or 0), col or 0 })
        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = a.buf })
      end
      at_cell(3)
      local saved
      if round ~= "never" then
        vim.cmd("write")
        saved = CP.load(key)
        if not (saved and saved.last and saved.last.idx == 3) then
          error(tag .. " the save wrote no place: " .. vim.inspect(saved), 0)
        end
      end
      vim.bo[a.buf].modified = false
      vim.bo[b.buf].modified = false
      -- the place the store must hold at the quit, and what it is
      local want, what = nil, "the place it left"
      local function place_shown()
        if vim.api.nvim_get_current_buf() ~= a.buf then return {} end
        local c = vim.api.nvim_win_get_cursor(0)
        local i, r = CM.cell_idx_at(a.buf, c[1])
        return { idx = i, line = c[1] - 1 - r.start, col = c[2] }
      end
      local function there()
        local s = place_shown()
        return s.idx == want.idx and s.line == want.line and s.col == want.col
      end
      if round == "reread" then
        -- on to another line and column of another cell than the save's, and
        -- read again (:e!): the new notebook has the cursor where it was, as
        -- Neovim keeps it for a file
        at_cell(6, 1, 2)
        want = place(a.buf, 6, 1, 2)
        vim.cmd("edit!")
        H.wait(10000, function()
          local n = NB.get(a.buf)
          return n ~= nil and n ~= a.nb
        end)
        H.wait(1000, there)
        chk(tag .. " the read keeps the cursor where it was", there(), flat(place_shown()) .. " / " .. flat(want))
        return
      elseif round == "bdelete" or round == "never" then
        -- on to another line and column of another cell, then closed from
        -- the other notebook
        if round == "never" then at_cell(4) else at_cell(6, 1, 2) end
        want = round == "never" and place(a.buf, 4) or place(a.buf, 6, 1, 2)
        vim.api.nvim_set_current_buf(b.buf)
        vim.cmd("bdelete " .. a.buf)
      elseif round == "nohidden" then
        at_cell(2, 1, 3)
        want = place(a.buf, 2, 1, 3)
        vim.o.hidden = false
        vim.cmd("buffer " .. b.buf)
      elseif round == "gone" then
        -- the cursor on the last cell, which is deleted, answered in the background
        at_cell(#a.nb.cells)
        vim.o.hidden = true
        local answer = later(a.nb, "delete_cell")
        J.delete_cell(a.buf)
        vim.cmd("buffer " .. b.buf)
        answer()
        H.wait(300)
        if #a.nb.cells ~= 6 then error(tag .. " the cell was not deleted: " .. #a.nb.cells, 0) end
        want = place(a.buf, 6)
      elseif round == "split" then
        -- in two windows of this tab page, the cursor in the one Neovim lists
        -- second, as one command line that splits below and quits leaves it
        -- (a notebook keeps one window: the next turn of the loop closes the
        -- others, so nothing here waits)
        vim.cmd("split")
        local wins = vim.fn.win_findbuf(a.buf)
        if #wins ~= 2 then error(tag .. " the notebook is not in two windows", 0) end
        vim.api.nvim_set_current_win(wins[2])
        vim.api.nvim_win_set_cursor(wins[1], { CM.ranges(a.buf)[2].start + 1, 0 })
        at_cell(6, 1, 2)
        want, what = place(a.buf, 6, 1, 2), "the current window's place"
      elseif round == "tabs" then
        -- at cell 2 in the first tab page, on in the second, the quit from the
        -- other notebook's window in the second (for the same turn of the loop)
        at_cell(2)
        vim.cmd("tabnew")
        vim.api.nvim_set_current_buf(a.buf)
        at_cell(6, 1, 2)
        want, what = place(a.buf, 6, 1, 2), "the place in this tab page"
        vim.cmd("vsplit")
        vim.api.nvim_set_current_buf(b.buf)
      elseif round == "zen" then
        -- shown in its window and in a float the cursor went into (the
        -- notebook's buffer stays current: only the window changes), whose
        -- cursor the window's does not follow (for the same turn of the loop)
        fw = float_of(a.buf, true)
        at_cell(6, 1, 2)
        want, what = place(a.buf, 6, 1, 2), "the place in the float it went into"
      else
        if round == "peek" or round == "picker" then
          at_cell(4)
          want = place(a.buf, 4)
        elseif not in_float then
          -- the cursor goes on after the save: to cell 4, to another line
          -- and column of cell 6 in the background
          if round == "hidden" then at_cell(6, 1, 2) else at_cell(4) end
          want = round == "hidden" and place(a.buf, 6, 1, 2) or place(a.buf, 4)
        end
        vim.o.hidden = true
        if round == "tab" then
          vim.cmd("tabnew")
          vim.api.nvim_set_current_buf(b.buf)
        elseif round == "write-all" then
          -- a change in cell 2 (as a paste makes it), then :wa from b
          J.set_cell_content(a.buf, 2, { "x = 41  # changed", "print('ran', x)" })
          at_cell(4)
          if not vim.deep_equal(place(a.buf, 4), want) then error(tag .. " the change moved cell 4", 0) end
          vim.cmd("buffer " .. b.buf)
          if not vim.bo[a.buf].modified then error(tag .. " the change left the notebook unmodified", 0) end
          vim.cmd("wa")
          chk(tag .. " the write from the other notebook saves the place it left",
            vim.deep_equal((CP.load(key) or {}).last, want), flat(CP.load(key)))
        else
          vim.cmd("buffer " .. b.buf)
          if round == "unseen" then
            -- no place known: none of the paths above leaves a notebook so,
            -- the state is made by hand
            want, what = saved.last, "the place the save wrote"
            a.nb._left_at = nil
          elseif round == "float" then
            -- then opened in a float the cursor goes into (one that showed the
            -- other notebook, as :buffer in a float does it), moved on in it,
            -- and the float closed
            fw = float_of(b.buf, true)
            vim.cmd("buffer " .. a.buf)
            at_cell(6, 1, 2)
            want = place(a.buf, 6, 1, 2)
            vim.cmd("close")
          elseif round == "float-left" then
            -- the same float, the cursor then back in the window below and
            -- the float still open
            local below = vim.api.nvim_get_current_win()
            fw = float_of(b.buf, true)
            vim.cmd("buffer " .. a.buf)
            at_cell(6, 1, 2)
            want, what = place(a.buf, 6, 1, 2), "the place in the float the cursor left"
            vim.api.nvim_set_current_win(below)
          elseif round == "late" then
            -- the same float, with the plugin set up while the cursor is in
            -- it, as a load on demand from an :edit typed there does it: no
            -- WinEnter has said where the cursor went
            pcall(vim.api.nvim_del_augroup_by_name, "jupynvim_entered_win")
            J._entered_win = nil
            fw = float_of(b.buf, true)
            J.setup({ core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, log_level = "warn" })
            vim.cmd("buffer " .. a.buf)
            at_cell(6, 1, 2)
            want = place(a.buf, 6, 1, 2)
            vim.cmd("close")
          elseif round == "picker" then
            -- then previewed as Snacks' pickers show a loaded buffer (LazyVim's
            -- buffer, diagnostics and LSP pickers): a float made with a
            -- scratch buffer, nvim_win_set_buf to the notebook, which fires
            -- its BufEnter with the float current, the cursor on the item's
            -- place in cell 2, nvim_win_set_buf on to the next item's buffer,
            -- and the float closed
            local s1, s2 = vim.api.nvim_create_buf(false, true), vim.api.nvim_create_buf(false, true)
            fw = float_of(s1, false)
            vim.api.nvim_win_set_buf(fw, a.buf)
            vim.api.nvim_win_set_cursor(fw, { CM.ranges(a.buf)[2].start + 2, 1 })
            vim.api.nvim_win_set_buf(fw, s2)
            vim.api.nvim_win_close(fw, true)
            vim.api.nvim_buf_delete(s1, { force = true })
            vim.api.nvim_buf_delete(s2, { force = true })
          elseif round == "peek" then
            -- then shown in a float the cursor does not go into, at line 1, as
            -- a picker previews a buffer drawn again in the background (its
            -- '" mark gone): the preview moves on to another buffer, and
            -- shown again, closes
            fw = float_of(a.buf, false)
            vim.api.nvim_win_set_cursor(fw, { 1, 0 })
            vim.api.nvim_win_set_buf(fw, b.buf)
            vim.api.nvim_win_set_buf(fw, a.buf)
            vim.api.nvim_win_set_cursor(fw, { 1, 0 })
            vim.api.nvim_win_close(fw, true)
          end
        end
      end
      if closed == vim.api.nvim_buf_is_loaded(a.buf) then error(tag .. " the notebook is not as the round needs", 0) end
      if shown ~= (vim.fn.bufwinid(a.buf) ~= -1) then error(tag .. " the notebook is not as the round needs", 0) end
      -- what its unload wrote
      local unloaded = closed and CP.load(key)
      local other_shows = #vim.fn.win_findbuf(b.buf) > 0
      -- the quit's own autocmd; its backends stay up for the reopen below
      J.clients = {}
      the_quit()
      J.clients, J._leaving = clients0, nil
      chk(tag .. " the store holds " .. what, vim.deep_equal((CP.load(key) or {}).last, want),
        flat(CP.load(key)) .. " / " .. flat(want))
      if closed then
        chk(tag .. " the quit leaves what the unload wrote", vim.deep_equal(CP.load(key), unloaded), flat(CP.load(key)))
      end
      chk(tag .. " the quit writes the place of " .. (other_shows and "a notebook that shows" or "the other, in the background"),
        (CP.load(other) or {}).last ~= nil, flat(CP.load(other)))
      -- a notebook still shown would save its place again at the :bdelete
      if shown then return end
      if not closed then
        pcall(vim.cmd, "silent! tabonly")
        -- a :wa's save is answered before the file is read again
        H.wait(10000, function() return not vim.bo[a.buf].modified or round == "gone" end)
        vim.cmd("bdelete! " .. a.buf)
      end
      vim.cmd("edit " .. vim.fn.fnameescape(a.path))
      H.wait(10000, function()
        local n = NB.get(a.buf)
        return n ~= nil and n ~= a.nb
      end)
      H.wait(1000, there)
      chk(tag .. " the reopened notebook has its cursor at that place", there(),
        flat(place_shown()) .. " / " .. flat(want))
    end)
    if fw then pcall(vim.api.nvim_win_close, fw, true) end
    J.clients, J._leaving, J._nb_client = clients0, nil, real
    vim.o.hidden = hidden0
    pcall(vim.cmd, "silent! tabonly")
    chk(tag .. " ran", pok, tostring(perr))
    reset_world()
  end

  -- The notebook opened by an :edit typed in a float the cursor is in, a
  -- zen-shaped one over the whole editor (zen-mode.nvim, Snacks zen), moved on
  -- to cell 4, line 2, column 2 there. The buffer is current in that float
  -- before the open attaches its autocmds, so no BufEnter follows the attach:
  -- the open itself says which window is the notebook's own.
  --   fopen-stay  the float is current at the quit
  --   fopen-left  the cursor is back in the window below it, the float open
  --   fopen-w     a :w typed in the float first, then the quit
  --   float-reread the notebook shown in the float by :buffer (a BufEnter
  --               there), read again with :e! (a new notebook model, which
  --               the open makes in a buffer that is current already), the
  --               cursor on to cell 6, then the quit
  -- Each is quit through the quit's own autocmd, the notebook then closed (the
  -- float with it) and read again with the store as the quit left it: what a
  -- new editor finds.
  local function zen_float(buf, enter)
    return vim.api.nvim_open_win(buf, enter,
      { relative = "editor", row = 0, col = 0, width = vim.o.columns, height = vim.o.lines - 2 })
  end
  for _, round in ipairs({ "fopen-stay", "fopen-left", "fopen-w", "float-reread" }) do
    reset_world()
    local tag = "BD6 " .. round
    local store = dir .. "/bd6_" .. round .. ".json"
    vim.env.JUPYNVIM_CURSOR_STORE = store
    local fw
    local pok, perr = pcall(function()
      local b = open_nb("bd6_b_" .. round)
      -- cell 4 with two source lines, so that its line 2 is one to be kept
      local path = dir .. "/bd6_a_" .. round .. ".ipynb"
      local model = H.fixture_model()
      model.cells[4].source = "print('third')\nprint('fourth')"
      local f = assert(io.open(path, "wb"))
      f:write(H.json_sorted(H.file_form(model)))
      f:close()
      local main = vim.api.nvim_get_current_win()
      vim.bo[b.buf].modified = false
      local abuf, anb
      if round == "float-reread" then
        -- opened in the window below, the float showing the other notebook,
        -- then the notebook shown in the float by :buffer
        abuf = J.open(path)
        anb = abuf and NB.get(abuf)
        if not anb then error(tag .. " the notebook did not open", 0) end
        vim.bo[abuf].modified = false
        vim.api.nvim_set_current_buf(b.buf)
        fw = zen_float(b.buf, true)
        vim.cmd("buffer " .. abuf)
      else
        fw = zen_float(b.buf, true)
        vim.cmd("edit " .. vim.fn.fnameescape(path))
        H.wait(10000, function()
          abuf = vim.api.nvim_get_current_buf()
          anb = NB.get(abuf)
          return anb ~= nil and abuf ~= b.buf
        end)
        if not anb or abuf == b.buf then error(tag .. " the notebook did not open in the float", 0) end
      end
      local key = vim.api.nvim_buf_get_name(abuf)
      if vim.api.nvim_get_current_win() ~= fw or vim.fn.bufwinid(abuf) ~= fw or #vim.fn.win_findbuf(abuf) ~= 1
          or vim.api.nvim_win_get_buf(main) ~= b.buf then
        error(tag .. " the notebook is not shown in the float alone: " .. flat(vim.fn.win_findbuf(abuf)), 0)
      end
      -- the second line of cell 4, column 2, in the float
      vim.api.nvim_win_set_cursor(fw, { CM.ranges(abuf)[4].start + 2, 2 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = abuf })
      local want = place(abuf, 4, 1, 2)
      local function place_at(win)
        local c = vim.api.nvim_win_get_cursor(win)
        local i, r = CM.cell_idx_at(abuf, c[1])
        return { idx = i, line = c[1] - 1 - r.start, col = c[2] }
      end
      if round == "float-reread" then
        vim.cmd("edit!")
        H.wait(10000, function()
          local n = NB.get(abuf)
          return n ~= nil and n ~= anb
        end)
        anb = NB.get(abuf)
        if anb == nil or vim.api.nvim_win_get_buf(fw) ~= abuf then
          error(tag .. " the read did not end in a notebook in the float", 0)
        end
        -- on to cell 6, line 2, column 2 in the float, as the notebook it read
        -- now has it
        vim.api.nvim_win_set_cursor(fw, { CM.ranges(abuf)[6].start + 2, 2 })
        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = abuf })
        want = place(abuf, 6, 1, 2)
      elseif round == "fopen-left" then
        vim.api.nvim_set_current_win(main)
      elseif round == "fopen-w" then
        vim.cmd("write")
        chk(tag .. " the write saves the place in the float", vim.deep_equal((CP.load(key) or {}).last, want),
          flat(CP.load(key)) .. " / " .. flat(want))
      end
      if (vim.api.nvim_get_current_win() == fw) ~= (round ~= "fopen-left") then
        error(tag .. " the cursor is not where the round needs it", 0)
      end
      J.clients = {}
      the_quit()
      J.clients, J._leaving = clients0, nil
      chk(tag .. " the store holds the place in the float", vim.deep_equal((CP.load(key) or {}).last, want),
        flat(CP.load(key)) .. " / " .. flat(want))
      -- what a new editor reads is what the quit left, whatever closing the
      -- notebook in this one writes after it
      local left = vim.fn.readfile(store, "b")
      pcall(vim.api.nvim_win_close, fw, true)
      fw = nil
      H.wait(10000, function() return not vim.bo[abuf].modified end)
      vim.cmd("bdelete! " .. abuf)
      vim.fn.writefile(left, store, "b")
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      H.wait(10000, function()
        local n = NB.get(abuf)
        return n ~= nil and n ~= anb
      end)
      local function there()
        if vim.api.nvim_get_current_buf() ~= abuf then return false end
        return vim.deep_equal(place_at(0), { idx = want.idx, line = want.line, col = want.col })
      end
      H.wait(1000, there)
      chk(tag .. " the reopened notebook has its cursor at that place", there(),
        vim.api.nvim_get_current_buf() == abuf and flat(place_at(0)) or "another buffer")
    end)
    if fw then pcall(vim.api.nvim_win_close, fw, true) end
    J.clients, J._leaving, J._nb_client = clients0, nil, real
    pcall(vim.cmd, "silent! tabonly")
    chk(tag .. " ran", pok, tostring(perr))
    reset_world()
  end
  vim.env.JUPYNVIM_CURSOR_STORE = store0
end)

-- :JupynvimReset reloads what is open. A notebook closed with :bdelete is not
-- reopened, or it would take the window; one 'nohidden' unloaded is still on
-- the buffer list and comes back, and so does one shown but off the list.
case("BD7 :JupynvimReset leaves a closed notebook closed", function()
  local hidden0 = vim.o.hidden
  local function at(o)
    local n = vim.fn.bufnr(o.path)
    return n > 0 and NB.get(n) or nil
  end
  for _, round in ipairs({ "bdelete", "nohidden", "nobuflisted" }) do
    reset_world()
    local tag = "BD7 " .. round
    local entered, au = {}, nil
    local pok, perr = pcall(function()
      local a = open_nb("bd7_a_" .. round)
      local b = open_nb("bd7_b_" .. round)
      chk(tag .. " both kernels start", wait_kernel(a.nb) and wait_kernel(b.nb),
        tostring(a.nb.kernel_error) .. " / " .. tostring(b.nb.kernel_error))
      vim.bo[a.buf].modified = false
      vim.bo[b.buf].modified = false
      vim.api.nvim_set_current_buf(a.buf)
      if round == "bdelete" then
        vim.api.nvim_set_current_buf(b.buf)
        vim.cmd("bdelete " .. a.buf)
      elseif round == "nohidden" then
        vim.o.hidden = false
        vim.cmd("buffer " .. b.buf)
      else
        -- shown, and taken off the buffer list by hand
        vim.cmd("setlocal nobuflisted")
      end
      if (round == "nobuflisted") ~= vim.api.nvim_buf_is_loaded(a.buf) then
        error(tag .. " the notebook is not as the round needs", 0)
      end
      local n0, opens = #notes, RPC.stats.out.open or 0
      -- every buffer a window is given while the reset runs, whatever order it
      -- reopens the notebooks in
      au = vim.api.nvim_create_autocmd("BufWinEnter", {
        callback = function(args) entered[#entered + 1] = vim.fs.basename(vim.api.nvim_buf_get_name(args.buf)) end,
      })
      vim.cmd("JupynvimReset")
      chk(tag .. " the notebook that shows is reopened", H.wait(10000, function()
        local nb = at(b)
        return nb ~= nil and nb ~= b.nb
      end))
      H.wait(600)
      vim.api.nvim_del_autocmd(au)
      au = nil
      if round == "bdelete" then
        chk(tag .. " the closed notebook stays closed", at(a) == nil and vim.fn.bufnr(a.path) == -1,
          tostring(vim.fn.bufnr(a.path)))
        chk(tag .. " it never takes a window", not vim.tbl_contains(entered, vim.fs.basename(a.path)),
          table.concat(entered, " "))
        chk(tag .. " one open was sent", (RPC.stats.out.open or 0) == opens + 1,
          ("%d -> %d"):format(opens, RPC.stats.out.open or 0))
        -- the end state; which notebook a reopen of both would leave shown
        -- depends on the order, the check above does not
        chk(tag .. " the window shows the other notebook", vim.api.nvim_get_current_buf() == vim.fn.bufnr(b.path),
          vim.fn.expand("%:t"))
      else
        chk(tag .. " the notebook " .. (round == "nohidden" and "on the buffer list" or "off the buffer list")
          .. " comes back", at(a) ~= nil and at(a) ~= a.nb)
        chk(tag .. " and is on the list", vim.fn.buflisted(a.path) == 1)
        chk(tag .. " two opens were sent", (RPC.stats.out.open or 0) == opens + 2,
          ("%d -> %d"):format(opens, RPC.stats.out.open or 0))
      end
      chk(tag .. " no warning or error", bad_since(n0) == "", bad_since(n0))
      for _, o in ipairs({ a, b }) do
        if at(o) then wait_kernel(at(o)) end
      end
    end)
    if au then pcall(vim.api.nvim_del_autocmd, au) end
    vim.o.hidden = hidden0
    chk(tag .. " ran", pok, tostring(perr))
    reset_world()
  end
end)

-- ── R49: cell undo and redo meet the restart ────────────────────────────────
-- What the editor keeps for a notebook stands after a restore as after an open:
-- the cell undo and redo stacks (lua/jupynvim/notebook/cellmode.lua) live in the
-- editor, and the restore only gives the session a new backend. Five rounds,
-- each its own notebook (a markdown cell and two code cells) and its own crash:
--   delete    dd on cell 2, SIGKILL, and after the restore u brings the cell
--             back, <C-r> deletes it again, u once more and :w: the file holds
--             the three cells in their order with their sources
--   four ops  an add, a delete, a move and a paste before the crash (one entry
--             of each kind on the stack), and after the restore four u walk
--             back to the first cell list, four <C-r> forward to the last one,
--             :w writes it and four u walk back again
--   redo      two operations taken back by u before the crash: the redo stack
--             of the dead backend's session is the editor's, so two <C-r> after
--             the restore do them again
--   in flight  a dd typed in the turn of the kill: the new backend makes the
--             delete, and u, <C-r> and :w follow as for any other
--   both      a delete before the crash and an add after the restore: u undoes
--             the add and then the delete made before the crash, <C-r> the two
--             again
-- The cell u re-inserts is a new cell: it has a new id and no output.
case("R49 cell undo and redo after a restore", function()
  local function round(tag, run)
    reset_world()
    local m = H.fixture_model()
    m.cells = { m.cells[1], m.cells[2], m.cells[3] }          -- md, c1, c2
    local o = open_nb("r49_" .. tag:gsub("%s", "_"), { model = m })
    local b = o.buf
    local n0 = #notes
    local t = "R49 " .. tag .. " "
    chk(t .. "the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
    local function sources()
      local out = {}
      for _, c in ipairs(o.nb.cells) do out[#out + 1] = c.source end
      return out
    end
    -- a cell operation asked for has landed or was refused; then the keys of a user in command mode
    local function settle()
      H.wait(3000, function() return (J._cellops[b] or 0) == 0 end)
      H.wait(60)
    end
    local function key(keys, times)
      for _ = 1, times or 1 do
        pcall(vim.cmd, "normal " .. keys)
        settle()
      end
    end
    local function select_nth(n)
      vim.api.nvim_set_current_win(o.win)
      vim.api.nvim_win_set_cursor(0, { CM.ranges(b)[n].start + 1, 0 })
      CM.enter_command(b)
    end
    local function crash()
      local rec = { pid = J.client.pid, kernels = H.kernel_pids(J.client.pid) }
      kernels_of(rec)
      vim.uv.kill(rec.pid, "sigkill")
      chk(t .. "the notebook is restored by a new backend", H.wait(20000, function() return done(o.nb) end),
        tostring(o.nb.detached) .. " " .. notice_of(o.nb))
      return rec
    end
    local function same(name, got, want)
      chk(t .. name, vim.deep_equal(got, want), vim.inspect(got) .. " vs " .. vim.inspect(want))
    end
    -- the file :w writes: each cell's source, in order
    local function written()
      local wok, werr = pcall(vim.cmd, "silent write")
      chk(t .. ":w returns without an error", wok, tostring(werr))
      local doc = decode_file(o.path)
      local out = {}
      for _, c in ipairs(doc and doc.cells or {}) do out[#out + 1] = src_of(c) end
      chk(t .. "the buffer is not modified", not vim.bo[b].modified)
      return out, doc
    end
    local ok, err = pcall(run, { o = o, sources = sources, key = key, select = select_nth, crash = crash,
      same = same, written = written, settle = settle, t = t,
      -- the file's sources of the fixture's three cells
      want = { m.cells[1].source, m.cells[2].source, m.cells[3].source } })
    chk(t .. "ran", ok, tostring(err))
    chk(t .. "no error", errors_since(n0) == "", errors_since(n0))
    reset_world()
  end

  round("delete", function(r)
    local ed, want = r.sources(), r.want   -- the editor's sources: a data image of the markdown cell is a stand-in there
    r.select(2)
    r.key("dd")
    r.same("dd took cell 2", r.sources(), { ed[1], ed[3] })
    local rec = r.crash()
    r.same("the restore kept the editor's cells", r.sources(), { ed[1], ed[3] })
    r.select(1)
    r.key("u")
    r.same("u brings cell 2 back, at its place, with its text", r.sources(), ed)
    r.key(vim.keycode("<C-r>"))
    r.same("<C-r> deletes it again", r.sources(), { ed[1], ed[3] })
    r.key("u")
    r.same("u once more brings it back", r.sources(), ed)
    chk(r.t .. "the cell u brought back is a code cell", r.o.nb.cells[2] and r.o.nb.cells[2].cell_type == "code",
      tostring(r.o.nb.cells[2] and r.o.nb.cells[2].cell_type))
    local file, doc = r.written()
    r.same("the file has the three cells in their order, with their sources", file, want)
    chk(r.t .. "the file keeps the ids of the cells u did not touch",
      doc and doc.cells[1].id == "md" and doc.cells[3].id == "c2", "")
    H.wait(20000, function() return r.o.nb.kernel_started == true end)
    H.stop_orphans(rec.kernels)
  end)

  round("four ops", function(r)
    local ed, want = r.sources(), r.want
    r.select(1); r.key("b")                              -- ed1, "", ed2, ed3
    r.select(3); r.key("dd")                             -- ed1, "", ed3
    r.select(1); J.move_cell(r.o.buf, 1); r.settle()     -- "", ed1, ed3
    CM.enter_command(r.o.buf)
    r.select(3); r.key("yy"); r.key("p")                 -- "", ed1, ed3, ed3
    local last = { "", ed[1], ed[3], ed[3] }
    r.same("the four operations", r.sources(), last)
    local rec = r.crash()
    r.same("the restore kept the editor's cells", r.sources(), last)
    r.key("u", 4)
    r.same("four u walk back to the first cell list", r.sources(), ed)
    r.key(vim.keycode("<C-r>"), 4)
    r.same("four <C-r> walk forward to the last one", r.sources(), last)
    local file = r.written()
    r.same("the file has the last cell list", file, { "", want[1], want[3], want[3] })
    r.key("u", 4)
    r.same("and four u walk back again", r.sources(), ed)
    H.stop_orphans(rec.kernels)
  end)

  round("redo", function(r)
    local ed, want = r.sources(), r.want
    r.select(1); r.key("b")                              -- ed1, "", ed2, ed3
    r.select(3); r.key("dd")                             -- ed1, "", ed3
    local last = r.sources()
    r.key("u", 2)
    r.same("two u before the crash", r.sources(), ed)
    local rec = r.crash()
    r.same("the restore kept the editor's cells", r.sources(), ed)
    r.select(1)
    r.key(vim.keycode("<C-r>"), 2)
    r.same("two <C-r> after the restore do the two operations again", r.sources(), last)
    local file = r.written()
    r.same("the file has them", file, { want[1], "", want[3] })
    H.stop_orphans(rec.kernels)
  end)

  round("in flight", function(r)
    local ed, want = r.sources(), r.want
    r.select(2)
    -- the delete is asked for and not answered when the backend dies
    pcall(vim.cmd, "normal dd")
    local rec = r.crash()
    r.settle()
    r.same("the delete in flight is made by the new backend", r.sources(), { ed[1], ed[3] })
    r.select(1)
    r.key("u")
    r.same("u brings the cell back", r.sources(), ed)
    r.key(vim.keycode("<C-r>"))
    r.same("<C-r> deletes it again", r.sources(), { ed[1], ed[3] })
    r.key("u")
    local file = r.written()
    r.same("the file has the three cells in their order", file, want)
    H.stop_orphans(rec.kernels)
  end)

  round("both sides", function(r)
    local ed, want = r.sources(), r.want
    r.select(2); r.key("dd")                             -- ed1, ed3
    local rec = r.crash()
    r.select(1); r.key("b")                              -- ed1, "", ed3
    local last = { ed[1], "", ed[3] }
    r.same("an add after the restore", r.sources(), last)
    r.key("u")
    r.same("u takes the add back", r.sources(), { ed[1], ed[3] })
    r.key("u")
    r.same("u again brings back the cell the delete before the crash took", r.sources(), ed)
    r.key(vim.keycode("<C-r>"))
    r.same("<C-r> deletes that cell again", r.sources(), { ed[1], ed[3] })
    r.key(vim.keycode("<C-r>"))
    r.same("a second <C-r> adds the cell again", r.sources(), last)
    local file = r.written()
    r.same("the file has the cells in their order", file, { want[1], "", want[3] })
    H.stop_orphans(rec.kernels)
  end)
end)

-- ── R50: the images an open left in the backend, after a crash (F36) ─────────
-- An open with stand-ins leaves each image member no window came near as its
-- box and its sum in the editor's model (Image.is_lazy); its bytes are only
-- in the backend that opened it and in the file. The restore after a crash
-- and the editor's own writer read each one back from the file, so a :w
-- after a crash keeps every image. The 40 plots of image_measure.py nb-open
-- (48 KB each, far over the inline size) and one small image (pal.png, sent
-- with its member inline) in a 20 row window:
--   R50 (a) SIGKILL, after the restore :w: every image member of the file
--       equals the original's; (b) jump to the last plot: its bytes arrive
--       within 10 s (a fetch from the restored session), SIGKILL again, :w:
--       equal; (c) the guard trips (no backend), :w through the editor's
--       writer: equal, and no line of images left out; then a far plot
--       scrolled to while no backend runs fails its fetch, and after
--       :JupynvimRecover its bytes arrive (the restore gives the editor's
--       stand-ins their places in the new session, which arms a failed
--       fetch again); (d) the nbformat 4.4 copy with no ids, a cell inserted
--       above cell 3 and saved through the backend, the guard trips, :w:
--       equal
--   R50e the notebook on a remote alias (a local backend behind a fake ssh):
--       the restore and :w, then the guard trips and :w writes the remote
--       file itself over the ssh channel (the remote body's tree): equal
--   R50f one real PNG and every member of an image type that is no image (a
--       base64 of no image, of bytes that are no UTF-8, with its padding cut,
--       with a stray bit, texts that start like GIF, WebP or BMP bytes, an
--       object, a list with a number, a number): after a restore and after
--       the writer, every member of the file is the original's
--   R50g on a real kernel with ipywidgets: a saved Output widget with an
--       image, an image in cell and notebook metadata, and a live Output
--       widget showing an image (interact): the editor holds them as bytes;
--       after a restore and after the writer each is the file's text again
--       (never ""), the writer's file is UTF-8 and JSON, and the backend
--       opens it
do
  local Image = require("jupynvim.notebook.image")
  local Fetch = require("jupynvim.notebook.image_fetch")
  local W = require("jupynvim.notebook.widgets")
  local FIXI = vim.fn.fnamemodify("tests/fixtures/images", ":p"):gsub("/$", "")
  local STATE = "application/vnd.jupyter.widget-state+json"
  local VIEW = "application/vnd.jupyter.widget-view+json"
  local LIMIT0 = J._crash_limit
  -- the guard tripped: nothing restarts the notebook by itself
  local function blocked(nb) return nb.detached ~= nil and nb.detached.blocked == true end

  local function brief(x)
    if type(x) == "string" then return #x .. " bytes " .. vim.inspect(x:sub(1, 16)) end
    return vim.inspect(x, { newline = " ", indent = "" })
  end
  local function strip(x) return type(x) == "string" and (x:gsub("%s", "")) or x end
  local function rdb(path)
    local f = assert(io.open(path, "rb"))
    local s = f:read("*a")
    f:close()
    return s
  end
  local function wr(path, s)
    local f = assert(io.open(path, "wb"))
    f:write(s)
    f:close()
  end

  -- A python with Pillow, for image_measure.py nb-open: the harness's, the
  -- kernel's, then every python3 on PATH; isolated (-I) when it has Pillow so.
  local function pil_python()
    local list = {}
    for _, p in pairs({ vim.env.JUPYNVIM_TEST_VKITTY_PYTHON or false, vim.env.JNV_KERNEL_PYTHON or false,
                        H.kernel_python() or false }) do
      if p then list[#list + 1] = p end
    end
    for d in (vim.env.PATH or ""):gmatch("[^:]+") do list[#list + 1] = d .. "/python3" end
    for _, iso in ipairs({ true, false }) do
      for _, p in ipairs(list) do
        if type(p) == "string" and p ~= "" and vim.fn.executable(p) == 1 then
          vim.fn.system(iso and { p, "-I", "-c", "import PIL" } or { p, "-c", "import PIL" })
          if vim.v.shell_error == 0 then return p, iso end
        end
      end
    end
  end

  -- The notebook of n plots (image_measure.py nb-open), written as Jupyter
  -- writes it, with one cell more holding pal.png (941 bytes: sent inline);
  -- with opts.noids the nbformat 4.4 form with no cell ids.
  local function plots_nb(name, n, opts)
    local py, iso = pil_python()
    if not py then error("no python with Pillow for image_measure.py nb-open", 0) end
    local path = dir .. "/" .. name .. ".ipynb"
    local argv = { py }
    if iso then argv[#argv + 1] = "-I" end
    vim.list_extend(argv, { "-B", vim.fn.fnamemodify("tests/lib/outputs/image_measure.py", ":p"), "nb-open", path,
      FIXI, tostring(n), "plots", name })
    local out = vim.fn.system(argv)
    if vim.v.shell_error ~= 0 then error("image_measure.py nb-open: " .. out, 0) end
    local fix = { py }
    if iso then fix[#fix + 1] = "-I" end
    vim.list_extend(fix, { "-c", [[
import base64, json, sys
p, pal, noids = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
nb = json.load(open(p, encoding="utf-8"))
b = base64.b64encode(open(pal, "rb").read()).decode() + "\n"
nb["cells"].append({"cell_type": "code", "execution_count": len(nb["cells"]) + 1, "id": "c%d" % (len(nb["cells"]) + 1),
    "metadata": {}, "outputs": [{"data": {"image/png": b, "text/plain": ["<IPython.core.display.Image object>"]},
    "metadata": {}, "output_type": "display_data"}], "source": ["show(pal)"]})
if noids:
    nb["nbformat_minor"] = 4
    for c in nb["cells"]:
        c.pop("id", None)
open(p, "w", encoding="utf-8", newline="\n").write(json.dumps(nb, indent=1, sort_keys=True, ensure_ascii=False) + "\n")
]], path, FIXI .. "/pal.png", (opts and opts.noids) and "1" or "0" })
    out = vim.fn.system(fix)
    if vim.v.shell_error ~= 0 then error("the small cell: " .. out, 0) end
    return path
  end

  -- Opens the notebook at path in the current window, in a window of 20 rows.
  local function open_path(path, opts)
    local n0 = #notes
    local buf = J.open(path, opts)
    H.wait(30000, function() return buf ~= nil and NB.get(buf) ~= nil end)
    local nb = buf and NB.get(buf)
    if not nb then error("the notebook " .. path .. " did not open: " .. all_since(n0), 0) end
    local win = vim.api.nvim_get_current_win()
    pcall(vim.api.nvim_win_set_height, win, 20)
    return { path = path, buf = buf, nb = nb, win = win }
  end

  local function lazy_count(nb)
    local n = 0
    for _, c in ipairs(nb.cells) do
      for _, o in ipairs(c.outputs or {}) do
        for _, v in pairs(type(o.data) == "table" and o.data or {}) do
          if Image.is_lazy(v) then n = n + 1 end
        end
      end
    end
    return n
  end

  -- Until no fetch is in flight and the number of stand-ins holds still.
  local function settle(nb, ms)
    local last, calm = -1, 0
    return H.wait(ms or 20000, function()
      local n = lazy_count(nb)
      if next(Fetch._inflight) == nil and n == last then calm = calm + 1 else calm = 0 end
      last = n
      return calm >= 30
    end)
  end

  -- Every image member of the file at path, in file order: { where, value }.
  local function image_members(path)
    local s = H.read(path)
    if not s then return nil, "no file" end
    local ok, doc = pcall(vim.json.decode, s)
    if not ok then return nil, "not JSON: " .. tostring(doc) end
    local t = {}
    for ci, c in ipairs(doc.cells or {}) do
      for k, o in ipairs(c.outputs or {}) do
        if type(o.data) == "table" then
          local mimes = {}
          for m in pairs(o.data) do if m:match("^image/") then mimes[#mimes + 1] = m end end
          table.sort(mimes)
          for _, m in ipairs(mimes) do
            t[#t + 1] = { where = ("cell %d (%s) output %d %s"):format(ci, tostring(c.id), k, m), value = o.data[m] }
          end
        end
      end
    end
    return t
  end
  -- Whether b holds a's members, value for value (nil and why when not).
  local function same_members(a, b)
    if not a or not b then return false, "a file could not be read" end
    if #a ~= #b then return false, ("%d image members against the original's %d"):format(#b, #a) end
    for i = 1, #a do
      if not vim.deep_equal(a[i].value, b[i].value) then
        return false, ("%s: %s against the original %s"):format(b[i].where, brief(b[i].value), brief(a[i].value))
      end
    end
    return true
  end

  local function wait_restored(nb, ms)
    return H.wait(ms or 60000, function() return done(nb) end)
  end
  local function write_in(o)
    vim.api.nvim_set_current_win(o.win)
    vim.cmd("write")
  end
  -- the bytes of the member at the place of an image of the original file
  local function file_bytes(members, i) return vim.base64.decode(strip(members[i].value)) end

  -- The world R50 runs in: the image pipeline of a kitty terminal, a 20 row
  -- window; everything put back after.
  -- (a case that tripped the guard leaves stubs standing in for its backends:
  -- they go, and the next open starts a backend)
  local function unblock()
    for alias, cl in pairs(J.clients or {}) do
      if cl.blocked then J.clients[alias] = nil end
    end
    if J.client and J.client.blocked then J.client = nil end
    J._blocked, J._lifted_stubs, J._crash_log = {}, {}, {}
  end
  local function in_r50(fn)
    reset_world()
    stop_backends()
    unblock()
    local term0, lines0, limit0 = vim.env.TERM, vim.o.lines, J._crash_limit
    vim.env.TERM = "xterm-kitty"
    vim.o.lines = 22
    local ok, err = pcall(fn)
    vim.env.TERM, J._crash_limit = term0, limit0
    reset_world()
    stop_backends()
    unblock()
    vim.o.lines = lines0
    if not ok then error(err, 0) end
  end

  -- Scrolls the window so that cell i is at its top, and asks for the images in view.
  local function scroll_to(o, i)
    vim.api.nvim_set_current_win(o.win)
    local r = CM.ranges(o.buf)[i]
    vim.api.nvim_win_set_cursor(o.win, { r.start + 1, 0 })
    vim.cmd("normal! zt")
    pcall(Image.sync_view)
  end
  local function entry_of(o, i)
    return Image._registry.entries[Image.output_key(Image.output_owner(o.buf, o.nb.cells[i].id), 1)]
  end

  case("R50 the plots an open never fetched come back from the file after a crash", function()
    in_r50(function()
      local path = plots_nb("r50", 40)
      local orig = image_members(path)
      chk("R50 the notebook has 41 image members", orig ~= nil and #orig == 41, orig and #orig or "none")
      local o = open_path(path)
      chk("R50 the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
      settle(o.nb)
      local lazy0 = lazy_count(o.nb)
      info(("R50 the model holds %d stand-ins in a window of %d rows"):format(lazy0, vim.api.nvim_win_get_height(o.win)))
      chk("R50 the plots past the first screen are stand-ins", lazy0 >= 30, tostring(lazy0))
      chk("R50 the small image is held as its bytes (it came inline)",
        o.nb.cells[41].outputs[1].data["image/png"] == file_bytes(orig, 41))

      -- (a) the restore, then :w through the new backend
      set_source(o.nb, "c1", "# cell 1 edited\nshow(1)")
      J._sync_model(o.nb)
      local n0 = #notes
      local rec = strike("sigkill")
      kernels_of(rec)
      chk("R50 (a) the notebook is restored", wait_restored(o.nb), notice_of(o.nb))
      write_in(o)
      local ok, why = same_members(orig, image_members(path))
      chk("R50 (a) after the restore :w keeps every image member as the file had it", ok, why)
      chk("R50 (a) and wrote the edit", (H.read(path) or ""):find("# cell 1 edited", 1, true) ~= nil)
      chk("R50 (a) no warning or error since the kill", bad_since(n0) == "", bad_since(n0))

      -- (b) the last plot, never fetched: from the restored session
      chk("R50 (b) the last plot is still a stand-in", Image.is_lazy(o.nb.cells[40].outputs[1].data["image/png"]))
      scroll_to(o, 40)
      local landed = H.wait(10000, function() return type(o.nb.cells[40].outputs[1].data["image/png"]) == "string" end)
      chk("R50 (b) jumped to, the last plot's bytes arrive within 10 s and are the file's",
        landed and o.nb.cells[40].outputs[1].data["image/png"] == file_bytes(orig, 40),
        brief(o.nb.cells[40].outputs[1].data["image/png"]))
      local e40 = entry_of(o, 40)
      chk("R50 (b) its entry holds them", e40 ~= nil and e40.lazy == nil, e40 and tostring(e40.lazy) or "no entry")
      n0 = #notes
      rec = strike("sigkill")
      kernels_of(rec)
      chk("R50 (b) restored after a second crash", wait_restored(o.nb), notice_of(o.nb))
      write_in(o)
      ok, why = same_members(orig, image_members(path))
      chk("R50 (b) after the second restore :w keeps every image member", ok, why)
      chk("R50 (b) no warning or error since the kill", bad_since(n0) == "", bad_since(n0))

      -- (c) no backend: the editor's writer reads them from the file
      J._crash_limit = 1
      n0 = #notes
      rec = strike("sigkill")
      kernels_of(rec)
      chk("R50 (c) the guard trips", H.wait(20000, function() return blocked(o.nb) end), notice_of(o.nb))
      local lazy_c = lazy_count(o.nb)
      chk("R50 (c) the model still holds stand-ins", lazy_c > 0, tostring(lazy_c))
      local n_w = #notes
      write_in(o)
      ok, why = same_members(orig, image_members(path))
      chk("R50 (c) :w with no backend keeps every image member", ok, why)
      chk("R50 (c) and says nothing of images left out", not all_since(n_w):find("left out", 1, true), all_since(n_w))
      -- a far plot scrolled to while no backend runs: its fetch fails, and
      -- after :JupynvimRecover it arrives
      local far
      for i = 39, 1, -1 do
        if Image.is_lazy(o.nb.cells[i].outputs[1].data["image/png"]) then far = i; break end
      end
      chk("R50 (c) a far plot is still a stand-in", far ~= nil)
      if far then
        scroll_to(o, far)
        local failed = H.wait(10000, function() local e = entry_of(o, far); return e ~= nil and e.failed ~= nil end)
        chk("R50 (c) its fetch with no backend fails", failed, vim.inspect(entry_of(o, far), { depth = 1 }))
        J._crash_limit = LIMIT0
        J.recover()
        chk("R50 (c) :JupynvimRecover restores the notebook", wait_restored(o.nb), notice_of(o.nb))
        pcall(Image.sync_view)
        landed = H.wait(10000, function() return type(o.nb.cells[far].outputs[1].data["image/png"]) == "string" end)
        chk("R50 (c) after the restore the far plot's bytes arrive within 10 s and are the file's",
          landed and o.nb.cells[far].outputs[1].data["image/png"] == file_bytes(orig, far),
          brief(o.nb.cells[far].outputs[1].data["image/png"]))
      end
      H.stop_orphans(rec.kernels)

      -- (d) the nbformat 4.4 copy with no ids, a cell inserted and saved
      reset_world()
      vim.o.lines = 22
      local pd = plots_nb("r50d", 40, { noids = true })
      local od = open_path(pd)
      chk("R50 (d) the kernel starts", wait_kernel(od.nb), tostring(od.nb.kernel_error))
      settle(od.nb)
      local n_cells = #od.nb.cells
      CM.goto_cell(od.buf, 3)
      J.add_cell(od.buf, "above")
      chk("R50 (d) a cell is inserted above cell 3", H.wait(5000, function() return #od.nb.cells == n_cells + 1 end))
      J._sync_model(od.nb)
      write_in(od)
      local orig_d = image_members(pd)
      local doc_d = vim.json.decode(H.read(pd))
      chk("R50 (d) the backend saved 42 cells", #doc_d.cells == 42 and orig_d ~= nil and #orig_d == 41,
        #doc_d.cells .. " cells")
      chk("R50 (d) the model still holds stand-ins", lazy_count(od.nb) > 0)
      J._crash_limit = 1
      rec = strike("sigkill")
      kernels_of(rec)
      chk("R50 (d) the guard trips", H.wait(20000, function() return blocked(od.nb) end), notice_of(od.nb))
      n_w = #notes
      write_in(od)
      ok, why = same_members(orig_d, image_members(pd))
      chk("R50 (d) :w with no backend keeps every image member of the saved copy", ok, why)
      chk("R50 (d) and says nothing of images left out", not all_since(n_w):find("left out", 1, true), all_since(n_w))
      H.stop_orphans(rec.kernels)
    end)
  end)

  case("R50e a remote notebook's plots come back after a crash, from the remote file", function()
    in_r50(function()
      local path = plots_nb("r50e", 40)
      local orig = image_members(path)
      local real_vsys = vim.system
      local python = vim.fn.exepath("python3")
      local fake_ssh = vim.fn.fnamemodify("tests/lib/remote/fake_ssh.py", ":p")
      with_fake_remote(function()
        -- the save over ssh runs its script on this machine (the remote's
        -- file is a local path here), as tests/lib/remote/fake_ssh.py does
        local fake_vsys = vim.system
        vim.system = function(cmd, opts, on_exit)
          if type(cmd) == "table" and cmd[1] == "ssh" and tostring(cmd[#cmd]):find("JNV_P=", 1, true) then
            return real_vsys({ python, "-I", fake_ssh, "fake-host", cmd[#cmd] }, opts, on_exit)
          end
          return fake_vsys(cmd, opts, on_exit)
        end
        local ok_body, err_body = pcall(function()
          local o = open_path(path, { alias = "fake" })
          chk("R50e the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
          settle(o.nb)
          chk("R50e the remote model holds stand-ins", lazy_count(o.nb) >= 30, tostring(lazy_count(o.nb)))
          set_source(o.nb, "c1", "# cell 1 edited\nshow(1)")
          J._sync_model(o.nb)
          local cl = J.clients.fake
          local rec = { pid = cl.pid, kernels = H.kernel_pids(cl.pid) }
          kernels_of(rec)
          local n0 = #notes
          vim.uv.kill(cl.pid, "sigkill")
          chk("R50e (a) the remote notebook is restored", wait_restored(o.nb), notice_of(o.nb))
          write_in(o)
          local ok, why = same_members(orig, image_members(path))
          chk("R50e (a) after the restore :w keeps every image member", ok, why)
          chk("R50e (a) and wrote the edit", (H.read(path) or ""):find("# cell 1 edited", 1, true) ~= nil)
          chk("R50e (a) no warning or error since the kill", bad_since(n0) == "", bad_since(n0))
          set_source(o.nb, "c1", "# cell 1 edited again\nshow(1)")
          J._sync_model(o.nb)
          J._crash_limit = 1
          J._remote_save_ms = 20000
          cl = J.clients.fake
          rec = { pid = cl.pid, kernels = H.kernel_pids(cl.pid) }
          kernels_of(rec)
          vim.uv.kill(cl.pid, "sigkill")
          chk("R50e (c) the guard trips", H.wait(20000, function() return blocked(o.nb) end), notice_of(o.nb))
          local n_w = #notes
          write_in(o)
          ok, why = same_members(orig, image_members(path))
          chk("R50e (c) :w with no backend writes the remote file and keeps every image member", ok, why)
          chk("R50e (c) the remote file has the edit (no copy was made)",
            (H.read(path) or ""):find("# cell 1 edited again", 1, true) ~= nil, all_since(n_w))
          chk("R50e (c) and says nothing of images left out", not all_since(n_w):find("left out", 1, true), all_since(n_w))
          J._remote_save_ms = nil
        end)
        vim.system = fake_vsys
        if not ok_body then error(err_body, 0) end
      end)
    end)
  end)

  case("R50f every member of an image type comes back as the file has it", function()
    in_r50(function()
      local plot = rdb(FIXI .. "/plot.png")
      local pal = rdb(FIXI .. "/pal.png")
      -- base64 that is no canonical text of its bytes: its padding cut, and a stray bit in its last character
      local odd = pal
      while #odd % 3 ~= 1 do odd = odd .. "x" end
      local unpadded = vim.base64.encode(odd):gsub("=+$", "")
      local B64C = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
      local at = B64C:find(unpadded:sub(-1), 1, true)
      local stray = unpadded:sub(1, -2) .. B64C:sub(at + 1, at + 1) .. "=="
      local members = {
        { "image/png", vim.base64.encode(plot) .. "\n" },
        { "image/png", "aGVsbG8=" },
        { "image/png", "AAEC/w==" },
        { "image/png", unpadded },
        { "image/png", stray },
        { "image/gif", "GIF89a, not base64" },
        { "image/gif", "GIF87aAA" },
        { "image/webp", "RIFFAAAAWEBP" },
        { "image/bmp", "BM\26\0\0\0\0\0\0\0\26\0\0\0\12\0\0\0 and text" },
        { "image/png", { a = 1, b = "QUJD" } },
        { "image/png", { "iVBO", 7 } },
        { "image/png", 12 },
      }
      local cells = {}
      for i, m in ipairs(members) do
        cells[i] = { cell_type = "code", id = "f" .. i, metadata = vim.empty_dict(), source = "show(" .. i .. ")",
                     execution_count = i, outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                     data = { [m[1]] = m[2], ["text/plain"] = "<" .. i .. ">" } } } }
      end
      local path = dir .. "/r50f.ipynb"
      wr(path, vim.json.encode({ cells = cells, nbformat = 4, nbformat_minor = 5,
        metadata = { kernelspec = { name = "python3", display_name = "Python 3", language = "python" } } }))
      local orig = image_members(path)
      local o = open_path(path)
      chk("R50f the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
      settle(o.nb)
      set_source(o.nb, "f2", "show(2) # edited")
      J._sync_model(o.nb)
      local rec = strike("sigkill")
      kernels_of(rec)
      chk("R50f restored", wait_restored(o.nb), notice_of(o.nb))
      write_in(o)
      local ok, why = same_members(orig, image_members(path))
      chk("R50f after the restore :w gives every member back as the file had it", ok, why)
      J._crash_limit = 1
      rec = strike("sigkill")
      kernels_of(rec)
      chk("R50f the guard trips", H.wait(20000, function() return blocked(o.nb) end), notice_of(o.nb))
      write_in(o)
      ok, why = same_members(orig, image_members(path))
      chk("R50f :w through the editor's writer gives every member back as the file had it", ok, why)
      H.stop_orphans(rec.kernels)
    end)
  end)

  case("R50g an Output widget's images and metadata images come back after a crash", function()
    in_r50(function()
      local pal = rdb(FIXI .. "/pal.png")
      local pal_b64 = vim.base64.encode(pal)
      local saved_outs = { { output_type = "display_data", metadata = vim.empty_dict(),
        data = { ["image/png"] = pal_b64 .. "\n", ["image/gif"] = "aGVsbG8=", ["text/plain"] = "<IPython.core.display.Image object>" } } }
      local file = {
        nbformat = 4, nbformat_minor = 5,
        metadata = {
          kernelspec = { name = "python3", display_name = "Python 3", language = "python" },
          myext = { data = { ["image/png"] = pal_b64 } },
          widgets = { [STATE] = { version_major = 2, version_minor = 0, state = { o1 = {
            model_name = "OutputModel", model_module = "@jupyter-widgets/output", model_module_version = "1.0.0",
            state = { _model_name = "OutputModel", outputs = saved_outs } } } } },
        },
        cells = {
          { cell_type = "code", id = "g1", metadata = { myext = { data = { ["image/png"] = pal_b64 } } }, source = "out",
            execution_count = 1, outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
            data = { [VIEW] = { version_major = 2, version_minor = 0, model_id = "o1" }, ["text/plain"] = "Output()" } } } },
          { cell_type = "code", id = "g2", metadata = vim.empty_dict(), execution_count = vim.NIL, outputs = {},
            source = "from ipywidgets import interact\nfrom IPython.display import display, Image\n"
              .. "png = open(" .. ("%q"):format(FIXI .. "/pal.png") .. ", 'rb').read()\n"
              .. "_ = interact(lambda x: display(Image(data=png)), x=(0, 3))" },
        },
      }
      local path = dir .. "/r50g.ipynb"
      wr(path, vim.json.encode(file))
      local o = open_path(path)
      chk("R50g the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
      chk("R50g the interact cell runs", run_cell(o, "g2", 30000))
      local sid = o.nb.session_id
      -- the Output widgets of the mirror, by id, and the live one interact made
      local function outputs_of()
        local t = {}
        for _, m in ipairs(W.export(o.nb.session_id)) do
          if m.model_name == "OutputModel" or (m.state and m.state._model_name == "OutputModel") then t[m.model_id] = m end
        end
        return t
      end
      local live
      H.wait(15000, function()
        for id in pairs(outputs_of()) do
          if id ~= "o1" then
            local e = W.get(o.nb.session_id, id)
            local outs = e and e.state and e.state.outputs
            if type(outs) == "table" and outs[1] and outs[1].data and outs[1].data["image/png"] then live = id; return true end
          end
        end
        return false
      end)
      chk("R50g the live Output widget shows the image", live ~= nil, vim.inspect(vim.tbl_keys(outputs_of())))
      vim.wait(5000, function() return not J._output_sync_pending(o.buf) end, 20)
      write_in(o)
      local ref_text = H.read(path)
      local refdoc = vim.json.decode(ref_text)
      local function eget(id)
        local e = W.get(sid, id)
        local outs = e and e.state and e.state.outputs
        return outs and outs[1] and outs[1].data and outs[1].data["image/png"]
      end
      chk("R50g the editor holds the images as bytes (both Output widgets, both metadata images)",
        eget("o1") == pal and live ~= nil and eget(live) == pal
          and o.nb.cells[1].metadata.myext.data["image/png"] == pal and o.nb.metadata.myext.data["image/png"] == pal,
        brief(eget("o1")) .. " / " .. brief(live and eget(live)) .. " / " .. brief(o.nb.cells[1].metadata.myext.data["image/png"]))
      -- every image member of the widget states and of the metadata
      local function places(doc)
        local t = {}
        local md = doc.metadata or {}
        t[#t + 1] = { "the notebook's metadata image", md.myext and md.myext.data and md.myext.data["image/png"] }
        local c1 = doc.cells and doc.cells[1]
        t[#t + 1] = { "the cell's metadata image", c1 and c1.metadata and c1.metadata.myext and c1.metadata.myext.data
          and c1.metadata.myext.data["image/png"] }
        local st = md.widgets and md.widgets[STATE] and md.widgets[STATE].state or {}
        local ids = vim.tbl_keys(st)
        table.sort(ids)
        for _, id in ipairs(ids) do
          local outs = type(st[id].state) == "table" and st[id].state.outputs
          for k, out in ipairs(type(outs) == "table" and outs or {}) do
            local mimes = {}
            for m in pairs(type(out.data) == "table" and out.data or {}) do if m:match("^image/") then mimes[#mimes + 1] = m end end
            table.sort(mimes)
            for _, m in ipairs(mimes) do t[#t + 1] = { ("widget %s output %d %s"):format(id, k, m), out.data[m] } end
          end
        end
        return t
      end
      local ref = places(refdoc)
      chk("R50g the reference file holds both widget states' images and both metadata images",
        #ref >= 5, vim.inspect(vim.tbl_map(function(x) return x[1] end, ref)))
      local function same_places(doc)
        local got = places(doc)
        if #got ~= #ref then return false, ("%d places against %d"):format(#got, #ref) end
        for i = 1, #ref do
          local a, b = ref[i][2], got[i][2]
          local ta = type(a) == "table" and table.concat(a) or a
          local tb = type(b) == "table" and table.concat(b) or b
          if strip(ta) ~= strip(tb) or tb == "" or tb == nil then
            return false, ("%s: %s against %s"):format(got[i][1], brief(tb), brief(ta))
          end
        end
        return true
      end
      local rec = strike("sigkill")
      kernels_of(rec)
      chk("R50g restored", wait_restored(o.nb), notice_of(o.nb))
      write_in(o)
      local ok, why = same_places(vim.json.decode(H.read(path)))
      chk("R50g after the restore :w keeps every widget and metadata image as the file's text", ok, why)
      J._crash_limit = 1
      rec = strike("sigkill")
      kernels_of(rec)
      chk("R50g the guard trips", H.wait(20000, function() return blocked(o.nb) end), notice_of(o.nb))
      write_in(o)
      local wtext = H.read(path) or ""
      local py = vim.fn.exepath("python3")
      vim.fn.system({ py, "-I", "-c", "import sys; open(sys.argv[1], 'rb').read().decode('utf-8')", path })
      chk("R50g the writer's file is UTF-8", vim.v.shell_error == 0)
      local okj, wdoc = pcall(vim.json.decode, wtext)
      chk("R50g the writer's file is JSON", okj, tostring(wdoc))
      if okj then
        ok, why = same_places(wdoc)
        chk("R50g the writer keeps every widget and metadata image as the file's text", ok, why)
      end
      J._crash_limit = LIMIT0
      J.recover()
      chk("R50g :JupynvimRecover restores the notebook", wait_restored(o.nb), notice_of(o.nb))
      local oerr, ores = J._nb_client(o.nb):call_sync("open", { path = path }, 20000)
      chk("R50g the backend opens the writer's file", oerr == nil and type(ores) == "table" and ores.session_id ~= nil,
        tostring(oerr))
      if ores and ores.session_id then pcall(function() J._nb_client(o.nb):call_sync("close", { session_id = ores.session_id }, 5000) end) end
      H.stop_orphans(rec.kernels)
    end)
  end)
end

-- ── K: Neovim leaving (last) ────────────────────────────────────────────────
case("K leaving", function()
  reset_world()
  local o = open_nb("k1")
  chk("K the kernel starts", wait_kernel(o.nb), tostring(o.nb.kernel_error))
  J._leaving = true
  local ran = false
  J.client:call("run", { argv = { "sleep", "1" }, session_id = o.nb.session_id }, function() ran = true end)
  -- a call held for a restore: queued by the hold, never written
  J.client:hold(o.nb.session_id, false)
  local held_ran = false
  J.client:call("snapshot", { session_id = o.nb.session_id }, function() held_ran = true end)
  local n0 = #notes
  local spawns = counter.n
  local rec = { pid = J.client.pid, kernels = H.kernel_pids(J.client.pid) }
  kernels_of(rec)
  vim.uv.kill(rec.pid, "sigkill")
  H.wait(1500)
  chk("K no backend is started", counter.n == spawns, ("%d -> %d"):format(spawns, counter.n))
  chk("K no notice", o.nb.notice == nil and o.nb.detached == nil)
  chk("K the call in flight is dropped without its callback", not ran)
  chk("K a held call is dropped without its callback", not held_ran)
  chk("K nothing is said at any level", all_since(n0) == "", all_since(n0))
  J._leaving = nil
  H.stop_orphans(rec.kernels)
  reset_world()
end)

-- ── cleanup ─────────────────────────────────────────────────────────────────
reset_world()
stop_backends()
H.stop_orphans(orphans)
counter.restore()
restore_notify()
vim.fn.delete(dir, "rf")
part.report(chk)

if #failures > 0 then
  io.write(#failures .. " RESTART CHECKS FAILED\n")
  vim.cmd("cquit 1")
else
  io.write("ALL RESTART CHECKS PASSED\n")
  vim.cmd("qa!")
end
