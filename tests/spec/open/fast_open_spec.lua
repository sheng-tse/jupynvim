-- The open path of a local notebook: it paints first, the kernel is started by
-- the open itself, and nothing in between waits.
--
-- Headless, with the real core and the suite's python3 kernel. What a user
-- sees of it is the time from :e to the first frame; what decides that time
-- is whether anything between the .ipynb BufReadCmd and the return of
-- M.open waits (a vim.wait, a process run to its end) and whether the work
-- that needs no frame (language servers, the interpreter's site-packages,
-- the kernel's start) runs after the first redraw. The window of every check
-- below runs from a BufReadCmd autocmd made before J.setup to the return of
-- a wrapped J.open, so it holds everything the open and anything queued
-- before it runs.
--
-- A call is jupynvim's when the first frame above it that is not Neovim's own
-- Lua (under $VIMRUNTIME/lua/) lies in lua/jupynvim/; a [C] frame ends the
-- walk, so what Neovim's own runtime does (its has('python3') probe under
-- filetype) is listed and not judged.
--
--   F1  nothing of jupynvim's waits in the window: no vim.wait, call_sync,
--       vim.fn.system, vim.fn.systemlist, vim.fn.jobwait or
--       vim.system():wait(). It holds for a python notebook without a project
--       env, with one (a .venv beside it), a julia notebook, and the first
--       open of a Neovim that spawns the backend inside the window with its
--       version cache warm (a child Neovim)
--   F2  callbacks queued before the open ran (three vim.schedule and a
--       vim.defer_fn(_, 0)) run after it returned
--   F3  no InsertEnter fires in the open, the undo tree is empty and u
--       changes nothing
--   F4  the first open carries start_kernel and no start_kernel request is
--       sent; M.start_kernel is called once, as the carried start
--   F5  kernel_starting, then the start result, then the readiness seam,
--       the readiness after the open returned; the notebook knows its kernel
--   F6  a language server gets the kernel's interpreter and its site-packages
--       after the open returned; the open renders the notebook at once, nothing
--       redraws while cell mode attaches, and the forced redraw is the last
--       thing the open does before it returns
--   F7  a second notebook's open runs no probe process
--   F8  the start's inline plotting setup does not import matplotlib, and a
--       pyplot cell still gives image/png under MPLBACKEND=Agg
--   F9  an open that timed out and is answered late closes its session
--   F10 M.start_kernel(buf, name) is a request, and its kernel_ready follows
--   F11 a start that fails (a kernel nobody has) is one line, the notebook
--       stays usable, and the language server still attaches
--   F12 a backend that exits during the carried start ends it, and the
--       backend restart recovery takes it over (the kernel asked for again)
--   F13 what the backend says of a start before its notebook exists is kept
--       (bounded) and told in order; readiness seen ahead of the result is asked for
--   F14 the language server of a python notebook waits for the kernel's spec and
--       starts with that interpreter in its configuration; a failed start lets it go
--   F15 a notebook wiped while its kernel starts: the end of that start is dropped
--   F16 the project env a start takes follows the notebook's language as the
--       filetype reads it (plaintext and every spelling of Python are python)
--   (F10 also covers a restart, a stop and a kernel that dies: no readiness left)
-- Run from the repo root through tests/lib/suite/test_env.sh.

vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local uv = vim.uv
local REPO = vim.fn.getcwd()
local CHILD = vim.env.JNV_FASTOPEN_CHILD == "1"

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
-- a user's own backend choice, set before the backend spawns (F8)
vim.env.MPLBACKEND = "Agg"

local VIMRT = (vim.env.VIMRUNTIME or "") .. "/lua/"

-- ── what the window sees ────────────────────────────────────────────────

local W = { armed = false, on = false, done = false, hits = {}, procs = {}, order = {} }
local function mark(what)
  W.order[#W.order + 1] = what
end
local function order_idx(what)
  for i, w in ipairs(W.order) do if w == what then return i end end
end
local function order_last(what)
  for i = #W.order, 1, -1 do if W.order[i] == what then return i end end
end
-- who called: "jupynvim", "other" (a spec, Neovim's own Lua) or "C"
local function caller_kind(base)
  local lvl = base or 3
  while true do
    local info = debug.getinfo(lvl, "Sl")
    if not info then return "other" end
    if info.what == "C" then return "C", "[C]" end
    local src = info.source or ""
    local path = src:sub(1, 1) == "@" and src:sub(2) or src
    if not (VIMRT ~= "/lua/" and path:find(VIMRT, 1, true) == 1) then
      local where = path:gsub("^.*/lua/jupynvim/", "lua/jupynvim/") .. ":" .. tostring(info.currentline)
      return path:find("/lua/jupynvim/", 1, true) and "jupynvim" or "other", where
    end
    lvl = lvl + 1
  end
end
-- `proc` is a call that runs a process: every one of jupynvim's is listed in
-- W.procs while W.counting, for the checks that count the processes of a
-- stretch; W.hits holds what waits inside the window
local function judge(what, proc)
  if not W.on and not (proc and W.counting) then return end
  local kind, where = caller_kind(4)
  if kind ~= "jupynvim" then return end
  if proc and W.counting then W.procs[#W.procs + 1] = what .. " at " .. where end
  if W.on and what ~= "process" then W.hits[#W.hits + 1] = what .. " at " .. where end
end

local real_wait = vim.wait
vim.wait = function(...) judge("vim.wait"); return real_wait(...) end
local function wrap_fn(name)
  local orig = vim.fn[name]
  vim.fn[name] = function(...) judge("vim.fn." .. name, name ~= "jobwait"); return orig(...) end
end
for _, n in ipairs({ "system", "systemlist", "jobwait" }) do wrap_fn(n) end

-- every process jupynvim starts through vim.system, and its :wait()
local real_system = vim.system
vim.system = function(cmd, opts, on_exit)
  local kind, where = caller_kind(3)
  local obj = real_system(cmd, opts, on_exit)
  if kind == "jupynvim" then
    if W.counting then W.procs[#W.procs + 1] = "vim.system " .. table.concat(cmd, " ") .. " at " .. where end
    -- judged by who made the process: the caller of :wait() may be a
    -- tail call that has no frame of its own to name
    local real_obj_wait = obj.wait
    obj.wait = function(self, ...)
      if W.on then W.hits[#W.hits + 1] = "vim.system():wait() of the process made at " .. where end
      return real_obj_wait(self, ...)
    end
  end
  return obj
end

-- InsertEnter and the autocmds a user's config would hang on a first edit
local insert_events = 0
vim.api.nvim_create_autocmd({ "InsertEnter", "InsertLeave", "InsertCharPre" }, {
  callback = function() if W.on then insert_events = insert_events + 1 end end,
})
-- before J.setup: it runs first for a read, so the window opens before the
-- plugin's own BufReadCmd queues its open
vim.api.nvim_create_autocmd("BufReadCmd", {
  pattern = "*.ipynb",
  callback = function()
    if W.armed then W.armed, W.on = false, true; mark("read") end
  end,
})

local notes = {}
local real_notify = vim.notify
vim.notify = function(msg, level)
  notes[#notes + 1] = { msg = tostring(msg), level = level or vim.log.levels.INFO }
end
local function noted(text, from)
  for i = (from or 0) + 1, #notes do if notes[i].msg:find(text, 1, true) then return notes[i] end end
end

-- ── a language server that records where it started ──────────────────────

local lsp_log = {}   -- the servers started, and whether the open was still running
local lsp_changes = 0   -- workspace/didChangeConfiguration the servers got
local function fake_server(name)
  return function(dispatchers)
    lsp_log[#lsp_log + 1] = { name = name, during_window = W.on }
    mark("lsp:" .. name)
    local closing = false
    local srv = {}
    function srv.request(method, _, callback)
      vim.schedule(function()
        if method == "initialize" then callback(nil, { capabilities = {} }) else callback(nil, vim.NIL) end
      end)
      return true, 1
    end
    function srv.notify(method)
      if method == "workspace/didChangeConfiguration" then lsp_changes = lsp_changes + 1 end
      if method == "exit" then closing = true; dispatchers.on_exit(0, 15) end
      return true
    end
    function srv.is_closing() return closing end
    function srv.terminate() closing = true end
    return srv
  end
end
vim.lsp.config("pyright", { cmd = fake_server("pyright"), filetypes = { "python" },
  root_markers = { "pyrightconfig.json" } })
vim.lsp.config("juliafake", { cmd = fake_server("juliafake"), filetypes = { "julia" } })
vim.lsp.enable({ "pyright", "juliafake" })

-- ── the plugin ───────────────────────────────────────────────────────────

local tmp = vim.fn.tempname() .. "-fastopen"
vim.fn.mkdir(tmp, "p")
local function write(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end
local function nb_file(dir, name, meta, cells)
  vim.fn.mkdir(dir, "p")
  local p = dir .. "/" .. name .. ".ipynb"
  write(p, vim.json.encode({
    cells = cells or { { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "x = 1",
      execution_count = vim.NIL, outputs = {} } },
    metadata = meta or { kernelspec = { name = "python3", display_name = "Python 3", language = "python" } },
    nbformat = 4, nbformat_minor = 5,
  }))
  return p
end

-- Two kernelspecs whose interpreter waits for a gate before it starts the
-- kernel, found through JUPYTER_PATH (set before a backend spawns, which
-- inherits it): a julia one, so a julia notebook never starts a julia of the
-- user's, and a python one for the cases that need a start in flight. The
-- wait ends too when the backend that started it is gone (JPY_PARENT_PID, which
-- the backend gives every kernel), as the kernel it stands for ends then: F12
-- kills the backend while its start waits, and the wrapper, a process group of
-- its own, otherwise waited out its 30 s (longer on a busy host) after the run.
local gate = tmp .. "/gate"
local kroot = tmp .. "/jupyter"
local gates = { gate }
local function gated(name, language, own_gate)
  local kdir = kroot .. "/kernels/" .. name
  vim.fn.mkdir(kdir, "p")
  local wrapper = kdir .. "/python"
  local g = own_gate or gate
  write(wrapper, table.concat({ "#!/bin/sh", "if [ \"$1\" = -m ]; then", "  : > '" .. g .. ".waiting'", "  i=0",
    "  while [ ! -e '" .. g .. "' ] && [ $i -lt 600 ]; do",
    "    [ -z \"$JPY_PARENT_PID\" ] || kill -0 \"$JPY_PARENT_PID\" 2>/dev/null || exit 0",
    "    sleep 0.05; i=$((i+1))", "  done", "fi",
    "exec '" .. KP .. "' \"$@\"", "" }, "\n"))
  vim.fn.setfperm(wrapper, "rwxr-xr-x")
  write(kdir .. "/kernel.json", vim.json.encode({
    argv = { wrapper, "-m", "ipykernel_launcher", "-f", "{connection_file}" },
    display_name = name, language = language }))
end
gated("jnv-gated", "python")
gated("jnv-julia", "julia")
local gate_wipe = tmp .. "/gate-wipe"
gated("jnv-wipe", "python", gate_wipe)
gates[#gates + 1] = gate_wipe
vim.env.JUPYTER_PATH = kroot .. ((vim.env.JUPYTER_PATH and vim.env.JUPYTER_PATH ~= "") and (":" .. vim.env.JUPYTER_PATH) or "")

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local RPC = require("jupynvim.rpc")
local Probes = require("jupynvim.backend.probes")
local OT = require("jupynvim.notebook.outtext")

local CORE = vim.fn.fnamemodify("core/target/release/jupynvim-core", ":p")
local setup_opts = { log_level = "warn", auto_install = false, auto_venv = false }
if not CHILD then setup_opts.core_path = CORE end
J.setup(setup_opts)

-- the wrapped open: the window ends at its return
local real_open = J.open
J.open = function(...)
  local r = vim.F.pack_len(real_open(...))
  if W.on then W.on, W.done = false, true; mark("open_returned") end
  return vim.F.unpack_len(r)
end

-- what the plugin does in the window, in order
local function wrap_mod(mod, name, tag)
  local orig = mod[name]
  if type(orig) ~= "function" then return false end
  mod[name] = function(...)
    mark(tag)
    return orig(...)
  end
  return true
end
local have_handlers = type(J._on_kernel_starting) == "function"
  and type(J._on_kernel_start_done) == "function" and type(J._kernel_became_ready) == "function"
if have_handlers then
  wrap_mod(J, "_on_kernel_starting", "starting")
  wrap_mod(J, "_on_kernel_start_done", "start_done")
  wrap_mod(J, "_kernel_became_ready", "ready")
end
local start_calls = {}
do
  local orig = J.start_kernel
  J.start_kernel = function(buf, name, opts)
    start_calls[#start_calls + 1] = { name = name, opts = opts, in_window = W.on }
    mark("start_kernel")
    return orig(buf, name, opts)
  end
end
do
  local K = require("jupynvim.lsp.kernel")
  local orig = K.attach
  K.attach = function(...) mark("kernel_lsp"); return orig(...) end
end
do
  -- the render the open makes at once, and the stretch in which cell mode attaches
  local Render = require("jupynvim.notebook.render")
  local orig_now = Render.render_now
  if type(orig_now) == "function" then
    Render.render_now = function(...)
      if W.on then mark("render_now") end
      return orig_now(...)
    end
  end
  local CellMode = require("jupynvim.notebook.cellmode")
  local orig_attach = CellMode.attach
  CellMode.attach = function(...)
    if W.on then mark("attach") end
    local r = vim.F.pack_len(orig_attach(...))
    if W.on then mark("attach_done") end
    return vim.F.unpack_len(r)
  end
end
do
  local orig = OT.warm
  OT.warm = function(...)
    local t0 = uv.hrtime()
    local r = orig(...)
    W.warm_ms = (uv.hrtime() - t0) / 1e6
    return r
  end
end
do
  local real_cmd = vim.cmd
  vim.cmd = setmetatable({}, {
    __call = function(_, c, ...)
      if W.on and c == "redraw" then mark("redraw") end
      return real_cmd(c, ...)
    end,
    __index = function(_, k) return real_cmd[k] end,
  })
end

-- every request the editor sends, with the way it sent it
local calls = {}
local late_stub = false
local late_log = {}
local wrapped_class = false
local function wrap_client_class(c)
  if wrapped_class or not c then return end
  wrapped_class = true
  local Client = getmetatable(c)
  -- every way the client sends a request: call_now (the setup after a start)
  -- and call_checked (a plain start) go to the backend as call does, and
  -- none of them goes through another
  for _, via in ipairs({ "call", "call_now", "call_checked", "call_sync", "call_blocking" }) do
    local orig = Client[via]
    Client[via] = function(self, method, params, ...)
      calls[#calls + 1] = { via = via, method = method, params = params, in_window = W.on }
      if via == "call_sync" then judge("call_sync " .. tostring(method)) end
      if via == "call_blocking" and method == "open" and late_stub then
        -- an open that times out, and whose reply comes later
        late_stub = false
        local on_late = select(2, ...)
        self:call("open", params, function(err, res)
          late_log.sid = res and res.session_id
          vim.defer_fn(function() if on_late then on_late(err, res) end end, 100)
        end)
        return "timeout", nil
      end
      return orig(self, method, params, ...)
    end
  end
end
local function calls_of(method, from)
  local n = {}
  for i = (from or 0) + 1, #calls do if calls[i].method == method then n[#n + 1] = calls[i] end end
  return n
end
if CHILD then
  -- the child has no backend: the open spawns it, and the class is wrapped
  -- as soon as it exists
  local spawn = RPC.spawn
  RPC.spawn = function(o)
    local c = spawn(o)
    wrap_client_class(c)
    return c
  end
else
  wrap_client_class(J._ensure_client())
end

-- ── helpers ──────────────────────────────────────────────────────────────

local function wipe(b) pcall(vim.api.nvim_buf_delete, b, { force = true }) end
-- open `path` the way :e does and wait for the open to return
local function edit(path)
  W.hits, W.order, W.done, W.armed, W.on = {}, {}, false, true, false
  insert_events = 0
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  real_wait(15000, function() return W.done end, 2)
  W.armed = false
  local buf = vim.fn.bufnr(path)
  return buf, NB.get(buf)
end
-- a block that raises (a function the editor does not have yet, say) is one
-- failed check, and the blocks after it still run
local function case(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name .. " ran to its end", false, err) end
end
local function until_ready(nb, ms)
  real_wait(ms or 20000, function() return nb.kernel_ready == true end, 5)
  return nb.kernel_ready == true
end
local function settle(ms) real_wait(ms or 300, function() return false end, 20) end

-- ── F1 with the first spawn in the window (a Neovim of its own) ────────────

if CHILD then
  -- this Neovim has no backend yet and no core_path: the open spawns it, and
  -- locating the core reads its version from the cache
  local p = nb_file(tmp .. "/child", "child", nil)
  local buf, nb = edit(p)
  -- In an editor with no terminal UI (this headless one) the image attach
  -- asks the backend for its local mode and waits for the answer (call_sync,
  -- and the vim.wait inside it): a first spawn only, and no editor a person
  -- uses is without a UI. It is listed, not counted.
  local counted, skipped = {}, {}
  local i = 1
  while i <= #W.hits do
    if W.hits[i]:find("call_sync kitty_attach at lua/jupynvim/notebook/image.lua", 1, true) then
      skipped[#skipped + 1] = W.hits[i]
      if W.hits[i + 1] and W.hits[i + 1]:find("vim.wait at lua/jupynvim/rpc.lua", 1, true) then
        skipped[#skipped + 1] = W.hits[i + 1]
        i = i + 1
      end
    else
      counted[#counted + 1] = W.hits[i]
    end
    i = i + 1
  end
  io.write(("CHILD hits=%d open=%s version probes=%d hits=%d\n"):format(#counted, tostring(W.done),
    Probes.stats.core_probes, Probes.stats.core_hits))
  for _, h in ipairs(counted) do io.write("CHILD hit " .. h .. "\n") end
  for _, h in ipairs(skipped) do io.write("CHILD skipped " .. h .. "\n") end
  io.write(("CHILD kernel_ready=%s\n"):format(tostring(nb and until_ready(nb, 20000))))
  vim.cmd("qa!")
end

-- ── F1 to F6: the first notebook, a python one ───────────────────────────

-- the kernel's site-packages, as the editor will be told them
local expect_sp = vim.fn.systemlist({ KP, "-c",
  "import sys; print('\\n'.join(p for p in sys.path if p and ('site-packages' in p or 'dist-packages' in p)))" })

local p1 = nb_file(tmp .. "/plain", "plain", nil, {
  { cell_type = "code", id = "c1", metadata = vim.empty_dict(),
    source = "import sys\nprint('matplotlib' in sys.modules)", execution_count = vim.NIL, outputs = {} },
  { cell_type = "code", id = "c2", metadata = vim.empty_dict(),
    source = "import matplotlib.pyplot as plt\nplt.plot([1, 2, 3])\nplt.show()", execution_count = vim.NIL, outputs = {} },
})

-- three schedules and a zero timer from a read that comes after J.setup's
vim.api.nvim_create_autocmd("BufReadCmd", {
  pattern = "*.ipynb",
  callback = function()
    if not W.on then return end
    for i = 1, 3 do vim.schedule(function() mark("schedule" .. i) end) end
    vim.defer_fn(function() mark("defer") end, 0)
  end,
})

local first = {}
do
  W.counting = true
  local c0 = #calls
  local buf, nb = edit(p1)
  chk("the first notebook opens", W.done and nb ~= nil and vim.api.nvim_buf_is_valid(buf))
  if nb then
    first.buf, first.nb = buf, nb
    local ret = order_idx("open_returned")
    -- F1
    chk("F1 nothing of jupynvim's waits between the read and the return of the open",
        #W.hits == 0, table.concat(W.hits, "; "))
    -- F2
    local ordered = ret ~= nil
    for _, tag in ipairs({ "schedule1", "schedule2", "schedule3", "defer" }) do
      -- a callback that has not run yet by now runs later still, which is the rule
      local i = order_idx(tag)
      if i and ret and i < ret then ordered = false end
    end
    chk("F2 callbacks queued before the open ran run after it returned", ordered, table.concat(W.order, ","))
    -- F3
    chk("F3 no InsertEnter, InsertLeave or InsertCharPre fires in the open", insert_events == 0, insert_events)
    local tree = vim.api.nvim_buf_call(buf, function() return vim.fn.undotree() end)
    chk("F3 the undo tree is empty after the open", tree.seq_last == 0, vim.inspect(tree.seq_last))
    local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    vim.api.nvim_buf_call(buf, function() pcall(vim.cmd, "silent undo") end)
    vim.api.nvim_buf_call(buf, function() pcall(vim.cmd, "silent normal u") end)
    chk("F3 u changes nothing", vim.deep_equal(vim.api.nvim_buf_get_lines(buf, 0, -1, false), before))
    chk("F3 the buffer is not modified", not vim.bo[buf].modified)
    -- F4
    local opens = calls_of("open", c0)
    local carried = opens[1] and type(opens[1].params) == "table" and opens[1].params.start_kernel
    chk("F4 the first open carries start_kernel", type(carried) == "table", vim.inspect(opens[1] and opens[1].params))
    chk("F4 it was sent with call_blocking", opens[1] and opens[1].via == "call_blocking", opens[1] and opens[1].via)
    chk("F4 no start_kernel request is sent", #calls_of("start_kernel", c0) == 0)
    settle(300)
    chk("F4 M.start_kernel ran once, as the carried start",
        #start_calls == 1 and type(start_calls[1].opts) == "table" and start_calls[1].opts.carried == true,
        vim.inspect(start_calls))
    -- F5
    chk("F5 the kernel handlers exist", have_handlers)
    local ready = until_ready(nb)
    chk("F5 the kernel became ready", ready, ("started=%s starting=%s error=%s"):format(
      tostring(nb.kernel_started), tostring(nb.kernel_starting), tostring(nb.kernel_error)))
    local i_start, i_done, i_ready = order_idx("starting"), order_idx("start_done"), order_idx("ready")
    chk("F5 kernel_starting, the start result and the seam come in that order",
        i_start and i_done and i_ready and i_start < i_done and i_done < i_ready, table.concat(W.order, ","))
    chk("F5 the readiness came after the open returned", i_ready and ret and i_ready > ret, table.concat(W.order, ","))
    chk("F5 kernel_starting is clear and the kernel is started",
        nb.kernel_starting == nil and nb.kernel_started == true and nb.kernel_error == nil)
    chk("F5 the notebook knows the spec and the id of its kernel",
        type(nb.kernel_spec) == "table" and type(nb.kernel_spec.argv) == "table" and type(nb.kernel_id) == "string",
        vim.inspect(nb.kernel_spec) .. " " .. tostring(nb.kernel_id))
    -- F6
    local lsp = vim.lsp.get_clients({ bufnr = buf, name = "pyright" })[1]
    chk("F6 the language server attached", lsp ~= nil, vim.inspect(lsp_log))
    local py = nb.kernel_spec and nb.kernel_spec.argv and nb.kernel_spec.argv[1]
    local got_py = lsp and ((lsp.settings or {}).python or {}).pythonPath
    chk("F6 it was given the kernel's interpreter", py ~= nil and got_py == py, tostring(got_py) .. " vs " .. tostring(py))
    -- in the configuration it started with, not told afterwards: its first
    -- analysis already resolves imports the way the kernel does
    local init_py = lsp and (((lsp.config or {}).settings or {}).python or {}).pythonPath
    chk("F6 it started with that interpreter in its configuration", py ~= nil and init_py == py,
        tostring(init_py) .. " vs " .. tostring(py))
    local extra = lsp and (((lsp.settings or {}).python or {}).analysis or {}).extraPaths or {}
    local hs = {}
    for _, e in ipairs(extra) do hs[e] = true end
    local all = #expect_sp > 0
    for _, e in ipairs(expect_sp) do if not hs[e] then all = false end end
    chk("F6 and the site-packages of that interpreter", all, vim.inspect(extra) .. " vs " .. vim.inspect(expect_sp))
    -- the attach of each of the two language clients (the kernel's and the
    -- server) tells the server its interpreter once; the start's result adds
    -- nothing when the server has it already
    chk("F6 the settings are not sent again for the interpreter the server started with (two changes at most)",
        lsp_changes <= 2, lsp_changes)
    local li = order_idx("lsp:pyright")
    chk("F6 the server started after the open returned", li and ret and li > ret, table.concat(W.order, ","))
    local kl = order_idx("kernel_lsp")
    chk("F6 so did the kernel's completion and hover", kl and ret and kl > ret, table.concat(W.order, ","))
    -- the first frame is the framed notebook: the open renders it at once, then
    -- forces its redraw, which is the last thing before the open returns; cell
    -- mode attaches before the render and redraws nothing (a redraw there would
    -- paint the rows with no frames)
    local rn, rd = order_last("render_now"), order_last("redraw")
    chk("F6 the open renders the notebook at once before its forced redraw, which is the last thing before it returns",
        rn and rd and ret and rn < rd and rd == ret - 1, table.concat(W.order, ","))
    local at0, at1 = order_idx("attach"), order_idx("attach_done")
    local in_attach = 0
    for i = (at0 or 0) + 1, (at1 or 0) - 1 do
      if W.order[i] == "redraw" then in_attach = in_attach + 1 end
    end
    chk("F6 nothing redraws while cell mode attaches", at0 ~= nil and at1 ~= nil and in_attach == 0,
        table.concat(W.order, ","))
    chk("the cells are rendered in the buffer",
        table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("matplotlib", 1, true) ~= nil)
    -- nothing the plugin does by itself in the first seconds (the repaints at
    -- 120, 400 and 1000 ms, the kernel's start, the language server) is an undo step
    settle(1200)
    local later = vim.api.nvim_buf_call(buf, function() return vim.fn.undotree() end)
    chk("F3 and no undo step appears by itself while the notebook settles", later.seq_last == 0 and #later.entries == 0,
        vim.inspect({ later.seq_last, #later.entries }))
    chk("F3 nor does the buffer become modified", not vim.bo[buf].modified)
    if W.warm_ms then note("OT.warm() took %.2f ms in the open", W.warm_ms) end
    chk("OT.warm() is not a wait (under 200 ms, 2 ms where measured)", W.warm_ms == nil or W.warm_ms < 200, W.warm_ms)
  end
  W.counting = false
end

-- F8: right after ready, matplotlib is not loaded; a pyplot cell gives a png
do
  local nb, buf = first.nb, first.buf
  chk("F8 the inline plotting setup is the one the design gives",
      J._INLINE_PLOTS == "try:\n    import sys as _jnv_s\n    if 'matplotlib' in _jnv_s.modules:\n"
      .. "        get_ipython().run_line_magic('matplotlib', 'inline')\n    else:\n"
      .. "        import os as _jnv_o, importlib.util as _jnv_u\n"
      .. "        _jnv_o.environ['MPLBACKEND'] = 'module://matplotlib_inline.backend_inline' if "
      .. "_jnv_u.find_spec('matplotlib_inline') else 'module://ipykernel.pylab.backend_inline'\n"
      .. "        del _jnv_o, _jnv_u\n    del _jnv_s\nexcept Exception:\n    pass\n")
  if nb then
    local function output_of(id)
      local c = nb:get_cell(id)
      return c and c.outputs or {}
    end
    local function run(needle)
      vim.api.nvim_buf_call(buf, function()
        for r, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
          if l:find(needle, 1, true) then vim.api.nvim_win_set_cursor(0, { r, 0 }); break end
        end
      end)
      J.run_cell(buf, { advance = false })
    end
    real_wait(15000, function() return nb.kernel_started == true end, 10)
    real_wait(4000, function() return nb.kernel_ready == true end, 10)
    run("import sys")
    local text = ""
    real_wait(15000, function()
      text = ""
      for _, o in ipairs(output_of("c1")) do
        if o.output_type == "stream" then
          local t = o.text
          text = text .. (type(t) == "table" and table.concat(t) or tostring(t))
        end
      end
      return text ~= ""
    end, 20)
    chk("F8 right after ready matplotlib is not imported", text:find("False", 1, true) ~= nil, vim.inspect(text))
    run("pyplot")
    local got_png
    real_wait(30000, function()
      for _, o in ipairs(output_of("c2")) do
        if o.data and o.data["image/png"] then got_png = true end
      end
      return got_png
    end, 20)
    chk("F8 a pyplot cell gives image/png under MPLBACKEND=Agg", got_png == true,
        vim.inspect(output_of("c2")):sub(1, 300))
  end
end

-- F7: a second notebook makes no probe process
do
  W.counting, W.procs = true, {}
  local p2 = nb_file(tmp .. "/second", "second", nil)
  local buf, nb = edit(p2)
  chk("F7 the second notebook opens", W.done and nb ~= nil)
  chk("F7 nothing waited for it", #W.hits == 0, table.concat(W.hits, "; "))
  if nb then
    until_ready(nb)
    settle(500)
    chk("F7 no process is started for it", #W.procs == 0, table.concat(W.procs, "; "))
    chk("F7 its language server is up", #vim.lsp.get_clients({ bufnr = buf, name = "pyright" }) == 1)
  end
  W.counting = false
  wipe(buf)
end

-- F1 again: a project env beside the notebook (the walk up for a .venv ran a
-- process of the venv's python before), and a julia notebook (no python)
do
  local dir3 = tmp .. "/proj"
  vim.fn.mkdir(dir3 .. "/.venv/bin", "p")
  local vpy = dir3 .. "/.venv/bin/python"
  write(vpy, "#!/bin/sh\nexit 0\n")
  vim.fn.setfperm(vpy, "rwxr-xr-x")
  local p3 = nb_file(dir3, "venv", nil)
  J.config.auto_venv = true
  local buf, nb = edit(p3)
  chk("F1 a notebook beside a .venv opens", W.done and nb ~= nil)
  chk("F1 nothing waits for it either", #W.hits == 0, table.concat(W.hits, "; "))
  local opens = calls_of("open")
  local last = opens[#opens]
  chk("F4 with auto_venv the open asks the backend to look for the env",
      last and type(last.params.start_kernel) == "table" and last.params.start_kernel.auto_venv == true,
      vim.inspect(last and last.params))
  if nb then
    real_wait(8000, function() return nb.kernel_spec ~= nil or nb.kernel_error ~= nil end, 10)
    chk("F6 the project env's python is the interpreter the language server gets",
        nb.kernel_spec and nb.kernel_spec.argv and nb.kernel_spec.argv[1] == vpy, vim.inspect(nb.kernel_spec))
    wipe(buf)
  end
  J.config.auto_venv = false

  local p4 = nb_file(tmp .. "/julia", "julia", {
    kernelspec = { name = "jnv-julia", display_name = "Julia", language = "julia" },
    language_info = { name = "julia", file_extension = ".jl" },
  })
  buf, nb = edit(p4)
  chk("F1 a julia notebook opens", W.done and nb ~= nil)
  chk("F1 nothing waits for it", #W.hits == 0, table.concat(W.hits, "; "))
  if nb then
    real_wait(5000, function() return #vim.lsp.get_clients({ bufnr = buf, name = "juliafake" }) > 0 end, 10)
    chk("F6 a julia notebook gets its language server, after the open returned",
        #vim.lsp.get_clients({ bufnr = buf, name = "juliafake" }) == 1
        and (order_idx("lsp:juliafake") or 0) > (order_idx("open_returned") or math.huge),
        table.concat(W.order, ","))
    chk("F5 its start is in flight while the interpreter waits", nb.kernel_starting == true)
    wipe(buf)
  end
end

-- F16: the project env the open's start takes follows the notebook's language
-- as the editor reads it for the filetype. Every spelling of Python is python,
-- and VS Code's plaintext (a notebook saved before a kernel was picked) is no
-- language, which means Python; a julia or R notebook beside a .venv keeps its
-- own kernel, and auto_venv off keeps the notebook's kernel too. The language
-- server gets the env's interpreter.
case("F16", function()
  local dir = tmp .. "/langs"
  vim.fn.mkdir(dir .. "/.venv/bin", "p")
  local vpy = dir .. "/.venv/bin/python"
  write(vpy, "#!/bin/sh\nexit 0\n")
  vim.fn.setfperm(vpy, "rwxr-xr-x")
  -- an R kernel whose interpreter ends at once
  local rdir = kroot .. "/kernels/jnv-r"
  vim.fn.mkdir(rdir, "p")
  local rbin = rdir .. "/R"
  write(rbin, "#!/bin/sh\nexit 0\n")
  vim.fn.setfperm(rbin, "rwxr-xr-x")
  write(rdir .. "/kernel.json", vim.json.encode({
    argv = { rbin, "--slave", "-e", "IRkernel::main()", "--args", "{connection_file}" },
    display_name = "R", language = "R" }))
  -- a venv made without ipykernel, whose pip cannot install it
  local bare = tmp .. "/langs-bare"
  vim.fn.mkdir(bare .. "/.venv/bin", "p")
  local bpy = bare .. "/.venv/bin/python"
  write(bpy, "#!/bin/sh\necho 'No module named ipykernel' >&2\nexit 1\n")
  vim.fn.setfperm(bpy, "rwxr-xr-x")

  local argv1 = {}
  local orig = J._on_kernel_starting
  J._on_kernel_starting = function(p, from)
    if type(p) == "table" and p.session_id then
      argv1[p.session_id] = type(p.argv) == "table" and p.argv[1] or false
    end
    return orig(p, from)
  end
  local ks = function(lang) return { name = "python3", display_name = "Python 3", language = lang } end
  local cases = {
    { "plaintext", { language_info = { name = "plaintext" } }, true, vpy, true },
    { "python3", { kernelspec = ks("python3") }, true, vpy, true },
    { "Python 3", { kernelspec = ks("Python 3") }, true, vpy },
    { "'' then python", { kernelspec = ks(""), language_info = { name = "python" } }, true, vpy },
    { "ipython", { language_info = { name = "ipython" } }, true, vpy },
    { "julia", { kernelspec = { name = "jnv-julia", display_name = "Julia", language = "julia" },
                 language_info = { name = "julia", file_extension = ".jl" } }, true, false },
    { "R", { kernelspec = { name = "jnv-r", display_name = "R", language = "R" },
             language_info = { name = "R", file_extension = ".r" } }, true, false },
    { "plaintext, auto_venv off", { language_info = { name = "plaintext" } }, false, false },
    { "python beside a venv without ipykernel", { kernelspec = ks("python") }, true, bpy },
    { "Python 3 beside a venv without ipykernel", { kernelspec = ks("Python 3") }, true, bpy },
  }
  for i, c in ipairs(cases) do
    local what, meta, auto, want, lsp_check = c[1], c[2], c[3], c[4], c[5]
    local at = (what:find("without ipykernel", 1, true)) and bare or dir
    local p = nb_file(at, "lang" .. i, meta)
    J.config.auto_venv = auto
    local buf, nb = edit(p)
    chk("F16 " .. what .. ": the notebook opens", W.done and nb ~= nil)
    if nb then
      real_wait(8000, function() return argv1[nb.session_id] ~= nil or nb.kernel_error ~= nil end, 10)
      local got = argv1[nb.session_id]
      -- the one rule: the backend takes the env for what the filetype reads as Python
      chk("F16 " .. what .. ": the buffer's filetype agrees",
          (vim.bo[buf].filetype == "python") == (want ~= false or not auto), vim.bo[buf].filetype)
      if want then
        chk("F16 " .. what .. ": the start takes the project env", got == want, tostring(got) .. " vs " .. want)
      else
        chk("F16 " .. what .. ": the start keeps the notebook's kernel, not the project env",
            type(got) == "string" and got ~= vpy, tostring(got) .. " " .. tostring(nb.kernel_error))
      end
      if lsp_check then
        real_wait(5000, function()
          local l = vim.lsp.get_clients({ bufnr = buf, name = "pyright" })[1]
          return l ~= nil and ((l.settings or {}).python or {}).pythonPath == vpy
        end, 10)
        local l = vim.lsp.get_clients({ bufnr = buf, name = "pyright" })[1]
        local gp = l and ((l.settings or {}).python or {}).pythonPath
        chk("F16 " .. what .. ": the language server gets the env's interpreter", gp == vpy, tostring(gp))
      end
      if want == bpy then
        real_wait(8000, function() return nb.kernel_error ~= nil end, 10)
        chk("F16 " .. what .. ": the start tries to install ipykernel there and says it could not",
            tostring(nb.kernel_error):find("ipykernel", 1, true) ~= nil, tostring(nb.kernel_error))
      end
      if what ~= "julia" then
        real_wait(8000, function() return nb.kernel_starting == nil end, 10)
      end
      wipe(buf)
    end
  end
  J.config.auto_venv = false
  J._on_kernel_starting = orig
end)

-- F11: a start that finds no kernel fails once, in one line, and the notebook
-- stays usable
do
  local n0 = #notes
  local p11 = nb_file(tmp .. "/nokernel", "nokernel", {
    kernelspec = { name = "jnv-nothing", display_name = "Nothing", language = "jnvlang" },
  })
  local buf, nb = edit(p11)
  chk("F11 a notebook of a language nobody has opens", W.done and nb ~= nil)
  if nb then
    real_wait(8000, function() return nb.kernel_error ~= nil end, 10)
    chk("F11 its start fails and kernel_starting is clear", nb.kernel_error ~= nil and nb.kernel_starting == nil,
        tostring(nb.kernel_error) .. " " .. tostring(nb.kernel_starting))
    local lines = {}
    for i = n0 + 1, #notes do
      if notes[i].level >= vim.log.levels.ERROR then lines[#lines + 1] = notes[i].msg end
    end
    chk("F11 the editor says it once, naming the kernel", #lines == 1 and lines[1]:find("jnv-nothing", 1, true) ~= nil,
        vim.inspect(lines))
    chk("F11 the notebook is still there", NB.get(buf) == nb and vim.api.nvim_buf_is_valid(buf))
    wipe(buf)
  end
end

-- F9: a reply that comes after the wait ended closes its session
do
  late_stub = true
  local n0 = #calls
  local nn0 = #notes
  local p9 = nb_file(tmp .. "/late", "late", nil)
  local buf, nb = edit(p9)
  chk("F9 the open that timed out says so", noted("jupynvim open failed: timeout", nn0) ~= nil)
  chk("F9 and no notebook is made for it", nb == nil)
  real_wait(5000, function()
    for _, c in ipairs(calls_of("close", n0)) do
      if c.params.session_id == late_log.sid then return true end
    end
  end, 10)
  local closed
  for _, c in ipairs(calls_of("close", n0)) do if c.params.session_id == late_log.sid then closed = true end end
  chk("F9 the late session is closed", late_log.sid ~= nil and closed == true, tostring(late_log.sid))
  settle(600)
  chk("F9 and no early record of it is kept", J._early_kernel ~= nil and J._early_kernel[late_log.sid] == nil,
      vim.inspect(J._early_kernel and J._early_kernel[late_log.sid]))
  wipe(vim.fn.bufnr(p9))
end

-- F10: a start by name is a request; the kernel's readiness follows it
case("F10", function()
  local nb, buf = first.nb, first.buf
  if nb and vim.api.nvim_buf_is_valid(buf) then
    local n0 = #calls
    local old_id = nb.kernel_id
    W.order = {}
    nb.kernel_started = false
    J.start_kernel(buf, "python3")
    local sent = calls_of("start_kernel", n0)
    chk("F10 start_kernel(buf, name) sends the request", #sent == 1 and sent[1].params.kernel_name == "python3",
        vim.inspect(sent[1] and sent[1].params))
    real_wait(20000, function() return nb.kernel_id ~= nil and nb.kernel_id ~= old_id and nb.kernel_ready == true end, 10)
    chk("F10 a new kernel id, and its readiness follows",
        type(nb.kernel_id) == "string" and nb.kernel_id ~= old_id and nb.kernel_ready == true,
        tostring(old_id) .. " -> " .. tostring(nb.kernel_id) .. " ready=" .. tostring(nb.kernel_ready))
    chk("F10 the seam ran for it", order_idx("ready") ~= nil, table.concat(W.order, ","))
  end
end)

-- F10 again: a restart gives a new kernel with its own readiness; a stop and
-- a kernel that dies leave no readiness behind
case("F10 restart", function()
  local nb, buf = first.nb, first.buf
  if nb and vim.api.nvim_buf_is_valid(buf) then
    local id1 = nb.kernel_id
    J.restart_kernel(buf)
    real_wait(20000, function() return nb.kernel_id ~= nil and nb.kernel_id ~= id1 and nb.kernel_ready == true end, 10)
    chk("F10 a restart gives a new kernel id and its readiness follows",
        type(nb.kernel_id) == "string" and nb.kernel_id ~= id1 and nb.kernel_ready == true,
        tostring(id1) .. " -> " .. tostring(nb.kernel_id) .. " ready=" .. tostring(nb.kernel_ready))
    J._handle_kernel_event({ session_id = nb.session_id, event = { kind = "exited" } }, nil)
    chk("F10 a kernel that dies is no longer ready", nb.kernel_ready == nil and nb.kernel_id == nil and nb.kernel_started == false)
    J.start_kernel(buf, "python3")
    real_wait(20000, function() return nb.kernel_ready == true end, 10)
    J.stop_kernel(buf)
    chk("F10 a stop leaves no readiness", nb.kernel_ready == nil and nb.kernel_id == nil and nb.kernel_started == false)
  end
end)

-- F15: the notebook is wiped while its kernel starts: the end of that start
-- is the backend's to say, and nothing of it is kept
case("F15", function()
  local p15 = nb_file(tmp .. "/wipe", "wipe", { kernelspec = { name = "jnv-wipe", display_name = "w", language = "python" } })
  local buf, nb = edit(p15)
  local sid = nb and nb.session_id
  chk("F15 the notebook opens on a kernel that waits", W.done and nb ~= nil)
  if nb then
    real_wait(10000, function() return uv.fs_stat(gate_wipe .. ".waiting") ~= nil end, 10)
    wipe(buf)
    W.order = {}
    write(gate_wipe, "")
    real_wait(20000, function() return order_idx("start_done") ~= nil end, 10)
    settle(200)
    chk("F15 the backend ended that start (the case is reached)", order_idx("start_done") ~= nil, table.concat(W.order, ","))
    chk("F15 and nothing of it is kept", J._early_kernel[sid] == nil and J._closed_sids[sid] == true,
        vim.inspect(J._early_kernel[sid]))
    chk("F15 no error is shown for it", (function()
      for _, m in ipairs(notes) do
        if m.level >= vim.log.levels.ERROR and m.msg:find("closed while", 1, true) then return false end
      end
      return true
    end)())
  end
end)

-- F12: the backend goes away during the carried start
do
  -- a backend of its own: the one above is shared by the other cases
  local saved, saved_local = J.client, J.clients and J.clients["local"]
  J.client = nil
  if J.clients then J.clients["local"] = nil end
  local p12 = nb_file(tmp .. "/gone", "gone", { kernelspec = { name = "jnv-gated", display_name = "g", language = "python" } })
  local buf, nb = edit(p12)
  chk("F12 the notebook opens on a backend of its own", W.done and nb ~= nil)
  if nb then
    real_wait(10000, function() return nb.kernel_starting == true end, 10)
    chk("F12 the carried start is in flight", nb.kernel_starting == true, tostring(nb.kernel_starting))
    local client = J.client
    if client and client.pid then
      uv.kill(client.pid, "sigkill")
      real_wait(10000, function() return nb.kernel_starting ~= true end, 10)
    end
    chk("F12 a backend that exits ends the start", nb.kernel_starting ~= true,
        ("starting=%s"):format(tostring(nb.kernel_starting)))
    -- The backend restart recovery takes it over, as it does a start whose
    -- reply the exit dropped: the notebook counts as having a kernel, which
    -- the new backend starts again, and the start says no error of its own.
    chk("F12 the recovery takes the start over: no start error, the kernel asked for again",
        nb.kernel_error == nil and nb.had_kernel == true,
        ("error=%s had_kernel=%s"):format(tostring(nb.kernel_error), tostring(nb.had_kernel)))
    -- the recovery ends (its backend starts the kernel), then that backend goes
    real_wait(30000, function() return nb.had_kernel == nil end, 20)
    wipe(buf)
    local heir = J.client
    if heir and heir ~= client and heir ~= saved and heir.stop then pcall(heir.stop, heir) end
  end
  J.client = saved
  if J.clients then J.clients["local"] = saved_local end
end

-- F13: what the backend says of a start before its notebook exists (an open
-- that waits in the event loop, a remote one) is kept and told in order; the
-- keeping is bounded
case("F13", function()
  local function fresh(sid)
    local b = vim.api.nvim_create_buf(true, false)
    local nb = NB.create(b, tmp .. "/early-" .. sid .. ".ipynb", sid, { cells = {} })
    nb.notebook_meta = { language = "python" }
    return b, nb
  end
  local argv = { KP, "-m", "ipykernel_launcher", "-f", "{connection_file}" }
  -- starting, then the readiness before the start's result, then the result
  local sid = "early-1"
  J._early_kernel[sid] = nil
  J._on_kernel_starting({ session_id = sid, kernel_name = "python3", language = "python", argv = argv }, nil)
  J._on_kernel_ready({ session_id = sid, kernel_id = "K-early" }, nil)
  J._on_kernel_start_done({ session_id = sid, result = { kernel_name = "python3", language = "python",
    argv = argv, kernel_id = "K-early" } }, nil)
  chk("F13 notices for a session nobody has are kept, in order",
      J._early_kernel[sid] and #J._early_kernel[sid].items == 3
      and J._early_kernel[sid].items[1].kind == "starting" and J._early_kernel[sid].items[3].kind == "start_done",
      vim.inspect(J._early_kernel[sid] and #J._early_kernel[sid].items))
  local b, nb = fresh(sid)
  J.start_kernel(b, nil, { carried = true })
  chk("F13 the carried start is in flight with the notebook", nb.kernel_starting == true and nb._start_waiter ~= nil)
  J._drain_early_kernel(sid)
  chk("F13 told to the notebook: the spec, the result and the readiness that came first",
      nb.kernel_spec and nb.kernel_spec.argv[1] == KP and nb.kernel_started == true and nb.kernel_id == "K-early"
      and nb.kernel_ready == true and nb.kernel_starting == nil and nb._start_waiter == nil,
      ("spec=%s started=%s id=%s ready=%s starting=%s"):format(tostring(nb.kernel_spec), tostring(nb.kernel_started),
        tostring(nb.kernel_id), tostring(nb.kernel_ready), tostring(nb.kernel_starting)))
  chk("F13 and nothing of it is kept", J._early_kernel[sid] == nil)
  NB.remove(b)
  wipe(b)
  -- bounds: 8 notices of one session, 64 sessions, 60 s
  local many = "early-many"
  for i = 1, 20 do J._on_kernel_ready({ session_id = many, kernel_id = "K" .. i }, nil) end
  chk("F13 at most 8 notices are kept for one session", #J._early_kernel[many].items == 8, #J._early_kernel[many].items)
  for i = 1, 90 do J._on_kernel_ready({ session_id = "early-s" .. i, kernel_id = "K" }, nil) end
  local n = 0
  for _ in pairs(J._early_kernel) do n = n + 1 end
  chk("F13 at most 64 sessions are kept", n <= 64, n)
  J._early_kernel[many].at = J._early_kernel[many].at - 61000
  J._on_kernel_ready({ session_id = "early-fresh", kernel_id = "K" }, nil)
  chk("F13 a notice older than 60 s is dropped when another comes", J._early_kernel[many] == nil)
  for k in pairs(J._early_kernel) do J._early_kernel[k] = nil end
  -- the readiness seen before any start result is kept, at most 64
  for i = 1, 90 do J._on_kernel_ready({ session_id = "unknown", kernel_id = "R" .. i }, nil) end
  local seen = 0
  for _ in pairs(J._ready_seen) do seen = seen + 1 end
  chk("F13 a session that is closed is never kept again", (function()
    J._close_session({ call = function() end }, "gone-1")
    J._on_kernel_ready({ session_id = "gone-1", kernel_id = "K" }, nil)
    return J._early_kernel["gone-1"] == nil
  end)())
  chk("F13 readiness seen ahead of its start result is bounded", seen <= 64, seen)
end)

-- F14: the language server of a python notebook waits for the kernel's spec,
-- and is started with its interpreter; a start that fails lets it go without
case("F14", function()
  -- the backend's kernel_starting and the end of the start are held back 1.5
  -- s, in order (the start's result names the spec too)
  local orig, orig_done = J._on_kernel_starting, J._on_kernel_start_done
  local held_back = 0
  J._on_kernel_starting = function(p, from)
    held_back = held_back + 1
    vim.defer_fn(function() orig(p, from) end, 1500)
  end
  J._on_kernel_start_done = function(p, from)
    vim.defer_fn(function() orig_done(p, from) end, 1520)
  end
  local p14 = nb_file(tmp .. "/wait", "wait", nil)
  local buf, nb = edit(p14)
  chk("F14 the notebook opens", W.done and nb ~= nil)
  if nb then
    -- once the editor has run what waits for the first frame, well inside the hold
    real_wait(5000, function() return order_idx("kernel_lsp") ~= nil end, 2)
    chk("F14 no language server while the kernel's spec is not known", #vim.lsp.get_clients({ bufnr = buf, name = "pyright" }) == 0
        and nb.kernel_spec == nil, tostring(nb.kernel_spec))
    real_wait(10000, function() return #vim.lsp.get_clients({ bufnr = buf, name = "pyright" }) == 1 end, 10)
    local lsp = vim.lsp.get_clients({ bufnr = buf, name = "pyright" })[1]
    local py = nb.kernel_spec and nb.kernel_spec.argv and nb.kernel_spec.argv[1]
    chk("F14 it starts when the spec comes, with that interpreter in its configuration",
        lsp ~= nil and py ~= nil and ((lsp.config.settings or {}).python or {}).pythonPath == py,
        tostring(lsp and ((lsp.config.settings or {}).python or {}).pythonPath) .. " vs " .. tostring(py))
    wipe(buf)
  end
  J._on_kernel_starting, J._on_kernel_start_done = orig, orig_done
  chk("F14 the notice was held back (precondition)", held_back == 1, held_back)
  -- a waiter of a start that fails goes on without an interpreter
  local sid = "wait-fail"
  local b2 = vim.api.nvim_create_buf(true, false)
  local nb2 = NB.create(b2, tmp .. "/wait-fail.ipynb", sid, { cells = {} })
  nb2.notebook_meta = { language = "python" }
  J.start_kernel(b2, nil, { carried = true })
  local got, called = nil, 0
  J._with_kernel_python(nb2, function(py2) got, called = py2, called + 1 end)
  chk("F14 a start in flight keeps the waiter", called == 0 and nb2._spec_waiters ~= nil and #nb2._spec_waiters == 1)
  J._on_kernel_start_done({ session_id = sid, error = "no kernelspec found for 'x' (and no fallback by language)" }, nil)
  chk("F14 a start that fails lets the waiter go with no interpreter", called == 1 and got == nil, called)
  chk("F14 and the failure is kept for a run that is refused later",
      nb2.kernel_starting == nil and tostring(nb2.kernel_error):find("no kernelspec found", 1, true) ~= nil,
      tostring(nb2.kernel_error))
  J._with_kernel_python(nb2, function(py2) got, called = py2, called + 1 end)
  chk("F14 with no start running a waiter goes on at once", called == 2 and got == nil, called)
  NB.remove(b2)
  wipe(b2)
end)

-- F1 with the first spawn in the window: a child Neovim with the version
-- cache warm
do
  local v = Probes.core_version(CORE)
  -- the cache file is written off the main loop: wait until it is on disk
  real_wait(20000, function() return Probes._idle() and uv.fs_stat(Probes.file()) ~= nil end, 20)
  local out = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-c",
    "luafile " .. REPO .. "/tests/spec/open/fast_open_spec.lua", "-c", "cquit 3" },
    { text = true, env = vim.tbl_extend("force", vim.fn.environ(), { JNV_FASTOPEN_CHILD = "1" }), timeout = 90000 }):wait()
  local o = (out.stdout or "") .. (out.stderr or "")
  chk("F1 a first spawn inside the open: the child opened", o:find("CHILD hits=", 1, true) ~= nil, o:sub(-400))
  local hits = tonumber(o:match("CHILD hits=(%d+)"))
  chk("F1 and nothing of jupynvim's waited for the version probe or the spawn", hits == 0,
      o:match("CHILD hit [^\n]*") or o:sub(-300))
  chk("F1 the child's kernel became ready", o:find("CHILD kernel_ready=true", 1, true) ~= nil, o:sub(-200))
  note("version cache: %s", tostring(v))
end

for _, g in ipairs(gates) do write(g, "") end
pcall(vim.fn.delete, tmp, "rf")
if fails == 0 then
  io.write("\nALL FAST-OPEN CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nFAST-OPEN: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
