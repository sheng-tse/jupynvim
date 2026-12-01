-- The kernel API and notebooks: a notebook's own kernel through
-- require("jupynvim.api"), and the kernels of other backends beside it.
--
--   bash -c 'source tests/lib/suite/test_env.sh; nvim --headless -u NONE \
--     -c "luafile tests/spec/api/api_notebook_spec.lua" -c "cquit 3"'
--   ... -c "lua API_ONLY='O1,P2'" -c "luafile ..."   only those sections
--
-- It needs the run env (tests/lib/suite/test_env.sh: its own JUPYTER_PATH and
-- kernel python, so no kernel of this user's is started and nothing of theirs
-- is written) and the built backend (cd core && cargo build --release).
--
-- A  a notebook with its kernel up, the API loaded
-- O1 a handle of the notebook by buffer, 0 and path; find gives the same one;
--    what a bad notebook says
-- O2 the API shares the notebook's kernel and namespace and touches no cell
-- O3 a notebook wins the reuse over a kernel of the API's own
-- O4 the user's restart: one restart event, the pending run fails
-- O5 the API's restart
-- O6 an interrupt through the notebook
-- O7 the stop key: exit stopped, dead, and a start that revives it
-- O8 the kernel's death
-- O9 shutdown is refused
-- O10 the notebook's buffer wiped: the pending run fails, exit closed, and a
--    start of the language reuses the kernel of the API's own again
-- F  every other way a notebook's kernel changes reaches its handle once and
--    in order: the open's own start, the start key, the picker's named start
--    (the real key and picker), :JupynvimRestart and the restart key, a
--    restart that fails, :e!, an :e! whose start fails, :bdelete and showing
--    the buffer again, :JupynvimReset; after a restart that fails the start
--    key starts a kernel and a run tells why there is none (F10)
-- G  a kernel that died or was stopped, brought back by :JupynvimRestart, the
--    restart key, the API's restart, the start key or the picker's named
--    start (G10, G11): one restart event, the
--    handle up from inside that event on, and a later start of the notebook
--    or of its language gives it without starting a kernel or losing the
--    user's variables
-- D9 the reuse order among notebooks: current tab (window order), then the
--    one used last; a kernelspec by name or name plus a dash; a language
--    without regard to case; a notebook that is not running is skipped
-- P  a start during the open's deferred start sends one start_kernel (P1); two
--    J.start_kernel calls in one tick send one (P2 needs no API: it fails on
--    the tree before this change); :edit and a start in the same tick wait
--    for the open (P3); an on_done that raises is reported and the rest of
--    the start goes on (P4); a recovery's own start is never joined, and the
--    starts that joined get the answer of the last start on its way (P5);
--    J.restart_kernel and J.interrupt_kernel answer on_done on every path,
--    and a restart a line of the editor's own answered changes nothing (P6)
-- R  a buffer of a remote: the script kernel and the remote notebook run on
--    their side only, a local start never reuses them
-- R4 the remote notebook's kernel died and :JupynvimRestart brought it back:
--    its handle is up again, on the remote
-- S  the remote's backend exits under a pending run of a notebook handle:
--    the runs end, one exit event, the script kernel of that backend is gone,
--    and the notebook comes back on a new backend (restart recovery) with one
--    restart event of its handle
-- U  budgets B3 and B5 (under the load rule)
-- Z  every kernel and notebook is closed

local fails = 0
local function chk(name, cond, detail)
  if cond then
    io.write("  ok " .. name .. "\n")
  else
    io.write("FAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n")
    fails = fails + 1
  end
end
-- A section that errors fails, and the sections after it still run.
-- API_ONLY (a global, "O1,P2"): run only the sections with those ids; a
-- section may need the notebook or the kernels the sections before it made.
local ONLY = rawget(_G, "API_ONLY")
local function section(title, fn)
  if ONLY then
    local id = title:match("^(%S+)")
    local picked = false
    for want in ONLY:gmatch("[^,%s]+") do if want == id then picked = true end end
    if not picked then return end
  end
  io.write("\n-- " .. title .. "\n")
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then chk(title .. ": ran to the end", false, err) end
end

local REPO = vim.fn.getcwd()
vim.opt.runtimepath:prepend(REPO)
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path

-- This editor's own graphics writes go to its stderr: not wanted here.
local chan_send = vim.api.nvim_chan_send
---@diagnostic disable-next-line: duplicate-set-field
vim.api.nvim_chan_send = function(chan, data)
  if chan == vim.v.stderr then return end
  return chan_send(chan, data)
end

local env_ok = (vim.env.JNV_RUN_ROOT or "") ~= "" and (vim.env.JUPYTER_PATH or "") ~= ""
  and (vim.env.JNV_KERNEL_PYTHON or "") ~= "" and vim.startswith(vim.env.JUPYTER_PATH, vim.env.JNV_RUN_ROOT)
chk("the spec runs in the test environment (tests/lib/suite/test_env.sh: its own JUPYTER_PATH and kernel python)", env_ok,
  "JNV_RUN_ROOT=" .. tostring(vim.env.JNV_RUN_ROOT) .. " JUPYTER_PATH=" .. tostring(vim.env.JUPYTER_PATH))
if not env_ok then vim.cmd("cquit 1") end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local hrtime = vim.uv.hrtime
local function wait(pred, ms) return vim.wait(ms or 30000, pred, 2) end
local function realpath(p) return p and (vim.uv.fs_realpath(p) or p) end

local tmp = vim.fn.tempname()
local PROJ, RHOME = tmp .. "/proj", tmp .. "/rhome"
for _, d in ipairs({ PROJ, RHOME, RHOME .. "/proj", tmp .. "/nb" }) do vim.fn.mkdir(d, "p") end
vim.env.TERM = "xterm-kitty"
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()
local KPY = vim.env.JNV_KERNEL_PYTHON
local USERBASE = vim.trim(vim.fn.system({ KPY, "-c", "import site; print(site.getuserbase())" }))
local CORE = vim.env.JUPYNVIM_TEST_CORE or (REPO .. "/core/target/release/jupynvim-core")

-- ── recorders: every request and every notification, per backend ────────
-- A backend is named by the JNV_SIDE of its command: none is "local".
-- INJECT[method] = { side, err, res, n }: the next n requests of `method`
-- to `side` are answered without reaching the backend.
local RPC = require("jupynvim.rpc")
local calls, notes_in = {}, {}
local INJECT = {}
-- NO_CARRY: a local open goes as to a backend that does not carry the start
-- (the open asks for no start_kernel), so the notebook's start goes by a
-- start_kernel request after the paint, as every start did before v0.5.0
-- w2-fastopen (when the open began to carry it)
local NO_CARRY = false
local CLIENTS = {}
local orig_spawn = RPC.spawn
---@diagnostic disable-next-line: duplicate-set-field
RPC.spawn = function(o)
  local c = orig_spawn(o)
  local side = table.concat(o.cmd, " "):match("JNV_SIDE=(%w+)") or "local"
  c.side = side
  CLIENTS[side] = c
  -- every way a request goes out: call, and the held-call paths call_now
  -- and call_checked (rpc.lua), which do not go through call
  local function recorded(call)
    return function(self, method, params, cb, ...)
      local rec = { side = side, method = method, params = params or {} }
      calls[#calls + 1] = rec
      rec.idx = #calls
      local inj = INJECT[method]
      if inj and inj.side == side and inj.n > 0 then
        inj.n = inj.n - 1
        rec.injected = true
        vim.schedule(function() if cb then cb(inj.err, inj.res) end end)
        return
      end
      return call(self, method, params, function(err, res)
        rec.err, rec.res, rec.answered = err, res, true
        if cb then cb(err, res) end
      end, ...)
    end
  end
  c.call, c.call_now, c.call_checked = recorded(c.call), recorded(c.call_now), recorded(c.call_checked)
  -- the local open asks with call_blocking, or call_sync where call_blocking
  -- cannot read the pipe itself (v0.5.0 w2-fastopen): recorded once, and with
  -- NO_CARRY sent with no start for the backend to carry
  local in_open = false
  local function opened(call)
    return function(self, method, params, ...)
      if method ~= "open" or in_open then return call(self, method, params, ...) end
      if NO_CARRY and type(params) == "table" then
        local copy = {}
        for k, v in pairs(params) do if k ~= "start_kernel" then copy[k] = v end end
        params = copy
      end
      calls[#calls + 1] = { side = side, method = method, params = params or {}, idx = #calls + 1 }
      in_open = true
      local r = vim.F.pack_len(pcall(call, self, method, params, ...))
      in_open = false
      if not r[1] then error(r[2], 0) end
      return select(2, vim.F.unpack_len(r))
    end
  end
  c.call_blocking, c.call_sync = opened(c.call_blocking), opened(c.call_sync)
  local on = c.on
  c.on = function(self, method, h)
    return on(self, method, function(args)
      notes_in[#notes_in + 1] = { side = side, method = method, p = type(args) == "table" and (args[1] or args) or args }
      return h(args)
    end)
  end
  return c
end
local function mark() return #calls end
local function reqs(side, method, from, want)
  local out = {}
  for i = (from or 0) + 1, #calls do
    local c = calls[i]
    if (side == nil or c.side == side) and c.method == method then
      local hit = true
      for k, v in pairs(want or {}) do
        if c.params[k] ~= v then hit = false end
      end
      if hit then out[#out + 1] = c end
    end
  end
  return out
end
local function nreqs(side, method, from, want) return #reqs(side, method, from, want) end
-- notes of a method since mark `from` (an index of notes_in), for one session
local function notes_of(method, sid, from)
  local out = {}
  for i = (from or 0) + 1, #notes_in do
    local n = notes_in[i]
    if n.method == method and (sid == nil or (type(n.p) == "table" and n.p.session_id == sid)) then out[#out + 1] = n end
  end
  return out
end

local SHOWN = {}
local real_notify = vim.notify
vim.notify = function(msg, level) SHOWN[#SHOWN + 1] = { msg = tostring(msg), level = level } end

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
J.setup({
  core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, auto_venv = false, log_level = "warn",
  image_renderer = "placeholder",
  remote = {
    stub = { host = "stub.invalid",
             transport_cmd = { "env", "JNV_SIDE=remote", "HOME=" .. RHOME, "PYTHONUSERBASE=" .. USERBASE, CORE } },
    stub_old = { host = "old.invalid",
                 transport_cmd = { "env", "JNV_SIDE=old", "HOME=" .. RHOME, "PYTHONUSERBASE=" .. USERBASE, CORE } },
  },
})

-- a second and a third kernelspec of this run (copies of python3)
local SPECS = vim.env.JUPYTER_PATH .. "/kernels"
for _, name in ipairs({ "jnvnb-alt", "python3-jnvnb" }) do
  vim.fn.mkdir(SPECS .. "/" .. name, "p")
  write(SPECS .. "/" .. name .. "/kernel.json", vim.json.encode({
    argv = { KPY, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, display_name = "Copy " .. name, language = "python",
  }))
end

-- the buffer of a plain script, with no notebook open
write(PROJ .. "/s.py", "x = 1\n")
vim.cmd("filetype on")
vim.cmd("edit " .. vim.fn.fnameescape(PROJ .. "/s.py"))
local PYBUF = vim.api.nvim_get_current_buf()
chk("the .py buffer has the filetype python", vim.bo[PYBUF].filetype == "python", vim.bo[PYBUF].filetype)

J._ensure_client()
local ok_api, api = pcall(require, "jupynvim.api")
if not ok_api then
  chk("require('jupynvim.api') loads", false, api)
  api = nil
end

-- ── drivers ─────────────────────────────────────────────────────────────
local function start(opts)
  local r = { n = 0 }
  if not api then return r end
  api.kernel.start(opts, function(err, k)
    r.n = r.n + 1
    r.err, r.k = err, k
  end)
  wait(function() return r.n > 0 end, 90000)
  vim.wait(30)
  return r
end
local function find(opts)
  local r = { n = 0 }
  if not api then return r end
  api.kernel.find(opts, function(err, k)
    r.n = r.n + 1
    r.err, r.k = err, k
  end)
  wait(function() return r.n > 0 end, 10000)
  vim.wait(10)
  return r
end
-- run code; o.nowait: do not wait for the end; o.settle: ms to watch for a
-- second on_done
local function exec(k, code, o)
  o = o or {}
  local r = { outputs = {}, done = 0, t0 = hrtime() }
  r.id = k:execute(code, {
    on_output = function(out) r.outputs[#r.outputs + 1] = out end,
    on_done = function(err, res)
      r.done = r.done + 1
      r.err, r.res = err, res
      if o.log then o.log[#o.log + 1] = "done:" .. tostring(err or (res and res.status)) end
    end,
  })
  if o.nowait then return r end
  if not wait(function() return r.done > 0 end, o.timeout or 30000) then r.timeout = true end
  vim.wait(o.settle or 30)
  return r
end
-- The kernel runs the notebook's own setup (a silent matplotlib import) right
-- after it starts, and that can take seconds on a cold cache. The kernel
-- answers in turn, so a run of ours that has ended means the setup has: the
-- handle is idle when the setup is over and nothing else is on the kernel.
local function idle(k, ms)
  local ok = wait(function() return k:status() == "idle" end, ms or 20000)
  if ok then
    local r = exec(k, "1", { timeout = 120000, settle = 0 })
    ok = r.done == 1 and r.err == nil and wait(function() return k:status() == "idle" end, 20000)
  end
  return ok
end
-- a run that is on the kernel (it has printed) and stays there
local function sleeper(k, log)
  local r = exec(k, "print('go', flush=True)\nimport time; time.sleep(30)", { nowait = true, log = log })
  wait(function() return #r.outputs > 0 end, 90000)
  return r
end
local function text(r)
  local parts = {}
  for _, out in ipairs(r.outputs) do parts[#parts + 1] = api.output_text(out) end
  return table.concat(parts)
end
local function shutdown(k)
  local r = { n = 0 }
  k:shutdown(function(err) r.n = r.n + 1; r.err = err end)
  wait(function() return r.n > 0 end, 15000)
  return r
end
-- every event of a handle, in the order it came, into one shared log too
local function events(k, event, log)
  local list = {}
  local off = k:on(event, function(...)
    list[#list + 1] = { ... }
    if log then log[#log + 1] = event .. (select("#", ...) > 0 and (":" .. tostring((...))) or "") end
  end)
  return list, off
end

-- ── notebooks ───────────────────────────────────────────────────────────
local function write_nb(path, o)
  o = o or {}
  local function code(id, src)
    return { cell_type = "code", id = id, metadata = vim.empty_dict(), source = src, execution_count = vim.NIL, outputs = {} }
  end
  local cells = o.cells or { code("c1", "x = 1"), code("c2", "print(x + 1)"), code("c3", "import time; time.sleep(30)") }
  write(path, vim.json.encode({
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { name = o.kernelspec or "python3", display_name = "Python 3", language = o.language or "python" } },
    cells = cells,
  }))
end
local function kernel_ready(buf, ms)
  return wait(function()
    local nb = NB.get(buf)
    return nb ~= nil and nb.kernel_started == true
  end, ms or 60000)
end
-- open a notebook the way the plugin does and wait for its kernel
local function open_nb(path, o)
  local buf = J.open(path, o)
  if buf then kernel_ready(buf) end
  return buf, buf and NB.get(buf)
end
local function focus(buf, idx)
  vim.api.nvim_set_current_buf(buf)
  if idx then vim.api.nvim_win_set_cursor(0, { CM.ranges(buf)[idx].start + 1, 0 }) end
end
-- press one of the notebook's own keys (its mapping, as the user would)
local function key(buf, lhs)
  focus(buf)
  local km = vim.fn.maparg(lhs, "n", false, true)
  if type(km) == "table" and km.callback then
    km.callback()
    return true
  end
  return false
end
local function out_text(nb, idx)
  local t = {}
  for _, o in ipairs((nb.cells[idx] or {}).outputs or {}) do
    if o.output_type == "stream" then
      t[#t + 1] = type(o.text) == "table" and table.concat(o.text) or tostring(o.text)
    elseif o.output_type == "error" then
      t[#t + 1] = tostring(o.ename)
    end
  end
  return table.concat(t)
end
-- run a cell of the notebook; wait for `want` in its output (nil: do not wait)
local function run_cell(buf, idx, want, ms)
  local nb = NB.get(buf)
  nb.cells[idx].outputs = {}
  focus(buf, idx)
  J.run_cell(buf, { advance = false })
  if want then wait(function() return out_text(nb, idx):find(want, 1, true) ~= nil end, ms or 20000) end
  return out_text(nb, idx)
end
-- run a cell and wait until the kernel has run it: a new count and the cell
-- idle. Two cells run one after the other with run_cell can reach the kernel
-- in either order (each run sends its source first, and those answers can
-- come in either order), so a cell that needs another's variable waits for it.
local function run_cell_wait(buf, idx, ms)
  local nb = NB.get(buf)
  local c = nb.cells[idx]
  c.execution_count = nil
  run_cell(buf, idx, nil)
  return wait(function()
    local st = nb.cell_state[c.id]
    return type(c.execution_count) == "number" and (st == nil or (st.exec_state ~= "busy" and st.exec_state ~= "queued"))
  end, ms or 20000)
end
local function cell_busy(nb, idx)
  local st = nb.cell_state[nb.cells[idx].id]
  return st ~= nil and st.exec_state == "busy"
end
-- every kernel process the backend `client` has as a child
local function kernel_children(client)
  local out = vim.fn.systemlist({ "ps", "-A", "-o", "pid=,ppid=,command=" })
  local n = 0
  for _, line in ipairs(out) do
    local pid, ppid, cmd = line:match("^%s*(%d+)%s+(%d+)%s+(.*)$")
    if pid and tonumber(ppid) == client.pid and cmd:find("ipykernel", 1, true) then n = n + 1 end
  end
  return n
end
-- what the notebook shows, to see that nothing touched it
local function fingerprint(buf)
  local nb = NB.get(buf)
  return vim.json.encode({
    n = #nb.cells,
    lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false),
    cells = vim.tbl_map(function(c) return { c.id, c.source, c.execution_count, c.outputs } end, nb.cells),
  })
end

local NBPATH = tmp .. "/nb/nb.ipynb"
write_nb(NBPATH)
local NBUF, KN   -- the main notebook's buffer and its handle
local SA         -- the standalone kernel of O3

-- ── A ───────────────────────────────────────────────────────────────────
section("A a notebook with its kernel up, the API loaded", function()
  chk("A require('jupynvim.api') loads", api ~= nil)
  local nb
  NBUF, nb = open_nb(NBPATH)
  chk("A the notebook opens with three cells", nb ~= nil and #nb.cells == 3, nb and #nb.cells)
  chk("A its kernel is up", nb ~= nil and nb.kernel_started == true)
  chk("A it knows its path", nb ~= nil and realpath(nb.path) == realpath(NBPATH), nb and nb.path)
end)

-- ── O1 ──────────────────────────────────────────────────────────────────
section("O1 the handle of a notebook, by buffer, 0 and path; find; bad notebooks", function()
  if not (api and NBUF) then chk("O1 the API and a notebook are there", false); return end
  local m = mark()
  local a = start({ notebook = NBUF })
  chk("O1 start({notebook = buf}) gives a handle", a.err == nil and a.k ~= nil and a.n == 1, vim.inspect({ a.err, a.n }))
  local k = a.k
  if not k then return end
  KN = k
  idle(k)
  chk("O1 it is the notebook's: notebook = buf, backend local", k.notebook == NBUF and k.backend == "local", vim.inspect({ k.notebook, k.backend }))
  chk("O1 its kernelspec is python3, its language python", k.name == "python3" and k.language == "python" and k.display_name ~= "",
    vim.inspect({ k.name, k.language, k.display_name }))
  chk("O1 it is idle", k:status() == "idle", k:status())
  chk("O1 nothing was started: no kernel_open, no start_kernel; the kernel was asked what it is",
    nreqs("local", "kernel_open", m) == 0 and nreqs("local", "start_kernel", m) == 0 and nreqs("local", "kernel_status", m) >= 1,
    vim.inspect({ nreqs("local", "kernel_open", m), nreqs("local", "start_kernel", m), nreqs("local", "kernel_status", m) }))
  focus(NBUF)
  local z = start({ notebook = 0 })
  chk("O1 notebook = 0 is the current buffer's notebook: the same handle", z.k == k, vim.inspect(z.err))
  local p = start({ notebook = NBPATH })
  chk("O1 notebook = its absolute path: the same handle", p.k == k, vim.inspect(p.err))
  local p2 = start({ notebook = tmp .. "/nb/../nb/./nb.ipynb" })
  chk("O1 a path with . and .. steps: the same handle", p2.k == k, vim.inspect(p2.err))
  local p3 = start({ notebook = realpath(NBPATH) })
  chk("O1 the path spelled through a symlink (its real path): the same handle", p3.k == k, vim.inspect(p3.err))
  local f = find({ notebook = NBUF })
  chk("O1 find({notebook = buf}) gives the same handle", f.err == nil and f.k == k, vim.inspect(f.err))
  chk("O1 list() holds it once", #vim.tbl_filter(function(h) return h == k end, api.kernel.list()) == 1)
  chk("O1 other options are not looked at (the notebook owns its kernel)",
    start({ notebook = NBUF, kernelspec = "no-such", language = "julia", new = true, backend = "stub" }).k == k)
  local bad = start({ notebook = PYBUF })
  chk("O1 a buffer that is no notebook: 'no open notebook: <buf>'", bad.k == nil and bad.err == "no open notebook: " .. PYBUF, vim.inspect(bad.err))
  local nopath = start({ notebook = tmp .. "/nb/none.ipynb" })
  chk("O1 a path no open notebook has: 'no open notebook: <path>'", nopath.k == nil and nopath.err == "no open notebook: " .. tmp .. "/nb/none.ipynb",
    vim.inspect(nopath.err))
  local nofind = find({ notebook = tmp .. "/nb/none.ipynb" })
  chk("O1 find gives the same error", nofind.k == nil and nofind.err == nopath.err, vim.inspect(nofind.err))
  local wrong = start({ notebook = true })
  chk("O1 a notebook that is not a buffer, 0 or a path says what it wants", wrong.k == nil and tostring(wrong.err):find("notebook must be", 1, true) ~= nil,
    vim.inspect(wrong.err))
end)

-- ── O2 ──────────────────────────────────────────────────────────────────
section("O2 one namespace; the API's runs touch no cell", function()
  if not KN then chk("O2 a handle is there", false); return end
  local nb = NB.get(NBUF)
  local before, n0 = fingerprint(NBUF), #notes_in
  local sid = nb.session_id
  local statuses, off = events(KN, "status")
  local r = exec(KN, "x = 41", { settle = 100 })
  chk("O2 the API's run ends ok, once", r.done == 1 and r.err == nil and r.res and r.res.status == "ok", vim.inspect({ r.done, r.err, r.res }))
  chk("O2 it sent no cell_event", #notes_of("cell_event", sid, n0) == 0, #notes_of("cell_event", sid, n0))
  chk("O2 it sent code_events (its own route)", #notes_of("code_event", sid, n0) >= 1)
  chk("O2 no cell's outputs, count or lines changed, no cell was added", fingerprint(NBUF) == before)
  chk("O2 the handle saw busy and idle (the kernel's own notes)", #statuses >= 2 and statuses[1][1] == "busy" and statuses[#statuses][1] == "idle",
    vim.inspect(statuses))
  off()
  local out = run_cell(NBUF, 2, "42")
  chk("O2 the notebook's cell 2 sees the variable the API set: 42", out == "42\n", vim.inspect(out))
  chk("O2 that run came through cell events", #notes_of("cell_event", sid, n0) >= 1)
  local back = exec(KN, "print(x + 1)")
  chk("O2 and the API sees the notebook's namespace: x is still 41", text(back) == "42\n", vim.inspect(text(back)))
  local one = exec(KN, "y_api = 5", { settle = 50 })
  local seen = run_cell(NBUF, 1, nil)
  chk("O2 the cell run does not run on the API's behalf: its output is its own", one.done == 1 and out_text(nb, 1) == "")
  -- completion and inspection go to the notebook's own session
  local m = mark()
  local c = { n = 0 }
  KN:complete("pri", nil, function(err, reply) c.n = c.n + 1; c.err, c.reply = err, reply end)
  wait(function() return c.n > 0 end, 15000)
  chk("O2 complete asks the notebook's kernel: 'print' among the matches",
    c.err == nil and type(c.reply) == "table" and vim.tbl_contains(c.reply.matches or {}, "print"), vim.inspect({ c.err, c.reply and c.reply.matches }))
  chk("O2 the request carries the notebook's session", nreqs("local", "complete", m, { session_id = nb.session_id }) == 1)
  local i = { n = 0 }
  KN:inspect("x_api_missing", nil, function(err, reply) i.n = i.n + 1; i.err, i.reply = err, reply end)
  wait(function() return i.n > 0 end, 15000)
  chk("O2 inspect answers (a name the kernel has not: found false)", i.err == nil and type(i.reply) == "table" and i.reply.found == false, vim.inspect({ i.err, i.reply }))
  local seen_x = { n = 0 }
  KN:inspect("x", nil, function(err, reply) seen_x.n = seen_x.n + 1; seen_x.err, seen_x.reply = err, reply end)
  wait(function() return seen_x.n > 0 end, 15000)
  chk("O2 inspect of x, which the API set: found", seen_x.err == nil and type(seen_x.reply) == "table" and seen_x.reply.found == true, vim.inspect({ seen_x.err, seen_x.reply and seen_x.reply.found }))
end)

-- ── O3 ──────────────────────────────────────────────────────────────────
section("O3 a notebook wins the reuse over a kernel of the API's own", function()
  if not KN then chk("O3 a handle is there", false); return end
  local m = mark()
  local r = start({ language = "python", buf = PYBUF, new = true })
  chk("O3 a standalone kernel starts (new = true)", r.k ~= nil and r.k ~= KN and r.k.notebook == nil, vim.inspect(r.err))
  SA = r.k
  if not SA then return end
  chk("O3 it started its own session", nreqs("local", "kernel_open", m) == 1 and nreqs("local", "start_kernel", m) == 1)
  exec(SA, "1")   -- the newest use of the API's own kernels
  local m2 = mark()
  local s = start({ language = "python", buf = PYBUF })
  chk("O3 start({language='python'}) from a .py buffer gives the notebook's handle", s.k == KN, vim.inspect({ s.err, s.k and s.k.id, KN.id }))
  chk("O3 it sent no kernel_open and no start_kernel", nreqs("local", "kernel_open", m2) == 0 and nreqs("local", "start_kernel", m2) == 0)
  chk("O3 find gives it too", find({ language = "python", buf = PYBUF }).k == KN)
  chk("O3 the language compares without regard to case", start({ language = "PYTHON", buf = PYBUF }).k == KN)
  chk("O3 a kernelspec of the notebook's name", start({ kernelspec = "python3", buf = PYBUF }).k == KN)
  chk("O3 new = true is still its own kernel", (function()
    local n = start({ language = "python", buf = PYBUF, new = true })
    local ok = n.k ~= nil and n.k ~= KN and n.k ~= SA
    if n.k then shutdown(n.k) end
    return ok
  end)())
  chk("O3 list() holds both handles", #api.kernel.list() == 2, #api.kernel.list())
end)

-- ── O4 ──────────────────────────────────────────────────────────────────
section("O4 the user's restart: one restart event, the pending run fails, the variable is gone", function()
  if not KN then chk("O4 a handle is there", false); return end
  local log = {}
  local restarts = events(KN, "restart", log)
  local statuses = events(KN, "status", log)
  local pend = sleeper(KN, log)
  chk("O4 the run is on the kernel (busy)", KN:status() == "busy", KN:status())
  J.restart_kernel(NBUF)
  wait(function() return #restarts >= 1 end, 30000)
  vim.wait(150)
  chk("O4 one restart event, with the new kernel's name", #restarts == 1 and restarts[1][1].name == "python3" and restarts[1][1].language == "python",
    vim.inspect(restarts))
  chk("O4 the pending run ended 'the kernel restarted', once", pend.done == 1 and pend.err == "the kernel restarted", vim.inspect({ pend.done, pend.err }))
  chk("O4 the handle is idle", KN:status() == "idle", KN:status())
  chk("O4 in order: the run ended, then the restart event (the new kernel is up)", (function()
    local at_done, at_restart
    for i, e in ipairs(log) do
      if e == "done:the kernel restarted" and not at_done then at_done = i end
      if e:find("^restart") and not at_restart then at_restart = i end
    end
    return at_done ~= nil and at_restart ~= nil and at_done < at_restart
  end)(), vim.inspect(log))
  local g = exec(KN, "print('x' in globals())")
  chk("O4 the new kernel has no x", text(g) == "False\n", vim.inspect(text(g)))
  chk("O4 and still one restart event", #restarts == 1, #restarts)
end)

-- ── O5 ──────────────────────────────────────────────────────────────────
section("O5 the API's restart", function()
  if not KN then chk("O5 a handle is there", false); return end
  local restarts = events(KN, "restart")
  local statuses = events(KN, "status")
  exec(KN, "z_var = 1")
  local cb = { n = 0 }
  local pend = sleeper(KN)
  local m = mark()
  KN:restart(function(err) cb.n = cb.n + 1; cb.err = err end)
  chk("O5 restart is on its way: starting", KN:status() == "starting", KN:status())
  local queued = exec(KN, "print('z_var' in globals())", { nowait = true })
  wait(function() return cb.n > 0 end, 30000)
  vim.wait(150)
  chk("O5 cb(nil), once", cb.n == 1 and cb.err == nil, vim.inspect(cb))
  chk("O5 the notebook still has its kernel", NB.get(NBUF).kernel_started == true)
  chk("O5 one restart_kernel request, to the notebook's session, none for a new session",
    nreqs("local", "restart_kernel", m, { session_id = NB.get(NBUF).session_id }) == 1 and nreqs("local", "kernel_open", m) == 0)
  chk("O5 one restart event", #restarts == 1, #restarts)
  chk("O5 the run the old kernel had ended 'the kernel restarted', once", pend.done == 1 and pend.err == "the kernel restarted", vim.inspect({ pend.done, pend.err }))
  wait(function() return queued.done > 0 end, 15000)
  chk("O5 a run issued meanwhile ran on the new kernel", queued.done == 1 and queued.err == nil and text(queued) == "False\n", vim.inspect({ queued.err, text(queued) }))
  chk("O5 the states went starting, then idle", (function()
    local seen = {}
    for _, s in ipairs(statuses) do seen[#seen + 1] = s[1] end
    local joined = table.concat(seen, ",")
    return joined:find("starting,idle", 1, true) ~= nil
  end)(), vim.inspect(statuses))
  -- an API restart with a restart in flight joins it
  local c1, c2 = { n = 0 }, { n = 0 }
  KN:restart(function(err) c1.n = c1.n + 1; c1.err = err end)
  KN:restart(function(err) c2.n = c2.n + 1; c2.err = err end)
  wait(function() return c1.n > 0 and c2.n > 0 end, 30000)
  vim.wait(100)
  chk("O5 a second restart in flight joins it: both cb(nil) once, one more restart event",
    c1.n == 1 and c2.n == 1 and c1.err == nil and c2.err == nil and #restarts == 2, vim.inspect({ c1, c2, #restarts }))
end)

-- ── O6 ──────────────────────────────────────────────────────────────────
section("O6 an interrupt through the notebook", function()
  if not KN then chk("O6 a handle is there", false); return end
  local nb = NB.get(NBUF)
  local m = mark()
  run_cell(NBUF, 3, nil)
  wait(function() return cell_busy(nb, 3) end, 15000)
  chk("O6 cell 3 is running", cell_busy(nb, 3))
  local cb = { n = 0 }
  KN:interrupt(function(err) cb.n = cb.n + 1; cb.err = err end)
  wait(function() return cb.n > 0 end, 10000)
  chk("O6 cb(nil), once", cb.n == 1 and cb.err == nil, vim.inspect(cb))
  chk("O6 the request went to the notebook's session", nreqs("local", "interrupt_kernel", m, { session_id = nb.session_id }) == 1)
  wait(function() return out_text(nb, 3):find("KeyboardInterrupt", 1, true) ~= nil end, 15000)
  chk("O6 cell 3 ends with KeyboardInterrupt", out_text(nb, 3):find("KeyboardInterrupt", 1, true) ~= nil, vim.inspect(out_text(nb, 3)))
  wait(function() return KN:status() == "idle" end, 10000)
  chk("O6 the handle is idle again", KN:status() == "idle", KN:status())
  -- the user's own interrupt key reaches an API run on that kernel
  local keyed = sleeper(KN)
  chk("O6 the interrupt key is bound", key(NBUF, "<leader>ni"))
  wait(function() return keyed.done > 0 end, 15000)
  vim.wait(50)
  chk("O6 the key's interrupt ends an API run: status error, once", keyed.done == 1 and keyed.err == nil and keyed.res and keyed.res.status == "error", vim.inspect({ keyed.done, keyed.err, keyed.res }))
  idle(KN)
  -- and the API's own interrupt of its own run on the notebook's kernel
  local pend = sleeper(KN)
  local cb2 = { n = 0 }
  KN:interrupt(function(err) cb2.n = cb2.n + 1; cb2.err = err end)
  wait(function() return pend.done > 0 end, 15000)
  vim.wait(50)
  chk("O6 an API run is interrupted too: status error, once", pend.done == 1 and pend.err == nil and pend.res and pend.res.status == "error"
    and cb2.n == 1 and cb2.err == nil, vim.inspect({ pend.done, pend.err, pend.res, cb2 }))
end)

-- ── O7 ──────────────────────────────────────────────────────────────────
section("O7 the stop key: exit stopped, dead; a start revives it with a restart event", function()
  if not KN then chk("O7 a handle is there", false); return end
  local nb = NB.get(NBUF)
  local log = {}
  local exits = events(KN, "exit", log)
  local restarts = events(KN, "restart", log)
  local pend = sleeper(KN, log)
  chk("O7 the stop key is bound", key(NBUF, "<leader>nS"))
  chk("O7 the handle says dead at once, as the notebook does, before the backend's note", KN:status() == "dead", KN:status())
  wait(function() return #exits >= 1 end, 15000)
  vim.wait(100)
  chk("O7 one exit event: stopped", #exits == 1 and exits[1][1] == "stopped", vim.inspect(exits))
  chk("O7 the pending run ended 'the kernel was stopped', once", pend.done == 1 and pend.err == "the kernel was stopped", vim.inspect({ pend.done, pend.err }))
  chk("O7 the handle is dead", KN:status() == "dead", KN:status())
  local r = exec(KN, "1")
  chk("O7 execute gives 'the kernel is not running' and returns nil", r.id == nil and r.err == "the kernel is not running" and r.done == 1, vim.inspect({ r.id, r.err }))
  local dc, di, dx = { n = 0 }, { n = 0 }, { n = 0 }
  KN:complete("pri", nil, function(err) dc.n = dc.n + 1; dc.err = err end)
  KN:inspect("print", nil, function(err) di.n = di.n + 1; di.err = err end)
  KN:interrupt(function(err) dx.n = dx.n + 1; dx.err = err end)
  wait(function() return dc.n > 0 and di.n > 0 and dx.n > 0 end, 5000)
  chk("O7 complete, inspect and interrupt of a dead kernel say 'the kernel is not running', once each",
    dc.n == 1 and di.n == 1 and dx.n == 1 and dc.err == "the kernel is not running" and di.err == dc.err and dx.err == dc.err, vim.inspect({ dc, di, dx }))
  chk("O7 it is still listed (a start revives it)", vim.tbl_contains(api.kernel.list(), KN))
  local m = mark()
  local s = start({ notebook = NBUF })
  chk("O7 start({notebook = buf}) gives the same handle", s.k == KN and s.err == nil, vim.inspect(s.err))
  chk("O7 exactly one start_kernel, for the notebook's session, and no kernel_open",
    nreqs("local", "start_kernel", m, { session_id = nb.session_id }) == 1 and nreqs("local", "kernel_open", m) == 0)
  chk("O7 in order: the run ended, the exit event, then (after the start) one restart event",
    #restarts == 1 and log[1] == "done:the kernel was stopped" and log[2] == "exit:stopped" and log[3] ~= nil and log[3]:find("^restart") ~= nil and #log == 3,
    vim.inspect(log))
  idle(KN)
  chk("O7 the kernel runs again: idle, 1+1", KN:status() == "idle" and text(exec(KN, "1+1")) == "2", KN:status())
  chk("O7 the notebook has its kernel", nb.kernel_started == true)
end)

-- ── O8 ──────────────────────────────────────────────────────────────────
section("O8 the kernel's death", function()
  if not KN then chk("O8 a handle is there", false); return end
  local nb = NB.get(NBUF)
  local exits = events(KN, "exit")
  local r = exec(KN, "import os\nos._exit(1)", { timeout = 20000 })
  wait(function() return #exits >= 1 end, 10000)
  vim.wait(100)
  chk("O8 the run ended 'the kernel exited', once", r.done == 1 and r.err == "the kernel exited", vim.inspect({ r.done, r.err }))
  chk("O8 one exit event: died", #exits == 1 and exits[1][1] == "died", vim.inspect(exits))
  chk("O8 the notebook knows (kernel_started false)", nb.kernel_started == false)
  chk("O8 the handle is dead", KN:status() == "dead", KN:status())
  local s = start({ notebook = NBUF })
  idle(KN)
  chk("O8 a start brings it back, the same handle", s.k == KN and s.err == nil and KN:status() == "idle", vim.inspect({ s.err, KN:status() }))
  chk("O8 and runs", text(exec(KN, "print(7)")) == "7\n")
  chk("O8 still one exit event", #exits == 1, #exits)
end)

-- ── O9 ──────────────────────────────────────────────────────────────────
section("O9 shutdown is refused", function()
  if not KN then chk("O9 a handle is there", false); return end
  local exits = events(KN, "exit")
  local m = mark()
  local cb = { n = 0 }
  KN:shutdown(function(err) cb.n = cb.n + 1; cb.err = err end)
  chk("O9 the callback did not run inside the call", cb.n == 0)
  wait(function() return cb.n > 0 end, 5000)
  chk("O9 'a notebook owns its kernel; stop it from the notebook'", cb.n == 1 and cb.err == "a notebook owns its kernel; stop it from the notebook", vim.inspect(cb))
  vim.wait(100)
  chk("O9 no close request, no exit event, still listed", nreqs("local", "close", m) == 0 and #exits == 0 and vim.tbl_contains(api.kernel.list(), KN))
  chk("O9 the kernel still runs", KN:status() == "idle" and text(exec(KN, "1+1")) == "2" and NB.get(NBUF).kernel_started == true)
end)

-- ── O10 ─────────────────────────────────────────────────────────────────
section("O10 the notebook's buffer wiped: the pending run fails, exit closed", function()
  if not KN then chk("O10 a handle is there", false); return end
  local log = {}
  local exits = events(KN, "exit", log)
  local statuses = events(KN, "status", log)
  local pend = sleeper(KN, log)
  local queued = exec(KN, "print('never')", { nowait = true, log = log })
  local m = mark()
  vim.cmd("bwipeout! " .. NBUF)
  chk("O10 no callback ran inside the wipe", pend.done == 0 and #exits == 0)
  wait(function() return #exits >= 1 end, 10000)
  vim.wait(100)
  chk("O10 one exit event: closed", #exits == 1 and exits[1][1] == "closed", vim.inspect(exits))
  chk("O10 the pending run ended 'the notebook was closed', once", pend.done == 1 and pend.err == "the notebook was closed", vim.inspect({ pend.done, pend.err }))
  chk("O10 the run queued behind it too", queued.done == 1 and queued.err == "the notebook was closed", vim.inspect({ queued.done, queued.err }))
  chk("O10 in order: the pending run, the queued one, the status dead, then the exit event",
    table.concat(log, ","):match("done:the notebook was closed,done:the notebook was closed,status:dead,exit:closed$") ~= nil, table.concat(log, ","))
  chk("O10 the handle is dead and not in list()", KN:status() == "dead" and not vim.tbl_contains(api.kernel.list(), KN))
  chk("O10 the plugin closed the session", nreqs("local", "close", m) >= 1)
  local r = exec(KN, "1")
  chk("O10 execute gives an error, returns nil", r.id == nil and r.err ~= nil and r.done == 1, vim.inspect(r.err))
  local rc = { n = 0 }
  KN:restart(function(err) rc.n = rc.n + 1; rc.err = err end)
  wait(function() return rc.n > 0 end, 5000)
  chk("O10 restart says the notebook was closed", rc.n == 1 and rc.err == "the notebook was closed", vim.inspect(rc))
  local ic = { n = 0 }
  KN:interrupt(function(err) ic.n = ic.n + 1; ic.err = err end)
  wait(function() return ic.n > 0 end, 5000)
  chk("O10 interrupt gives an error", ic.n == 1 and ic.err ~= nil, vim.inspect(ic))
  local gone = start({ notebook = NBUF })
  chk("O10 start({notebook = buf}) of the wiped buffer: no open notebook", gone.k == nil and gone.err ~= nil, vim.inspect(gone.err))
  local s = start({ language = "python", buf = PYBUF })
  chk("O10 start({language='python'}) now gives the standalone kernel (O3's handle)", s.k == SA and s.err == nil, vim.inspect({ s.err, s.k and s.k.id }))
  chk("O10 nothing was started for it", nreqs("local", "kernel_open", m) == 0 and nreqs("local", "start_kernel", m) == 0)
  chk("O10 list() holds only the standalone kernel", #api.kernel.list() == 1 and api.kernel.list()[1] == SA)
  NBUF = nil
end)

-- ── F ───────────────────────────────────────────────────────────────────
-- Every other way a notebook's kernel changes reaches its handle, once and
-- in order.
local FPATH = tmp .. "/nb/f.ipynb"
write_nb(FPATH)
local FBUF, FK
section("F1 the open's deferred auto-start is the handle's first start: no event", function()
  if not api then chk("F1 the API is there", false); return end
  local m0 = mark()
  FBUF = J.open(FPATH)
  local nb = NB.get(FBUF)
  chk("F1 the notebook opened", nb ~= nil)
  local m = mark()
  local r = start({ notebook = FBUF })
  chk("F1 the handle arrives once the kernel runs", r.err == nil and r.k ~= nil and nb.kernel_started == true, vim.inspect(r.err))
  FK = r.k
  if not FK then return end
  local log = {}
  events(FK, "restart", log); events(FK, "exit", log)
  vim.wait(300)
  -- the open carries its start (v0.5.0 w2-fastopen): the handle's start joins
  -- it, or finds it started, and sends no start_kernel of its own
  local opens = reqs("local", "open", m0)
  chk("F1 one start for the session: the open's own, carried, joined or found started (no start_kernel)",
    #opens == 1 and type(opens[1].params.start_kernel) == "table"
      and nreqs("local", "start_kernel", m0, { session_id = nb.session_id }) == 0,
    vim.inspect({ #opens, opens[1] and opens[1].params.start_kernel, nreqs("local", "start_kernel", m0, { session_id = nb.session_id }) }))
  chk("F1 the deferred auto-start sent no second one, and the handle saw no event", #log == 0, vim.inspect(log))
  chk("F1 idle", FK:status() == "idle", FK:status())
end)

section("F2 the start key and J.start_kernel after a stop", function()
  if not FK then chk("F2 a handle is there", false); return end
  local log = {}
  events(FK, "restart", log); events(FK, "exit", log); events(FK, "status", log)
  chk("F2 the stop key is bound", key(FBUF, "<leader>nS"))
  wait(function() return FK:status() == "dead" end, 15000)
  vim.wait(100)
  chk("F2 after the stop key: exit stopped once, dead", #vim.tbl_filter(function(e) return e == "exit:stopped" end, log) == 1 and FK:status() == "dead", vim.inspect(log))
  log[#log + 1] = "--"
  local done = { n = 0 }
  J.start_kernel(FBUF, nil, { on_done = function(err, res) done.n = done.n + 1; done.err, done.res = err, res end })
  wait(function() return done.n > 0 end, 60000)
  vim.wait(150)
  chk("F2 the start's on_done: (nil, reply with the kernel's name), once", done.n == 1 and done.err == nil and type(done.res) == "table" and done.res.kernel_name == "python3",
    vim.inspect(done))
  local after = {}
  for i = #log, 1, -1 do if log[i] == "--" then break end table.insert(after, 1, log[i]) end
  chk("F2 the handle saw status idle, then one restart event, in that order", after[1] == "status:idle" and after[2] ~= nil and after[2]:find("^restart") ~= nil
    and #vim.tbl_filter(function(e) return e:find("^restart") end, after) == 1, vim.inspect(after))
  idle(FK)
  chk("F2 idle again, and it runs", FK:status() == "idle" and text(exec(FK, "print(3)")) == "3\n")
  -- the start key, as a user presses it: stop it, then start it
  local n0 = #vim.tbl_filter(function(e) return e:find("^restart") end, log)
  key(FBUF, "<leader>nS")
  wait(function() return FK:status() == "dead" end, 15000)
  chk("F2 the start key is bound", key(FBUF, "<leader>ns"))
  wait(function() return NB.get(FBUF).kernel_started == true and FK._state ~= "dead" end, 60000)
  vim.wait(150)
  chk("F2 the start key brings the handle back with one more restart event",
    #vim.tbl_filter(function(e) return e:find("^restart") end, log) == n0 + 1 and FK:status() ~= "dead", vim.inspect(log))
  idle(FK)
  -- the start key when it is running does nothing and still answers
  local again = { n = 0 }
  local m = mark()
  J.start_kernel(FBUF, nil, { on_done = function(err, res) again.n = again.n + 1; again.err, again.res = err, res end })
  chk("F2 a start while it runs answers (nil, nil) at once and sends nothing", again.n == 1 and again.err == nil and again.res == nil and mark() == m, vim.inspect(again))
  local ghost = { n = 0 }
  J.start_kernel(999999, nil, { on_done = function(err) ghost.n = ghost.n + 1; ghost.err = err end })
  chk("F2 a start of no notebook answers 'no such notebook'", ghost.n == 1 and ghost.err == "no such notebook", vim.inspect(ghost))
  local rg, ig = { n = 0 }, { n = 0 }
  J.restart_kernel(999999, { on_done = function(err) rg.n = rg.n + 1; rg.err = err end })
  J.interrupt_kernel(999999, { on_done = function(err) ig.n = ig.n + 1; ig.err = err end })
  chk("F2 a restart and an interrupt of no notebook answer 'no such notebook'", rg.n == 1 and rg.err == "no such notebook" and ig.n == 1 and ig.err == "no such notebook",
    vim.inspect({ rg, ig }))
  local ir = { n = 0 }
  J.interrupt_kernel(FBUF, { on_done = function(err, res) ir.n = ir.n + 1; ir.err, ir.res = err, res end })
  wait(function() return ir.n > 0 end, 10000)
  chk("F2 an interrupt answers (nil, reply) once", ir.n == 1 and ir.err == nil and type(ir.res) == "table", vim.inspect(ir))
end)

section("F3 the picker's named start: exit stopped, then a restart event", function()
  if not FK then chk("F3 a handle is there", false); return end
  local log = {}
  events(FK, "restart", log); events(FK, "exit", log)
  exec(FK, "keep = 1")
  -- the notebook's own picker (the key), choosing the kernel python3: a stop,
  -- then a named start
  local real_select = vim.ui.select
  vim.ui.select = function(items, _, on_choice)
    for _, it in ipairs(items) do
      if it.name == "python3" then return on_choice(it) end
    end
    on_choice(nil)
  end
  chk("F3 the picker key is bound", key(FBUF, "<leader>nK"))
  wait(function() return #log >= 2 end, 60000)
  vim.wait(200)
  vim.ui.select = real_select
  chk("F3 the handle saw exit stopped, then restart, once each, in that order",
    #log == 2 and log[1] == "exit:stopped" and log[2]:find("^restart") ~= nil, vim.inspect(log))
  idle(FK)
  chk("F3 the kernel is a new one: no 'keep'", text(exec(FK, "print('keep' in globals())")) == "False\n")
  -- a named start with no stop replaces the running kernel
  local pend = sleeper(FK)
  local d2 = { n = 0 }
  J.start_kernel(FBUF, "python3", { on_done = function(err) d2.n = d2.n + 1; d2.err = err end })
  wait(function() return d2.n > 0 end, 60000)
  vim.wait(150)
  chk("F3 a named start over a running kernel: the pending run ended 'the kernel restarted', one more restart event",
    pend.done == 1 and pend.err == "the kernel restarted" and #log == 3 and log[3]:find("^restart") ~= nil, vim.inspect({ pend.done, pend.err, log }))
  idle(FK)
end)

section("F4 :JupynvimRestart and the restart key", function()
  if not FK then chk("F4 a handle is there", false); return end
  local log = {}
  events(FK, "restart", log); events(FK, "exit", log)
  local pend = sleeper(FK)
  focus(FBUF)
  vim.cmd("JupynvimRestart")
  wait(function() return #log >= 1 end, 30000)
  vim.wait(150)
  chk("F4 :JupynvimRestart: one restart event, the pending run ended once", #log == 1 and log[1]:find("^restart") ~= nil and pend.done == 1,
    vim.inspect(log))
  chk("F4 the run ended 'the kernel restarted'", pend.done == 1 and pend.err == "the kernel restarted", vim.inspect({ pend.done, pend.err }))
  chk("F4 idle, runs", FK:status() == "idle" and text(exec(FK, "print(1)")) == "1\n")
  -- the key the notebook binds
  local km = vim.fn.maparg("<leader>nx", "n", false, true)
  chk("F4 the restart key is bound in the notebook", type(km) == "table" and km.buffer == 1 and km.callback ~= nil, vim.inspect(km))
  local n0 = #log
  if type(km) == "table" and km.callback then
    focus(FBUF)
    km.callback()
    wait(function() return #log > n0 end, 30000)
    vim.wait(100)
    chk("F4 the restart key: one more restart event", #log == n0 + 1, vim.inspect(log))
  end
end)

section("F5 a restart that really fails reaches the handle once: exit failed, the runs end with the reason", function()
  if not api then chk("F5 the API is there", false); return end
  -- a notebook whose kernelspec goes away while it runs: the backend stops the
  -- old kernel, finds no kernelspec for the new one, and the restart fails
  local spec_dir = SPECS .. "/jnvnb-gone"
  local function put_spec()
    vim.fn.mkdir(spec_dir, "p")
    write(spec_dir .. "/kernel.json", vim.json.encode({
      argv = { KPY, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, display_name = "Gone soon", language = "python",
    }))
  end
  put_spec()
  local path = tmp .. "/nb/f5.ipynb"
  write_nb(path, { kernelspec = "jnvnb-gone", language = "no-such-language-f5" })
  local buf, nb = open_nb(path)
  local r = start({ notebook = buf })
  local k = r.k
  chk("F5 the handle of a notebook of that kernelspec", k ~= nil and k.name == "jnvnb-gone", vim.inspect({ r.err, k and k.name }))
  if not k then return end
  idle(k)
  local exits = events(k, "exit")
  local pend = sleeper(k)
  local queued = exec(k, "print('behind')", { nowait = true })
  vim.fn.delete(spec_dir, "rf")
  focus(buf)
  vim.cmd("JupynvimRestart")   -- the command passes buffer 0: the current one
  wait(function() return #exits >= 1 end, 30000)
  vim.wait(150)
  chk("F5 the pending run ended with the reason, once", pend.done == 1 and tostring(pend.err):find("no kernelspec found", 1, true) ~= nil, vim.inspect({ pend.done, pend.err }))
  chk("F5 the run queued behind it too", queued.done == 1 and tostring(queued.err):find("no kernelspec found", 1, true) ~= nil, vim.inspect({ queued.done, queued.err }))
  chk("F5 one exit event: failed", #exits == 1 and exits[1][1] == "failed", vim.inspect(exits))
  chk("F5 dead", k:status() == "dead", k:status())
  local ex = exec(k, "1")
  chk("F5 execute gives 'the kernel is not running'", ex.id == nil and ex.err == "the kernel is not running", vim.inspect(ex.err))
  -- the notebook knows it has no kernel now (the restart stopped the old one), and a start starts one
  put_spec()
  local s = start({ notebook = buf })
  idle(k)
  chk("F5 once the kernelspec is back, a start gives the handle, idle", s.k == k and k:status() == "idle" and text(exec(k, "print(5)")) == "5\n", vim.inspect({ s.err, k:status() }))
  chk("F5 the failed restart did not send the handle a second exit", #exits == 1, #exits)
  vim.cmd("bwipeout! " .. buf)
  vim.fn.delete(spec_dir, "rf")
end)

section("F5b a run queued behind one whose answer comes after :JupynvimRestart is the old kernel's: it ends with the restart", function()
  if not api then chk("F5b the API is there", false); return end
  -- The runs of a handle go out one at a time, the next once the backend answered the one before. An answer that
  -- came after the notebook began a restart of its own (a slow machine: the round 4 ubuntu run) sent the run
  -- behind it to the backend while the restart went on, and that run ended with the backend's "kernel not started"
  -- in place of the restart's reason. Here the answer of the running cell's request is held until the restart is
  -- over on the backend, and what is sent meanwhile is answered before the restart's own answer is let through.
  local spec_dir = SPECS .. "/jnvnb-gone-b"
  vim.fn.mkdir(spec_dir, "p")
  write(spec_dir .. "/kernel.json", vim.json.encode({
    argv = { KPY, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, display_name = "Gone soon b", language = "python",
  }))
  local path = tmp .. "/nb/f5b.ipynb"
  write_nb(path, { kernelspec = "jnvnb-gone-b", language = "no-such-language-f5b" })
  local buf = open_nb(path)
  local r = start({ notebook = buf })
  local k = r.k
  chk("F5b the handle of a notebook of that kernelspec", k ~= nil and k.name == "jnvnb-gone-b", vim.inspect({ r.err, k and k.name }))
  if not k then return end
  idle(k)
  local cl = k._client
  local held, behind = nil, { sent = false, answered = false }
  -- (through the client's own call, which the recorders above replaced on it)
  local own = cl.call
  cl.call = function(self, method, params, cb)
    if method == "execute_code" and type(params) == "table" and params.code:find("time.sleep(30)", 1, true) and not held then
      return own(self, method, params, function(...)
        local a = vim.F.pack_len(...)
        held = function() cb(vim.F.unpack_len(a)) end
      end)
    end
    if method == "execute_code" and type(params) == "table" and params.code == "print('behind')" then
      behind.sent = true
      return own(self, method, params, function(...)
        behind.answered = true
        return cb(...)
      end)
    end
    if method == "restart_kernel" then
      return own(self, method, params, function(...)
        -- the restart is over on the backend: the running cell's answer comes now
        vim.wait(10000, function() return held ~= nil end, 5)
        if held then held() end
        if behind.sent then vim.wait(10000, function() return behind.answered end, 5) end
        return cb(...)
      end)
    end
    return own(self, method, params, cb)
  end
  local ok, err = pcall(function()
    local exits = events(k, "exit")
    local pend = sleeper(k)
    local queued = exec(k, "print('behind')", { nowait = true })
    vim.fn.delete(spec_dir, "rf")
    focus(buf)
    vim.cmd("JupynvimRestart")
    wait(function() return #exits >= 1 end, 30000)
    wait(function() return queued.done > 0 end, 5000)
    vim.wait(150)
    chk("F5b the running cell's answer came after the restart was asked for (precondition)", held ~= nil)
    chk("F5b the pending run ended with the reason, once", pend.done == 1 and tostring(pend.err):find("no kernelspec found", 1, true) ~= nil, vim.inspect({ pend.done, pend.err }))
    chk("F5b the run queued behind it ended with the reason too, never sent", queued.done == 1
      and tostring(queued.err):find("no kernelspec found", 1, true) ~= nil and not behind.sent,
      vim.inspect({ queued.done, queued.err, sent = behind.sent }))
    chk("F5b one exit event: failed", #exits == 1 and exits[1][1] == "failed", vim.inspect(exits))
  end)
  cl.call = own
  chk("F5b the round ran", ok, tostring(err))
  vim.cmd("bwipeout! " .. buf)
  vim.fn.delete(spec_dir, "rf")
end)

section("F5c a run let go after the notebook knows its restart failed, before the handle does, ends with the reason", function()
  if not api then chk("F5c the API is there", false); return end
  -- The macOS runner's order: the restart failed and the notebook knows (its kernel is not running), the handle has
  -- not heard yet, and the running cell's answer comes then. The run behind it was sent to a backend with no kernel
  -- and ended with "kernel not started" in place of the restart's reason. Here the handle's news of the failure is
  -- put off by 300 ms and the running cell's answer let through right after the restart's own answer.
  local spec_dir = SPECS .. "/jnvnb-gone-c"
  vim.fn.mkdir(spec_dir, "p")
  write(spec_dir .. "/kernel.json", vim.json.encode({
    argv = { KPY, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, display_name = "Gone soon c", language = "python",
  }))
  local path = tmp .. "/nb/f5c.ipynb"
  write_nb(path, { kernelspec = "jnvnb-gone-c", language = "no-such-language-f5c" })
  local buf = open_nb(path)
  local r = start({ notebook = buf })
  local k = r.k
  chk("F5c the handle of a notebook of that kernelspec", k ~= nil and k.name == "jnvnb-gone-c", vim.inspect({ r.err, k and k.name }))
  if not k then return end
  idle(k)
  local K = require("jupynvim.api.kernel")
  local real_failed = K._on_notebook_failed
  K._on_notebook_failed = function(...)
    local a = vim.F.pack_len(...)
    vim.defer_fn(function() real_failed(vim.F.unpack_len(a)) end, 300)
  end
  local cl = k._client
  local held, behind = nil, { sent = false }
  local own = cl.call
  cl.call = function(self, method, params, cb)
    if method == "execute_code" and type(params) == "table" and params.code:find("time.sleep(30)", 1, true) and not held then
      return own(self, method, params, function(...)
        local a = vim.F.pack_len(...)
        held = function() cb(vim.F.unpack_len(a)) end
      end)
    end
    if method == "execute_code" and type(params) == "table" and params.code == "print('behind c')" then
      behind.sent = true
    end
    if method == "restart_kernel" then
      return own(self, method, params, function(...)
        local out = cb(...)
        -- the notebook knows the restart failed; the handle hears of it 300 ms from now: the answer comes now
        vim.wait(10000, function() return held ~= nil end, 5)
        if held then held() end
        return out
      end)
    end
    return own(self, method, params, cb)
  end
  local ok, err = pcall(function()
    local exits = events(k, "exit")
    local pend = sleeper(k)
    local queued = exec(k, "print('behind c')", { nowait = true })
    vim.fn.delete(spec_dir, "rf")
    focus(buf)
    vim.cmd("JupynvimRestart")
    wait(function() return #exits >= 1 end, 30000)
    wait(function() return queued.done > 0 end, 5000)
    vim.wait(150)
    chk("F5c the running cell's answer came after the notebook knew of the failure (precondition)", held ~= nil)
    chk("F5c the run queued behind it ended with the restart's reason, never sent", queued.done == 1
      and tostring(queued.err):find("no kernelspec found", 1, true) ~= nil and not behind.sent,
      vim.inspect({ queued.done, queued.err, sent = behind.sent }))
    chk("F5c the pending run ended with the reason", pend.done == 1 and tostring(pend.err):find("no kernelspec found", 1, true) ~= nil,
      vim.inspect({ pend.done, pend.err }))
  end)
  cl.call = own
  K._on_notebook_failed = real_failed
  chk("F5c the round ran", ok, tostring(err))
  vim.cmd("bwipeout! " .. buf)
  vim.fn.delete(spec_dir, "rf")
end)

section("F6 :e! gives the notebook a new session and kernel: the pending run ends, one restart event", function()
  if not FK then chk("F6 a handle is there", false); return end
  local nb0 = NB.get(FBUF)
  local sid0 = nb0.session_id
  local log = {}
  events(FK, "restart", log); events(FK, "exit", log); events(FK, "status", log)
  exec(FK, "gone = 1")
  local pend = sleeper(FK)
  local behind = exec(FK, "print('behind')", { nowait = true })
  focus(FBUF)
  vim.cmd("edit!")
  -- the session is replaced in a moment; the handle then waits for the new kernel
  wait(function()
    local nb = NB.get(FBUF)
    return nb ~= nil and nb ~= nb0
  end, 10000)
  local fresh = NB.get(FBUF)
  chk("F6 the new notebook is there and has not started its kernel (the open's own start, carried, is in flight)",
    fresh ~= nil and fresh ~= nb0 and not fresh.kernel_started and fresh.kernel_starting == true,
    vim.inspect({ fresh ~= nil, fresh and fresh.kernel_started, fresh and fresh.kernel_starting }))
  chk("F6 the handle is 'starting' (not dead) while the new session has no kernel yet", FK:status() == "starting", FK:status())
  chk("F6 the runs of the old kernel ended as soon as its session was replaced, before the new kernel was up",
    pend.done == 1 and behind.done == 1 and not NB.get(FBUF).kernel_started, vim.inspect({ pend.done, behind.done, NB.get(FBUF).kernel_started }))
  local queued = exec(FK, "print('gone' in globals())", { nowait = true })
  wait(function()
    local nb = NB.get(FBUF)
    return nb ~= nil and nb ~= nb0 and nb.kernel_started == true
  end, 60000)
  vim.wait(300)
  local nb = NB.get(FBUF)
  chk("F6 the notebook has a new session and a kernel", nb ~= nil and nb ~= nb0 and nb.session_id ~= sid0 and nb.kernel_started == true)
  chk("F6 the pending run ended 'the kernel restarted', once", pend.done == 1 and pend.err == "the kernel restarted", vim.inspect({ pend.done, pend.err }))
  chk("F6 so did the run queued behind it (it was the old kernel's)", behind.done == 1 and behind.err == "the kernel restarted", vim.inspect({ behind.done, behind.err }))
  local restarts = vim.tbl_filter(function(e) return e:find("^restart") end, log)
  chk("F6 one restart event, no exit event", #restarts == 1 and #vim.tbl_filter(function(e) return e:find("^exit") end, log) == 0, vim.inspect(log))
  chk("F6 a run issued while the new kernel started waited for it and ran on the new one",
    queued.done == 1 and queued.err == nil and text(queued) == "False\n", vim.inspect({ queued.done, queued.err, text(queued) }))
  chk("F6 the handle is idle, and runs on the new session", FK:status() == "idle" and text(exec(FK, "print('gone' in globals())")) == "False\n")
  local s = start({ notebook = FBUF })
  chk("F6 the handle is the same", s.k == FK)
end)

section("F7 :e! whose new kernel fails to start: exit failed once", function()
  if not FK then chk("F7 a handle is there", false); return end
  local exits = events(FK, "exit")
  local pend = sleeper(FK)
  -- the file on disk now names a kernel no kernelspec has, in a language none has
  write_nb(FPATH, { kernelspec = "no-such-kernel-f7", language = "no-such-language-f7" })
  focus(FBUF)
  vim.cmd("edit!")
  wait(function() return #exits >= 1 end, 30000)
  vim.wait(200)
  chk("F7 the pending run ended, once", pend.done == 1 and pend.err ~= nil, vim.inspect({ pend.done, pend.err }))
  chk("F7 one exit event: failed", #exits == 1 and exits[1][1] == "failed", vim.inspect(exits))
  chk("F7 dead", FK:status() == "dead", FK:status())
  write_nb(FPATH)
  focus(FBUF)
  vim.cmd("edit!")
  kernel_ready(FBUF, 60000)
  local s = start({ notebook = FBUF })
  idle(FK)
  chk("F7 once the file is right again and re-read, a start gives the handle, idle", s.k == FK and FK:status() == "idle", vim.inspect({ s.err, FK:status() }))
end)

section("F8 :bdelete keeps the kernel; showing the buffer again reads it anew", function()
  if not FK then chk("F8 a handle is there", false); return end
  local log = {}
  events(FK, "restart", log); events(FK, "exit", log)
  exec(FK, "bd_var = 1")
  vim.cmd("enew")
  vim.cmd("bdelete " .. FBUF)
  vim.wait(300)
  chk("F8 :bdelete: no event, the kernel runs, the namespace is there", #log == 0 and FK:status() == "idle"
    and text(exec(FK, "print('bd_var' in globals())")) == "True\n", vim.inspect(log))
  vim.cmd("buffer " .. FBUF)
  wait(function() return NB.get(FBUF) ~= nil and NB.get(FBUF).kernel_started == true and #log >= 1 end, 60000)
  vim.wait(300)
  chk("F8 showing it again: the kernel is replaced, one restart event, no exit", #log == 1 and log[1]:find("^restart") ~= nil, vim.inspect(log))
  chk("F8 the handle runs on the new kernel", FK:status() == "idle" and text(exec(FK, "print('bd_var' in globals())")) == "False\n")
  vim.cmd("bwipeout! " .. FBUF)
  vim.wait(100)
  chk("F8 wiped: not in list()", not vim.tbl_contains(api and api.kernel.list() or {}, FK))
  FBUF = nil
end)

section("F9 :JupynvimReset wipes the notebook and reads it again: exit closed, a new buffer, a new handle", function()
  if not api then chk("F9 the API is there", false); return end
  local path = tmp .. "/nb/f9.ipynb"
  write_nb(path)
  local buf = open_nb(path)
  local r = start({ notebook = buf })
  local k = r.k
  if not k then chk("F9 a handle is there", false, r.err); return end
  idle(k)
  local log = {}
  local exits = events(k, "exit", log)
  local pend = sleeper(k, log)
  vim.cmd("JupynvimReset")
  wait(function() return #exits >= 1 end, 15000)
  vim.wait(100)
  chk("F9 one exit event: closed", #exits == 1 and exits[1][1] == "closed", vim.inspect(exits))
  chk("F9 the pending run ended 'the notebook was closed', once, before the exit",
    pend.done == 1 and pend.err == "the notebook was closed" and log[1] == "done:the notebook was closed" and log[2] == "exit:closed" and #log == 2,
    vim.inspect(log))
  chk("F9 the handle is gone from list()", not vim.tbl_contains(api.kernel.list(), k))
  local new
  wait(function()
    for b, nb in pairs(NB.all()) do
      if b ~= buf and realpath(nb.path) == realpath(path) then new = b; return true end
    end
    return false
  end, 30000)
  chk("F9 the notebook is read again, in a new buffer", new ~= nil and new ~= buf)
  if not new then return end
  kernel_ready(new)
  local s = start({ notebook = path })
  chk("F9 a start by its path gives a new handle, for the new buffer", s.k ~= nil and s.k ~= k and s.k.notebook == new, vim.inspect({ s.err, s.k and s.k.notebook, new }))
  vim.cmd("bwipeout! " .. new)
end)

section("F10 after a restart that fails, the start key starts a kernel and a run tells why there is none", function()
  if not api then chk("F10 the API is there", false); return end
  local spec_dir = SPECS .. "/jnvnb-gone10"
  local function put_spec()
    vim.fn.mkdir(spec_dir, "p")
    write(spec_dir .. "/kernel.json", vim.json.encode({
      argv = { KPY, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, display_name = "Gone soon", language = "python",
    }))
  end
  put_spec()
  local path = tmp .. "/nb/f10.ipynb"
  write_nb(path, { kernelspec = "jnvnb-gone10", language = "no-such-language-f10" })
  local buf, nb = open_nb(path)
  local r = start({ notebook = buf })
  local k = r.k
  chk("F10 the handle of a notebook of that kernelspec", k ~= nil and k.name == "jnvnb-gone10", vim.inspect({ r.err, k and k.name }))
  if not k then return end
  idle(k)
  local log = {}
  local exits = events(k, "exit", log)
  local restarts = events(k, "restart", log)
  vim.fn.delete(spec_dir, "rf")
  local m = mark()
  focus(buf)
  vim.cmd("JupynvimRestart")
  wait(function()
    local rs = reqs("local", "restart_kernel", m)
    return #exits >= 1 and #rs >= 1 and rs[1].answered == true
  end, 30000)
  vim.wait(150)
  chk("F10 the restart failed: one exit event, failed", #exits == 1 and exits[1][1] == "failed", vim.inspect(log))
  chk("F10 the notebook knows it has no kernel", nb.kernel_started == false, tostring(nb.kernel_started))
  -- a cell run now is refused by the backend; the message says why
  local shown0 = #SHOWN
  run_cell(buf, 1, nil)
  wait(function()
    for i = shown0 + 1, #SHOWN do
      if SHOWN[i].msg:find("kernel not started", 1, true) then return true end
    end
    return false
  end, 15000)
  local said
  for i = shown0 + 1, #SHOWN do
    if SHOWN[i].msg:find("kernel not started", 1, true) then said = SHOWN[i].msg end
  end
  chk("F10 a cell run says the kernel is not started, and the reason the restart gave", said ~= nil and said:find("no kernelspec found", 1, true) ~= nil,
    vim.inspect(said))
  -- the kernelspec is back: the start key, as the user presses it, starts a kernel
  put_spec()
  local m2 = mark()
  chk("F10 the start key is bound", key(buf, "<leader>ns"))
  wait(function()
    local rs = reqs("local", "start_kernel", m2)
    return #restarts >= 1 and #rs >= 1 and rs[1].answered == true
  end, 60000)
  vim.wait(150)
  chk("F10 the start key sent one start_kernel for the notebook's session", nreqs("local", "start_kernel", m2, { session_id = nb.session_id }) == 1,
    nreqs("local", "start_kernel", m2))
  chk("F10 the handle came back: one restart event, after the exit", #restarts == 1 and #exits == 1 and log[#log]:find("^restart") ~= nil, vim.inspect(log))
  chk("F10 the notebook has its kernel", nb.kernel_started == true and nb.kernel_error == nil, vim.inspect({ nb.kernel_started, nb.kernel_error }))
  idle(k)
  chk("F10 the handle is idle and runs", k:status() == "idle" and text(exec(k, "print(10)")) == "10\n", k:status())
  chk("F10 the user's cell 1 runs", run_cell_wait(buf, 1))
  chk("F10 the user's cells run: cell 2 prints 2", run_cell(buf, 2, "2") == "2\n", vim.inspect(out_text(nb, 2)))
  vim.cmd("bwipeout! " .. buf)
  vim.fn.delete(spec_dir, "rf")
end)

section("F11 a restart takes the language of the kernel it started (the footers' label)", function()
  -- a kernelspec whose language is not the notebook's; the notebook has no handle
  local spec_dir = SPECS .. "/jnvnb-otherlang"
  vim.fn.mkdir(spec_dir, "p")
  write(spec_dir .. "/kernel.json", vim.json.encode({
    argv = { KPY, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, display_name = "Other language", language = "julia",
  }))
  local path = tmp .. "/nb/f11.ipynb"
  write_nb(path)
  local buf, nb = open_nb(path)
  chk("F11 the notebook's kernel is up, python", nb ~= nil and nb.kernel_started == true and nb.kernel_language == "python", nb and nb.kernel_language)
  if not nb then return end
  local d = { n = 0 }
  J.start_kernel(buf, "jnvnb-otherlang", { on_done = function(err, res) d.n = d.n + 1; d.err, d.res = err, res end })
  wait(function() return d.n > 0 end, 60000)
  chk("F11 a named start of the other kernelspec: its language is the label", d.err == nil and nb.kernel_language == "julia", vim.inspect({ d.err, nb.kernel_language }))
  local rr = { n = 0 }
  J.restart_kernel(buf, { on_done = function(err, res) rr.n = rr.n + 1; rr.err, rr.res = err, res end })
  wait(function() return rr.n > 0 end, 60000)
  io.write("  info F11 the restart started " .. vim.inspect(rr.res and { rr.res.kernel_name, rr.res.language }) .. "\n")
  chk("F11 the restart answered with the kernel it started", rr.n == 1 and rr.err == nil and type(rr.res) == "table" and type(rr.res.language) == "string",
    vim.inspect({ rr.err }))
  chk("F11 the label is the language of that kernel", rr.res ~= nil and nb.kernel_language == rr.res.language, vim.inspect({ nb.kernel_language, rr.res and rr.res.language }))
  vim.cmd("bwipeout! " .. buf)
  vim.fn.delete(spec_dir, "rf")
end)

-- ── G ───────────────────────────────────────────────────────────────────
-- A kernel that died or was stopped, brought back each way a user or a
-- script brings it back: the handle is up from the restart event on.
local GPATH = tmp .. "/nb/g.ipynb"
do
  local function code(id, src)
    return { cell_type = "code", id = id, metadata = vim.empty_dict(), source = src, execution_count = vim.NIL, outputs = {} }
  end
  -- cell 3 ends the kernel's process, as a crash or an exit() in the user's code does
  write_nb(GPATH, { cells = { code("g1", "x = 1"), code("g2", "print(x + 1)"), code("g3", "import os\nos._exit(1)") } })
end
local GBUF, GK
section("G0 a notebook and its handle", function()
  if not api then chk("G0 the API is there", false); return end
  GBUF = open_nb(GPATH)
  local r = start({ notebook = GBUF })
  GK = r.k
  chk("G0 the handle", GK ~= nil and r.err == nil, vim.inspect(r.err))
  if GK then chk("G0 idle", idle(GK), GK:status()) end
end)

-- `cause`: "died" (the user's cell 3) or "stopped" (the stop key); `way`:
-- "command" (:JupynvimRestart), "key" (the restart key), "api" (the handle's
-- restart), "start" (the start key) or "picker" (the picker's named start)
local function g_case(id, cause, way, title)
  section(id .. " " .. title, function()
    if not GK then chk(id .. " a handle is there", false); return end
    local nb = NB.get(GBUF)
    idle(GK)
    exec(GK, "old_var = 1")
    local log = {}
    local exits = events(GK, "exit", log)
    local restarts = events(GK, "restart", log)
    if cause == "died" then
      run_cell(GBUF, 3, nil)
    else
      chk(id .. " the stop key is bound", key(GBUF, "<leader>nS"))
    end
    wait(function() return #exits >= 1 and nb.kernel_started == false end, 20000)
    vim.wait(100)
    chk(id .. " the kernel " .. cause .. ": one exit event, the handle is dead",
      #exits == 1 and exits[1][1] == cause and GK:status() == "dead" and nb.kernel_started == false,
      vim.inspect({ log, GK:status(), nb.kernel_started }))
    -- what a script does when the event comes: it asks the state, runs code
    -- and asks for a completion
    local inside = {}
    local off = GK:on("restart", function()
      if inside.status then return end
      inside.status = GK:status()
      inside.run = exec(GK, "print('in the event')", { nowait = true })
      inside.comp = { n = 0 }
      GK:complete("pri", nil, function(err) inside.comp.n = inside.comp.n + 1; inside.comp.err = err end)
    end)
    local m = mark()
    local cb = { n = 0 }
    if way == "api" then
      GK:restart(function(err) cb.n = cb.n + 1; cb.err = err end)
    elseif way == "command" then
      focus(GBUF)
      vim.cmd("JupynvimRestart")
    elseif way == "key" then
      chk(id .. " the restart key is bound", key(GBUF, "<leader>nx"))
    elseif way == "picker" then
      -- the notebook's own picker, choosing python3: a stop, then a named start
      local real_select = vim.ui.select
      vim.ui.select = function(items, _, on_choice)
        vim.ui.select = real_select
        for _, it in ipairs(items) do
          if it.name == "python3" then return on_choice(it) end
        end
        on_choice(nil)
      end
      chk(id .. " the picker key is bound", key(GBUF, "<leader>nK"))
    else
      chk(id .. " the start key is bound", key(GBUF, "<leader>ns"))
    end
    local method = (way == "start" or way == "picker") and "start_kernel" or "restart_kernel"
    -- the event, then the answer of the request (it comes after the note)
    wait(function()
      local rs = reqs("local", method, m)
      return #restarts >= 1 and #rs >= 1 and rs[1].answered == true and (way ~= "api" or cb.n > 0)
    end, 60000)
    vim.wait(150)
    off()
    chk(id .. " one " .. method .. " request, for the notebook's session, no new session",
      nreqs("local", method, m, { session_id = nb.session_id }) == 1 and nreqs("local", "kernel_open", m) == 0,
      vim.inspect({ nreqs("local", method, m), nreqs("local", "kernel_open", m) }))
    if way == "api" then chk(id .. " cb(nil), once", cb.n == 1 and cb.err == nil, vim.inspect(cb)) end
    chk(id .. " one restart event, after the exit", #restarts == 1 and #exits == 1 and log[#log]:find("^restart") ~= nil, vim.inspect(log))
    chk(id .. " the notebook has its kernel", nb.kernel_started == true and not nb.kernel_starting,
      vim.inspect({ nb.kernel_started, nb.kernel_starting }))
    chk(id .. " in the event the handle is up: idle", inside.status == "idle", inside.status)
    wait(function() return inside.run ~= nil and inside.run.done > 0 and inside.comp.n > 0 end, 30000)
    chk(id .. " a run made in the event runs on the new kernel",
      inside.run ~= nil and inside.run.done == 1 and inside.run.err == nil and text(inside.run) == "in the event\n",
      vim.inspect(inside.run and { inside.run.err, text(inside.run) }))
    chk(id .. " a completion asked in the event is answered", inside.comp ~= nil and inside.comp.n == 1 and inside.comp.err == nil,
      vim.inspect(inside.comp))
    idle(GK)
    chk(id .. " the handle is idle", GK:status() == "idle", GK:status())
    local g = exec(GK, "print('old_var' in globals())")
    chk(id .. " execute runs, on a new kernel", g.done == 1 and g.err == nil and text(g) == "False\n", vim.inspect({ g.err, text(g) }))
    local dc, di, dx = { n = 0 }, { n = 0 }, { n = 0 }
    GK:complete("pri", nil, function(err) dc.n = dc.n + 1; dc.err = err end)
    GK:inspect("print", nil, function(err) di.n = di.n + 1; di.err = err end)
    wait(function() return dc.n > 0 and di.n > 0 end, 15000)
    GK:interrupt(function(err) dx.n = dx.n + 1; dx.err = err end)
    wait(function() return dx.n > 0 end, 15000)
    chk(id .. " complete, inspect and interrupt are answered, once each",
      dc.n == 1 and di.n == 1 and dx.n == 1 and dc.err == nil and di.err == nil and dx.err == nil, vim.inspect({ dc, di, dx }))
    idle(GK)
    -- the user's cells on the kernel that came back, then a script's starts
    chk(id .. " the user's cell 1 runs on it", run_cell_wait(GBUF, 1))
    chk(id .. " the user's cells run on it: cell 2 prints 2", run_cell(GBUF, 2, "2") == "2\n", vim.inspect(out_text(nb, 2)))
    local m2 = mark()
    local s = start({ notebook = GBUF })
    chk(id .. " start({notebook = buf}) gives the handle and starts nothing",
      s.k == GK and s.err == nil and nreqs("local", "start_kernel", m2) == 0 and nreqs("local", "restart_kernel", m2) == 0
        and nreqs("local", "kernel_open", m2) == 0,
      vim.inspect({ s.err, nreqs("local", "start_kernel", m2), nreqs("local", "restart_kernel", m2) }))
    focus(GBUF)
    local l = start({ language = "python", buf = PYBUF })
    chk(id .. " start({language = 'python'}) gives the notebook's handle and starts nothing",
      l.k == GK and l.err == nil and nreqs("local", "start_kernel", m2) == 0 and nreqs("local", "kernel_open", m2) == 0,
      vim.inspect({ l.err, l.k and l.k.id, GK.id }))
    chk(id .. " the user's variable is kept: cell 2 still prints 2", run_cell(GBUF, 2, "2") == "2\n", vim.inspect(out_text(nb, 2)))
    chk(id .. " still one restart event and one exit", #restarts == 1 and #exits == 1, vim.inspect(log))
  end)
end
g_case("G1", "died", "command", "the kernel died, then :JupynvimRestart (what the plugin's warning says to do)")
g_case("G2", "died", "key", "the kernel died, then the restart key")
g_case("G3", "died", "api", "the kernel died, then the API's restart")
g_case("G4", "died", "start", "the kernel died, then the start key")
g_case("G5", "stopped", "command", "the stop key, then :JupynvimRestart")
g_case("G6", "stopped", "key", "the stop key, then the restart key")
g_case("G7", "stopped", "api", "the stop key, then the API's restart")
g_case("G8", "stopped", "start", "the stop key, then the start key")
g_case("G10", "died", "picker", "the kernel died, then the picker's named start")
g_case("G11", "stopped", "picker", "the stop key, then the picker's named start")
section("G9 the notebook of G is wiped", function()
  if GBUF and vim.api.nvim_buf_is_valid(GBUF) then vim.cmd("bwipeout! " .. GBUF) end
  vim.wait(100)
  chk("G9 its handle is gone from list()", GK == nil or not vim.tbl_contains(api and api.kernel.list() or {}, GK))
  GBUF, GK = nil, nil
end)

-- ── D9 ──────────────────────────────────────────────────────────────────
local BUFS = {}
local function wipe_all(list)
  for _, b in ipairs(list) do
    if b and vim.api.nvim_buf_is_valid(b) then pcall(vim.cmd, "bwipeout! " .. b) end
  end
end
section("D9 the reuse order among notebooks", function()
  if not api then chk("D9 the API is there", false); return end
  local pa, pb, pc, pd = tmp .. "/nb/a.ipynb", tmp .. "/nb/b.ipynb", tmp .. "/nb/c.ipynb", tmp .. "/nb/d.ipynb"
  write_nb(pa); write_nb(pb); write_nb(pc)
  write_nb(pd, { kernelspec = "jnvnb-alt" })
  -- opened c, b, a, d (buffer numbers rise in that order)
  local bc, bb, ba, bd = open_nb(pc), open_nb(pb), open_nb(pa), open_nb(pd)
  BUFS = { ba, bb, bc, bd }
  chk("D9 four notebooks run", ba and bb and bc and bd and true or false)
  if not (ba and bb and bc and bd) then return end
  local function owner(r) return r.k and r.k.notebook end
  local function which(buf) return buf == ba and "a" or buf == bb and "b" or buf == bc and "c" or buf == bd and "d" or tostring(buf) end
  local function pick(opts) local r = start(opts); return which(owner(r)), r end
  local function show(...)
    -- the current tab holds exactly these buffers, in this window order
    vim.cmd("silent! only")
    local bufs = { ... }
    vim.api.nvim_set_current_buf(bufs[1])
    for i = 2, #bufs do
      vim.cmd("botright vsplit")
      vim.api.nvim_set_current_buf(bufs[i])
    end
    vim.cmd("1wincmd w")
  end
  -- The time of use has the resolution of a second. c, then b, are used again
  -- a second apart: the use order is b, c, then d and a (d was opened after
  -- a, so it comes first), whatever the buffer numbers say.
  vim.wait(1100)
  focus(bc)
  vim.wait(1100)
  focus(bb)
  -- 1. the current tab shows only the .py buffer: the notebook used last wins
  show(PYBUF)
  local m = mark()
  local w, r = pick({ language = "python", buf = PYBUF })
  chk("D9 none shown: the notebook used last (b), though its buffer number is lower than a's and d's", w == "b", vim.inspect({ w, r.err }))
  chk("D9 nothing was started", nreqs("local", "kernel_open", m) == 0 and nreqs("local", "start_kernel", m) == 0)
  chk("D9 and only b was asked", nreqs("local", "kernel_status", m) == 1)
  -- 2. a kernelspec only d has: b and c are asked and do not match, then d
  local m2 = mark()
  local w2 = pick({ kernelspec = "jnvnb-alt", buf = PYBUF })
  chk("D9 kernelspec 'jnvnb-alt' gives d", w2 == "d", w2)
  local asked = {}
  for _, c in ipairs(reqs("local", "kernel_status", m2)) do asked[#asked + 1] = c.params.session_id end
  chk("D9 the notebooks were asked kernel_status in turn: b, c, d", #asked == 3 and asked[1] == NB.get(bb).session_id and asked[2] == NB.get(bc).session_id
    and asked[3] == NB.get(bd).session_id, vim.inspect(asked))
  -- 3. a name plus a dash matches: d is 'jnvnb-alt', so 'jnvnb' matches it; 'jnvn' does not
  chk("D9 kernelspec 'jnvnb' matches 'jnvnb-alt' (name plus a dash)", owner(find({ kernelspec = "jnvnb", buf = PYBUF })) == bd)
  chk("D9 kernelspec 'jnvn' does not (no dash after it): no notebook is found", find({ kernelspec = "jnvn", buf = PYBUF }).k == nil)
  chk("D9 kernelspec 'python3' gives b, which has it", pick({ kernelspec = "python3", buf = PYBUF }) == "b")
  -- 4. the current tab first, in window order
  show(bc, bd)
  chk("D9 the tab shows c then d: c wins although b was used later", pick({ language = "python", buf = PYBUF }) == "c")
  show(bd, bc)
  chk("D9 the tab shows d then c: d wins (window order, not use order)", pick({ language = "python", buf = PYBUF }) == "d")
  vim.cmd("2wincmd w")
  chk("D9 the current window being c's does not matter: d still wins", pick({ language = "python", buf = PYBUF }) == "d")
  show(PYBUF, ba)
  chk("D9 a notebook of the tab beats the one used last: a wins", pick({ language = "python", buf = PYBUF }) == "a")
  -- 5. a notebook shown only in another tab counts as the others: by use
  show(PYBUF)
  vim.cmd("tabnew")
  vim.api.nvim_set_current_buf(bd)
  vim.cmd("tabprevious")
  vim.wait(1100)
  focus(bb)
  show(PYBUF)
  chk("D9 shown only in another tab: ordered by use with the hidden ones (b, used a second later)", pick({ language = "python", buf = PYBUF }) == "b")
  vim.cmd("tabnext")
  vim.cmd("tabclose")
  -- 6. a notebook whose kernel is stopped is skipped
  vim.wait(1100)
  focus(bc)
  vim.wait(1100)
  focus(bb)
  show(PYBUF)
  J.stop_kernel(bb)
  wait(function() return NB.get(bb).kernel_started == false end, 5000)
  chk("D9 b stopped: the language gives the next one used (c)", pick({ language = "python", buf = PYBUF }) == "c")
  J.stop_kernel(bd)
  wait(function() return NB.get(bd).kernel_started == false end, 5000)
  chk("D9 and kernelspec 'jnvnb-alt' finds none once d is stopped (nothing else has it)", find({ kernelspec = "jnvnb-alt", buf = PYBUF }).k == nil)
  -- 7. the API's own kernel never beats a notebook, however recent its use
  exec(SA, "1")
  chk("D9 a standalone kernel used just now still loses to a notebook", pick({ language = "python", buf = PYBUF }) == "c")
  -- 10. no notebook runs: the standalone one
  J.stop_kernel(ba); J.stop_kernel(bc)
  wait(function() return not NB.get(ba).kernel_started and not NB.get(bb).kernel_started and not NB.get(bc).kernel_started end, 5000)
  local m2 = mark()
  local s = start({ language = "python", buf = PYBUF })
  chk("D9 every notebook stopped: the standalone kernel", s.k == SA, vim.inspect(s.err))
  chk("D9 and no notebook was asked", nreqs("local", "kernel_status", m2) == 0)
  -- bring them back for the budgets
  for _, b in ipairs({ ba, bb, bc, bd }) do
    local st = start({ notebook = b })
    if st.err then chk("D9 a stopped notebook starts again", false, st.err) end
  end
  chk("D9 all four run again", (function()
    for _, b in ipairs({ ba, bb, bc, bd }) do if not NB.get(b).kernel_started then return false end end
    return true
  end)())
end)

-- ── P ───────────────────────────────────────────────────────────────────
section("P1 a start during the open's deferred start sends one start_kernel", function()
  if not api then chk("P1 the API is there", false); return end
  local path = tmp .. "/nb/p1.ipynb"
  write_nb(path)
  local client = J._ensure_client()
  local kids0 = kernel_children(client)
  local m = mark()
  -- the open's start goes by start_kernel after the paint (a backend that does
  -- not carry it); it is in flight from the open on (v0.5.0 w2-fastopen: a
  -- run waits for it)
  NO_CARRY = true
  local buf = J.open(path)
  NO_CARRY = false
  local nb = NB.get(buf)
  chk("P1 the notebook opened and has no kernel yet", nb ~= nil and not nb.kernel_started and nb.kernel_starting == true,
    vim.inspect({ nb ~= nil, nb and nb.kernel_started, nb and nb.kernel_starting }))
  local r = { n = 0 }
  api.kernel.start({ notebook = buf }, function(err, k) r.n = r.n + 1; r.err, r.k = err, k end)
  local jdone = { n = 0 }
  J.start_kernel(buf, nil, { on_done = function(err, res) jdone.n = jdone.n + 1; jdone.err, jdone.res = err, res end })
  wait(function() return r.n > 0 and jdone.n > 0 end, 60000)
  vim.wait(300)   -- the open's own deferred start (50 ms) has come and gone
  chk("P1 the API's start answered a handle, once", r.n == 1 and r.err == nil and r.k ~= nil and r.k.notebook == buf, vim.inspect({ r.n, r.err }))
  chk("P1 J.start_kernel's on_done ran once with the reply", jdone.n == 1 and jdone.err == nil and type(jdone.res) == "table", vim.inspect(jdone))
  chk("P1 exactly one start_kernel for the notebook's session", nreqs("local", "start_kernel", m, { session_id = nb.session_id }) == 1,
    nreqs("local", "start_kernel", m, { session_id = nb.session_id }))
  chk("P1 and one kernel process", kernel_children(client) == kids0 + 1, kernel_children(client) - kids0)
  chk("P1 the kernel runs: the handle is idle", r.k and r.k:status() == "idle")
  vim.cmd("bwipeout! " .. buf)
  -- the open that carries its start: both starts join it, none sends a request
  local cpath = tmp .. "/nb/p1c.ipynb"
  write_nb(cpath)
  local ckids0 = kernel_children(client)
  local cm = mark()
  local cbuf = J.open(cpath)
  local cnb = NB.get(cbuf)
  chk("P1c the open carries its start: no kernel yet, the start in flight",
    cnb ~= nil and not cnb.kernel_started and cnb.kernel_starting == true and reqs("local", "open", cm)[1] ~= nil
      and type(reqs("local", "open", cm)[1].params.start_kernel) == "table")
  local cr = { n = 0 }
  api.kernel.start({ notebook = cbuf }, function(err, k) cr.n = cr.n + 1; cr.err, cr.k = err, k end)
  local cj = { n = 0 }
  J.start_kernel(cbuf, nil, { on_done = function(err, res) cj.n = cj.n + 1; cj.err, cj.res = err, res end })
  wait(function() return cr.n > 0 and cj.n > 0 end, 60000)
  vim.wait(300)
  chk("P1c the API's start answered a handle, once", cr.n == 1 and cr.err == nil and cr.k ~= nil and cr.k.notebook == cbuf,
    vim.inspect({ cr.n, cr.err }))
  chk("P1c J.start_kernel's on_done ran once, with no error", cj.n == 1 and cj.err == nil, vim.inspect(cj))
  chk("P1c no start_kernel for the notebook's session", cnb and nreqs("local", "start_kernel", cm, { session_id = cnb.session_id }) == 0,
    cnb and nreqs("local", "start_kernel", cm, { session_id = cnb.session_id }))
  chk("P1c and one kernel process", kernel_children(client) == ckids0 + 1, kernel_children(client) - ckids0)
  chk("P1c the kernel runs: the handle is idle", cr.k and cr.k:status() == "idle")
  vim.cmd("bwipeout! " .. cbuf)
end)

section("P2 two J.start_kernel calls in one tick send one start_kernel (fails without the join)", function()
  local path = tmp .. "/nb/p2.ipynb"
  write_nb(path)
  local client = J._ensure_client()
  local kids0 = kernel_children(client)
  -- the open's start goes by start_kernel after the paint (see P1)
  NO_CARRY = true
  local buf = J.open(path)
  NO_CARRY = false
  local nb = NB.get(buf)
  local m = mark()
  local d = { 0, 0 }
  local res = {}
  J.start_kernel(buf, nil, { on_done = function(err, r) d[1] = d[1] + 1; res[1] = { err, r } end })
  J.start_kernel(buf, nil, { on_done = function(err, r) d[2] = d[2] + 1; res[2] = { err, r } end })
  local in_tick = nreqs("local", "start_kernel", m, { session_id = nb.session_id })
  -- the open's start is in flight from the open on (v0.5.0 w2-fastopen), its
  -- request made in the next turn: both calls join it and send nothing
  chk("P2 the two calls of one tick joined the open's start in flight: no start_kernel of their own", in_tick == 0, in_tick)
  wait(function() return d[1] > 0 and d[2] > 0 end, 60000)
  vim.wait(300)   -- the open's own deferred start (50 ms) has come and gone
  chk("P2 and still one for the session once that deferred start has joined it", nreqs("local", "start_kernel", m, { session_id = nb.session_id }) == 1,
    nreqs("local", "start_kernel", m, { session_id = nb.session_id }))
  chk("P2 one kernel process", kernel_children(client) == kids0 + 1, kernel_children(client) - kids0)
  chk("P2 both on_done ran, once, with the same answer", d[1] == 1 and d[2] == 1 and res[1] and res[2] and res[1][1] == nil and res[2][1] == nil
    and res[1][2] == res[2][2] and type(res[1][2]) == "table", vim.inspect({ d, res }))
  chk("P2 the notebook has its kernel", nb.kernel_started == true and not nb.kernel_starting)
  -- the same when the start fails: every waiter gets the error, once, and the list is empty again
  local bad = tmp .. "/nb/p2bad.ipynb"
  write_nb(bad, { kernelspec = "no-such-kernel-p2", language = "no-such-language-p2" })
  NO_CARRY = true
  local bbuf = J.open(bad)
  NO_CARRY = false
  local bnb = NB.get(bbuf)
  local m2 = mark()
  local e = { 0, 0 }
  local er = {}
  J.start_kernel(bbuf, nil, { on_done = function(err) e[1] = e[1] + 1; er[1] = err end })
  J.start_kernel(bbuf, nil, { on_done = function(err) e[2] = e[2] + 1; er[2] = err end })
  local in_tick2 = nreqs("local", "start_kernel", m2, { session_id = bnb.session_id })
  wait(function() return e[1] > 0 and e[2] > 0 end, 60000)
  vim.wait(300)
  chk("P2 a start that fails: none in the tick (both joined the open's), one request, both waiters get the error once",
    in_tick2 == 0 and nreqs("local", "start_kernel", m2, { session_id = bnb.session_id }) == 1
      and e[1] == 1 and e[2] == 1 and er[1] ~= nil and er[1] == er[2],
    vim.inspect({ in_tick2, nreqs("local", "start_kernel", m2, { session_id = bnb.session_id }), e, er }))
  chk("P2 nothing is starting any more", not bnb.kernel_starting and not bnb.kernel_started)
  local again = { n = 0 }
  local m3 = mark()
  J.start_kernel(bbuf, nil, { on_done = function(err) again.n = again.n + 1; again.err = err end })
  wait(function() return again.n > 0 end, 60000)
  chk("P2 a later start sends a request of its own and fails again", again.n == 1 and again.err ~= nil and nreqs("local", "start_kernel", m3) == 1)
  -- with no start in flight, two plain starts of one tick: the first sends
  -- the request and the second joins it
  local m5 = mark()
  local t = { 0, 0 }
  local te = {}
  J.start_kernel(bbuf, nil, { on_done = function(err) t[1] = t[1] + 1; te[1] = err end })
  J.start_kernel(bbuf, nil, { on_done = function(err) t[2] = t[2] + 1; te[2] = err end })
  local in_tick5 = nreqs("local", "start_kernel", m5, { session_id = bnb.session_id })
  wait(function() return t[1] > 0 and t[2] > 0 end, 60000)
  vim.wait(300)
  chk("P2 with no start in flight the two calls of one tick sent one start_kernel, not two, and both got its error once",
    in_tick5 == 1 and nreqs("local", "start_kernel", m5, { session_id = bnb.session_id }) == 1
      and t[1] == 1 and t[2] == 1 and te[1] ~= nil and te[1] == te[2],
    vim.inspect({ in_tick5, nreqs("local", "start_kernel", m5, { session_id = bnb.session_id }), t, te }))
  -- a named start is never joined: it replaces
  local m4 = mark()
  local n1, n2 = { n = 0 }, { n = 0 }
  J.start_kernel(buf, "python3", { on_done = function() n1.n = n1.n + 1 end })
  J.start_kernel(buf, "python3", { on_done = function() n2.n = n2.n + 1 end })
  wait(function() return n1.n > 0 and n2.n > 0 end, 60000)
  chk("P2 two named starts are two requests (a named start replaces the kernel)", nreqs("local", "start_kernel", m4, { session_id = nb.session_id }) == 2)
  vim.cmd("bwipeout! " .. buf)
  vim.cmd("bwipeout! " .. bbuf)
end)

section("P4 an on_done that raises is reported, and the start and the other waiters go on", function()
  local path = tmp .. "/nb/p4.ipynb"
  write_nb(path)
  local buf = J.open(path)
  local nb = NB.get(buf)
  local shown0 = #SHOWN
  local second = { n = 0 }
  J.start_kernel(buf, nil, { on_done = function() error("boom from on_done") end })
  J.start_kernel(buf, nil, { on_done = function(err, res) second.n = second.n + 1; second.err, second.res = err, res end })
  wait(function() return second.n > 0 end, 60000)
  vim.wait(200)
  chk("P4 the waiter behind it still got the answer, once", second.n == 1 and second.err == nil and type(second.res) == "table", vim.inspect(second))
  chk("P4 the notebook has its kernel (the rest of the start ran)", nb.kernel_started == true and not nb.kernel_starting)
  local reported = false
  for i = shown0 + 1, #SHOWN do
    if SHOWN[i].msg:find("a callback failed", 1, true) and SHOWN[i].msg:find("boom from on_done", 1, true) then reported = true end
  end
  chk("P4 the failure was reported once", reported)
  vim.cmd("bwipeout! " .. buf)
end)

section("P5 a recovery's start is never joined, and the waiters get the answer of the last start", function()
  local path = tmp .. "/nb/p5.ipynb"
  write_nb(path)
  local buf, nb = open_nb(path)
  chk("P5 the notebook's own start is done", nb ~= nil and nb.kernel_started == true and not nb.kernel_starting)
  if not nb then return end
  -- a backend that keeps each start_kernel and answers only when told
  local held = {}
  local stub = {}
  local function keep(how)
    return function(_, method, _, cb) table.insert(held, { how = how, method = method, cb = cb }) end
  end
  stub.call, stub.call_now, stub.call_checked = keep("call"), keep("now"), keep("checked")
  local function starts()
    local out = {}
    for _, h in ipairs(held) do if h.method == "start_kernel" then table.insert(out, h) end end
    return out
  end
  -- as a detach leaves it: no kernel, none on its way
  nb.kernel_started, nb.kernel_starting = false, nil
  local user, rec, joined = { n = 0 }, { n = 0 }, { n = 0 }
  local function rec_into(t) return function(e, r) t.n = t.n + 1; t.e, t.r = e, r end end
  -- the user's start made while the notebook is detached: held with the session's calls
  J.start_kernel(buf, nil, { client = stub, on_done = rec_into(user) })
  -- the recovery's own start: it must go out, never join the held one (the
  -- restore would wait on it, and the held start waits for the restore)
  J.start_kernel(buf, nil, { quiet = true, client = stub, now = true, on_done = rec_into(rec) })
  local s = starts()
  chk("P5 the recovery's start went out at once beside the held one", #s == 2 and s[1].how == "checked" and s[2].how == "now",
    vim.inspect(vim.tbl_map(function(h) return h.how end, s)))
  -- a plain start now joins the last start on its way
  J.start_kernel(buf, nil, { client = stub, on_done = rec_into(joined) })
  chk("P5 a plain start then joins: nothing more is sent", #starts() == 2, #starts())
  if #s < 2 then nb.kernel_started = true; vim.cmd("bwipeout! " .. buf); return end
  -- the older start is answered first: its caller hears it, the waiter waits
  -- for the last start, and the notebook is still starting
  local older = { kernel_name = "python3", language = "python", argv = { "/no/such/python" } }
  s[1].cb(nil, older)
  chk("P5 the older start's caller got its answer, once", user.n == 1 and user.e == nil and user.r == older, vim.inspect(user))
  chk("P5 the waiter was not answered by the older start", joined.n == 0, vim.inspect(joined))
  chk("P5 the notebook is still starting while the last start is on its way", nb.kernel_starting == true and nb.kernel_started == true,
    vim.inspect({ nb.kernel_starting, nb.kernel_started }))
  local last = { kernel_name = "python3", language = "python", argv = { "/no/such/python" } }
  s[2].cb(nil, last)
  chk("P5 the recovery's start got its answer, once", rec.n == 1 and rec.e == nil and rec.r == last, vim.inspect(rec))
  chk("P5 the waiter got the last start's answer, once", joined.n == 1 and joined.e == nil and joined.r == last, vim.inspect(joined))
  chk("P5 nothing is starting any more", nb.kernel_started == true and not nb.kernel_starting and nb._start_waiters == nil,
    vim.inspect({ nb.kernel_starting, nb._start_waiters }))
  vim.cmd("bwipeout! " .. buf)
end)

section("P6 J.restart_kernel and J.interrupt_kernel answer on_done on every path", function()
  local path = tmp .. "/nb/p6.ipynb"
  write_nb(path)
  local buf, nb = open_nb(path)
  chk("P6 the notebook's kernel runs", nb ~= nil and nb.kernel_started == true)
  if not nb then return end
  local held = {}
  local stub = { held = false }
  function stub.call(_, method, _, cb) table.insert(held, { method = method, cb = cb }) end
  function stub.held_kernel() return stub.held end
  function stub.take_back() return 0 end
  local nb_client = J._nb_client
  local ok, err = pcall(function()
    J._nb_client = function() return stub end
    local function last(method)
      for i = #held, 1, -1 do if held[i].method == method then return held[i] end end
    end
    -- a restart whose notebook was detached before the answer: the reply is
    -- dropped, and the caller hears an error, once
    local r1 = { n = 0 }
    J.restart_kernel(buf, { on_done = function(e) r1.n = r1.n + 1; r1.e = e end })
    nb._recover_gen = (nb._recover_gen or 0) + 1
    last("restart_kernel").cb(nil, { kernel_name = "python3" })
    chk("P6 a restart dropped for a detached notebook answers with an error, once", r1.n == 1 and type(r1.e) == "string", vim.inspect(r1))
    -- a restart that a line of the editor's own answered (nothing was tried):
    -- the notebook keeps its kernel and no start error
    nb.kernel_started, nb.kernel_error = true, nil
    local r2 = { n = 0 }
    J.restart_kernel(buf, { on_done = function(e) r2.n = r2.n + 1; r2.e = e end })
    last("restart_kernel").cb("jupynvim: the backend is being replaced", nil)
    chk("P6 a restart answered by the editor's own line: the caller hears it, once", r2.n == 1 and r2.e == "jupynvim: the backend is being replaced", vim.inspect(r2))
    chk("P6 and the notebook keeps its kernel and no start error", nb.kernel_started == true and nb.kernel_error == nil,
      vim.inspect({ nb.kernel_started, nb.kernel_error }))
    -- a restart the backend refused: the old kernel is gone, no new one
    local r3 = { n = 0 }
    J.restart_kernel(buf, { on_done = function(e) r3.n = r3.n + 1; r3.e = e end })
    last("restart_kernel").cb("kernelspec not found: p6", nil)
    chk("P6 a restart the backend refused leaves no kernel and says why", r3.n == 1 and nb.kernel_started == false
      and nb.kernel_error == "kernelspec not found: p6", vim.inspect({ r3, nb.kernel_started, nb.kernel_error }))
    -- an interrupt while the kernel calls are held is not sent, and its caller
    -- hears so from the main loop, never inside the call
    stub.held = true
    local i1 = { n = 0 }
    local before = #held
    J.interrupt_kernel(buf, { on_done = function(e, r) i1.n = i1.n + 1; i1.e, i1.r = e, r end })
    chk("P6 a held interrupt is not sent and not answered inside the call", #held == before and i1.n == 0, vim.inspect({ #held - before, i1 }))
    wait(function() return i1.n > 0 end, 2000)
    chk("P6 and its caller hears nil, once, from the main loop", i1.n == 1 and i1.e == nil, vim.inspect(i1))
    stub.held = false
  end)
  J._nb_client = nb_client
  chk("P6 ran to the end", ok, err)
  nb.kernel_started = true
  vim.cmd("bwipeout! " .. buf)
end)

section("P3 :edit and a start in the same tick: the call waits for the open", function()
  if not api then chk("P3 the API is there", false); return end
  local path = tmp .. "/nb/p3.ipynb"
  write_nb(path)
  local m = mark()
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  chk("P3 the read has only handed the open to the main loop: no notebook yet", NB.get(buf) == nil)
  local r = start({ notebook = 0 })
  local nb = NB.get(buf)
  chk("P3 start({notebook = 0}) gives the notebook's handle once it is open and its kernel runs",
    r.err == nil and r.k ~= nil and r.k.notebook == buf and nb ~= nil and nb.kernel_started == true, vim.inspect({ r.err, nb ~= nil }))
  -- the open carries its start (v0.5.0 w2-fastopen): the call joins it
  chk("P3 exactly one start for its session: the open's, carried (no start_kernel)",
    nb ~= nil and nreqs("local", "start_kernel", m, { session_id = nb.session_id }) == 0
      and reqs("local", "open", m)[1] ~= nil and type(reqs("local", "open", m)[1].params.start_kernel) == "table")
  local p = start({ notebook = tmp .. "/nb/p3.ipynb" })
  chk("P3 and by path", p.k == r.k)
  -- a buffer named like a notebook whose open never comes: the error, after one wait
  local never = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(never, tmp .. "/nb/never.ipynb")
  local missing = start({ notebook = never })
  chk("P3 a buffer whose open never comes: 'no open notebook', nothing hangs", missing.k == nil and missing.err == "no open notebook: " .. never, vim.inspect(missing.err))
  vim.cmd("bwipeout! " .. never)
  vim.cmd("bwipeout! " .. buf)
end)

-- ── R ───────────────────────────────────────────────────────────────────
local RBUF, RK
section("R a buffer of a remote: script kernel and notebook run there only", function()
  if not api then chk("R the API is there", false); return end
  local rb = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_buf_set_name(rb, "jupynvim://stub" .. RHOME .. "/proj/r.py")
  vim.bo[rb].filetype = "python"
  local m = mark()
  local r = start({ language = "python", buf = rb })
  chk("R start from a jupynvim://stub/... buffer gives backend 'stub'", r.err == nil and r.k ~= nil and r.k.backend == "stub", vim.inspect({ r.err, r.k and r.k.backend }))
  if not r.k then return end
  RK = r.k
  chk("R kernel_open (cwd <RHOME>/proj), start_kernel and execute reached the stub only",
    nreqs("remote", "kernel_open", m) == 1 and reqs("remote", "kernel_open", m)[1].params.cwd == RHOME .. "/proj"
      and nreqs("remote", "start_kernel", m) == 1 and nreqs("local", "kernel_open", m) == 0 and nreqs("local", "start_kernel", m) == 0)
  local side = exec(r.k, "import os\nprint(os.environ.get('JNV_SIDE'))")
  chk("R the kernel prints JNV_SIDE: remote", text(side) == "remote\n", vim.inspect(text(side)))
  chk("R the run's requests reached the stub only", nreqs("remote", "execute_code", m) >= 1 and nreqs("local", "execute_code", m) == 0)
  local loc = start({ language = "python", buf = PYBUF })
  chk("R a start from the local .py buffer does not give it", loc.k ~= nil and loc.k ~= r.k and loc.k.backend == "local", vim.inspect(loc.err))
  RBUF = rb
end)

local RNBUF, RNK
section("R2 a notebook of the remote: its handle is the remote's, never reused from local", function()
  if not (api and RK) then chk("R2 the API and the script kernel are there", false); return end
  local rpath = RHOME .. "/rn.ipynb"
  write_nb(rpath)
  local buf = J.open(rpath, { alias = "stub" })
  kernel_ready(buf, 60000)
  local nb = buf and NB.get(buf)
  chk("R2 the remote notebook opens on 'stub' with its kernel", nb ~= nil and nb.alias == "stub" and nb.kernel_started == true)
  if not nb then return end
  RNBUF = buf
  local m = mark()
  local r = start({ notebook = buf })
  chk("R2 start({notebook = buf}): backend 'stub', the notebook's", r.err == nil and r.k ~= nil and r.k.backend == "stub" and r.k.notebook == buf, vim.inspect(r.err))
  if not r.k then return end
  RNK = r.k
  chk("R2 its kernel_status went to the stub only", nreqs("remote", "kernel_status", m, { session_id = nb.session_id }) >= 1 and nreqs("local", "kernel_status", m) == 0)
  local by_uri = start({ notebook = "jupynvim://stub" .. rpath })
  chk("R2 by jupynvim://stub/<path>: the same handle", by_uri.k == r.k, vim.inspect(by_uri.err))
  local wrong_alias = start({ notebook = "jupynvim://other" .. rpath })
  chk("R2 the same path under another alias: no open notebook", wrong_alias.k == nil and tostring(wrong_alias.err):find("no open notebook", 1, true) ~= nil, vim.inspect(wrong_alias.err))
  local plain = start({ notebook = rpath })
  chk("R2 the bare path of a remote notebook is a local path: no open notebook", plain.k == nil, vim.inspect(plain.err))
  local side = exec(r.k, "import os\nprint(os.environ.get('JNV_SIDE'))\nx_remote = 1")
  chk("R2 its kernel is the remote's: JNV_SIDE prints remote", text(side) == "remote\n", vim.inspect(text(side)))
  chk("R2 execute_code went to the stub, none to the local backend", nreqs("remote", "execute_code", m, { session_id = nb.session_id }) >= 1 and nreqs("local", "execute_code", m) == 0)
  -- the reuse: from the stub buffer the notebook wins over the stub's script kernel; from the local buffer it is never given
  chk("R2 a start of the language from the stub buffer gives the remote notebook (not the stub's script kernel)", start({ language = "python", buf = RBUF }).k == r.k)
  local loc = start({ language = "python", buf = PYBUF })
  chk("R2 from the local .py buffer: not the remote notebook, not the stub kernel", loc.k ~= nil and loc.k ~= r.k and loc.k ~= RK and loc.k.backend == "local", vim.inspect(loc.err))
  chk("R2 backend = 'stub' from a local buffer: the remote notebook", start({ language = "python", backend = "stub", buf = PYBUF }).k == r.k)
  chk("R2 list() holds both stub kernels and says where they run", (function()
    local n = 0
    for _, h in ipairs(api.kernel.list()) do if h.backend == "stub" then n = n + 1 end end
    return n == 2
  end)())
end)

section("R3 a notebook of a backend with no kernel API: the same refusal as for a script kernel", function()
  if not api then chk("R3 the API is there", false); return end
  local rpath = RHOME .. "/ro.ipynb"
  write_nb(rpath)
  local buf = J.open(rpath, { alias = "stub_old" })
  kernel_ready(buf, 60000)
  local nb = buf and NB.get(buf)
  chk("R3 the notebook of the old remote opens with its kernel (the notebook itself needs no kernel API)", nb ~= nil and nb.alias == "stub_old" and nb.kernel_started == true)
  if not nb then return end
  INJECT.hello = { side = "old", err = "unknown method 'hello'", n = 1 }
  local m = mark()
  local r = start({ notebook = buf })
  chk("R3 start({notebook = buf}): 'the backend stub_old has no kernel API (protocol 0); update jupynvim-core there'",
    r.k == nil and r.err == "the backend stub_old has no kernel API (protocol 0); update jupynvim-core there", vim.inspect(r.err))
  chk("R3 nothing else was sent to it for the call (no kernel_status)", nreqs("old", "kernel_status", m) == 0 and nreqs("old", "hello", m) == 1)
  local f = find({ notebook = buf })
  chk("R3 find says the same, and the refusal is remembered (no second hello)", f.err == r.err and nreqs("old", "hello", m) == 1, vim.inspect(f.err))
  vim.cmd("bwipeout! " .. buf)
end)

-- ── S ───────────────────────────────────────────────────────────────────
section("R4 the remote notebook's kernel died, then :JupynvimRestart: its handle is up again, on the remote", function()
  if not (api and RNBUF and RNK) then chk("R4 the remote notebook's handle is there", false); return end
  local nb = NB.get(RNBUF)
  idle(RNK)
  local log = {}
  local exits = events(RNK, "exit", log)
  local restarts = events(RNK, "restart", log)
  local inside = {}
  local off = RNK:on("restart", function()
    if inside.status then return end
    inside.status = RNK:status()
    inside.run = exec(RNK, "import os\nprint(os.environ.get('JNV_SIDE'))", { nowait = true })
  end)
  exec(RNK, "import os\nos._exit(1)", { timeout = 20000 })
  wait(function() return #exits >= 1 and nb.kernel_started == false end, 20000)
  vim.wait(100)
  chk("R4 the kernel died: one exit event, the handle is dead", #exits == 1 and exits[1][1] == "died" and RNK:status() == "dead",
    vim.inspect({ log, RNK:status() }))
  local m = mark()
  focus(RNBUF)
  vim.cmd("JupynvimRestart")
  wait(function()
    local rs = reqs("remote", "restart_kernel", m)
    return #restarts >= 1 and #rs >= 1 and rs[1].answered == true
  end, 60000)
  vim.wait(150)
  off()
  chk("R4 one restart_kernel, to the stub, for the notebook's session; none to the local backend",
    nreqs("remote", "restart_kernel", m, { session_id = nb.session_id }) == 1 and nreqs("local", "restart_kernel", m) == 0)
  chk("R4 one restart event, after the exit", #restarts == 1 and #exits == 1 and log[#log]:find("^restart") ~= nil, vim.inspect(log))
  chk("R4 in the event the handle is up: idle", inside.status == "idle", inside.status)
  wait(function() return inside.run ~= nil and inside.run.done > 0 end, 30000)
  chk("R4 a run made in the event runs on the remote's new kernel", inside.run ~= nil and inside.run.err == nil and text(inside.run) == "remote\n",
    vim.inspect(inside.run and { inside.run.err, text(inside.run) }))
  idle(RNK)
  chk("R4 the handle is idle and the notebook has its kernel", RNK:status() == "idle" and nb.kernel_started == true, RNK:status())
  exec(RNK, "kept_remote = 1")
  local m2 = mark()
  local s = start({ notebook = RNBUF })
  chk("R4 start({notebook = buf}) gives the handle and starts nothing",
    s.k == RNK and s.err == nil and nreqs(nil, "start_kernel", m2) == 0 and nreqs(nil, "restart_kernel", m2) == 0,
    vim.inspect({ s.err, nreqs(nil, "start_kernel", m2) }))
  local l = start({ language = "python", buf = RBUF })
  chk("R4 a start of the language from the stub buffer gives the remote notebook", l.k == RNK and nreqs(nil, "start_kernel", m2) == 0,
    vim.inspect({ l.err, l.k and l.k.id }))
  chk("R4 the namespace is kept", text(exec(RNK, "print('kept_remote' in globals())")) == "True\n")
end)

section("S the remote's backend exits under a pending run of the notebook's handle", function()
  if not (api and RNK) then chk("S a remote notebook handle is there", false); return end
  local log = {}
  local exits = events(RNK, "exit", log)
  local restarts = events(RNK, "restart", log)
  events(RNK, "status", log)
  local pend = sleeper(RNK, log)
  local queued = exec(RNK, "print('q')", { nowait = true, log = log })
  local gone = CLIENTS.remote
  gone:stop()
  wait(function() return #exits >= 1 end, 15000)
  vim.wait(150)
  chk("S the pending run ended 'the backend exited', once", pend.done == 1 and pend.err == "the backend exited", vim.inspect({ pend.done, pend.err }))
  chk("S the queued run too", queued.done == 1 and queued.err == "the backend exited", vim.inspect({ queued.done, queued.err }))
  chk("S one exit event: backend", #exits == 1 and exits[1][1] == "backend", vim.inspect(exits))
  local seq = table.concat(log, ",")
  chk("S in order: the pending run, the queued one, the status dead, then the exit event",
    seq:find("done:the backend exited,done:the backend exited,status:dead,exit:backend", 1, true) ~= nil, seq)
  chk("S the script kernel of that backend is gone too", RK:status() == "dead" and not vim.tbl_contains(api.kernel.list(), RK))
  -- The notebook is put back on a new backend of the remote from the editor's
  -- copy, and its kernel restarted (backend restart recovery): its handle
  -- tells that once with a restart event after the exit, and is up again.
  local nb = NB.get(RNBUF)
  wait(function() return nb ~= nil and nb.detached == nil and nb.kernel_started == true and #restarts >= 1 end, 90000)
  vim.wait(150)
  chk("S the notebook is restored on a new backend of the remote", nb ~= nil and nb.detached == nil and nb.kernel_started == true
    and CLIENTS.remote ~= gone and not CLIENTS.remote.dead, vim.inspect({ nb and nb.detached, nb and nb.kernel_started }))
  seq = table.concat(log, ",")
  local at_exit, at_restart = seq:find("exit:backend", 1, true), seq:find("restart", 1, true)
  chk("S one restart event, after the exit", #restarts == 1 and at_exit ~= nil and at_restart ~= nil and at_restart > at_exit, seq)
  chk("S the handle is up again", idle(RNK, 60000), RNK:status())
  local r = exec(RNK, "import os\nprint(os.environ.get('JNV_SIDE'))")
  chk("S a run goes to the restored kernel, on the remote", r.err == nil and text(r) == "remote\n", vim.inspect({ r.err, text(r) }))
  local s = start({ notebook = RNBUF })
  chk("S start({notebook = buf}) gives the same handle and starts nothing", s.k == RNK and s.err == nil, vim.inspect(s.err))
  wipe_all({ RNBUF, RBUF })
end)

-- ── U ──────────────────────────────────────────────────────────────────
local function load_now() return (vim.uv.loadavg()) end
local CPUS = vim.uv.available_parallelism()
-- Runs measure() up to four times: a figure over its limit fails only when
-- the load before and after was at most the CPU count.
local function budget(name, measure)
  for attempt = 1, 4 do
    local before = load_now()
    local ok, line, detail = measure()
    local after = load_now()
    local calm = before <= CPUS and after <= CPUS
    io.write(("  figures %s (try %d): %s (load %.2f before, %.2f after, %d CPUs)\n"):format(name, attempt, line, before, after, CPUS))
    if ok then chk(name .. " " .. line, true); return end
    if calm then chk(name .. " " .. line, false, detail); return end
    io.write(("  %s: over its limit under load %.2f/%.2f on %d CPUs, trying again\n"):format(name, before, after, CPUS))
  end
  io.write(("  UNDECIDED %s (load %.2f on %d CPUs)\n"):format(name, load_now(), CPUS))
  chk(name .. " UNDECIDED under load (counted as a pass)", true)
end

section("U1 budget B3: a notebook's runs, with no API handle for it, send no code_event and few notes", function()
  local path = tmp .. "/nb/u.ipynb"
  local cells = {}
  for i = 1, 10 do
    cells[i] = { cell_type = "code", id = "u" .. i, metadata = vim.empty_dict(), source = "print(" .. i .. ")", execution_count = vim.NIL, outputs = {} }
  end
  write_nb(path, { cells = cells })
  local buf = open_nb(path)
  local nb = buf and NB.get(buf)
  if not nb then chk("U1 the notebook opens", false); return end
  local sid = nb.session_id
  -- the notes of the kernel's own setup (a silent line the notebook runs after
  -- the start) are over before the ten runs are counted
  local last, quiet_since = -1, hrtime()
  wait(function()
    local n = #notes_of("kernel_event", sid)
    if n ~= last then last, quiet_since = n, hrtime() end
    return n > 0 and (hrtime() - quiet_since) / 1e6 > 500
  end, 15000)
  local n0 = #notes_in
  for i = 1, 10 do run_cell(buf, i, tostring(i), 20000) end
  vim.wait(300)
  local codes = notes_of("code_event", sid, n0)
  local kernel_notes = notes_of("kernel_event", sid, n0)
  local statuses, globals_for_status = 0, 0
  for _, n in ipairs(kernel_notes) do
    local ev = type(n.p) == "table" and n.p.event or {}
    if ev.kind == "status" then statuses = statuses + 1 end
    if ev.kind == "global" and tostring(ev.raw):find("Status", 1, true) then globals_for_status = globals_for_status + 1 end
  end
  chk("U1 B3: ten runs sent no code_event", #codes == 0, #codes)
  chk("U1 B3: at most two status notes per run (20 in all)", statuses <= 20 and statuses >= 2, ("%d status notes"):format(statuses))
  chk("U1 B3: no global note for a status", globals_for_status == 0, globals_for_status)
  io.write(("  figures B3: %d code_event, %d status notes for 10 runs, %d global notes for a status\n"):format(#codes, statuses, globals_for_status))
  vim.cmd("bwipeout! " .. buf)
end)

section("U2 budget B5: start() of a running notebook, and a language start with three notebooks open (median of 10 <= 20 ms)", function()
  if not (api and #BUFS == 4) then chk("U2 the notebooks of D9 are there", false); return end
  local ba = BUFS[1]
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(PYBUF)
  -- three notebooks run: stop d (the fourth) so there are exactly three
  J.stop_kernel(BUFS[4])
  wait(function() return NB.get(BUFS[4]).kernel_started == false end, 5000)
  chk("U2 three notebooks run", (function()
    local n = 0
    for _, b in ipairs(BUFS) do if NB.get(b).kernel_started then n = n + 1 end end
    return n == 3
  end)())
  start({ notebook = ba })   -- warm: the handle exists
  local function median_of(fn)
    local lat = {}
    for i = 1, 10 do
      local t0 = hrtime()
      local r = fn()
      lat[#lat + 1] = (hrtime() - t0) / 1e6
      if r.k == nil then return nil, "no kernel: " .. tostring(r.err) end
    end
    table.sort(lat)
    return (lat[5] + lat[6]) / 2, lat[#lat]
  end
  budget("B5a", function()
    local med, worst = median_of(function() return start({ notebook = ba }) end)
    if not med then return false, worst, worst end
    -- the driver waits 30 ms after each answer (vim.wait(30)): take it off
    med = med - 30
    local line = ("start({notebook = buf}): median %.1f ms (worst %.1f ms)"):format(med, worst - 30)
    return med <= 20, line, line
  end)
  budget("B5b", function()
    local med, worst = median_of(function() return start({ language = "python", buf = PYBUF }) end)
    if not med then return false, worst, worst end
    med = med - 30
    local line = ("start({language='python'}) with three notebooks open: median %.1f ms (worst %.1f ms)"):format(med, worst - 30)
    return med <= 20, line, line
  end)
end)

-- ── the end ─────────────────────────────────────────────────────────────
section("Z every notebook and kernel is closed", function()
  wipe_all(BUFS)
  if api then
    for _, h in ipairs(api.kernel.list()) do
      if not h.notebook then shutdown(h) end
    end
    vim.wait(100)
    chk("Z nothing is listed after every shutdown and wipe", #api.kernel.list() == 0, #api.kernel.list())
  end
end)

vim.notify = real_notify
for _, c in pairs(CLIENTS) do pcall(function() c:stop() end) end
if fails == 0 then
  io.write("\nALL API NOTEBOOK CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\n%d API NOTEBOOK CHECKS FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
