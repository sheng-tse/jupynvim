-- A kernel start that ends because its notebook was closed or reloaded, or
-- because a newer start replaced it, is not an error for the user. The
-- backend ends such a start with "the notebook was closed while its kernel
-- started" or "a newer kernel start replaced this one"; the editor decides
-- from its own numbering of the notebook's starts that the outcome is no
-- longer the notebook's, says nothing about it and leaves kernel_starting and
-- kernel_error to the newest start. Before, every such answer was shown as
-- "start_kernel: ..." at error level, which also made a :w of another
-- notebook that was waiting at that moment fail.
--
-- Each case uses a kernelspec of its own whose interpreter waits for the
-- case to open its gate, so the start is in flight for exactly as long as the
-- case needs, on any host load. Run from the repo root through
-- tests/lib/suite/test_env.sh (it sets JNV_KERNEL_PYTHON and the python3
-- kernelspec).
vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end

local py = vim.env.JNV_KERNEL_PYTHON
if not py or py == "" or vim.fn.executable(py) ~= 1 then
  io.write("FAIL JNV_KERNEL_PYTHON names an interpreter (run through tests/lib/suite/test_env.sh)\n")
  vim.cmd("cquit 1")
end

-- Every notice is kept; warnings and errors are also shown as usual, since
-- an error notice raised inside a command (a :w waiting for its reply) is
-- what made that command fail.
local notes = {}
local orig_notify = vim.notify
vim.notify = function(msg, level, o)
  level = level or vim.log.levels.INFO
  notes[#notes + 1] = { msg = tostring(msg), level = level }
  if level >= vim.log.levels.WARN then return orig_notify(msg, level, o) end
end
local function errors_since(n0)
  local e = {}
  for i = n0 + 1, #notes do
    if notes[i].level >= vim.log.levels.ERROR then e[#e + 1] = notes[i].msg end
  end
  return e
end
local function said_since(n0, text)
  for i = n0 + 1, #notes do
    if notes[i].msg:find(text, 1, true) then return true end
  end
  return false
end

local function write(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

-- Gated kernelspecs, found through JUPYTER_PATH (set before the backend
-- starts, which inherits it).
local root = vim.fn.tempname() .. "-kstart"
vim.fn.mkdir(root .. "/kernels", "p")
vim.env.JUPYTER_PATH = root .. ((vim.env.JUPYTER_PATH and vim.env.JUPYTER_PATH ~= "") and (":" .. vim.env.JUPYTER_PATH) or "")
local gates = {}
local function gated(name)
  local dir = root .. "/kernels/" .. name
  vim.fn.mkdir(dir, "p")
  local g = { name = name, gate = root .. "/" .. name .. ".open", waiting = root .. "/" .. name .. ".waiting" }
  -- A kernel launch (`-m ipykernel_launcher`) says it waits, then waits for
  -- the gate (at most 60 s, so nothing outlives a failed case for long);
  -- every other use (the editor's `-c` probes) runs at once.
  local wrapper = dir .. "/python"
  write(wrapper, table.concat({
    "#!/bin/sh",
    "if [ \"$1\" = -m ]; then",
    "  : > '" .. g.waiting .. "'",
    "  i=0",
    "  while [ ! -e '" .. g.gate .. "' ] && [ $i -lt 1200 ]; do sleep 0.05; i=$((i+1)); done",
    "fi",
    "exec '" .. py .. "' \"$@\"",
    "",
  }, "\n"))
  vim.fn.setfperm(wrapper, "rwxr-xr-x")
  write(dir .. "/kernel.json", vim.json.encode({
    argv = { wrapper, "-m", "ipykernel_launcher", "-f", "{connection_file}" },
    display_name = name, language = "python",
  }))
  function g.open() write(g.gate, "") end
  function g.close() os.remove(g.gate) end
  function g.reset_waiting() os.remove(g.waiting) end
  function g.is_waiting() return vim.uv.fs_stat(g.waiting) ~= nil end
  gates[#gates + 1] = g
  return g
end

local function nb_file(kernel_name, src)
  local path = vim.fn.tempname() .. ".ipynb"
  write(path, vim.json.encode({
    cells = { { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = src or "x = 1",
      execution_count = vim.NIL, outputs = {} } },
    metadata = { kernelspec = { name = kernel_name, display_name = kernel_name, language = "python" } },
    nbformat = 4, nbformat_minor = 5,
  }))
  return path
end

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
-- The kernel is what the notebook names: no project env is looked for.
J.setup({ log_level = "warn", auto_venv = false })

-- Every start and restart request, with its answer: `replied` once the
-- answer came (before the editor's own callback ran), `done` after it. The
-- first start of an open is not a request of its own: the open carries it
-- (its start_kernel param) and the backend ends it with kernel_start_done,
-- which is the answer recorded for it, by session.
local starts = {}
local carried = {}
local hooked = setmetatable({}, { __mode = "k" })
do
  local orig = J._on_kernel_start_done
  J._on_kernel_start_done = function(p, from)
    local rec = type(p) == "table" and carried[p.session_id]
    if rec then rec.replied, rec.err, rec.res = true, p.error, p.result end
    local r = vim.F.pack_len(orig(p, from))
    if rec then rec.done = true end
    return vim.F.unpack_len(r)
  end
end
local function hook(cl)
  if not cl or hooked[cl] then return end
  hooked[cl] = true
  local orig_blocking = cl.call_blocking
  cl.call_blocking = function(self, method, params, ...)
    local rec
    if method == "open" and type(params) == "table" and type(params.start_kernel) == "table" then
      rec = { method = "open", name = params.start_kernel.kernel_name }
      starts[#starts + 1] = rec
    end
    local err, res = orig_blocking(self, method, params, ...)
    if rec and type(res) == "table" then
      rec.sid = res.session_id
      carried[res.session_id] = rec
    end
    return err, res
  end
  local orig = cl.call
  cl.call = function(self, method, params, cb, ...)
    if method == "start_kernel" or method == "restart_kernel" then
      local rec = { method = method, sid = params and params.session_id, name = params and params.kernel_name }
      starts[#starts + 1] = rec
      local inner = cb
      cb = function(err, res, ...)
        rec.replied, rec.err, rec.res = true, err, res
        if inner then inner(err, res, ...) end
        rec.done = true
      end
    end
    return orig(self, method, params, cb, ...)
  end
end

local function open(path)
  -- the backend is hooked before the open, which carries the first start
  hook(J._ensure_client())
  local b = J.open(path)
  vim.wait(5000, function() return b and NB.get(b) ~= nil end, 5)
  hook(J._nb_client(NB.get(b)))
  return b
end
-- the next start or restart request after index `s0`
local function next_start(s0, ms)
  vim.wait(ms or 5000, function() return #starts > s0 end, 2)
  return starts[s0 + 1]
end
local function state(nb)
  return ("kernel_started=%s kernel_starting=%s kernel_error=%s"):format(
    tostring(nb and nb.kernel_started), tostring(nb and nb.kernel_starting), tostring(nb and nb.kernel_error))
end
local function settled(nb)
  return nb and nb.kernel_started == true and nb.kernel_starting == nil and nb.kernel_error == nil
end
local function wipe(b) pcall(vim.api.nvim_buf_delete, b, { force = true }) end

local function case(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name .. " ran to its end", false, err) end
end

-- A. Every order of two starts' outcomes, with a stand-in backend that
--    holds each request's callback until the case answers it.
do
  local Render = require("jupynvim.notebook.render")
  local orig_refresh, orig_client = Render.refresh, J._nb_client
  local held = {}
  local stub = {}
  function stub:call(method, params, cb)
    if method == "start_kernel" or method == "restart_kernel" then
      held[#held + 1] = { method = method, params = params, cb = cb }
    elseif cb then
      cb(nil, {})
    end
  end
  -- the client's other ways to send a request, which send at once here as
  -- they do on a client with no hold (rpc.lua): a plain start goes by
  -- call_checked, the setup after a start by call_now
  function stub:call_checked(method, params, cb) return self:call(method, params, cb) end
  function stub:call_now(method, params, cb) return self:call(method, params, cb) end
  Render.refresh = function() end
  J._nb_client = function() return stub end
  local STALE_NEWER = "a newer kernel start replaced this one"
  local STALE_CLOSED = "the notebook was closed while its kernel started"
  local function ok_result(lang) return { kernel_name = "k-" .. lang, language = lang, argv = { "/no/such/python" } } end
  local function new_nb()
    local b = vim.api.nvim_create_buf(true, false)
    local nb = NB.create(b, "/no/such/dir/nb.ipynb", "stub-" .. b, { cells = {} })
    nb.notebook_meta = { language = "python" }
    return b, nb
  end
  local function answer(i, err, res) held[i].cb(err, res) end
  local function infos_since(n0)
    local t = {}
    for i = n0 + 1, #notes do if notes[i].level == vim.log.levels.INFO then t[#t + 1] = notes[i].msg end end
    return t
  end

  -- two starts in flight; `order` answers them, as {which, err, lang}
  local function two_starts(label, second, order, want)
    case(label, function()
      held = {}
      local b, nb = new_nb()
      local n0 = #notes
      J.start_kernel(b)
      if second == "restart" then J.restart_kernel(b) else J.start_kernel(b, "k2") end
      chk(label .. ": both requests went out", #held == 2, #held)
      for step, a in ipairs(order) do
        answer(a[1], a[2], (not a[2]) and ok_result(a[3]) or nil)
        if want.after and want.after[step] then want.after[step](nb, n0) end
      end
      local errs = errors_since(n0)
      chk(label .. ": errors shown " .. vim.inspect(want.errors), vim.deep_equal(errs, want.errors), vim.inspect(errs))
      local infos = infos_since(n0)
      chk(label .. ": notices told " .. vim.inspect(want.infos), vim.deep_equal(infos, want.infos), vim.inspect(infos))
      chk(label .. ": kernel_starting is clear", nb.kernel_starting == nil, state(nb))
      chk(label .. ": kernel_error is " .. tostring(want.kernel_error), nb.kernel_error == want.kernel_error, state(nb))
      if want.language then
        chk(label .. ": the footers name the language of " .. want.language, nb.kernel_language == want.language,
            tostring(nb.kernel_language))
      end
      NB.remove(b)
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end)
  end
  local function after_older(label)
    return function(nb)
      chk(label .. ": while the newer start is in flight, kernel_starting stays and kernel_error is not set",
          nb.kernel_starting == true and nb.kernel_error == nil, state(nb))
    end
  end

  two_starts("order older stale, newer ok", "start", { { 1, STALE_NEWER }, { 2, nil, "R" } },
    { errors = {}, infos = { "jupynvim: kernel 'k-R' started" }, language = "R",
      after = { after_older("order older stale, newer ok") } })
  two_starts("order newer ok, older stale", "start", { { 2, nil, "R" }, { 1, STALE_NEWER } },
    { errors = {}, infos = { "jupynvim: kernel 'k-R' started" }, language = "R" })
  two_starts("order older ok, newer ok", "start", { { 1, nil, "python" }, { 2, nil, "R" } },
    { errors = {}, infos = { "jupynvim: kernel 'k-python' started", "jupynvim: kernel 'k-R' started" }, language = "R",
      after = { after_older("order older ok, newer ok") } })
  two_starts("order newer ok, older ok (late)", "start", { { 2, nil, "R" }, { 1, nil, "python" } },
    { errors = {}, infos = { "jupynvim: kernel 'k-R' started" }, language = "R" })
  two_starts("order older failed, newer ok", "start", { { 1, "no kernelspec found for 'x'" }, { 2, nil, "R" } },
    { errors = {}, infos = { "jupynvim: kernel 'k-R' started" }, language = "R",
      after = { after_older("order older failed, newer ok") } })
  two_starts("order older ok, newer failed", "start", { { 1, nil, "python" }, { 2, "no kernelspec found for 'k2'" } },
    { errors = { "jupynvim: no kernelspec found for 'k2'. Pick a kernel with :JupynvimKernel." }, infos = { "jupynvim: kernel 'k-python' started" },
      kernel_error = "no kernelspec found for 'k2'", language = "python" })
  two_starts("order newer failed, older ok (late)", "start", { { 2, "no kernelspec found for 'k2'" }, { 1, nil, "python" } },
    { errors = { "jupynvim: no kernelspec found for 'k2'. Pick a kernel with :JupynvimKernel." }, infos = {},
      kernel_error = "no kernelspec found for 'k2'" })
  two_starts("order start stale, restart ok", "restart", { { 1, STALE_NEWER }, { 2, nil, "python" } },
    { errors = {}, infos = { "jupynvim: kernel restarted" },
      after = { after_older("order start stale, restart ok") } })
  two_starts("order restart ok, start stale", "restart", { { 2, nil, "python" }, { 1, STALE_NEWER } },
    { errors = {}, infos = { "jupynvim: kernel restarted" } })
  two_starts("order restart failed, start stale", "restart", { { 2, "no kernelspec found for 'p'" }, { 1, STALE_NEWER } },
    { errors = { "jupynvim: no kernelspec found for 'p'. Pick a kernel with :JupynvimKernel." }, infos = {},
      kernel_error = "no kernelspec found for 'p'" })

  -- a restart, then a start: the restart is the older one
  case("order restart stale, start ok", function()
    held = {}
    local b, nb = new_nb()
    local n0 = #notes
    J.restart_kernel(b)
    J.start_kernel(b, "k2")
    answer(1, STALE_NEWER)
    answer(2, nil, ok_result("R"))
    chk("order restart stale, start ok: no error is shown", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
    chk("order restart stale, start ok: the start is told", vim.deep_equal(infos_since(n0), { "jupynvim: kernel 'k-R' started" }),
        vim.inspect(infos_since(n0)))
    chk("order restart stale, start ok: the notebook ends started", settled(nb), state(nb))
    chk("order restart stale, start ok: the restart's stop was answered (its kernel's late events are dropped no more)",
        nb.retiring == nil, tostring(nb.retiring))
    NB.remove(b)
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end)

  -- one start alone: its error is the user's, as before
  for _, how in ipairs({ "start", "restart" }) do
    case("alone " .. how, function()
      held = {}
      local b, nb = new_nb()
      local n0 = #notes
      if how == "start" then J.start_kernel(b) else J.restart_kernel(b) end
      answer(1, "no kernelspec found for 'p'")
      -- a start that found no kernelspec is said as one line with the way out
      -- (tests/spec/backend/kernel_choice_spec.lua has the other wordings), for
      -- a start and for a restart alike, and is kept for the run it refuses later
      local want = "jupynvim: no kernelspec found for 'p'. Pick a kernel with :JupynvimKernel."
      chk("alone " .. how .. ": its error is shown", vim.deep_equal(errors_since(n0), { want }), vim.inspect(errors_since(n0)))
      chk("alone " .. how .. ": kernel_error is set and kernel_starting clear",
          nb.kernel_error == "no kernelspec found for 'p'" and nb.kernel_starting == nil, state(nb))
      NB.remove(b)
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end)
  end

  -- the notebook is closed, or reloaded into a new notebook on the same
  -- buffer, while its start is in flight
  for _, how in ipairs({ "closed", "reloaded" }) do
    case("gone " .. how, function()
      held = {}
      local b, nb = new_nb()
      local n0 = #notes
      J.start_kernel(b)
      NB.remove(b)
      local nb2
      if how == "reloaded" then
        nb2 = NB.create(b, "/no/such/dir/nb.ipynb", "stub2-" .. b, { cells = {} })
        nb2.notebook_meta = { language = "python" }
        J.start_kernel(b)
      end
      answer(1, STALE_CLOSED)
      chk("gone " .. how .. ": no error is shown", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
      chk("gone " .. how .. ": the old notebook's state is left alone", nb.kernel_error == nil, state(nb))
      if nb2 then
        chk("gone reloaded: the reloaded notebook's start is still in flight", nb2.kernel_starting == true and nb2.kernel_error == nil,
            state(nb2))
        answer(2, nil, ok_result("python"))
        chk("gone reloaded: the reloaded notebook ends started", settled(nb2), state(nb2))
        NB.remove(b)
      end
      -- a start that did start for a closed notebook is not told either
      held = {}
      local b3, nb3 = new_nb()
      local n1 = #notes
      J.start_kernel(b3)
      NB.remove(b3)
      answer(1, nil, ok_result("python"))
      chk("gone " .. how .. ": a success for a closed notebook is not told", #infos_since(n1) == 0 and nb3.kernel_started == nil,
          vim.inspect(infos_since(n1)))
      pcall(vim.api.nvim_buf_delete, b, { force = true })
      pcall(vim.api.nvim_buf_delete, b3, { force = true })
    end)
  end

  -- a start asked for buffer 0 (the :Jupynvim commands, the picker) answers
  -- to its own notebook when another buffer is current by then
  case("buffer 0", function()
    held = {}
    local b, nb = new_nb()
    local other = vim.api.nvim_create_buf(true, false)
    local orig_sync = J._sync_lsp_python_path
    local synced
    J._sync_lsp_python_path = function(buf) synced = buf end
    vim.api.nvim_set_current_buf(b)
    J.start_kernel(0, "k2")
    vim.api.nvim_set_current_buf(other)
    answer(1, nil, { kernel_name = "k2", language = "python", argv = { "/bin/echo" } })
    vim.wait(1000, function() return synced ~= nil end, 5)
    J._sync_lsp_python_path = orig_sync
    chk("buffer 0: the kernel's interpreter goes to the notebook's own buffer", synced == b,
        ("synced %s, notebook %d"):format(tostring(synced), b))
    chk("buffer 0: the notebook ends started", settled(nb), state(nb))
    NB.remove(b)
    pcall(vim.api.nvim_buf_delete, b, { force = true })
    pcall(vim.api.nvim_buf_delete, other, { force = true })
  end)

  Render.refresh, J._nb_client = orig_refresh, orig_client
end

-- B. The real backend.
-- 1. The notebook is wiped (:bw, nvim_buf_delete, BufWipeout) while its
--    kernel starts.
case("wipe", function()
  local g = gated("jnvgate-wipe")
  local n0, s0 = #notes, #starts
  local b = open(nb_file(g.name))
  local rec = next_start(s0)
  chk("wipe: the start request went out", rec ~= nil)
  vim.wait(10000, g.is_waiting, 5)
  wipe(b)
  g.open()
  vim.wait(30000, function() return rec and rec.replied end, 5)
  vim.wait(100)
  chk("wipe: the backend ended the start because the notebook was closed (the case is reached)",
      rec and rec.replied and tostring(rec.err):find("closed", 1, true), rec and tostring(rec.err))
  chk("wipe: no error is shown for it", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
end)

-- 2. :bd and closing the window keep the notebook (only a wipe closes it):
--    its start goes on and is told as started, with no error.
for _, how in ipairs({ "bd", "close" }) do
  case(how, function()
    local g = gated("jnvgate-" .. how)
    local n0, s0 = #notes, #starts
    local b = open(nb_file(g.name))
    local rec = next_start(s0)
    vim.wait(10000, g.is_waiting, 5)
    if how == "bd" then
      pcall(vim.cmd, "bdelete! " .. b)
    else
      -- another window stays; the one that shows the notebook closes
      vim.api.nvim_set_current_buf(b)
      vim.cmd("vnew")
      vim.cmd("wincmd p")
      vim.cmd("close")
    end
    g.open()
    vim.wait(30000, function() return rec and rec.replied end, 5)
    vim.wait(100)
    local nb = NB.get(b)
    chk(how .. ": the start is told as started", rec and rec.done and rec.err == nil and said_since(n0, "started"),
        rec and tostring(rec.err))
    chk(how .. ": no error is shown", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
    chk(how .. ": the notebook ends started", settled(nb), state(nb))
    wipe(b)
    pcall(vim.cmd, "only")
  end)
end

-- 3. :e! reloads the notebook while its first start is in flight: the old
--    session is closed, the reloaded notebook starts its own kernel.
case("reload", function()
  local g = gated("jnvgate-reload")
  local n0, s0 = #notes, #starts
  local b = open(nb_file(g.name))
  vim.api.nvim_set_current_buf(b)
  local rec1 = next_start(s0)
  vim.wait(10000, g.is_waiting, 5)
  local old = NB.get(b)
  vim.cmd("edit!")
  local rec2 = next_start(s0 + 1, 10000)
  chk("reload: the reloaded notebook starts its own kernel", rec2 ~= nil and NB.get(b) ~= old)
  g.open()
  vim.wait(30000, function() return rec1 and rec1.replied and rec2 and rec2.replied end, 5)
  vim.wait(100)
  local nb = NB.get(b)
  chk("reload: the backend ended the first start because its notebook was closed (the case is reached)",
      rec1 and tostring(rec1.err):find("closed", 1, true), rec1 and tostring(rec1.err))
  chk("reload: no error is shown", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
  chk("reload: the reloaded notebook ends started", settled(nb), state(nb))
  wipe(b)
end)

-- 4. Another notebook is saved again and again while the start of a wiped
--    one ends: no :w fails (the error, raised inside a :w that waited for its
--    reply, failed it, which also stops :wa, :wq and mappings).
case("save", function()
  local pb = nb_file("python3", "b = 0")
  local s0 = #starts
  local b = open(pb)
  local recb = next_start(s0)
  vim.wait(30000, function() return recb and recb.replied end, 5)
  chk("save: the other notebook's kernel is up", recb and recb.done and recb.err == nil, recb and tostring(recb.err))
  local g = gated("jnvgate-save")
  local n0, s1 = #notes, #starts
  local a = open(nb_file(g.name))
  local reca = next_start(s1)
  vim.wait(10000, g.is_waiting, 5)
  wipe(a)
  vim.api.nvim_set_current_buf(b)
  g.open()
  local failed, n, after = nil, 0, 0
  local t0 = vim.uv.hrtime()
  while not failed and after < 3 and (vim.uv.hrtime() - t0) / 1e6 < 30000 do
    n = n + 1
    if reca and reca.replied then after = after + 1 end
    vim.bo[b].modifiable = true
    local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
    for i, l in ipairs(lines) do
      if l:match("^b = ") then vim.api.nvim_buf_set_lines(b, i - 1, i, false, { "b = " .. n }); break end
    end
    local ok, err = pcall(vim.cmd, "write")
    if not ok then failed = ("save number %d: %s"):format(n, tostring(err):gsub("\n", " ")) end
  end
  chk("save: the backend ended the wiped notebook's start (the case is reached)",
      reca and tostring(reca.err):find("closed", 1, true), reca and tostring(reca.err))
  chk("save: no :w of the other notebook failed (" .. n .. " saves)", failed == nil, failed)
  chk("save: no error is shown", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
  wipe(b)
end)

-- 5. A second start while the first is in flight, the way the picker
--    starts its choice; then the picker itself (it stops the kernel, then
--    starts the chosen one 200 ms later).
for _, how in ipairs({ "second", "picker" }) do
  case(how, function()
    local g = gated("jnvgate-" .. how)
    local n0, s0 = #notes, #starts
    local b = open(nb_file(g.name))
    local rec1 = next_start(s0)
    vim.wait(10000, g.is_waiting, 5)
    if how == "second" then
      J.start_kernel(b, "python3")
    else
      local orig_select = vim.ui.select
      vim.ui.select = function(items, _, on_choice)
        vim.ui.select = orig_select
        for _, k in ipairs(items) do
          if k.name == "python3" then return on_choice(k) end
        end
        on_choice(nil)
      end
      J.kernel_picker(b)
    end
    local rec2 = next_start(s0 + 1, 10000)
    vim.wait(30000, function() return rec2 and rec2.replied end, 5)
    local nb = NB.get(b)
    chk(how .. ": the newer start is told as started", rec2 and rec2.done and rec2.err == nil, rec2 and tostring(rec2.err))
    chk(how .. ": the notebook is started while the older start is still in flight", settled(nb), state(nb))
    g.open()
    vim.wait(30000, function() return rec1 and rec1.replied end, 5)
    vim.wait(100)
    chk(how .. ": the backend ended the older start because a newer one replaced it (the case is reached)",
        rec1 and tostring(rec1.err):find("newer", 1, true), rec1 and tostring(rec1.err))
    chk(how .. ": no error is shown", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
    chk(how .. ": the notebook ends started", settled(nb), state(nb))
    wipe(b)
  end)
end

-- 6. A restart while the first start is in flight (the restart is the
--    newer start), then a start while a restart is in flight (the restart is
--    the older one and its "restart: ..." error is not shown either).
case("restart during start", function()
  local g = gated("jnvgate-restart1")
  local n0, s0 = #notes, #starts
  local b = open(nb_file(g.name))
  local rec1 = next_start(s0)
  vim.wait(10000, g.is_waiting, 5)
  J.restart_kernel(b)
  local rec2 = next_start(s0 + 1)
  g.open()
  vim.wait(30000, function() return rec1 and rec1.replied and rec2 and rec2.replied end, 5)
  vim.wait(100)
  local nb = NB.get(b)
  chk("restart during start: the backend ended the first start because the restart replaced it (the case is reached)",
      rec1 and tostring(rec1.err):find("newer", 1, true), rec1 and tostring(rec1.err))
  chk("restart during start: the restart is told", rec2 and rec2.err == nil and said_since(n0, "kernel restarted"),
      rec2 and tostring(rec2.err))
  chk("restart during start: no error is shown", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
  chk("restart during start: kernel_starting and kernel_error are clear",
      nb and nb.kernel_starting == nil and nb.kernel_error == nil, state(nb))
  wipe(b)
end)

case("start during restart", function()
  local g = gated("jnvgate-restart2")
  local s0 = #starts
  local b = open(nb_file(g.name))
  local rec1 = next_start(s0)
  g.open()
  vim.wait(30000, function() return rec1 and rec1.replied end, 5)
  chk("start during restart: the first kernel is up", rec1 and rec1.done and rec1.err == nil, rec1 and tostring(rec1.err))
  g.close()
  g.reset_waiting()
  local n0, s1 = #notes, #starts
  J.restart_kernel(b)
  local rec2 = next_start(s1)
  -- the restart's own start has spawned its interpreter, which waits
  vim.wait(10000, g.is_waiting, 5)
  chk("start during restart: the restart's start is in flight", g.is_waiting() and rec2 and not rec2.replied)
  J.start_kernel(b, "python3")
  local rec3 = next_start(s1 + 1)
  vim.wait(30000, function() return rec3 and rec3.replied end, 5)
  g.open()
  vim.wait(30000, function() return rec2 and rec2.replied end, 5)
  vim.wait(100)
  local nb = NB.get(b)
  chk("start during restart: the newer start is told as started", rec3 and rec3.err == nil, rec3 and tostring(rec3.err))
  chk("start during restart: the backend ended the restart because a newer start replaced it (the case is reached)",
      rec2 and tostring(rec2.err):find("newer", 1, true), rec2 and tostring(rec2.err))
  chk("start during restart: no error is shown", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
  chk("start during restart: the notebook ends started", settled(nb), state(nb))
  wipe(b)
end)

-- 7. A restart and a start asked in one go: the start, asked last, is the
--    newer one in the backend too (it numbers starts as they arrive), so it
--    starts and the restart is the one replaced.
case("restart then start", function()
  local s0 = #starts
  local b = open(nb_file("python3"))
  local rec1 = next_start(s0)
  vim.wait(30000, function() return rec1 and rec1.replied end, 5)
  for round = 1, 3 do
    local n0, s1 = #notes, #starts
    J.restart_kernel(b)
    J.start_kernel(b, "python3")
    local r, s = starts[s1 + 1], starts[s1 + 2]
    vim.wait(30000, function() return r and r.replied and s and s.replied end, 5)
    vim.wait(100)
    local nb = NB.get(b)
    local label = "restart then start, round " .. round
    chk(label .. ": the start asked last starts", s and s.replied and s.err == nil, s and tostring(s.err))
    chk(label .. ": the restart is the one replaced", r and tostring(r.err):find("newer", 1, true), r and tostring(r.err))
    chk(label .. ": no error is shown", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
    chk(label .. ": the notebook ends started", settled(nb), state(nb))
  end
  wipe(b)
end)

-- 8. The older start ends while the newer one is still in flight: the
--    notebook is still starting, and a run in that moment waits for the newer
--    start (it is not refused, so nothing is said of the older start's
--    ending as "last start_kernel error", nor of a kernel still starting),
--    and runs once the newer start is up.
case("older ends first", function()
  local ga, gb = gated("jnvgate-first-a"), gated("jnvgate-first-b")
  local n0, s0 = #notes, #starts
  local b = open(nb_file(ga.name))
  local rec1 = next_start(s0)
  vim.wait(10000, ga.is_waiting, 5)
  J.start_kernel(b, gb.name)
  local rec2 = next_start(s0 + 1)
  vim.wait(10000, gb.is_waiting, 5)
  ga.open()
  vim.wait(30000, function() return rec1 and rec1.replied end, 5)
  vim.wait(100)
  local nb = NB.get(b)
  chk("older ends first: the backend ended the older start because the newer replaced it (the case is reached)",
      rec1 and tostring(rec1.err):find("newer", 1, true), rec1 and tostring(rec1.err))
  chk("older ends first: the notebook is still starting, with no start error",
      nb and nb.kernel_starting == true and nb.kernel_error == nil, state(nb))
  vim.api.nvim_set_current_buf(b)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
    if l == "x = 1" then vim.api.nvim_win_set_cursor(0, { i, 0 }); break end
  end
  local n1 = #notes
  J.run_cell(b)
  local function noted()
    for i = n1 + 1, #notes do
      if notes[i].level >= vim.log.levels.WARN then return true end
    end
    return false
  end
  local function waiting() return nb._pending_runs ~= nil and #nb._pending_runs == 1 end
  vim.wait(5000, function() return waiting() or noted() end, 5)
  vim.wait(300)
  chk("older ends first: a run now waits for the newer start, with no message",
      waiting() and not noted() and nb.cell_state and nb.cell_state[nb.cells[1].id]
        and nb.cell_state[nb.cells[1].id].exec_state == "queued", vim.inspect(nb.cell_state))
  gb.open()
  vim.wait(30000, function() return rec2 and rec2.replied end, 5)
  vim.wait(100)
  chk("older ends first: the run goes once the newer start is up",
      vim.wait(15000, function() return type(nb.cells[1].execution_count) == "number" and nb._pending_runs == nil end, 5),
      tostring(nb.cells[1].execution_count))
  chk("older ends first: no error is shown", #errors_since(n0) == 0, vim.inspect(errors_since(n0)))
  chk("older ends first: the notebook ends started", settled(nb), state(nb))
  wipe(b)
end)

for _, g in ipairs(gates) do g.open() end
if fails == 0 then
  io.write("ALL KERNEL-START CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(fails .. " KERNEL-START CHECK(S) FAILED\n")
  vim.cmd("cquit 1")
end
