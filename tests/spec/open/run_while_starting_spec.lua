-- Runs requested while the kernel starts. A run asked for while a start is in
-- flight (the open's own start, a start by request, a restart, the kernel
-- picker's start) is queued: its cell shows as queued, nothing is sent to the
-- backend (which has no kernel to run it and would refuse it), and the runs go
-- to the kernel in the order they were asked for once the start succeeded. A
-- start that fails, a stop, a restart, a kernel that dies or a notebook that
-- is closed releases them, and says nothing of its own: the start's one line
-- is the only message.
--
-- Headless, with the real core and the suite's python3 kernel. A start is
-- held in flight by a kernelspec whose interpreter waits for a gate file the
-- case opens (so the start lasts exactly as long as the case needs, on any
-- host load), or, for RS1, by the delayed kernelspec a start takes 1 s to
-- boot (the sh -c form `sleep 1; exec python -m ipykernel_launcher`). Run
-- from the repo root through tests/lib/suite/test_env.sh.
--
--   RS1  open with the delayed kernelspec, run the cell at once: no warning,
--        the cell is queued, nothing is sent while the kernel starts, READY
--        42 arrives, and the first request of the queued run is sent from the
--        start's success handler (the gap to the start result is printed)
--   RS2  run all at once on 3 cells: queued as one entry, outputs in order,
--        counts 1, 2, 3
--   RS3  two presses on two cells keep their order, also against the order of
--        the notebook
--   RS4  a start that fails (a kernelspec whose interpreter is gone, and a
--        kernel that dies when it is started): the queued cell is released
--        and the only message is the start's line
--   RS5  stop_kernel while queued: released, nothing runs later
--   RS6  a run with no start and no kernel: the backend's refusal, as before
--   RS7  restart_kernel is a start too: runs during it are queued and run on
--        the new kernel
--   RS8  the kernel picker's stop and start: a run in the moments between the
--        pick and the start, and during the start
--   RS9  run above and run below
--   RS10 the :Jupynvim run commands
--   RS11 the kernel dies (a kernel_event) while a run is queued
--   RS12 the notebook is closed while a run is queued
--   RS13 a queued cell runs the source it holds when the kernel is up
--   RS14 a queued cell that was deleted meanwhile is not run, and no error
--   RS15 a run asked for while the queued runs are being sent waits behind
--        them, and a stop while they are being sent holds the rest back
--   RS16 restart_kernel while a run is queued releases it
--   RS17 a start the open did not carry (an older backend) is a start too
--   RS18 M.start_kernel by request after a stop
--   RS19 a restart that fails: the queued cell is released with the start's line
--   RS20 a restart that follows a kernel that died starts the kernel for good
--        (the notebook has a kernel again: nothing is refused after it)
--   RS21 a restart that replaces the open's start: the run waits for the
--        newest start and runs once
--   RS22 a cell asked to run twice runs twice, in order
--   RS23 a markdown cell is never queued
--   RS24 run and advance (<S-CR>) while the kernel starts queues the cell and
--        advances as it does when the kernel is up
--   RS25 the first use of an env that installs ipykernel: the start lasts as
--        long as the install, and the run waits for it
--   RS26 a start that begins while the first one's setup is being answered
--        takes the queue: only the newest start's success sends it
--   RS27 a queued cell turned into text meanwhile is not run
--   RS28 a client that cannot be reached when the queue is sent: the cells are
--        released and the error is shown, and the entries after it still go
--   RS29 a newer start that fails while the queue is being sent leaves the
--        entry being sent alone: its cells stay queued until they run
--   RS30 a restart that cannot reach its backend marks no start in flight
--   RS31 a restart is a start in flight for whoever waits for the kernel's spec,
--        and ends it
--   RS32 a start the open did not carry whose request cannot be made (the
--        notebook's backend cannot be reached) is not in flight any more: the
--        queued run is released with no message, the error is raised as before
--   RS33 an interrupt while runs wait for the start takes them back at once,
--        as it takes back the runs a recovery holds: a queued Run all and a
--        run whose source is still being answered never run, nothing is said,
--        and a run asked for after the interrupt still waits and runs

vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local uv = vim.uv
local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
local function note(fmt, ...) io.write("  # " .. string.format(fmt, ...) .. "\n") end

local KP = vim.env.JNV_KERNEL_PYTHON
if not KP or KP == "" or vim.fn.executable(KP) ~= 1 then
  io.write("FAIL JNV_KERNEL_PYTHON names an interpreter (run through tests/lib/suite/test_env.sh)\n")
  vim.cmd("cquit 1")
end

local real_wait = vim.wait
local function wait(ms, cond) return real_wait(ms, cond, 5) end
local function settle(ms) real_wait(ms or 300, function() return false end, 20) end

-- every notice, with its level; warnings and errors are shown as usual
local notes = {}
local orig_notify = vim.notify
vim.notify = function(msg, level, o)
  level = level or vim.log.levels.INFO
  notes[#notes + 1] = { msg = tostring(msg), level = level }
  if level >= vim.log.levels.WARN then return orig_notify(msg, level, o) end
end
-- the messages of `min` level and above after notice number n0
local function since(n0, min)
  local r = {}
  for i = n0 + 1, #notes do
    if notes[i].level >= (min or vim.log.levels.WARN) then r[#r + 1] = notes[i].msg end
  end
  return r
end
local function said(n0, text)
  for i = n0 + 1, #notes do
    if notes[i].msg:find(text, 1, true) then return true end
  end
  return false
end

local tmp = vim.fn.tempname() .. "-rswait"
vim.fn.mkdir(tmp, "p")
local function write(path, text, exec)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
  if exec then vim.fn.setfperm(path, "rwxr-xr-x") end
end

-- ── kernelspecs, found through JUPYTER_PATH (set before the backend spawns) ──

local kroot = tmp .. "/jupyter"
local GONE = tmp .. "/no/such/python"
local function spec(name, argv, language)
  local dir = kroot .. "/kernels/" .. name
  vim.fn.mkdir(dir, "p")
  write(dir .. "/kernel.json", vim.json.encode({ argv = argv, display_name = name, language = language or "python" }))
end
-- the delayed kernelspec: the interpreter is started after a 1 s sleep
spec("jnv-fastopen-delayed",
  { "/bin/sh", "-c", 'sleep 1; exec "$0" -m ipykernel_launcher -f "$1"', KP, "{connection_file}" })
-- a kernelspec whose interpreter is gone (the broken-kernel specs), of a
-- language no other kernelspec has, so no fallback replaces it
spec("jnvbroken", { GONE, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, "jnvlang")
-- a gated kernelspec: the kernel's interpreter waits for the gate (at most 60
-- s, so nothing outlives a failed case for long); `die` exits instead of
-- starting the kernel once the gate opens. The editor's own `-c` probes run
-- at once.
local gates = {}
local function gated(name, die)
  local dir = kroot .. "/kernels/" .. name
  vim.fn.mkdir(dir, "p")
  local g = { name = name, gate = tmp .. "/" .. name .. ".open" }
  local wrapper = dir .. "/python"
  write(wrapper, table.concat({
    "#!/bin/sh",
    'if [ "$1" = -m ]; then',
    "  i=0",
    "  while [ ! -e '" .. g.gate .. "' ] && [ $i -lt 1200 ]; do sleep 0.05; i=$((i+1)); done",
    die and "  exit 3" or ":",
    "fi",
    "exec '" .. KP .. "' \"$@\"",
    "",
  }, "\n"), true)
  write(dir .. "/kernel.json", vim.json.encode({
    argv = { wrapper, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, display_name = name, language = "python" }))
  function g.open() write(g.gate, "") end
  function g.close() os.remove(g.gate) end
  gates[#gates + 1] = g
  return g
end
-- a kernelspec of an env with no ipykernel: the backend installs it on first use
-- (`import ipykernel` fails, then `pip install ipykernel` runs, here until the
-- gate opens, and from then on the import works), and starts the kernel after it
local function installing(name)
  local dir = kroot .. "/kernels/" .. name
  vim.fn.mkdir(dir, "p")
  local g = { name = name, gate = tmp .. "/" .. name .. ".open", state = tmp .. "/" .. name .. ".installed" }
  local wrapper = dir .. "/python"
  write(wrapper, table.concat({
    "#!/bin/sh",
    'if [ "$1" = -c ] && [ "$2" = "import ipykernel" ]; then',
    "  if [ -e '" .. g.state .. "' ]; then exit 0; else exit 1; fi",
    "fi",
    'if [ "$1" = -m ] && [ "$2" = pip ]; then',
    "  i=0",
    "  while [ ! -e '" .. g.gate .. "' ] && [ $i -lt 1200 ]; do sleep 0.05; i=$((i+1)); done",
    "  : > '" .. g.state .. "'",
    "  exit 0",
    "fi",
    "exec '" .. KP .. "' \"$@\"",
    "",
  }, "\n"), true)
  write(dir .. "/kernel.json", vim.json.encode({
    argv = { wrapper, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, display_name = name, language = "python",
    metadata = { jupynvim = { ensure_ipykernel = true } } }))
  function g.open() write(g.gate, "") end
  gates[#gates + 1] = g
  return g
end
vim.env.JUPYTER_PATH = kroot .. ((vim.env.JUPYTER_PATH and vim.env.JUPYTER_PATH ~= "") and (":" .. vim.env.JUPYTER_PATH) or "")

local function nb_file(kernel_name, cells, language)
  local path = vim.fn.tempname() .. ".ipynb"
  local list = {}
  for i, c in ipairs(cells) do
    list[i] = { cell_type = c[3] or "code", id = c[1], metadata = vim.empty_dict(), source = c[2],
      execution_count = c[3] == "markdown" and nil or vim.NIL, outputs = c[3] == "markdown" and nil or {} }
  end
  write(path, vim.json.encode({
    cells = list,
    metadata = { kernelspec = { name = kernel_name, display_name = kernel_name, language = language or "python" } },
    nbformat = 4, nbformat_minor = 5,
  }))
  return path
end
local function three(kernel)
  return nb_file(kernel, { { "c1", 'print("one")' }, { "c2", 'print("two")' }, { "c3", 'print("three")' } })
end

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local CORE = vim.fn.fnamemodify("core/target/release/jupynvim-core", ":p")
J.setup({ log_level = "warn", auto_install = false, auto_venv = false, core_path = CORE })

-- ── what the editor sends, and what it is told ───────────────────────────────

local sent = {}
local T = {}
do
  local Client = getmetatable(J._ensure_client())
  local orig_blocking = Client.call_blocking
  -- every way the client sends a request is recorded and can be held: call,
  -- call_now (the setup after a start) and call_checked (a plain start); none
  -- of them goes through another, so each request is recorded once
  local function recorded(orig)
    return function(self, method, params, cb, ...)
      local p = type(params) == "table" and params or {}
      sent[#sent + 1] = { method = method, cell = p.cell_id, sid = p.session_id, t = uv.hrtime(),
        tb = (method == "execute" or method == "update_cell_source") and debug.traceback("", 2) or nil }
      local h = T.hold
      if h and h.method == method and cb and (not h.sid or p.session_id == h.sid) then
        -- the answer is kept, and delivered when the case says
        T.hold = nil
        local real = cb
        cb = function(...) h.held = vim.F.pack_len(...) end
        function h.release() if h.held then real(vim.F.unpack_len(h.held)) end end
      end
      return orig(self, method, params, cb, ...)
    end
  end
  Client.call = recorded(Client.call)
  Client.call_now = recorded(Client.call_now)
  Client.call_checked = recorded(Client.call_checked)
  Client.call_blocking = function(self, method, params, ...)
    if method == "open" and T.no_carry and type(params) == "table" then
      T.no_carry = nil
      local copy = {}
      for k, v in pairs(params) do if k ~= "start_kernel" then copy[k] = v end end
      params = copy
    end
    return orig_blocking(self, method, params, ...)
  end
end
local deliver_done
do
  -- the start result of a carried start, and the way a case can hold it back
  local orig = J._on_kernel_start_done
  J._on_kernel_start_done = function(p, from)
    T.start_done_t = T.start_done_t or uv.hrtime()
    if T.hold_done then T.hold_done.held = { p, from }; return end
    return orig(p, from)
  end
  deliver_done = function()
    local h = T.hold_done
    T.hold_done = nil
    if h and h.held then orig(h.held[1], h.held[2]) end
  end
end
if type(J._flush_pending_runs) == "function" then
  local orig = J._flush_pending_runs
  J._flush_pending_runs = function(nb)
    T.flush_t = T.flush_t or uv.hrtime()
    return orig(nb)
  end
end

-- what the notebook knows of its kernel at the moment the open returns
local real_open = J.open
J.open = function(...)
  local r = vim.F.pack_len(real_open(...))
  local abs = (...)
  for _, n in pairs(NB.all()) do
    if n.path == abs then
      T.open_ret = { starting = n.kernel_starting, started = n.kernel_started }
    end
  end
  return vim.F.unpack_len(r)
end
-- :e on the file, as a user does; the editor opens it from the event loop
local function open(path)
  T.open_ret = nil
  vim.cmd("silent edit " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  wait(15000, function() return NB.get(buf) ~= nil end)
  return buf, NB.get(buf)
end
local function wipe(buf) pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
-- the cursor on the first line of the cell, by the layout of the buffer
local function goto_cell(nb, id)
  local c, idx = nb:get_cell(id)
  local r = c and require("jupynvim.notebook.cellmode").ranges(nb.buf)[idx]
  if not r then return false end
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
  return true
end
local function press(nb, id, opts)
  assert(goto_cell(nb, id), "no cell " .. id)
  J.run_cell(nb.buf, opts)
end
local function st(nb, id) return nb.cell_state[id] or {} end
local function queued(nb, id) return st(nb, id).exec_state == "queued" end
local function idle(nb, id) return (st(nb, id).exec_state or "idle") == "idle" and (st(nb, id).pending or 0) == 0 end
local function out_text(nb, id)
  local c = nb:get_cell(id)
  local t = {}
  for _, o in ipairs(c and c.outputs or {}) do
    if type(o.text) == "string" then t[#t + 1] = o.text
    elseif type(o.text) == "table" then t[#t + 1] = table.concat(o.text) end
  end
  return table.concat(t)
end
local function has_out(nb, id, text) return out_text(nb, id):find(text, 1, true) ~= nil end
-- the cells of the execute requests sent after request number `from`, in order
local function execs(from, cell)
  local r = {}
  for i = from + 1, #sent do
    local s = sent[i]
    if s.method == "execute" and (cell == nil or s.cell == cell) then r[#r + 1] = s.cell end
  end
  return r
end
local function count_of(nb, id) local c = nb:get_cell(id); return c and c.execution_count end
local function started(nb) return nb.kernel_started == true end
local function case(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name .. " ran to its end", false, err) end
end
local function reset_stamps() T.start_done_t, T.flush_t, T.hold, T.hold_done, T.open_ret = nil, nil, nil, nil, nil end
local function pending_count(nb) return nb._pending_runs and #nb._pending_runs or 0 end

-- ── RS1 ─────────────────────────────────────────────────────────────────────

case("RS1", function()
  reset_stamps()
  local path = nb_file("jnv-fastopen-delayed", { { "c1", 'print("READY", 6 * 7)' } })
  local n0, s0 = #notes, #sent
  local buf, nb = open(path)
  chk("RS1 the open's start is in flight", nb.kernel_starting == true and not started(nb),
    ("starting=%s started=%s"):format(tostring(nb.kernel_starting), tostring(nb.kernel_started)))
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") or #since(n0) > 0 end)
  settle(300)
  chk("RS1 the cell is shown queued", queued(nb, "c1"), vim.inspect(nb.cell_state.c1))
  chk("RS1 no warning and no error", #since(n0) == 0, vim.inspect(since(n0)))
  chk("RS1 nothing is sent to execute while the kernel starts", #execs(s0) == 0 and not started(nb), vim.inspect(execs(s0)))
  chk("RS1 the run waits as one entry", pending_count(nb) == 1, tostring(pending_count(nb)))
  chk("RS1 READY 42 arrives within 10 s", wait(10000, function() return has_out(nb, "c1", "READY 42") end),
    out_text(nb, "c1"))
  local first = execs(s0)
  chk("RS1 the cell ran once", #first == 1 and first[1] == "c1", vim.inspect(first))
  local ex
  for i = s0 + 1, #sent do if sent[i].method == "execute" then ex = sent[i]; break end end
  chk("RS1 the start result came before the run was sent", T.start_done_t and ex and ex.t >= T.start_done_t,
    tostring(T.start_done_t))
  chk("RS1 the run was sent from the start's success handler (the flush ran after the result)",
    T.flush_t ~= nil and T.start_done_t ~= nil and T.flush_t >= T.start_done_t and ex and T.flush_t <= ex.t,
    ("flush %s done %s"):format(tostring(T.flush_t), tostring(T.start_done_t)))
  if ex and T.start_done_t then note("RS1 start result to the first execute request: %.1f ms", (ex.t - T.start_done_t) / 1e6) end
  chk("RS1 the cell is done, not queued", wait(5000, function() return idle(nb, "c1") end) and count_of(nb, "c1") == 1,
    vim.inspect(nb.cell_state.c1))
  chk("RS1 nothing was said but the start", #since(n0) == 0 and #(nb._pending_runs or {}) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS2 ─────────────────────────────────────────────────────────────────────

case("RS2", function()
  reset_stamps()
  local g = gated("jnv-g-rs2")
  local buf, nb = open(three("jnv-g-rs2"))
  local n0, s0 = #notes, #sent
  chk("RS2 the start is in flight", nb.kernel_starting == true and not started(nb))
  J.run_all(buf)
  chk("RS2 all three cells are queued at once", queued(nb, "c1") and queued(nb, "c2") and queued(nb, "c3"),
    vim.inspect(nb.cell_state))
  chk("RS2 as one entry", pending_count(nb) == 1, tostring(pending_count(nb)))
  settle(300)
  chk("RS2 nothing is sent to the backend and nothing is said", #execs(s0) == 0 and #since(n0) == 0, vim.inspect(since(n0)))
  g.open()
  chk("RS2 the three outputs arrive", wait(20000, function()
    return has_out(nb, "c1", "one") and has_out(nb, "c2", "two") and has_out(nb, "c3", "three") end))
  chk("RS2 they ran in the order of the notebook", table.concat(execs(s0), ",") == "c1,c2,c3", table.concat(execs(s0), ","))
  chk("RS2 the counts are 1, 2, 3", wait(5000, function() return count_of(nb, "c3") == 3 end)
    and count_of(nb, "c1") == 1 and count_of(nb, "c2") == 2 and count_of(nb, "c3") == 3,
    ("%s %s %s"):format(tostring(count_of(nb, "c1")), tostring(count_of(nb, "c2")), tostring(count_of(nb, "c3"))))
  chk("RS2 every cell is done and the queue is empty", wait(5000, function() return idle(nb, "c1") and idle(nb, "c2") and idle(nb, "c3") end)
    and pending_count(nb) == 0, vim.inspect(nb.cell_state))
  chk("RS2 nothing was said but the start", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS3 ─────────────────────────────────────────────────────────────────────

case("RS3", function()
  reset_stamps()
  local g = gated("jnv-g-rs3")
  local buf, nb = open(three("jnv-g-rs3"))
  local n0, s0 = #notes, #sent
  press(nb, "c3")
  wait(3000, function() return queued(nb, "c3") end)
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") end)
  chk("RS3 both cells are queued, as two entries", queued(nb, "c3") and queued(nb, "c1") and not queued(nb, "c2")
    and pending_count(nb) == 2, ("%s %s %d"):format(tostring(queued(nb, "c3")), tostring(queued(nb, "c1")), pending_count(nb)))
  g.open()
  chk("RS3 both outputs arrive", wait(20000, function() return has_out(nb, "c3", "three") and has_out(nb, "c1", "one") end))
  chk("RS3 they ran in the order of the presses, not of the notebook", table.concat(execs(s0), ",") == "c3,c1",
    table.concat(execs(s0), ","))
  chk("RS3 the first press ran first: counts 1 and 2", wait(5000, function() return count_of(nb, "c1") ~= nil end)
    and count_of(nb, "c3") == 1 and count_of(nb, "c1") == 2, ("%s %s"):format(tostring(count_of(nb, "c3")), tostring(count_of(nb, "c1"))))
  chk("RS3 nothing was said but the start", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS4 ─────────────────────────────────────────────────────────────────────

case("RS4", function()
  reset_stamps()
  -- the broken kernel's start fails at once; its end is held back so that the
  -- editor still sees the start in flight, as it does for a start that takes
  -- time to fail
  T.hold_done = {}
  local path = nb_file("jnvbroken", { { "c1", 'print("never")' }, { "c2", 'print("never2")' } }, "jnvlang")
  local n0, s0 = #notes, #sent
  local buf, nb = open(path)
  chk("RS4 the start is in flight", nb.kernel_starting == true and not started(nb))
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") or #since(n0) > 0 end)
  J.run_all(buf)
  wait(1000, function() return queued(nb, "c2") or #since(n0) > 0 end)
  chk("RS4 the runs are queued", queued(nb, "c1") and queued(nb, "c2"), vim.inspect(nb.cell_state))
  chk("RS4 nothing was sent or said", #execs(s0) == 0 and #since(n0) == 0, vim.inspect(since(n0)))
  deliver_done()
  wait(3000, function() return nb.kernel_error ~= nil end)
  chk("RS4 the start failed", nb.kernel_error ~= nil and not nb.kernel_starting, tostring(nb.kernel_error))
  chk("RS4 the queued cells are released", idle(nb, "c1") and idle(nb, "c2") and not queued(nb, "c1") and not queued(nb, "c2"),
    vim.inspect(nb.cell_state))
  chk("RS4 the queue is gone", nb._pending_runs == nil, vim.inspect(nb._pending_runs))
  local errs = since(n0)
  local line = "jupynvim: no working kernel for 'jnvbroken': 'jnvbroken' " .. GONE .. " is missing. Pick a kernel with :JupynvimKernel."
  chk("RS4 the only message is the start's line", #errs == 1 and errs[1] == line, vim.inspect(errs))
  settle(500)
  chk("RS4 nothing ran later", #execs(s0) == 0 and #since(n0) == 1, vim.inspect(execs(s0)))
  wipe(buf)
end)

case("RS4b", function()
  reset_stamps()
  -- a kernel that dies when it is started: the start fails after the cell was queued
  local g = gated("jnv-g-die", true)
  local buf, nb = open(nb_file("jnv-g-die", { { "c1", 'print("never")' } }))
  local n0, s0 = #notes, #sent
  chk("RS4b the start is in flight", nb.kernel_starting == true and not started(nb))
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") or #since(n0) > 0 end)
  chk("RS4b the cell is queued", queued(nb, "c1"), vim.inspect(since(n0)))
  g.open()
  chk("RS4b the start fails", wait(40000, function() return nb.kernel_error ~= nil end), tostring(nb.kernel_error))
  chk("RS4b the cell is released", idle(nb, "c1") and nb._pending_runs == nil, vim.inspect(nb.cell_state))
  local errs = since(n0)
  chk("RS4b the only message is the start's line", #errs == 1 and errs[1]:find("^start_kernel: ") ~= nil, vim.inspect(errs))
  chk("RS4b nothing was sent", #execs(s0) == 0, vim.inspect(execs(s0)))
  wipe(buf)
end)

-- ── RS5 ─────────────────────────────────────────────────────────────────────

case("RS5", function()
  reset_stamps()
  local g = gated("jnv-g-rs5")
  local buf, nb = open(three("jnv-g-rs5"))
  local n0, s0 = #notes, #sent
  J.run_all(buf)
  chk("RS5 the cells are queued", queued(nb, "c1") and queued(nb, "c3") and pending_count(nb) == 1)
  J.stop_kernel(buf)
  chk("RS5 stop releases them at once", idle(nb, "c1") and idle(nb, "c2") and idle(nb, "c3") and nb._pending_runs == nil,
    vim.inspect(nb.cell_state))
  g.open()
  -- the start that was in flight is not stopped by the stop (the backend had no kernel to stop yet)
  wait(20000, function() return started(nb) end)
  settle(1500)
  chk("RS5 nothing ran later", #execs(s0) == 0 and out_text(nb, "c1") == "" and out_text(nb, "c3") == "",
    vim.inspect(execs(s0)))
  chk("RS5 the cells stay idle", idle(nb, "c1") and idle(nb, "c2") and idle(nb, "c3"), vim.inspect(nb.cell_state))
  chk("RS5 nothing was said", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS6 ─────────────────────────────────────────────────────────────────────

case("RS6", function()
  reset_stamps()
  local buf, nb = open(nb_file("python3", { { "c1", 'print("six")' } }))
  chk("RS6 the kernel starts", wait(30000, function() return started(nb) end))
  J.stop_kernel(buf)
  chk("RS6 the stop is answered", wait(10000, function() return nb.retiring == nil end))
  local n0, s0 = #notes, #sent
  press(nb, "c1")
  wait(5000, function() return #since(n0) > 0 end)
  local errs = since(n0)
  chk("RS6 a run with no start and no kernel is refused as before", #errs == 1 and errs[1] == "execute: kernel not started",
    vim.inspect(errs))
  chk("RS6 it was sent, and is not shown queued", #execs(s0) == 1 and idle(nb, "c1") and nb._pending_runs == nil,
    vim.inspect(nb.cell_state))
  wipe(buf)
end)

-- ── RS7 ─────────────────────────────────────────────────────────────────────

case("RS7", function()
  reset_stamps()
  local g = gated("jnv-g-rs7")
  g.open()
  local buf, nb = open(three("jnv-g-rs7"))
  chk("RS7 the kernel starts", wait(30000, function() return started(nb) end))
  g.close()
  local n0, s0 = #notes, #sent
  J.restart_kernel(buf)
  chk("RS7 a restart is a start in flight", nb.kernel_starting == true and not started(nb),
    ("starting=%s started=%s"):format(tostring(nb.kernel_starting), tostring(nb.kernel_started)))
  press(nb, "c2")
  wait(3000, function() return queued(nb, "c2") or #since(n0) > 0 end)
  chk("RS7 the run is queued, with no message", queued(nb, "c2") and #since(n0) == 0, vim.inspect(since(n0)))
  J.run_below(buf)
  chk("RS7 run below is queued too", queued(nb, "c2") and queued(nb, "c3") and pending_count(nb) == 2, tostring(pending_count(nb)))
  settle(300)
  chk("RS7 nothing was sent to the backend meanwhile", #execs(s0) == 0, vim.inspect(execs(s0)))
  g.open()
  chk("RS7 the runs go to the new kernel in order", wait(30000, function() return has_out(nb, "c3", "three") end)
    and table.concat(execs(s0), ",") == "c2,c2,c3", table.concat(execs(s0), ","))
  chk("RS7 the restarted kernel is started", started(nb) and nb.kernel_starting == nil,
    ("started=%s starting=%s"):format(tostring(nb.kernel_started), tostring(nb.kernel_starting)))
  chk("RS7 only the restart's message", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS8 ─────────────────────────────────────────────────────────────────────

case("RS8", function()
  reset_stamps()
  local ga, gb = gated("jnv-g-rs8a"), gated("jnv-g-rs8b")
  ga.open()
  local buf, nb = open(three("jnv-g-rs8a"))
  chk("RS8 the first kernel starts", wait(30000, function() return started(nb) end))
  local real_select = vim.ui.select
  local picked = false
  vim.ui.select = function(items, _, cb)
    for _, k in ipairs(items) do
      if k.name == "jnv-g-rs8b" then picked = true; cb(k); return end
    end
    cb(nil)
  end
  local n0, s0 = #notes, #sent
  J.kernel_picker(0)   -- as :JupynvimKernel asks for it
  chk("RS8 the pick was made", wait(5000, function() return picked end))
  vim.ui.select = real_select
  -- in the moments between the pick and the start
  chk("RS8 the picked kernel's start counts as in flight at the pick", nb.kernel_starting == true and not started(nb),
    ("starting=%s started=%s"):format(tostring(nb.kernel_starting), tostring(nb.kernel_started)))
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") or #since(n0) > 0 end)
  chk("RS8 a run between the pick and the start is queued", queued(nb, "c1") and #since(n0) == 0, vim.inspect(since(n0)))
  -- and during the start
  settle(500)
  chk("RS8 the start is in flight", nb.kernel_starting == true and not started(nb))
  press(nb, "c2")
  wait(3000, function() return queued(nb, "c2") or #since(n0) > 0 end)
  chk("RS8 a run during the start is queued", queued(nb, "c1") and queued(nb, "c2") and pending_count(nb) == 2,
    vim.inspect(since(n0)))
  chk("RS8 nothing was sent", #execs(s0) == 0, vim.inspect(execs(s0)))
  gb.open()
  chk("RS8 both ran on the picked kernel, in order", wait(30000, function() return has_out(nb, "c2", "two") and has_out(nb, "c1", "one") end)
    and table.concat(execs(s0), ",") == "c1,c2", table.concat(execs(s0), ","))
  chk("RS8 the counts are 1 and 2 (a new kernel)", wait(5000, function() return count_of(nb, "c2") ~= nil end)
    and count_of(nb, "c1") == 1 and count_of(nb, "c2") == 2)
  chk("RS8 nothing was said but the start", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS9 ─────────────────────────────────────────────────────────────────────

case("RS9", function()
  reset_stamps()
  local g = gated("jnv-g-rs9")
  local buf, nb = open(nb_file("jnv-g-rs9", { { "c1", 'print("one")' }, { "c2", 'print("two")' },
    { "c3", 'print("three")' }, { "c4", 'print("four")' } }))
  local n0, s0 = #notes, #sent
  goto_cell(nb, "c3")
  J.run_above(buf)
  chk("RS9 run above queues the cells above", queued(nb, "c1") and queued(nb, "c2") and not queued(nb, "c3")
    and pending_count(nb) == 1, vim.inspect(nb.cell_state))
  goto_cell(nb, "c3")
  J.run_below(buf)
  chk("RS9 run below queues this cell and the ones below", queued(nb, "c3") and queued(nb, "c4") and pending_count(nb) == 2)
  g.open()
  chk("RS9 all four ran, in the order asked for", wait(30000, function() return has_out(nb, "c4", "four") end)
    and table.concat(execs(s0), ",") == "c1,c2,c3,c4", table.concat(execs(s0), ","))
  chk("RS9 nothing was said but the start", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS10 ────────────────────────────────────────────────────────────────────

case("RS10", function()
  reset_stamps()
  local g = gated("jnv-g-rs10")
  local buf, nb = open(three("jnv-g-rs10"))
  local n0, s0 = #notes, #sent
  goto_cell(nb, "c2")
  vim.cmd("JupynvimRunCell")
  wait(3000, function() return queued(nb, "c2") or #since(n0) > 0 end)
  vim.cmd("JupynvimRunAll")
  chk("RS10 :JupynvimRunCell and :JupynvimRunAll queue", queued(nb, "c1") and queued(nb, "c2") and queued(nb, "c3")
    and pending_count(nb) == 2 and #since(n0) == 0, vim.inspect(since(n0)))
  g.open()
  chk("RS10 they ran in order", wait(30000, function() return has_out(nb, "c3", "three") end)
    and table.concat(execs(s0), ",") == "c2,c1,c2,c3", table.concat(execs(s0), ","))
  chk("RS10 nothing was said but the start", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS11 ────────────────────────────────────────────────────────────────────

case("RS11", function()
  reset_stamps()
  local g = gated("jnv-g-rs11")
  local buf, nb = open(three("jnv-g-rs11"))
  local n0, s0 = #notes, #sent
  J.run_all(buf)
  chk("RS11 the cells are queued", queued(nb, "c1") and pending_count(nb) == 1)
  J._handle_kernel_event({ session_id = nb.session_id, event = { kind = "exited" } }, nil)
  chk("RS11 a kernel that died releases them", idle(nb, "c1") and idle(nb, "c3") and nb._pending_runs == nil,
    vim.inspect(nb.cell_state))
  chk("RS11 and says only that it died", #since(n0) == 1 and said(n0, "the kernel died"), vim.inspect(since(n0)))
  g.open()
  wait(20000, function() return started(nb) end)
  settle(1500)
  chk("RS11 nothing ran later", #execs(s0) == 0 and out_text(nb, "c1") == "", vim.inspect(execs(s0)))
  wipe(buf)
end)

-- ── RS12 ────────────────────────────────────────────────────────────────────

case("RS12", function()
  reset_stamps()
  local g = gated("jnv-g-rs12")
  local buf, nb = open(three("jnv-g-rs12"))
  local n0, s0 = #notes, #sent
  J.run_all(buf)
  chk("RS12 the cells are queued", queued(nb, "c1") and pending_count(nb) == 1)
  wipe(buf)
  g.open()
  settle(3000)
  chk("RS12 a closed notebook runs nothing and says nothing", #execs(s0) == 0 and #since(n0) == 0,
    vim.inspect({ execs(s0), since(n0) }))
end)

-- ── RS13 ────────────────────────────────────────────────────────────────────

case("RS13", function()
  reset_stamps()
  local g = gated("jnv-g-rs13")
  local buf, nb = open(nb_file("jnv-g-rs13", { { "c1", 'print("OLD")' } }))
  local n0 = #notes
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") end)
  -- edited the way a user does, in edit mode
  require("jupynvim.notebook.cellmode").enter_edit(buf)
  local _, ranges = nb:to_lines()
  vim.api.nvim_buf_set_lines(buf, ranges[1].start, ranges[1].start + 1, false, { 'print("NEW")' })
  g.open()
  chk("RS13 the queued cell runs the source it holds when the kernel is up",
    wait(30000, function() return has_out(nb, "c1", "NEW") end) and not has_out(nb, "c1", "OLD"), out_text(nb, "c1"))
  chk("RS13 nothing was said but the start", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS14 ────────────────────────────────────────────────────────────────────

case("RS14", function()
  reset_stamps()
  local g = gated("jnv-g-rs14")
  local buf, nb = open(three("jnv-g-rs14"))
  local n0, s0 = #notes, #sent
  press(nb, "c2")
  wait(3000, function() return queued(nb, "c2") end)
  press(nb, "c3")
  wait(3000, function() return queued(nb, "c3") end)
  goto_cell(nb, "c2")
  J.delete_cell(buf)
  chk("RS14 the cell is deleted", wait(5000, function() return nb:get_cell("c2") == nil end))
  g.open()
  chk("RS14 the other queued cell runs", wait(30000, function() return has_out(nb, "c3", "three") end))
  chk("RS14 the deleted cell was not run", table.concat(execs(s0), ",") == "c3", table.concat(execs(s0), ","))
  chk("RS14 no error", #since(n0) == 0, vim.inspect(since(n0)))
  chk("RS14 the surviving cell is done", wait(5000, function() return idle(nb, "c3") end))
  wipe(buf)
end)

-- ── RS15 ────────────────────────────────────────────────────────────────────

case("RS15a", function()
  reset_stamps()
  -- a run asked for while the queued ones are being sent waits behind them
  local g = gated("jnv-g-rs15a")
  local buf, nb = open(three("jnv-g-rs15a"))
  local n0, s0 = #notes, #sent
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") end)
  T.hold = { method = "update_cell_source", sid = nb.session_id }
  local hold = T.hold
  g.open()
  chk("RS15a the queued run is being sent (its first answer is held)", wait(30000, function() return hold.held ~= nil end))
  chk("RS15a the kernel is up", started(nb))
  press(nb, "c2")
  wait(3000, function() return queued(nb, "c2") end)
  chk("RS15a a run asked for now waits behind it", queued(nb, "c2") and #execs(s0) == 0, vim.inspect(execs(s0)))
  hold.release()
  chk("RS15a both run, in the order they were asked for", wait(30000, function() return has_out(nb, "c2", "two") end)
    and table.concat(execs(s0), ",") == "c1,c2", table.concat(execs(s0), ","))
  chk("RS15a the counts are 1 and 2", wait(5000, function() return count_of(nb, "c2") ~= nil end)
    and count_of(nb, "c1") == 1 and count_of(nb, "c2") == 2)
  chk("RS15a a run asked for afterwards goes straight to the kernel",
    (function()
      local s1 = #sent
      press(nb, "c3")
      return wait(15000, function() return has_out(nb, "c3", "three") end) and #execs(s1) == 1
    end)())
  chk("RS15a nothing was said", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

case("RS15b", function()
  reset_stamps()
  -- a stop while the queued runs are being sent holds the rest back
  local g = gated("jnv-g-rs15b")
  local buf, nb = open(three("jnv-g-rs15b"))
  local n0, s0 = #notes, #sent
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") end)
  press(nb, "c2")
  wait(3000, function() return queued(nb, "c2") end)
  chk("RS15b two entries wait", pending_count(nb) == 2)
  T.hold = { method = "update_cell_source", sid = nb.session_id }
  local hold = T.hold
  g.open()
  chk("RS15b the first is being sent", wait(30000, function() return hold.held ~= nil end))
  J.stop_kernel(buf)
  chk("RS15b the stop releases the one still waiting", idle(nb, "c2") and nb._pending_runs == nil, vim.inspect(nb.cell_state))
  hold.release()
  settle(2500)
  chk("RS15b the one still waiting never ran", #execs(s0, "c2") == 0 and out_text(nb, "c2") == "", vim.inspect(execs(s0)))
  chk("RS15b the cell of the first entry is not left queued", idle(nb, "c1") and idle(nb, "c2"), vim.inspect(nb.cell_state))
  wipe(buf)
end)

-- ── RS16 ────────────────────────────────────────────────────────────────────

case("RS16", function()
  reset_stamps()
  local g = gated("jnv-g-rs16")
  local buf, nb = open(three("jnv-g-rs16"))
  local n0, s0 = #notes, #sent
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") end)
  J.restart_kernel(buf)
  chk("RS16 a restart releases the queued run", idle(nb, "c1") and nb._pending_runs == nil, vim.inspect(nb.cell_state))
  g.open()
  chk("RS16 the restart's kernel starts", wait(30000, function() return started(nb) and nb.kernel_starting == nil end),
    ("started=%s starting=%s"):format(tostring(nb.kernel_started), tostring(nb.kernel_starting)))
  settle(1500)
  chk("RS16 nothing ran later and nothing was said", #execs(s0) == 0 and out_text(nb, "c1") == "" and #since(n0) == 0,
    vim.inspect({ execs(s0), since(n0) }))
  wipe(buf)
end)

-- ── RS17 ────────────────────────────────────────────────────────────────────

case("RS17", function()
  reset_stamps()
  -- a backend that does not carry the start: the editor asks for it after the first paint
  local g = gated("jnv-g-rs17")
  g.open()
  T.no_carry = true
  local n0, s0 = #notes, #sent
  local buf, nb = open(three("jnv-g-rs17"))
  chk("RS17 the open carried no start", T.no_carry == nil)
  chk("RS17 the start the editor asks for next counts as in flight when the open returns",
    T.open_ret ~= nil and T.open_ret.starting == true and not T.open_ret.started, vim.inspect(T.open_ret))
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") or has_out(nb, "c1", "one") or #since(n0) > 0 end)
  chk("RS17 the run waits for it and goes once it is up", wait(30000, function() return has_out(nb, "c1", "one") end),
    vim.inspect(since(n0)))
  chk("RS17 nothing was said but the start", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS18 ────────────────────────────────────────────────────────────────────

case("RS18", function()
  reset_stamps()
  local g = gated("jnv-g-rs18")
  g.open()
  local buf, nb = open(three("jnv-g-rs18"))
  chk("RS18 the kernel starts", wait(30000, function() return started(nb) end))
  J.stop_kernel(buf)
  chk("RS18 the stop is answered", wait(10000, function() return nb.retiring == nil end))
  g.close()
  local n0, s0 = #notes, #sent
  J.start_kernel(buf)
  chk("RS18 a start by request is a start in flight", nb.kernel_starting == true and not started(nb))
  press(nb, "c3")
  wait(3000, function() return queued(nb, "c3") or #since(n0) > 0 end)
  chk("RS18 the run is queued, with no message", queued(nb, "c3") and #since(n0) == 0, vim.inspect(since(n0)))
  g.open()
  chk("RS18 it runs once the kernel is up", wait(30000, function() return has_out(nb, "c3", "three") end)
    and table.concat(execs(s0), ",") == "c3", table.concat(execs(s0), ","))
  chk("RS18 nothing was said but the start", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS19 ────────────────────────────────────────────────────────────────────

case("RS19", function()
  reset_stamps()
  -- a restart whose start fails (the kernelspec's interpreter is gone): its
  -- answer is held back, so that the run is asked for while it is in flight
  local path = nb_file("jnvbroken", { { "c1", 'print("never")' }, { "c2", 'print("never2")' } }, "jnvlang")
  local buf, nb = open(path)
  chk("RS19 the open's start fails", wait(10000, function() return nb.kernel_error ~= nil end), tostring(nb.kernel_error))
  local n0, s0 = #notes, #sent
  T.hold = { method = "restart_kernel", sid = nb.session_id }
  local hold = T.hold
  J.restart_kernel(buf)
  chk("RS19 the restart's answer is in", wait(20000, function() return hold.held ~= nil end))
  chk("RS19 the restart is in flight for the editor", nb.kernel_starting == true and not started(nb))
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") or #since(n0) > 0 end)
  J.run_all(buf)
  chk("RS19 the runs are queued", queued(nb, "c1") and queued(nb, "c2") and pending_count(nb) == 2 and #since(n0) == 0,
    vim.inspect(since(n0)))
  hold.release()
  chk("RS19 the restart failed", nb.kernel_error ~= nil and not nb.kernel_starting, tostring(nb.kernel_error))
  chk("RS19 the cells are released", idle(nb, "c1") and idle(nb, "c2") and nb._pending_runs == nil, vim.inspect(nb.cell_state))
  local errs = since(n0)
  local line = "jupynvim: no working kernel for 'jnvbroken': 'jnvbroken' " .. GONE .. " is missing. Pick a kernel with :JupynvimKernel."
  chk("RS19 the only message is the start's line", #errs == 1 and errs[1] == line, vim.inspect(errs))
  chk("RS19 nothing was sent for the runs", #execs(s0) == 0, vim.inspect(execs(s0)))
  wipe(buf)
end)

-- ── RS20 ────────────────────────────────────────────────────────────────────

case("RS20", function()
  reset_stamps()
  -- a kernel that died, then a restart: the notebook has a kernel again
  local g = gated("jnv-g-rs20")
  g.open()
  local buf, nb = open(three("jnv-g-rs20"))
  chk("RS20 the kernel starts", wait(30000, function() return started(nb) end))
  J._handle_kernel_event({ session_id = nb.session_id, event = { kind = "exited" } }, nil)
  chk("RS20 the death leaves the notebook with no kernel", nb.kernel_started == false)
  g.close()
  local n0, s0 = #notes, #sent
  J.restart_kernel(buf)
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") or #since(n0) > 0 end)
  chk("RS20 a run during the restart is queued", queued(nb, "c1") and #since(n0) == 0, vim.inspect(since(n0)))
  g.open()
  chk("RS20 it runs on the new kernel", wait(30000, function() return has_out(nb, "c1", "one") end))
  chk("RS20 the restart leaves the notebook with a started kernel", started(nb) and nb.kernel_starting == nil)
  press(nb, "c2")
  chk("RS20 a run afterwards goes straight to the kernel", wait(15000, function() return has_out(nb, "c2", "two") end)
    and nb._pending_runs == nil and #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS21 ────────────────────────────────────────────────────────────────────

case("RS21", function()
  reset_stamps()
  -- a restart replaces the open's start: the run waits for the newest start and runs once
  local g = gated("jnv-g-rs21")
  local buf, nb = open(three("jnv-g-rs21"))
  local n0, s0 = #notes, #sent
  J.restart_kernel(buf)
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") or #since(n0) > 0 end)
  chk("RS21 the run waits for the newest start", queued(nb, "c1") and pending_count(nb) == 1, vim.inspect(since(n0)))
  g.open()
  chk("RS21 it runs once", wait(30000, function() return has_out(nb, "c1", "one") end) and #execs(s0, "c1") == 1,
    vim.inspect(execs(s0)))
  settle(500)
  chk("RS21 and only once, with only the start's messages", #execs(s0, "c1") == 1 and #since(n0) == 0,
    vim.inspect({ execs(s0), since(n0) }))
  wipe(buf)
end)

-- ── RS22 ────────────────────────────────────────────────────────────────────

case("RS22", function()
  reset_stamps()
  local g = gated("jnv-g-rs22")
  local buf, nb = open(three("jnv-g-rs22"))
  local n0, s0 = #notes, #sent
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") end)
  press(nb, "c1")
  wait(3000, function() return pending_count(nb) == 2 end)
  chk("RS22 two runs of one cell are two entries, the cell counts both", pending_count(nb) == 2 and st(nb, "c1").pending == 2,
    vim.inspect(nb.cell_state.c1))
  g.open()
  chk("RS22 it runs twice", wait(30000, function() return #execs(s0, "c1") == 2 end), vim.inspect(execs(s0)))
  chk("RS22 and is done", wait(10000, function() return idle(nb, "c1") end), vim.inspect(nb.cell_state.c1))
  wipe(buf)
end)

-- ── RS23 ────────────────────────────────────────────────────────────────────

case("RS23", function()
  reset_stamps()
  local g = gated("jnv-g-rs23")
  local buf, nb = open(nb_file("jnv-g-rs23", { { "m1", "# title", "markdown" }, { "c1", 'print("one")' } }))
  local n0, s0 = #notes, #sent
  press(nb, "m1")
  settle(500)
  chk("RS23 a markdown cell is not queued and is not run", not queued(nb, "m1") and pending_count(nb) == 0 and #execs(s0) == 0
    and #since(n0) == 0, vim.inspect({ nb.cell_state, since(n0) }))
  g.open()
  wipe(buf)
end)

-- ── RS24 ────────────────────────────────────────────────────────────────────

case("RS24", function()
  reset_stamps()
  local g = gated("jnv-g-rs24")
  local buf, nb = open(three("jnv-g-rs24"))
  local n0, s0 = #notes, #sent
  press(nb, "c1", { advance = true })
  wait(3000, function() return queued(nb, "c1") or #since(n0) > 0 end)
  chk("RS24 the cell is queued, with no message", queued(nb, "c1") and #since(n0) == 0, vim.inspect(since(n0)))
  local CellMode = require("jupynvim.notebook.cellmode")
  chk("RS24 the cursor advanced to the next cell", wait(3000, function()
    return CellMode.cell_idx_at(buf, vim.api.nvim_win_get_cursor(0)[1]) == 2 end),
    tostring(CellMode.cell_idx_at(buf, vim.api.nvim_win_get_cursor(0)[1])))
  g.open()
  chk("RS24 it runs once the kernel is up", wait(30000, function() return has_out(nb, "c1", "one") end)
    and table.concat(execs(s0), ",") == "c1", table.concat(execs(s0), ","))
  chk("RS24 nothing was said but the start", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS25 ────────────────────────────────────────────────────────────────────

case("RS25", function()
  reset_stamps()
  local g = installing("jnv-g-install")
  -- The install's message counts from before the open: the backend starts the
  -- kernel, and says it installs ipykernel, while the open is still being
  -- answered, so on a slow machine the message is in before open() returns.
  local n_open = #notes
  local buf, nb = open(three("jnv-g-install"))
  local n0, s0 = #notes, #sent
  chk("RS25 the start is in flight", nb.kernel_starting == true and not started(nb))
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") or #since(n0) > 0 end)
  J.run_below(buf)
  chk("RS25 the runs are queued, without the still-starting warning", queued(nb, "c1") and queued(nb, "c3")
    and #since(n0) == 0, vim.inspect(since(n0)))
  chk("RS25 the backend is installing ipykernel", wait(10000, function() return said(n_open, "installing ipykernel") end),
    vim.inspect(notes))
  settle(1500)
  chk("RS25 still waiting after a while of the install", queued(nb, "c1") and not started(nb) and #execs(s0) == 0
    and pending_count(nb) == 2, vim.inspect(nb.cell_state))
  g.open()
  chk("RS25 the runs go once the install and the start are over, in order", wait(40000, function() return has_out(nb, "c3", "three") end)
    and table.concat(execs(s0), ",") == "c1,c1,c2,c3", table.concat(execs(s0), ","))
  chk("RS25 nothing was said but the start", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS26 ────────────────────────────────────────────────────────────────────

case("RS26", function()
  reset_stamps()
  local ga, gb = gated("jnv-g-rs26a"), gated("jnv-g-rs26b")
  local buf, nb = open(three("jnv-g-rs26a"))
  local n0, s0 = #notes, #sent
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") end)
  -- the first start succeeds, and the answer to its setup is held back
  T.hold = { method = "execute_silent", sid = nb.session_id }
  local hold = T.hold
  ga.open()
  chk("RS26 the first start is up and its setup is answered", wait(30000, function() return hold.held ~= nil end))
  chk("RS26 the kernel is started", started(nb))
  -- a newer start begins now
  J.start_kernel(buf, "jnv-g-rs26b")
  chk("RS26 the newer start is in flight", nb.kernel_starting == true)
  hold.release()
  settle(500)
  chk("RS26 the older start's success does not send the queue", queued(nb, "c1") and #execs(s0) == 0 and pending_count(nb) == 1,
    vim.inspect(execs(s0)))
  gb.open()
  chk("RS26 the newest start's success does", wait(30000, function() return has_out(nb, "c1", "one") end)
    and table.concat(execs(s0), ",") == "c1", table.concat(execs(s0), ","))
  chk("RS26 nothing was said but the starts", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- ── RS27 ────────────────────────────────────────────────────────────────────

case("RS27", function()
  reset_stamps()
  local g = gated("jnv-g-rs27")
  local buf, nb = open(three("jnv-g-rs27"))
  local n0, s0 = #notes, #sent
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") end)
  press(nb, "c2")
  wait(3000, function() return queued(nb, "c2") end)
  goto_cell(nb, "c1")
  J.set_cell_type(buf, "markdown")
  chk("RS27 the cell is text now", wait(5000, function() local c = nb:get_cell("c1"); return c and c.cell_type == "markdown" end))
  g.open()
  chk("RS27 the other queued cell runs", wait(30000, function() return has_out(nb, "c2", "two") end))
  chk("RS27 the text cell was not run", table.concat(execs(s0), ",") == "c2", table.concat(execs(s0), ","))
  chk("RS27 nothing was said", #since(n0) == 0, vim.inspect(since(n0)))
  chk("RS27 the text cell is not left queued", idle(nb, "c1"), vim.inspect(nb.cell_state.c1))
  wipe(buf)
end)

-- ── RS28 ────────────────────────────────────────────────────────────────────

case("RS28", function()
  reset_stamps()
  local g = gated("jnv-g-rs28")
  local buf, nb = open(three("jnv-g-rs28"))
  local n0, s0 = #notes, #sent
  press(nb, "c1")
  wait(3000, function() return queued(nb, "c1") end)
  press(nb, "c2")
  wait(3000, function() return queued(nb, "c2") end)
  -- the backend client cannot be reached once, when the first entry is sent
  local real = J._nb_client
  local raised = 0
  J._nb_client = function(n)
    if n == nb and raised == 0 and started(nb) and nb._pending_runs ~= nil then raised = 1; error("no backend for this notebook") end
    return real(n)
  end
  g.open()
  chk("RS28 the second entry still runs", wait(30000, function() return has_out(nb, "c2", "two") end))
  J._nb_client = real
  chk("RS28 the first entry was not run, and its cell is released", raised == 1 and idle(nb, "c1") and out_text(nb, "c1") == ""
    and table.concat(execs(s0), ",") == "c2", table.concat(execs(s0), ","))
  local errs = since(n0)
  chk("RS28 the error is shown once", #errs == 1 and errs[1]:find("no backend for this notebook", 1, true) ~= nil, vim.inspect(errs))
  chk("RS28 the queue is gone", wait(5000, function() return nb._pending_runs == nil end))
  wipe(buf)
end)

-- ── RS29 ────────────────────────────────────────────────────────────────────

case("RS29", function()
  reset_stamps()
  local g = gated("jnv-g-rs29")
  local buf, nb = open(three("jnv-g-rs29"))
  local n0, s0 = #notes, #sent
  J.run_all(buf)
  chk("RS29 the cells are queued", queued(nb, "c1") and queued(nb, "c3") and pending_count(nb) == 1)
  T.hold = { method = "update_cell_source", sid = nb.session_id }
  local hold = T.hold
  g.open()
  chk("RS29 the queue is being sent (its first answer is held)", wait(30000, function() return hold.held ~= nil end))
  -- a newer start, of a kernel that cannot start, fails now
  local n1 = #notes
  J.start_kernel(buf, "jnvbroken")
  chk("RS29 the newer start fails", wait(10000, function() return nb.kernel_error ~= nil end), tostring(nb.kernel_error))
  chk("RS29 its line is the message", #since(n1) == 1 and since(n1)[1]:find("jnvbroken", 1, true) ~= nil, vim.inspect(since(n1)))
  chk("RS29 the entry being sent keeps its cells queued", queued(nb, "c1") and queued(nb, "c2") and queued(nb, "c3"),
    vim.inspect(nb.cell_state))
  hold.release()
  chk("RS29 the three cells run, in order", wait(30000, function() return has_out(nb, "c3", "three") end)
    and table.concat(execs(s0), ",") == "c1,c2,c3", table.concat(execs(s0), ","))
  chk("RS29 and are done", wait(5000, function() return idle(nb, "c1") and idle(nb, "c2") and idle(nb, "c3") end),
    vim.inspect(nb.cell_state))
  wipe(buf)
end)

-- ── RS30 ────────────────────────────────────────────────────────────────────

case("RS30", function()
  reset_stamps()
  local g = gated("jnv-g-rs30")
  g.open()
  local buf, nb = open(three("jnv-g-rs30"))
  chk("RS30 the kernel starts", wait(30000, function() return started(nb) end))
  local real = J._nb_client
  J._nb_client = function(n)
    if n == nb then error("no backend for this notebook") end
    return real(n)
  end
  local ok = pcall(J.restart_kernel, buf)
  J._nb_client = real
  chk("RS30 the restart fails as it did", not ok)
  chk("RS30 no start is marked in flight and the kernel is as it was", nb.kernel_starting == nil and started(nb),
    ("starting=%s started=%s"):format(tostring(nb.kernel_starting), tostring(nb.kernel_started)))
  press(nb, "c1")
  chk("RS30 a run goes straight to the kernel", wait(15000, function() return has_out(nb, "c1", "one") end))
  wipe(buf)
end)

-- ── RS31 ────────────────────────────────────────────────────────────────────

case("RS31", function()
  reset_stamps()
  local g = gated("jnv-g-rs31")
  g.open()
  local buf, nb = open(three("jnv-g-rs31"))
  chk("RS31 the kernel starts", wait(30000, function() return started(nb) end))
  -- no spec is known (the open's start failed, say), and the restart's is in flight
  nb.kernel_spec = nil
  T.hold = { method = "restart_kernel", sid = nb.session_id }
  local hold = T.hold
  J.restart_kernel(buf)
  chk("RS31 the restart's answer is in", wait(20000, function() return hold.held ~= nil end))
  local told = false
  J._with_kernel_python(nb, function() told = true end)
  chk("RS31 a waiter waits for the kernel in flight", not told)
  hold.release()
  chk("RS31 the restart's end lets it go on", told, tostring(nb.kernel_starting))
  g.open()
  wipe(buf)
end)

-- ── RS32 ────────────────────────────────────────────────────────────────────

case("RS32", function()
  reset_stamps()
  local g = gated("jnv-g-rs32")
  g.open()
  -- a backend that does not carry the start; the start the editor asks for
  -- after the first paint is kept back until the case makes it
  T.no_carry = true
  local made = J._start_marked
  local held
  J._start_marked = function(b, name, seq) held = { b, name, seq } end
  local n0 = #notes
  local buf, nb = open(three("jnv-g-rs32"))
  chk("RS32 the start is waiting to be made", wait(5000, function() return held ~= nil end))
  J._start_marked = made
  chk("RS32 it counts as in flight", nb.kernel_starting == true and not started(nb))
  press(nb, "c1")
  wait(5000, function() return queued(nb, "c1") end)
  chk("RS32 the run waits for it", queued(nb, "c1") and nb._pending_runs ~= nil and #nb._pending_runs == 1)
  -- its request cannot be made: the notebook's backend is not there
  local real = J._nb_client
  J._nb_client = function(n)
    if n == nb then error("no backend for this notebook") end
    return real(n)
  end
  local ok, err = pcall(J._start_marked, held[1], held[2], held[3])
  J._nb_client = real
  chk("RS32 the error is raised as it was", not ok and tostring(err):find("no backend for this notebook", 1, true) ~= nil,
    tostring(err))
  chk("RS32 no start is in flight any more", nb.kernel_starting == nil and not started(nb),
    ("starting=%s started=%s"):format(tostring(nb.kernel_starting), tostring(nb.kernel_started)))
  chk("RS32 the run is released, with no message", not queued(nb, "c1") and nb._pending_runs == nil and #since(n0) == 0,
    vim.inspect({ queued(nb, "c1"), nb._pending_runs, since(n0) }))
  chk("RS32 whoever waited for the start's interpreter went on", nb._spec_waiters == nil)
  wipe(buf)
end)

-- ── RS33 ────────────────────────────────────────────────────────────────────

case("RS33", function()
  reset_stamps()
  local g = gated("jnv-g-rs33")
  local buf, nb = open(three("jnv-g-rs33"))
  local n0, s0 = #notes, #sent
  J.run_all(buf)
  chk("RS33 the cells are queued", queued(nb, "c1") and queued(nb, "c3") and pending_count(nb) == 1)
  -- a run whose source is on its way to the backend when the interrupt comes
  local u0 = #sent
  press(nb, "c2")
  chk("RS33 the run's source went out", sent[u0 + 1] ~= nil and sent[u0 + 1].method == "update_cell_source")
  J.interrupt_kernel(buf)
  chk("RS33 the interrupt takes the queued runs back at once",
    idle(nb, "c1") and idle(nb, "c2") and idle(nb, "c3") and nb._pending_runs == nil, vim.inspect(nb.cell_state))
  settle(500)
  chk("RS33 the run whose source was being answered is not queued after it",
    idle(nb, "c2") and nb._pending_runs == nil, vim.inspect({ nb.cell_state, pending_count(nb) }))
  -- a run asked for after the interrupt waits for the start as any does
  press(nb, "c3")
  chk("RS33 a run after the interrupt waits", wait(5000, function() return queued(nb, "c3") end) and pending_count(nb) == 1)
  g.open()
  chk("RS33 the kernel starts", wait(30000, function() return started(nb) end))
  chk("RS33 the run after the interrupt runs", wait(20000, function() return has_out(nb, "c3", "three") end),
    out_text(nb, "c3"))
  settle(1000)
  chk("RS33 only it ran: the runs taken back never reached the kernel",
    table.concat(execs(s0), " ") == "c3" and out_text(nb, "c1") == "" and out_text(nb, "c2") == "",
    vim.inspect(execs(s0)))
  chk("RS33 nothing was said", #since(n0) == 0, vim.inspect(since(n0)))
  wipe(buf)
end)

-- open every gate so no kernel waits, whatever a case left
for _, g in ipairs(gates) do g.open() end
io.write(fails == 0 and "ALL RUN-WHILE-STARTING CHECKS PASSED\n" or ("%d RUN-WHILE-STARTING CHECKS FAILED\n"):format(fails))
vim.cmd(fails == 0 and "qa!" or "cquit 1")
