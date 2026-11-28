-- A kernelspec whose interpreter cannot be found: what the editor shows and
-- does about it. The backend says which specs are broken (`broken` in the
-- kernel list), which kernel replaced the notebook's own (`replaced` in a
-- start's result) and fails a start that names one with one line. The
-- editor's half is
--   KC1 the picker labels a broken entry with its path and reason,
--   KC2 choosing one shows one warning and sends nothing (the running kernel
--       stays),
--   KC3 `_start_error_line` words every start error of the family,
--   KC4 a default start that found no kernel offers the picker once per
--       notebook with a UI attached, and never headless,
--   KC5 the started notice names a replaced spec (a start and a restart),
--   KC6 a run refused for "kernel not started" appends the one-line reason
--       of the start that failed, never the raw spawn error.
-- The backend is a stand-in that records its requests and gives canned
-- answers, so every case is on its own terms; the real backend and kernel are
-- driven by tests/e2e/backend_integration.py (B6 to B10) and
-- tests/screen/backend/kernel_picker_screen.sh. Run from the repo root
-- through tests/lib/suite/test_env.sh.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end

-- every notice, with its level
local notes = {}
local orig_notify = vim.notify
vim.notify = function(msg, level)
  notes[#notes + 1] = { msg = tostring(msg), level = level or vim.log.levels.INFO }
end
local function since(n0, level)
  local t = {}
  for i = n0 + 1, #notes do
    if level == nil or notes[i].level == level then t[#t + 1] = notes[i].msg end
  end
  return t
end

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local Render = require("jupynvim.notebook.render")
J.setup({ log_level = "warn", auto_venv = false })
Render.refresh = function() end

local GONE = "/nonexistent/jnv-miniconda3/bin/python"
local KERNELS = {
  { name = "python3", display_name = "Python 3 (jnv broken)", language = "python", argv = { GONE },
    broken = { path = GONE, reason = "missing" } },
  { name = "python3-jnvok", display_name = "A Python (jnvok)", language = "python", argv = { "/usr/bin/python3" } },
  { name = "jnv-nopath", display_name = "Z bare name", language = "python", argv = { "jnvpy" },
    broken = { path = "jnvpy", reason = "not on PATH" } },
}

-- The stand-in backend: every request is recorded; `answers[method]` (a
-- function of the params) gives the reply, else an empty one.
local requests = {}
local answers = {}
local stub = {}
function stub:call(method, params, cb)
  requests[#requests + 1] = { method = method, params = params }
  local answer = answers[method]
  local err, res = nil, {}
  if answer then err, res = answer(params) end
  if cb then cb(err, res) end
end
-- the client's other ways to send a request, which send at once here as they
-- do on a client with no hold (rpc.lua): a plain start goes by call_checked,
-- the setup after a start by call_now
function stub:call_checked(method, params, cb) return self:call(method, params, cb) end
function stub:call_now(method, params, cb) return self:call(method, params, cb) end
local function count(method)
  local n = 0
  for _, r in ipairs(requests) do if r.method == method then n = n + 1 end end
  return n
end
J._nb_client = function() return stub end
answers.list_kernels = function() return nil, KERNELS end

-- vim.ui.select: what was offered, and the choice the case makes
local selects = {}
vim.ui.select = function(items, opts, on_choice)
  selects[#selects + 1] = { items = items, opts = opts or {}, on_choice = on_choice }
end
local function label(sel, i) return sel.opts.format_item(sel.items[i]) end

local function new_nb(cells)
  local b = vim.api.nvim_create_buf(true, false)
  local nb = NB.create(b, "/no/such/dir/nb" .. b .. ".ipynb", "stub-" .. b, { cells = cells or {} })
  nb.notebook_meta = { language = "python" }
  return b, nb
end
local function wipe(b)
  pcall(NB.remove, b)
  pcall(vim.api.nvim_buf_delete, b, { force = true })
end
local function case(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name .. " ran to its end", false, err) end
end

-- KC1 and KC2. The picker.
case("KC1", function()
  local b, nb = new_nb()
  nb.kernel_started = true
  local n0, s0, r0 = #notes, #selects, #requests
  J.kernel_picker(b)
  chk("KC1 the picker lists the kernels of the notebook's backend", #selects == s0 + 1 and count("list_kernels") == 1,
      ("selects %d requests %d"):format(#selects - s0, count("list_kernels")))
  local sel = selects[#selects]
  chk("KC1 the picker's prompt is unchanged", sel and sel.opts.prompt == "Select kernel:", sel and sel.opts.prompt)
  chk("KC1 a broken entry shows its path and why",
      label(sel, 1) == "Python 3 (jnv broken)  (python3)  [broken: " .. GONE .. " is missing]", label(sel, 1))
  chk("KC1 a working entry shows what it showed before", label(sel, 2) == "A Python (jnvok)  (python3-jnvok)", label(sel, 2))
  chk("KC1 a bare name that is on no PATH says so",
      label(sel, 3) == "Z bare name  (jnv-nopath)  [broken: jnvpy is not on PATH]", label(sel, 3))
  chk("KC1 the list request asked for the notebook's own directory", requests[#requests].params.dir == "/no/such/dir",
      vim.inspect(requests[#requests].params))

  -- KC2: a broken entry is refused with one warning and nothing is sent
  local before = #requests
  sel.on_choice(sel.items[1])
  vim.wait(500)
  local warns = since(n0, vim.log.levels.WARN)
  chk("KC2 choosing a broken entry shows one warning",
      #warns == 1 and warns[1] == "jupynvim: kernel 'python3' cannot start: " .. GONE
        .. " is missing. Pick another kernel with :JupynvimKernel.", vim.inspect(warns))
  chk("KC2 and nothing else: no stop, no start, no other request",
      #requests == before and count("stop_kernel") == 0 and count("start_kernel") == 0, vim.inspect(requests))
  chk("KC2 the running kernel stays", nb.kernel_started == true)
  chk("KC2 no error is shown", #since(n0, vim.log.levels.ERROR) == 0, vim.inspect(since(n0, vim.log.levels.ERROR)))
  sel.on_choice(sel.items[3])
  vim.wait(300)
  warns = since(n0, vim.log.levels.WARN)
  chk("KC2 a bare name that is on no PATH is refused with its own wording",
      #warns == 2 and warns[2] == "jupynvim: kernel 'jnv-nopath' cannot start: jnvpy was not found on PATH."
        .. " Pick another kernel with :JupynvimKernel.", vim.inspect(warns))
  chk("KC2 still nothing sent", #requests == before, vim.inspect(requests))
  -- a cancelled picker does nothing
  sel.on_choice(nil)
  vim.wait(300)
  chk("KC2 a cancelled picker sends nothing", #requests == before)
  -- the control: a working entry stops the kernel and starts the chosen one
  sel.on_choice(sel.items[2])
  vim.wait(2000, function() return count("start_kernel") == 1 end, 5)
  local stop_at, start_at
  for i = before + 1, #requests do
    if requests[i].method == "stop_kernel" then stop_at = i end
    if requests[i].method == "start_kernel" then start_at = i end
  end
  chk("KC2 a working entry stops the kernel and starts the chosen one, in that order",
      stop_at and start_at and stop_at < start_at and requests[start_at].params.kernel_name == "python3-jnvok",
      vim.inspect(requests))
  wipe(b)
  chk("KC1 nothing from the picker was raised as an error", #since(n0, vim.log.levels.ERROR) == 0)
end)

-- KC3. The one line, for every message site of the family.
case("KC3", function()
  local L = J._start_error_line
  chk("KC3 a start error naming a broken interpreter gets the picker hint",
      L("kernel 'python3' cannot start: " .. GONE .. " is missing")
        == "jupynvim: kernel 'python3' cannot start: " .. GONE .. " is missing. Pick another kernel with :JupynvimKernel.",
      L("kernel 'python3' cannot start: " .. GONE .. " is missing"))
  chk("KC3 a bare name that is on no PATH",
      L("kernel 'py' cannot start: python was not found on PATH")
        == "jupynvim: kernel 'py' cannot start: python was not found on PATH. Pick another kernel with :JupynvimKernel.")
  chk("KC3 no working kernel asks for a kernel",
      L("no working kernel for 'jnvbroken': 'jnvbroken' /x/python is missing")
        == "jupynvim: no working kernel for 'jnvbroken': 'jnvbroken' /x/python is missing. Pick a kernel with :JupynvimKernel.")
  chk("KC3 no matching kernelspec asks for a kernel",
      L("no kernelspec found for 'julia-1.10' (and no fallback by language)")
        == "jupynvim: no kernelspec found for 'julia-1.10' (and no fallback by language). Pick a kernel with :JupynvimKernel.")
  chk("KC3 any other error is worded as before",
      L("something else broke") == "start_kernel: something else broke", L("something else broke"))
  chk("KC3 and keeps its own prefix where the site had one", L("something else broke", "restart") == "restart: something else broke")
  chk("KC3 a raw spawn error is not taken for a broken interpreter",
      L("spawning [\"/x/python\"]: No such file or directory (os error 2)")
        == "start_kernel: spawning [\"/x/python\"]: No such file or directory (os error 2)")
  chk("KC3 a number or a table as the error is still worded", L(42) == "start_kernel: 42")
  chk("KC3 the line is one line", not L("kernel 'a' cannot start: /x is missing"):find("\n", 1, true))
end)

-- KC4. The picker is offered once per notebook, with a UI, after a default start found no kernel.
case("KC4", function()
  local real_uis = vim.api.nvim_list_uis
  local NONE = "no working kernel for 'jnvbroken': 'jnvbroken' " .. GONE .. " is missing"
  local FALLBACK = "no kernelspec found for 'julia-1.10' (and no fallback by language)"
  local function fail_with(msg) answers.start_kernel = function() return msg, nil end end

  -- headless: this Neovim has no UI attached
  chk("KC4 the case runs headless (no UI attached)", #real_uis() == 0, vim.inspect(real_uis()))
  local b, nb = new_nb()
  local n0, s0, l0 = #notes, #selects, count("list_kernels")
  fail_with(NONE)
  J.start_kernel(b)
  vim.wait(300)
  chk("KC4 headless: the error is shown as the one line",
      since(n0, vim.log.levels.ERROR)[1] == "jupynvim: " .. NONE .. ". Pick a kernel with :JupynvimKernel.", vim.inspect(since(n0)))
  chk("KC4 headless: the picker is never opened", #selects == s0 and count("list_kernels") == l0, ("selects %d"):format(#selects - s0))
  chk("KC4 headless: the error is kept for a later refused run", nb.kernel_error == NONE, tostring(nb.kernel_error))

  -- with a UI
  vim.api.nvim_list_uis = function() return { { chan = 1 } } end
  local b2, nb2 = new_nb()
  n0, s0, l0 = #notes, #selects, count("list_kernels")
  J.start_kernel(b2)
  vim.wait(1000, function() return #selects > s0 end, 5)
  chk("KC4 with a UI the picker opens after a start that found no working kernel", #selects == s0 + 1, #selects - s0)
  chk("KC4 it asks the notebook's own backend for the kernels", count("list_kernels") == l0 + 1)
  -- the same notebook fails again: the picker is not offered a second time
  J.start_kernel(b2)
  vim.wait(300)
  chk("KC4 a second failing start of that notebook does not offer it again", #selects == s0 + 1, #selects - s0)
  -- a restart that finds no kernel does not either
  answers.restart_kernel = function() return NONE, nil end
  J.restart_kernel(b2)
  vim.wait(300)
  chk("KC4 nor does a restart of that notebook", #selects == s0 + 1, #selects - s0)
  chk("KC4 the restart's error is the one line and is kept",
      since(n0, vim.log.levels.ERROR)[#since(n0, vim.log.levels.ERROR)] == "jupynvim: " .. NONE .. ". Pick a kernel with :JupynvimKernel."
        and nb2.kernel_error == NONE, vim.inspect(since(n0, vim.log.levels.ERROR)))
  -- another notebook is offered its own
  local b3, nb3 = new_nb()
  s0 = #selects
  fail_with(FALLBACK)
  J.start_kernel(b3)
  vim.wait(1000, function() return #selects > s0 end, 5)
  chk("KC4 a notebook with no matching kernelspec is offered the picker too", #selects == s0 + 1, #selects - s0)
  -- a restart is offered it when it is the first to fail
  local b4, nb4 = new_nb()
  s0 = #selects
  answers.restart_kernel = function() return NONE, nil end
  J.restart_kernel(b4)
  vim.wait(1000, function() return #selects > s0 end, 5)
  chk("KC4 a restart that found no working kernel offers it as well", #selects == s0 + 1, #selects - s0)
  -- an explicit choice that fails is not a default start
  local b5 = new_nb()
  s0 = #selects
  fail_with("kernel 'python3' cannot start: " .. GONE .. " is missing")
  J.start_kernel(b5, "python3")
  vim.wait(300)
  chk("KC4 an explicit choice that fails does not open the picker", #selects == s0, #selects - s0)
  -- a default start whose error names a kernel (not 'no kernel') does not either
  local b6 = new_nb()
  J.start_kernel(b6)
  vim.wait(300)
  chk("KC4 a default start that failed on one named kernel does not open the picker", #selects == s0, #selects - s0)
  local b7 = new_nb()
  fail_with("some other failure")
  J.start_kernel(b7)
  vim.wait(300)
  chk("KC4 any other failure does not open the picker", #selects == s0, #selects - s0)
  -- a notebook closed before the scheduled picker runs does not get one
  local b8 = new_nb()
  s0 = #selects
  fail_with(NONE)
  J.start_kernel(b8)
  wipe(b8)
  vim.wait(300)
  chk("KC4 a notebook that was closed meanwhile is not offered it", #selects == s0, #selects - s0)
  vim.api.nvim_list_uis = real_uis
  answers.start_kernel, answers.restart_kernel = nil, nil
  for _, x in ipairs({ b, b2, b3, b4, b5, b6, b7 }) do wipe(x) end
end)

-- KC5. The started notice names a replaced spec.
case("KC5", function()
  local b = new_nb()
  local n0 = #notes
  answers.start_kernel = function()
    return nil, { kernel_name = "python3-jnvok", language = "python", argv = { "/no/such/python" },
      replaced = { kernel_name = "python3", path = GONE, reason = "missing" } }
  end
  J.start_kernel(b)
  vim.wait(300)
  chk("KC5 a start that replaced the notebook's spec says so",
      since(n0, vim.log.levels.INFO)[1] == "jupynvim: kernel 'python3-jnvok' started (the notebook's kernel 'python3' cannot start: "
        .. GONE .. " is missing)", vim.inspect(since(n0)))
  n0 = #notes
  answers.start_kernel = function()
    return nil, { kernel_name = "python3-jnvok", language = "python", argv = { "/no/such/python" },
      replaced = { kernel_name = "py", path = "python", reason = "not on PATH" } }
  end
  J.start_kernel(b, "other")
  vim.wait(300)
  chk("KC5 a bare name that is on no PATH, in the notice",
      since(n0, vim.log.levels.INFO)[1] == "jupynvim: kernel 'python3-jnvok' started (the notebook's kernel 'py' cannot start: python is not on PATH)",
      vim.inspect(since(n0)))
  n0 = #notes
  answers.start_kernel = function()
    return nil, { kernel_name = "python3", language = "python", argv = { "/no/such/python" } }
  end
  J.start_kernel(b, "python3")
  vim.wait(300)
  chk("KC5 a start that replaced nothing is worded as before",
      since(n0, vim.log.levels.INFO)[1] == "jupynvim: kernel 'python3' started", vim.inspect(since(n0)))
  chk("KC5 and no warning or error comes with it", #since(n0, vim.log.levels.WARN) == 0 and #since(n0, vim.log.levels.ERROR) == 0)
  -- a restart that replaced it
  n0 = #notes
  answers.restart_kernel = function()
    return nil, { kernel_name = "python3-jnvok", language = "python", argv = { "/no/such/python" },
      replaced = { kernel_name = "python3", path = GONE, reason = "missing" } }
  end
  J.restart_kernel(b)
  vim.wait(300)
  chk("KC5 a restart that replaced the notebook's spec says so",
      since(n0, vim.log.levels.INFO)[1] == "jupynvim: kernel 'python3-jnvok' restarted (the notebook's kernel 'python3' cannot start: "
        .. GONE .. " is missing)", vim.inspect(since(n0)))
  n0 = #notes
  answers.restart_kernel = function() return nil, { kernel_name = "python3", language = "python", argv = {} } end
  J.restart_kernel(b)
  vim.wait(300)
  chk("KC5 a restart that replaced nothing is worded as before",
      since(n0, vim.log.levels.INFO)[1] == "jupynvim: kernel restarted", vim.inspect(since(n0)))
  answers.start_kernel, answers.restart_kernel = nil, nil
  wipe(b)
end)

-- KC6. A refused run appends the one-line reason of the start that failed.
case("KC6", function()
  local cells = { { id = "c1", cell_type = "code", source = "x = 1", outputs = {}, metadata = {} } }
  local b, nb = new_nb(cells)
  vim.api.nvim_set_current_buf(b)
  J._populate_buffer(nb)
  local ONE = "kernel 'python3' cannot start: " .. GONE .. " is missing"
  answers.start_kernel = function() return ONE, nil end
  J.start_kernel(b)
  vim.wait(300)
  answers.execute = function() return "kernel not started", nil end
  local n0 = #notes
  J.run_all(b)
  vim.wait(300)
  local errs = since(n0, vim.log.levels.ERROR)
  chk("KC6 the refused run shows the failed start's one line",
      #errs == 1 and errs[1] == "execute: kernel not started\n  last start_kernel error: " .. ONE
        .. ". Pick another kernel with :JupynvimKernel.", vim.inspect(errs))
  chk("KC6 the reason is not the raw spawn error", not (errs[1] or ""):find("spawning", 1, true), errs[1])
  -- no failed start: today's message
  nb.kernel_error = nil
  n0 = #notes
  J.run_all(b)
  vim.wait(300)
  chk("KC6 with no failed start only the refusal is shown", since(n0, vim.log.levels.ERROR)[1] == "execute: kernel not started",
      vim.inspect(since(n0)))
  -- a start in flight and no kernel up: the run waits for the start (it is
  -- not sent, so it is not refused), and says nothing
  nb.kernel_error = ONE
  nb.kernel_starting = true
  n0 = #notes
  J.run_all(b)
  vim.wait(300)
  chk("KC6 a run while a start is in flight and no kernel is up waits, with no message",
      #since(n0, vim.log.levels.ERROR) == 0 and #since(n0, vim.log.levels.WARN) == 0 and nb._pending_runs ~= nil
        and #nb._pending_runs == 1, vim.inspect(since(n0)))
  J._release_pending(nb)
  chk("KC6 a release drops it", nb._pending_runs == nil)
  -- a start in flight with the kernel of an earlier one up: the run is sent,
  -- and a refusal is told calmly, with no reason
  nb.kernel_started = true
  n0 = #notes
  J.run_all(b)
  vim.wait(300)
  chk("KC6 a refusal while a start is in flight the calm text is shown and no error",
      #since(n0, vim.log.levels.ERROR) == 0 and (since(n0, vim.log.levels.WARN)[1] or ""):find("still starting", 1, true) ~= nil,
      vim.inspect(since(n0)))
  nb.kernel_starting, nb.kernel_started = nil, nil
  -- an error of another kind keeps its own words
  nb.kernel_error = "start_kernel failed in some other way"
  n0 = #notes
  J.run_all(b)
  vim.wait(300)
  chk("KC6 another kind of start failure is appended as before",
      since(n0, vim.log.levels.ERROR)[1] == "execute: kernel not started\n  last start_kernel error: start_kernel failed in some other way",
      vim.inspect(since(n0)))
  answers.start_kernel, answers.execute = nil, nil
  wipe(b)
end)

vim.notify = orig_notify
io.write(fails == 0 and "kernel_choice_spec: all ok\n" or ("kernel_choice_spec: " .. fails .. " FAIL\n"))
vim.cmd(fails == 0 and "qa!" or "cquit 1")
