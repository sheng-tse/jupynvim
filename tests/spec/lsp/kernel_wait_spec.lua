-- Hover and completion on a notebook come at the language server's time while its kernel runs (family F21, B22).
--
-- ipykernel reads its shell socket only between runs, so what the plugin's own kernel client
-- (lua/jupynvim/lsp/kernel.lua) asks the kernel while a cell runs waits for the run: the backend gives up after
-- 2 s. Neovim shows a hover or a completion menu only once every client has answered, so the language server's
-- answer came with the kernel's, 2 s after the key. The kernel client now answers nil at once, asking the backend
-- nothing, while a cell of the notebook runs or waits (Notebook:running); a run no cell shows (one the API started)
-- is the backend's to tell: `complete` and `inspect` given `if_idle` answer {status = "busy"} at once while the run
-- gate of the kernel holds a run, and write nothing to the kernel. With the kernel idle its answer joins as before.
--
-- Real python3 kernels run a cell that prints every 50 ms; the servers are tests/lib/lsp/fake_server.py processes
-- that answer 300 ms after the ask (text mode: ywin, ycomp; notebook mode: ynb, a server with notebook sync).
--
--   N0  Notebook:running on a notebook of made-up cell states
--   K1  the kernel idle (each flavour): the kernel's docstring and its items join the server's, one call each
--   K2  c1 runs, command and edit mode: hover and completion; the kernel client asks the backend nothing (B22)
--   K3  a run queued behind the running one: hover and completion (B22)
--   K4  a run started through the API: no cell shows it, the backend answers busy at once, hover and completion
--       (B22); the kernel's answer joins again when that run ends
--   K5  a remote notebook (a stub alias): no call to its backend while its cell runs (B22), the kernel's answer
--       joins when it is idle
--   K6  no kernel, and a kernel that is starting (each flavour): the server's time as before
--   K7  a cell deleted while it runs (dd, and dd then u while it runs) and one deleted while it waits: only the
--       notebook's own cells count, the backend answers busy while the deleted cell's run is on, and once the
--       kernel is idle its docstring and its items join again, after a restart too
--
-- B22: while a cell runs, the time from the ask to the hover float and to the completion item on the notebook is at
-- most the same ask on a `.py` file of its code view with the same servers plus 150 ms (median of 3 asks each).
-- Beside other sections of a parallel suite (JNV_SECTION_QUIET names a file, given by tests/lib/suite/sections.sh)
-- the host is never quiet: a timed check over its limit is not judged there but deferred, and when no check failed
-- the spec names the deferred checks in that file and ends 0, so the suite runs it again alone, where the load rule
-- decides (a run over its limit fails only when the 1-minute load average before and after it was at most the CPU
-- count, else it is measured again and then reported UNDECIDED and passed, unless JNV_COALESCE_DECIDE=1, which makes
-- it a failure). JNV_COALESCE_FORCE_OVER=1 makes every timed run read as over its limit (the tests of this rule
-- only: tests/spec/suite/timed_beside_spec.sh).
--
-- Run: nvim --headless -u NONE -c "luafile tests/spec/lsp/kernel_wait_spec.lua" -c 'cquit 3'
-- from the repository root, inside tests/lib/suite/test_env.sh.

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local QUIET = vim.env.JNV_SECTION_QUIET or ""
local FORCE_OVER = vim.env.JNV_COALESCE_FORCE_OVER == "1"
local DECIDE = vim.env.JNV_COALESCE_DECIDE == "1"
local deferred = {}
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end

vim.notify = function() end

local ROOT = vim.fn.getcwd()
local FAKE = ROOT .. "/tests/lib/lsp/fake_server.py"
local CORE = vim.env.JUPYNVIM_TEST_CORE or (ROOT .. "/core/target/release/jupynvim-core")
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
local CV = require("jupynvim.lsp.codeview")
J.setup({ log_level = "warn" })
-- No completion menu puts its first item into the line it was asked about: Neovim 0.11 inserts it where 0.12 offers
-- only the items that start with what was typed, and the rows a case types (`c`, `pri`) stay for the next ask.
vim.o.completeopt = "menuone,noinsert,noselect"

local function wait_for(fn, ms) return vim.wait(ms or 5000, fn, 10) end
-- for a condition that itself asks a server: polled from here, never from inside vim.wait's predicate
local function poll_for(fn, ms)
  local deadline = vim.uv.hrtime() / 1e6 + (ms or 5000)
  while true do
    local v = fn()
    if v then return v end
    if vim.uv.hrtime() / 1e6 > deadline then return false end
    vim.wait(20)
  end
end
local function dump(t) return vim.inspect(t):gsub("%s+", " ") end
local function ms_now() return vim.uv.hrtime() / 1e6 end
local cpus = vim.uv.available_parallelism()
local function median(t) table.sort(t); return t[math.floor(#t / 2) + 1] end
local function load1() return (vim.uv.loadavg()) end

-- run `measure` (returns a median in ms) up to four times while the load is over the CPU count; beside other
-- sections (JNV_SECTION_QUIET) a run over its limit is deferred, not judged
local function budgeted(label, limit, measure)
  -- the limit held at this machine's speed: times the run's machine factor (tests/lib/suite/machine_factor.lua)
  limit = (package.loaded.jnv_machine_factor or dofile((vim.env.JNV_REPO or vim.fn.getcwd())
    .. "/tests/lib/suite/machine_factor.lua")).limit(limit)
  local last
  for _ = 1, 4 do
    local before = load1()
    local v = measure()
    local after = load1()
    last = v
    local over = v > limit or FORCE_OVER
    if not over then
      chk(("%s: %.3f ms <= %.2f ms"):format(label, v, limit), true)
      return
    end
    if QUIET ~= "" then
      io.write(("  DEFERRED beside other sections (run again alone): %s: %.3f ms > %.2f ms%s (load %.1f/%.1f on %d CPUs)\n")
        :format(label, v, limit, FORCE_OVER and " (JNV_COALESCE_FORCE_OVER=1)" or "", before, after, cpus))
      deferred[#deferred + 1] = label
      return
    end
    if before <= cpus and after <= cpus then
      chk(("%s: %.3f ms <= %.2f ms"):format(label, v, limit), false, ("load %.1f/%.1f on %d CPUs"):format(before, after, cpus))
      return
    end
  end
  if DECIDE then
    chk(label, false, ("UNDECIDED (JNV_COALESCE_DECIDE=1): load %.1f on %d CPUs, last %.3f ms"):format(load1(), cpus, last))
  else
    io.write(("  ok %s UNDECIDED (load %.1f on %d CPUs), last %.3f ms\n"):format(label, load1(), cpus, last))
  end
end

-- ── notebooks ───────────────────────────────────────────────────────────────
local RUN_SRC = "import time\nfor i in range(1200):\n    print('line', i, flush=True)\n    time.sleep(0.05)"
local nb_n = 0
-- the notebook file: c1 prints every 50 ms for a minute, c3 holds `c`, c4 `price` and `pri`
local function write_nb(dir, tag)
  nb_n = nb_n + 1
  local p = ("%s/t23_%s%d.ipynb"):format(dir, tag, nb_n)
  local function code(id, src)
    return { cell_type = "code", id = id, metadata = vim.empty_dict(), source = src, execution_count = vim.NIL, outputs = {} }
  end
  local f = assert(io.open(p, "w"))
  f:write(vim.json.encode({
    nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = "python", language = "python", name = "python3" },
                 language_info = { name = "python" } },
    cells = {
      code("c1", RUN_SRC),
      { cell_type = "markdown", id = "c2", metadata = vim.empty_dict(), source = "notes" },
      code("c3", "b = a + 1\nc = a * 2\n# MARK\nc"),
      code("c4", "price = 3\nprint\npri"),
    },
  }))
  f:close()
  return p
end

local scratch = vim.api.nvim_create_buf(true, false)
-- a buffer to stand on while another is deleted (a closing notebook may take it with it: a new one then)
local function standby()
  if not vim.api.nvim_buf_is_valid(scratch) then scratch = vim.api.nvim_create_buf(true, false) end
  vim.cmd("buffer " .. scratch)
end
-- open `path` and wait for the notebook; the kernel is started by the caller (a start the open makes by itself is
-- waited for too)
local function open_nb(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local buf = vim.fn.bufnr(path)
  vim.wait(8000, function() return NB.get(buf) ~= nil and vim.b[buf].jupynvim_filetype ~= nil end, 20)
  vim.wait(300)
  return buf
end
local function close_buf(buf)
  standby()
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

local function client_of(buf, name) return vim.lsp.get_clients({ bufnr = buf, name = name })[1] end
local function kernel_client(buf) return client_of(buf, "jupynvim_kernel") end
local function lines_of(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end
local function buf_row(buf, text)
  for i, l in ipairs(lines_of(buf)) do
    if l == text then return i - 1 end
  end
end
local function put(buf, text, col)
  vim.api.nvim_win_set_cursor(0, { buf_row(buf, text) + 1, col })
end
local function floats()
  local out = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      out[#out + 1] = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false), "\n")
    end
  end
  return out
end
local function close_floats()
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then pcall(vim.api.nvim_win_close, w, true) end
  end
end
local function float_has(s)
  for _, t in ipairs(floats()) do
    if t:find(s, 1, true) then return true end
  end
  return false
end

-- ── the servers (answers 300 ms after the ask) ──────────────────────────────
local SEL = { { notebook = { notebookType = "jupyter-notebook", scheme = "file" }, cells = { { language = "python" } } } }
local function fake(name, caps, extra)
  local cmd = { "python3", "-I", FAKE, "--log", tmp .. "/" .. name .. ".log", "--caps", vim.json.encode(caps),
                "--name", name, "--answer-delay", "300" }
  vim.list_extend(cmd, extra or {})
  vim.lsp.config(name, { cmd = cmd, filetypes = { "python" } })
end
local SYNC = { openClose = true, change = 2 }
fake("ywin", { textDocumentSync = SYNC, hoverProvider = true }, { "--rows" })
fake("ycomp", { textDocumentSync = SYNC, completionProvider = { resolveProvider = false } })
fake("ynb", { textDocumentSync = SYNC, notebookDocumentSync = { notebookSelector = SEL, save = false },
              hoverProvider = true, completionProvider = { resolveProvider = false } })
local function stop_servers(names)
  vim.lsp.enable(names, false)
  for _, n in ipairs(names) do
    for _, cl in ipairs(vim.lsp.get_clients({ name = n })) do cl:stop(true) end
  end
  vim.wait(1000, function()
    for _, n in ipairs(names) do
      if #vim.lsp.get_clients({ name = n }) > 0 then return false end
    end
    return true
  end, 20)
end
-- the clients of `names` are up and hold the buffer (a notebook-mode server holds a notebook document: fake/state's `nb`)
local function settle(buf, names, nbmode)
  local uri = vim.uri_from_bufnr(buf)
  for _, n in ipairs(names) do
    wait_for(function() local c = client_of(buf, n); return c ~= nil and c.initialized end, 8000)
    local c = client_of(buf, n)
    if c then
      poll_for(function()
        local r = c:request_sync("fake/state", {}, 5000, buf)
        if not (r and r.result) then return false end
        if nbmode then return r.result.nb ~= nil and r.result.nb[uri] ~= nil end
        return r.result.documents[uri] ~= nil
      end, 5000)
    end
  end
end
local function ids_of(buf, names)
  local ids = {}
  for _, n in ipairs(names) do
    local cl = client_of(buf, n)
    if cl then ids[#ids + 1] = cl.id end
  end
  return ids
end

-- ── asking, and what the backend was asked ──────────────────────────────────
local function brief(log)
  return dump({ inspect = log.inspect, complete = log.complete, replies = vim.tbl_map(function(r)
    return { r.method, r.err and (type(r.err) == "table" and r.err.message or tostring(r.err)) or nil, r.res and r.res.status }
  end, log.replies) })
end
-- the `inspect` and `complete` calls the backend client is given for notebook `nb`, and how each was answered; the
-- second result puts the client back
local function rpc_log(nb)
  local cl = J._live_client(nb)
  local sid = nb.session_id
  local log = { inspect = 0, complete = 0, replies = {} }
  if not cl then return log, function() end end
  local had = rawget(cl, "call")
  local base = had or getmetatable(cl).__index.call
  cl.call = function(self, method, params, cb)
    if (method == "inspect" or method == "complete") and cb and type(params) == "table" and params.session_id == sid then
      log[method] = log[method] + 1
      local inner = cb
      cb = function(err, res)
        log.replies[#log.replies + 1] = { method = method, err = err, res = res }
        return inner(err, res)
      end
    end
    return base(self, method, params, cb)
  end
  return log, function() cl.call = had end
end
-- the backend holds no run of the notebook's kernel: an `inspect` with `if_idle` is answered by the kernel
local function backend_idle(nb)
  local cl = J._live_client(nb)
  local t0 = ms_now()
  while ms_now() - t0 < 20000 do
    local done, st
    cl:call("inspect", { session_id = nb.session_id, code = "print", cursor_pos = 5, detail_level = 0, if_idle = true },
      function(err, res) st = err and "err" or (res and res.status) or "nil"; done = true end)
    vim.wait(3000, function() return done end, 5)
    if st == "ok" then return true end
    vim.wait(100)
  end
  return false
end
-- The kernel's completer and inspector load on their first ask (IPython's completer and jedi), and a loaded host
-- takes that past the backend's 2 s for a shell request: on the 3-vCPU CI VM beside two other sections, K1's first
-- completion of notebook mode was answered `complete_request timed out` and offered only the server's item, which
-- fails K1 twice though the kernel answers in its own time once loaded. So each is asked here, through the backend,
-- until one answer is ok (at most 60 s): K1 then asks a kernel that is ready, as the K7 cases do.
local function kernel_ready(nb)
  local cl = J._live_client(nb)
  if not cl then return false end
  local asks = {
    { "complete", { session_id = nb.session_id, code = "pri", cursor_pos = 3 } },
    { "inspect", { session_id = nb.session_id, code = "print", cursor_pos = 5, detail_level = 0 } },
  }
  local t0 = ms_now()
  for _, a in ipairs(asks) do
    local ok = false
    while not ok and ms_now() - t0 < 60000 do
      local done
      cl:call(a[1], a[2], function(err, res) ok = err == nil and type(res) == "table" and res.status == "ok"; done = true end)
      vim.wait(10000, function() return done end, 10)
    end
    if not ok then return false end
  end
  return true
end
-- B22 cold: the kernel's first completion, before anything loaded its completer, is answered ok through the backend
-- within the backend's 2 s for a shell request (what K1 asked before kernel_ready, which now warms the kernel first). A
-- timed check by the plan's load rule: beside other sections (JNV_SECTION_QUIET) a run over its limit is deferred;
-- alone it fails when the 1-minute load before and after it was at most the CPU count, else it is UNDECIDED (a pass,
-- a failure with JNV_COALESCE_DECIDE=1). A first ask cannot be made twice, so there is one measurement, not budgeted()'s
-- retries.
local function cold_first(L, nb)
  local cl = J._live_client(nb)
  local label = L .. ": B22 the kernel's first completion, cold, is answered ok within the backend's 2 s"
  if not cl then chk(label, false, "no backend client"); return end
  local before = load1()
  local t0 = ms_now()
  local done, ok, why
  cl:call("complete", { session_id = nb.session_id, code = "pri", cursor_pos = 3 }, function(err, res)
    ok = err == nil and type(res) == "table" and res.status == "ok"
    why = err ~= nil and (type(err) == "table" and (err.message or vim.inspect(err)) or tostring(err))
      or (type(res) == "table" and res.status) or "no answer"
    done = true
  end)
  vim.wait(10000, function() return done end, 5)
  local ms, after = ms_now() - t0, load1()
  if ok and not FORCE_OVER then
    chk(("%s: %.0f ms"):format(label, ms), true)
    return
  end
  if QUIET ~= "" then
    io.write(("  DEFERRED beside other sections (run again alone): %s: %.0f ms, %s%s (load %.1f/%.1f on %d CPUs)\n")
      :format(label, ms, tostring(why), FORCE_OVER and " (JNV_COALESCE_FORCE_OVER=1)" or "", before, after, cpus))
    deferred[#deferred + 1] = label
    return
  end
  if (before <= cpus and after <= cpus) or DECIDE then
    chk(label, false, ("%.0f ms, %s (load %.1f/%.1f on %d CPUs)"):format(ms, tostring(why), before, after, cpus))
  else
    io.write(("  ok %s UNDECIDED (load %.1f on %d CPUs), %.0f ms, %s\n"):format(label, math.max(before, after), cpus, ms, tostring(why)))
  end
end
-- ms from vim.lsp.buf.hover() (after `prep`) to a float that holds every string of `wants` (nil: none within 8 s),
-- and the floats
local function hover_ms(prep, wants)
  close_floats()
  prep()
  local t0 = ms_now()
  vim.lsp.buf.hover()
  local ok = vim.wait(8000, function()
    for _, w in ipairs(wants) do
      if not float_has(w) then return false end
    end
    return true
  end, 5)
  local ms = ms_now() - t0
  local shown = floats()
  close_floats()
  return ok and ms or nil, shown
end
-- ms from vim.lsp.completion.get() in insert mode (after `prep`) to a menu that holds an item (nil: none within
-- 8 s), and the items
local function comp_ms(buf, prep, ids)
  local res = {}
  _G.__t23_comp = function()
    local function items() return vim.fn.complete_info({ "items" }).items or {} end
    local t0 = ms_now()
    vim.lsp.completion.get()
    local ok = vim.wait(8000, function() return #items() > 0 end, 5)
    res.ms = ok and (ms_now() - t0) or nil
    res.items = vim.tbl_map(function(i) return i.word end, items())
  end
  prep()
  for _, id in ipairs(ids) do vim.lsp.completion.enable(true, id, buf, { autotrigger = false }) end
  vim.api.nvim_feedkeys(vim.keycode("A<Cmd>lua __t23_comp()<CR><Esc>"), "nx", false)
  _G.__t23_comp = nil
  return res.ms, res.items or {}
end
-- the median of three asks (1e6 ms when one is never answered)
local function med3(ask)
  local t = {}
  for _ = 1, 3 do
    local ms = ask()
    if ms == nil then return 1e6 end
    t[#t + 1] = ms
    vim.wait(30)
  end
  return median(t)
end

local function busy_cell(nb, id)
  local st = nb.cell_state and nb.cell_state[id]
  return st ~= nil and st.exec_state == "busy"
end
-- c1 runs (command mode, the cursor on c1)
local function run_c1(buf, nb)
  CM.enter_command(buf)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  J.run_cell(buf)
  local ok = vim.wait(15000, function()
    return busy_cell(nb, "c1") and #(nb.cells[1].outputs or {}) >= 1 and nb:running()
  end, 20)
  vim.wait(300)
  return ok
end
local function end_run(buf, nb)
  pcall(J.interrupt_kernel, buf)
  vim.wait(20000, function() return not nb:running() end, 50)
  backend_idle(nb)
end
-- a `.py` file holding the code view of `buf`, open with the servers: the B22 control
local function control_of(buf, tag, names)
  local pyf = tmp .. "/t23_ctl_" .. tag .. ".py"
  local fh = assert(io.open(pyf, "w"))
  fh:write(table.concat(CV.text_lines(buf), "\n") .. "\n")
  fh:close()
  vim.cmd("edit " .. vim.fn.fnameescape(pyf))
  local ctl = vim.fn.bufnr(pyf)
  -- (no filetype detection under -u NONE)
  vim.bo[ctl].filetype = "python"
  settle(ctl, names, false)
  return ctl, ids_of(ctl, names)
end

-- ═══ N0: Notebook:running ═══
io.write("-- N0 Notebook:running\n")
do
  local b = vim.api.nvim_create_buf(true, false)
  local nbu = NB.create(b, tmp .. "/t23u.ipynb", "t23u-" .. b, { cells = {
    { id = "u1", cell_type = "code", source = "1", outputs = {} },
    { id = "u2", cell_type = "code", source = "2", outputs = {} } } })
  chk("N0 Notebook:running is false when no cell ran", nbu:running() == false)
  nbu:mark_queued("u1")
  chk("N0 Notebook:running is true while a cell is queued", nbu:running() == true)
  nbu:unqueue("u1")
  chk("N0 Notebook:running is false when the queued submission was refused", nbu:running() == false)
  nbu.cell_state["u2"] = { exec_state = "busy" }
  chk("N0 Notebook:running is true while a cell is busy", nbu:running() == true)
  nbu.cell_state["u2"] = { exec_state = "idle", pending = 1 }
  chk("N0 Notebook:running is true while a submission waits for the kernel (pending, state idle)", nbu:running() == true)
  nbu.cell_state["u2"] = { exec_state = "queued", pending = 0 }
  chk("N0 Notebook:running is true for a cell an event left queued (the state alone)", nbu:running() == true)
  nbu.cell_state["u2"] = { exec_state = "idle", pending = 0, duration_ns = 5 }
  chk("N0 Notebook:running is false for a cell that ended", nbu:running() == false)
  nbu:mark_queued("u1")
  nbu:release_pending()
  chk("N0 Notebook:running is false once the kernel's runs were released (a stop, a restart)", nbu:running() == false)
  pcall(vim.api.nvim_buf_delete, b, { force = true })
end
-- A cell that left the notebook keeps its state: a delete (dd) takes it out of the cells and its events are
-- dropped from then on, so nothing clears it, and release_pending walks only the cells. Only the notebook's own
-- cells count, whatever state the one that left was in, whichever way it left.
do
  local function made(states)
    local b = vim.api.nvim_create_buf(true, false)
    local nbu = NB.create(b, tmp .. "/t23d.ipynb", "t23d-" .. b, { cells = {
      { id = "d1", cell_type = "code", source = "1", outputs = {} },
      { id = "d2", cell_type = "code", source = "2", outputs = {} },
      { id = "d3", cell_type = "code", source = "3", outputs = {} } } })
    for id, st in pairs(states) do nbu.cell_state[id] = st end
    return nbu, b
  end
  local function drop(nbu, id)
    for i, c in ipairs(nbu.cells) do
      if c.id == id then table.remove(nbu.cells, i); return true end
    end
  end
  for _, case in ipairs({
    { "a busy cell deleted", { exec_state = "busy", run = "busy", started_ns = 1 } },
    { "a queued cell deleted", { exec_state = "queued", pending = 1 } },
    { "a submission the kernel had not taken, its cell deleted", { exec_state = "idle", pending = 1 } },
  }) do
    local nbu, b = made({ d1 = case[2] })
    chk("N0 (precondition) true before " .. case[1], nbu:running() == true)
    drop(nbu, "d1")
    chk("N0 Notebook:running is false once " .. case[1], nbu:running() == false, dump(nbu.cell_state))
    nbu:release_pending()
    chk("N0 Notebook:running is still false after a stop or restart, " .. case[1], nbu:running() == false, dump(nbu.cell_state))
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end
  -- a cell the notebook still holds keeps counting beside a deleted one
  do
    local nbu, b = made({ d1 = { exec_state = "busy" }, d2 = { exec_state = "queued", pending = 1 } })
    drop(nbu, "d1")
    chk("N0 Notebook:running is true while a cell still in the notebook waits, the busy one deleted", nbu:running() == true)
    nbu:unqueue("d2")
    chk("N0 Notebook:running is false once that one was refused too", nbu:running() == false, dump(nbu.cell_state))
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end
  -- a cell gone from the text, as sync_from_buffer drops it when the buffer holds fewer cells
  do
    local nbu, b = made({ d3 = { exec_state = "busy" } })
    nbu:sync_from_buffer({ "1", NB.CELL_SEP, "2" })
    chk("N0 (precondition) the text held two cells, d3 left", #nbu.cells == 2 and nbu:get_cell("d3") == nil)
    chk("N0 Notebook:running is false once a busy cell left with the text", nbu:running() == false, dump(nbu.cell_state))
    pcall(vim.api.nvim_buf_delete, b, { force = true })
  end
end

-- ═══ K1 to K4: one flavour of server: text mode (ywin and ycomp) or notebook mode (ynb) ═══
local function flavour(F)
  local L = "K " .. F.name
  io.write("-- K1 to K4 " .. F.name .. "\n")
  stop_servers({ "ywin", "ycomp", "ynb" })
  vim.lsp.enable(F.names)
  local buf = open_nb(write_nb(tmp, F.tag))
  vim.cmd("buffer " .. buf)
  settle(buf, F.names, F.nbmode)
  local nb = NB.get(buf)
  -- (the open starts the notebook's kernel by itself once it is painted)
  vim.wait(4000, function() return nb.kernel_started or nb.kernel_starting end, 20)
  if not (nb.kernel_started or nb.kernel_starting) then pcall(J.start_kernel, buf) end
  local up = vim.wait(60000, function() return nb.kernel_started == true end, 50)
  chk(L .. ": the kernel started (precondition)", up, tostring(nb.kernel_started))
  local kc = kernel_client(buf)
  chk(L .. ": the kernel client is on the notebook (precondition)", kc ~= nil)
  if not (up and kc) then
    pcall(J.stop_kernel, buf)
    close_buf(buf)
    return
  end
  local ids = ids_of(buf, F.names)
  ids[#ids + 1] = kc.id
  local ctl, ctl_ids = control_of(buf, F.tag, F.names)
  chk(L .. ": the `.py` control has the servers (precondition)", #ctl_ids >= #F.names, dump(ctl_ids))
  local function cprep(text, col) return function() put(ctl, text, col) end end
  vim.cmd("buffer " .. buf)
  chk(L .. ": the backend holds no run (precondition)", backend_idle(nb))
  cold_first(L, nb)
  chk(L .. ": the kernel's completer and inspector are loaded (precondition)", kernel_ready(nb))

  -- K1 the kernel idle: its answer joins the server's, one call each
  do
    local log, restore = rpc_log(nb)
    CM.enter_command(buf)
    local ms, shown = hover_ms(function() put(buf, "print", 2) end, { F.hover, "Prints the values" })
    chk(L .. " [idle]: the float holds the server's text and the kernel's docstring", ms ~= nil, dump(shown))
    chk(L .. " [idle]: the kernel client made one inspect call, answered ok", log.inspect == 1 and log.complete == 0
        and #log.replies == 1 and log.replies[1].res ~= nil and log.replies[1].res.status == "ok", brief(log))
    local cms, items = comp_ms(buf, function()
      put(buf, "pri", 1)
      CM.enter_edit(buf)
      put(buf, "pri", 1)
    end, ids)
    chk(L .. " [idle]: completion at `pri` offers the kernel's `print` and the server's `price`",
        cms ~= nil and vim.tbl_contains(items, "print") and vim.tbl_contains(items, "price"), dump(items))
    chk(L .. " [idle]: the kernel client made one complete call, answered ok", log.complete == 1 and log.inspect == 1
        and log.replies[2] ~= nil and log.replies[2].res ~= nil and log.replies[2].res.status == "ok", brief(log))
    restore()
    CM.enter_command(buf)
  end

  -- K2 c1 runs: hover in both cell modes and completion; no call reaches the backend
  for _, mode in ipairs({ "command", "edit" }) do
    local lab = ("%s [c1 runs, %s mode]"):format(L, mode)
    chk(lab .. ": c1 runs and prints (precondition)", run_c1(buf, nb))
    local function hprep() put(buf, "c = a * 2", 4) end
    if mode == "edit" then
      hprep()
      CM.enter_edit(buf)
    end
    local log, restore = rpc_log(nb)
    vim.cmd("buffer " .. ctl)
    local ctl_h = med3(function() return hover_ms(cprep("c = a * 2", 4), { F.hover }) end)
    vim.cmd("buffer " .. buf)
    budgeted(("B22 hover while c1 runs, %s, %s mode"):format(F.name, mode), ctl_h + 150, function()
      return med3(function() return hover_ms(hprep, { F.hover }) end)
    end)
    chk(lab .. ": c1 ran all the while (precondition)", busy_cell(nb, "c1") and nb:running())
    chk(lab .. ": the kernel client asked the backend nothing for the hover", log.inspect == 0 and log.complete == 0, brief(log))
    if mode == "edit" then
      vim.cmd("buffer " .. ctl)
      local ctl_c = med3(function()
        return (comp_ms(ctl, function() put(ctl, "c", 1) end, ctl_ids))
      end)
      vim.cmd("buffer " .. buf)
      local items
      budgeted(("B22 completion while c1 runs, %s, %s mode"):format(F.name, mode), ctl_c + 150, function()
        return med3(function()
          local ms, it = comp_ms(buf, function()
            put(buf, "c", 1)
            CM.enter_edit(buf)
            put(buf, "c", 1)
          end, ids)
          items = it
          return ms
        end)
      end)
      chk(lab .. ": the server's item `c` is offered while c1 runs", vim.tbl_contains(items or {}, "c"), dump(items))
      chk(lab .. ": the kernel client asked the backend nothing for the completion", log.inspect == 0 and log.complete == 0, brief(log))
    end
    restore()
    end_run(buf, nb)
  end

  -- K3 a run queued behind the running one: c4 waits while c1 runs
  do
    local lab = L .. " [c1 runs, c4 queued]"
    chk(lab .. ": c1 runs and prints (precondition)", run_c1(buf, nb))
    CM.enter_command(buf)
    put(buf, "price = 3", 0)
    J.run_cell(buf)
    local queued = vim.wait(5000, function()
      local st = nb.cell_state["c4"]
      return st ~= nil and st.exec_state == "queued"
    end, 20)
    chk(lab .. ": c4 waits behind c1 (precondition)", queued, dump(nb.cell_state["c4"]))
    local log, restore = rpc_log(nb)
    vim.cmd("buffer " .. ctl)
    local ctl_h = med3(function() return hover_ms(cprep("c = a * 2", 4), { F.hover }) end)
    vim.cmd("buffer " .. buf)
    budgeted(("B22 hover while c1 runs and c4 waits, %s"):format(F.name), ctl_h + 150, function()
      return med3(function() return hover_ms(function() put(buf, "c = a * 2", 4) end, { F.hover }) end)
    end)
    chk(lab .. ": the kernel client asked the backend nothing", log.inspect == 0 and log.complete == 0, brief(log))
    vim.cmd("buffer " .. ctl)
    local ctl_c = med3(function() return (comp_ms(ctl, function() put(ctl, "c", 1) end, ctl_ids)) end)
    vim.cmd("buffer " .. buf)
    local items
    budgeted(("B22 completion while c1 runs and c4 waits, %s"):format(F.name), ctl_c + 150, function()
      return med3(function()
        local ms, it = comp_ms(buf, function()
          put(buf, "c", 1)
          CM.enter_edit(buf)
          put(buf, "c", 1)
        end, ids)
        items = it
        return ms
      end)
    end)
    chk(lab .. ": the server's item `c` is offered", vim.tbl_contains(items or {}, "c"), dump(items))
    chk(lab .. ": and the kernel client asked the backend nothing for the completion", log.inspect == 0 and log.complete == 0, brief(log))
    restore()
    end_run(buf, nb)
    chk(lab .. ": the interrupt ended the runs (nothing runs or waits)", not nb:running(), dump(nb.cell_state))
  end

  -- K4 a run started through the API: no cell shows it, the backend answers busy at once
  do
    local lab = L .. " [the API's run]"
    local api = require("jupynvim.api")
    local k, found
    api.kernel.find({ language = "python" }, function(_, kk) k, found = kk, true end)
    vim.wait(10000, function() return found end, 20)
    chk(lab .. ": the API has the notebook's kernel (precondition)", k ~= nil)
    if k then
      local ended
      k:execute("import time\ntime.sleep(40)", { on_done = function() ended = true end })
      vim.wait(800)
      chk(lab .. ": the API's run is on and no cell of the notebook runs or waits (precondition)",
          not ended and not nb:running(), tostring(ended) .. " " .. dump(nb.cell_state))
      local log, restore = rpc_log(nb)
      CM.enter_command(buf)
      vim.cmd("buffer " .. ctl)
      local ctl_h = med3(function() return hover_ms(cprep("c = a * 2", 4), { F.hover }) end)
      vim.cmd("buffer " .. buf)
      budgeted(("B22 hover while the API's run is in flight, %s"):format(F.name), ctl_h + 150, function()
        return med3(function() return hover_ms(function() put(buf, "c = a * 2", 4) end, { F.hover }) end)
      end)
      local all_busy = #log.replies > 0
      for _, r in ipairs(log.replies) do
        if not (r.res and r.res.status == "busy") then all_busy = false end
      end
      chk(lab .. ": the backend was asked and answered {status = busy} each time", log.inspect >= 1 and all_busy, brief(log))
      vim.cmd("buffer " .. ctl)
      local ctl_c = med3(function() return (comp_ms(ctl, function() put(ctl, "c", 1) end, ctl_ids)) end)
      vim.cmd("buffer " .. buf)
      local items
      budgeted(("B22 completion while the API's run is in flight, %s"):format(F.name), ctl_c + 150, function()
        return med3(function()
          local ms, it = comp_ms(buf, function()
            put(buf, "c", 1)
            CM.enter_edit(buf)
            put(buf, "c", 1)
          end, ids)
          items = it
          return ms
        end)
      end)
      chk(lab .. ": the server's item `c` is offered", vim.tbl_contains(items or {}, "c"), dump(items))
      local c_busy = log.complete >= 1
      for _, r in ipairs(log.replies) do
        if r.method == "complete" and not (r.res and r.res.status == "busy") then c_busy = false end
      end
      chk(lab .. ": the backend was asked for the completion and answered {status = busy} each time", c_busy, brief(log))
      restore()
      CM.enter_command(buf)
      pcall(function() k:interrupt() end)
      vim.wait(15000, function() return ended end, 50)
      backend_idle(nb)
      local log2, restore2 = rpc_log(nb)
      local ms, shown = hover_ms(function() put(buf, "print", 2) end, { F.hover, "Prints the values" })
      chk(lab .. ": once the API's run ended the kernel's docstring joins again", ms ~= nil, dump(shown))
      chk(lab .. ": and its answer was ok", log2.inspect == 1 and log2.replies[1] ~= nil and log2.replies[1].res ~= nil
          and log2.replies[1].res.status == "ok", brief(log2))
      restore2()
    end
  end

  -- K6 no kernel, and a kernel that is starting: the server's time, as before (the backend refuses, the kernel
  -- client answers nil)
  do
    local function stopped() return nb.kernel_started ~= true and nb.kernel_starting ~= true end
    local function stop_kernel()
      pcall(J.stop_kernel, buf)
      vim.wait(15000, stopped, 50)
      vim.wait(300)
    end
    local function hprep() put(buf, "c = a * 2", 4) end
    local function cprep2()
      put(buf, "c", 1)
      CM.enter_edit(buf)
      put(buf, "c", 1)
    end
    vim.cmd("buffer " .. ctl)
    local ctl_h = med3(function() return hover_ms(cprep("c = a * 2", 4), { F.hover }) end)
    local ctl_c = med3(function() return (comp_ms(ctl, function() put(ctl, "c", 1) end, ctl_ids)) end)
    vim.cmd("buffer " .. buf)
    CM.enter_command(buf)
    stop_kernel()
    chk(L .. " [no kernel]: the kernel is stopped (precondition)", stopped())
    local log, restore = rpc_log(nb)
    budgeted(("B22 hover with no kernel, %s"):format(F.name), ctl_h + 150, function()
      CM.enter_command(buf)
      return med3(function() return hover_ms(hprep, { F.hover }) end)
    end)
    budgeted(("B22 completion with no kernel, %s"):format(F.name), ctl_c + 150, function()
      return med3(function() return (comp_ms(buf, cprep2, ids)) end)
    end)
    local refused = #log.replies > 0
    for _, r in ipairs(log.replies) do
      if r.err == nil then refused = false end
    end
    chk(L .. " [no kernel]: the backend refused each ask (an error, no status) and the kernel client answered nil",
        refused, brief(log))
    restore()
    -- one start: the kernel is asked right after the start began (the asks may come before the kernel is up)
    CM.enter_command(buf)
    local log2, restore2 = rpc_log(nb)
    local seen_starting
    budgeted(("B22 hover while the kernel starts, %s"):format(F.name), ctl_h + 150, function()
      if not stopped() then stop_kernel() end
      CM.enter_command(buf)
      J.start_kernel(buf)
      seen_starting = nb.kernel_starting == true or nb.kernel_started == true
      local ms = hover_ms(hprep, { F.hover })
      vim.wait(60000, function() return nb.kernel_started == true end, 50)
      return ms or 1e6
    end)
    chk(L .. " [starting]: the start was on when the hover was asked (precondition)", seen_starting == true)
    restore2()
    local log3, restore3 = rpc_log(nb)
    budgeted(("B22 completion while the kernel starts, %s"):format(F.name), ctl_c + 150, function()
      if not stopped() then stop_kernel() end
      CM.enter_command(buf)
      J.start_kernel(buf)
      local ms = comp_ms(buf, cprep2, ids)
      vim.wait(60000, function() return nb.kernel_started == true end, 50)
      return ms or 1e6
    end)
    restore3()
    chk(L .. " [starting]: the kernel is up at the end (precondition)", nb.kernel_started == true)
    chk(L .. " [starting]: the backend never answered busy (no run was in flight)",
        (function()
          for _, lg in ipairs({ log2, log3 }) do
            for _, r in ipairs(lg.replies) do
              if r.res and r.res.status == "busy" then return false end
            end
          end
          return true
        end)(), brief(log2) .. " " .. brief(log3))
  end

  pcall(J.stop_kernel, buf)
  close_buf(buf)
  close_buf(ctl)
end

flavour({ name = "text mode", tag = "tx", names = { "ywin", "ycomp" }, hover = "mark row" })
flavour({ name = "notebook mode", tag = "nb", names = { "ynb" }, hover = "defined on row", nbmode = true })

-- ═══ K5: a remote notebook (a second backend started through the alias's transport, with a home of its own) ═══
io.write("-- K5 a remote notebook\n")
do
  local L = "K remote notebook"
  local names = { "ywin", "ycomp" }
  stop_servers({ "ywin", "ycomp", "ynb" })
  vim.lsp.enable(names)
  local rhome = tmp .. "/t23rhome"
  vim.fn.mkdir(rhome, "p")
  -- (the remote's kernel keeps this machine's user site, where a Homebrew python keeps ipykernel)
  local userbase = vim.trim(vim.fn.system({ vim.env.JNV_KERNEL_PYTHON or "python3", "-c", "import site; print(site.getuserbase())" }))
  J.config.remote = J.config.remote or {}
  J.config.remote.t23stub = { host = "t23stub.invalid", transport_cmd = {
    "env", "JNV_SIDE=remote", "HOME=" .. rhome, "PYTHONUSERBASE=" .. userbase, CORE } }
  local buf = J.open(write_nb(rhome, "rm"), { alias = "t23stub" })
  vim.wait(15000, function() return buf ~= nil and NB.get(buf) ~= nil and vim.b[buf].jupynvim_filetype ~= nil end, 20)
  local nb = buf and NB.get(buf)
  chk(L .. ": the notebook is open on its remote (precondition)", nb ~= nil and nb.alias == "t23stub", tostring(nb and nb.alias))
  if nb then
    vim.cmd("buffer " .. buf)
    settle(buf, names, false)
    vim.wait(4000, function() return nb.kernel_started or nb.kernel_starting end, 20)
    if not (nb.kernel_started or nb.kernel_starting) then pcall(J.start_kernel, buf) end
    local up = vim.wait(90000, function() return nb.kernel_started == true end, 50)
    chk(L .. ": the remote kernel started (precondition)", up, tostring(nb.kernel_started))
    local kc = kernel_client(buf)
    chk(L .. ": the kernel client is on the notebook (precondition)", kc ~= nil)
    local cl = J._live_client(nb)
    chk(L .. ": its backend is the remote's, not the local one (precondition)", cl ~= nil and cl ~= J.client, tostring(cl))
    if up and kc and cl then
      local ids = ids_of(buf, names)
      ids[#ids + 1] = kc.id
      local ctl, ctl_ids = control_of(buf, "remote", names)
      local function cprep(text, col) return function() put(ctl, text, col) end end
      vim.cmd("buffer " .. buf)
      chk(L .. ": the remote backend holds no run (precondition)", backend_idle(nb))
      chk(L .. ": the remote kernel's completer and inspector are loaded (precondition)", kernel_ready(nb))
      do
        local log, restore = rpc_log(nb)
        CM.enter_command(buf)
        local ms, shown = hover_ms(function() put(buf, "print", 2) end, { "mark row", "Prints the values" })
        chk(L .. " [idle]: the float holds the server's text and the remote kernel's docstring", ms ~= nil, dump(shown))
        chk(L .. " [idle]: the remote backend was asked once, answered ok", log.inspect == 1 and #log.replies == 1
            and log.replies[1].res ~= nil and log.replies[1].res.status == "ok", brief(log))
        restore()
      end
      chk(L .. " [c1 runs]: c1 runs and prints (precondition)", run_c1(buf, nb))
      local log, restore = rpc_log(nb)
      vim.cmd("buffer " .. ctl)
      local ctl_h = med3(function() return hover_ms(cprep("c = a * 2", 4), { "mark row" }) end)
      local ctl_c = med3(function() return (comp_ms(ctl, function() put(ctl, "c", 1) end, ctl_ids)) end)
      vim.cmd("buffer " .. buf)
      budgeted("B22 hover while c1 runs, a remote notebook", ctl_h + 150, function()
        return med3(function() return hover_ms(function() put(buf, "c = a * 2", 4) end, { "mark row" }) end)
      end)
      local items
      budgeted("B22 completion while c1 runs, a remote notebook", ctl_c + 150, function()
        return med3(function()
          local ms, it = comp_ms(buf, function()
            put(buf, "c", 1)
            CM.enter_edit(buf)
            put(buf, "c", 1)
          end, ids)
          items = it
          return ms
        end)
      end)
      chk(L .. " [c1 runs]: the server's item `c` is offered", vim.tbl_contains(items or {}, "c"), dump(items))
      chk(L .. " [c1 runs]: c1 ran all the while (precondition)", busy_cell(nb, "c1") and nb:running())
      chk(L .. " [c1 runs]: the kernel client asked the remote backend nothing", log.inspect == 0 and log.complete == 0, brief(log))
      restore()
      end_run(buf, nb)
      pcall(J.stop_kernel, buf)
      close_buf(buf)
      close_buf(ctl)
    end
  end
end
stop_servers({ "ywin", "ycomp" })

-- ═══ K7: a cell deleted while it runs or waits (dd), a delete undone (u), then a restart: once the kernel is idle
-- its docstring and its items join again. Two notebooks, so that each way a cell leaves is the only one in its
-- notebook: the busy cell (and its undo), and the queued one. ═══
io.write("-- K7 a cell deleted while it runs or waits\n")
stop_servers({ "ywin", "ycomp", "ynb" })
local function deleted_case(tag, body)
  local L = "K deleted cell, " .. tag
  local p = ("%s/t23_del_%s.ipynb"):format(tmp, tag)
  -- e2 runs until the case makes its gate file (at most 60 s): a cell queued behind it is still queued when the case
  -- deletes it, on a machine of any speed (a 3 s sleep had ended, and the 1 s cell behind it too, before the delete
  -- beside other sections on a loaded runner)
  local gate = ("%s/t23_gate_%s"):format(tmp, tag)
  local function code(id, src)
    return { cell_type = "code", id = id, metadata = vim.empty_dict(), source = src, execution_count = vim.NIL, outputs = {} }
  end
  local f = assert(io.open(p, "w"))
  f:write(vim.json.encode({ nbformat = 4, nbformat_minor = 5,
    metadata = { kernelspec = { display_name = "python", language = "python", name = "python3" },
                 language_info = { name = "python" } },
    cells = { code("e1", "import time\ntime.sleep(4)"), code("e2", ('import os, time\nt0 = time.time()\nwhile not os.path.exists("%s") and time.time() - t0 < 60:\n'
                .. "    time.sleep(0.02)"):format(gate)),
              code("e3", "import time\ntime.sleep(1)"), code("e4", "price = 3\nprint\npri") } }))
  f:close()
  local buf = open_nb(p)
  vim.cmd("buffer " .. buf)
  local nb = NB.get(buf)
  vim.wait(4000, function() return nb.kernel_started or nb.kernel_starting end, 20)
  if not (nb.kernel_started or nb.kernel_starting) then pcall(J.start_kernel, buf) end
  local up = vim.wait(60000, function() return nb.kernel_started == true end, 50)
  chk(L .. ": the kernel started (precondition)", up, tostring(nb.kernel_started))
  local kc = kernel_client(buf)
  chk(L .. ": the kernel client is the only one on the notebook (precondition)", kc ~= nil
      and #vim.lsp.get_clients({ bufnr = buf }) == 1, dump(vim.tbl_map(function(c) return c.name end,
        vim.lsp.get_clients({ bufnr = buf }))))
  local T = { L = L, buf = buf, nb = nb }
  -- e2's run ends
  function T.release()
    local g = assert(io.open(gate, "w"))
    g:close()
  end
  function T.ids_now() return vim.tbl_map(function(c) return c.id end, nb.cells) end
  function T.key(keys)
    CM.enter_command(buf)
    vim.api.nvim_feedkeys(vim.keycode(keys), "mx", false)
    J._settle(buf)
    vim.wait(200)
  end
  -- the kernel's docstring on `print` and its `print` item at `pri`: each ask reaches the backend (one call) and the
  -- kernel's answer joins. A kernel answer the backend gave up on (`timed out`: a host far over its CPU count, the
  -- kernel's completer loading) is asked again, up to three asks; the kernel client asks every time all the same.
  local function timed_out(r)
    local e = r and r.err
    return e ~= nil and tostring(type(e) == "table" and e.message or e):find("timed out", 1, true) ~= nil
  end
  local function last_of(log, method)
    for i = #log.replies, 1, -1 do
      if log.replies[i].method == method then return log.replies[i] end
    end
  end
  function T.joins(lab)
    chk(lab .. ": no cell of the notebook runs or waits", not nb:running(), dump(nb.cell_state) .. " cells " .. dump(T.ids_now()))
    local log, restore = rpc_log(nb)
    local ms, shown, asks = nil, nil, 0
    repeat
      asks = asks + 1
      CM.enter_command(buf)
      ms, shown = hover_ms(function() put(buf, "print", 2) end, { "Prints the values" })
    until ms ~= nil or asks == 3 or not timed_out(last_of(log, "inspect"))
    chk(lab .. ": the kernel's docstring joins the hover", ms ~= nil, dump(shown) .. " " .. brief(log))
    chk(lab .. ": each hover asked the backend once, the last answered ok", log.inspect == asks
        and (last_of(log, "inspect") or {}).res ~= nil and last_of(log, "inspect").res.status == "ok", brief(log))
    -- (the menu inserts nothing: `pri` stays for the next ask)
    local cot = vim.o.completeopt
    vim.o.completeopt = "menuone,noinsert,noselect"
    local cms, items, casks = nil, {}, 0
    repeat
      casks = casks + 1
      cms, items = comp_ms(buf, function()
        put(buf, "pri", 1)
        CM.enter_edit(buf)
        put(buf, "pri", 1)
      end, { kc.id })
    until cms ~= nil or casks == 3 or not timed_out(last_of(log, "complete"))
    vim.o.completeopt = cot
    chk(lab .. ": `pri` is left as it was (precondition)", buf_row(buf, "pri") ~= nil)
    chk(lab .. ": the kernel's `print` joins the completion", cms ~= nil and vim.tbl_contains(items, "print"),
        dump(items) .. " " .. brief(log))
    chk(lab .. ": each completion asked the backend once, the last answered ok", log.complete == casks
        and (last_of(log, "complete") or {}).res ~= nil and last_of(log, "complete").res.status == "ok", brief(log))
    restore()
    CM.enter_command(buf)
  end
  -- while a deleted cell's run is still on the kernel, the backend's run gate answers the kernel client at once
  function T.gate_answers(lab)
    local log, restore = rpc_log(nb)
    CM.enter_command(buf)
    put(buf, "print", 2)
    vim.lsp.buf.hover()
    vim.wait(8000, function() return #log.replies >= 1 end, 5)
    close_floats()
    chk(lab .. ": the kernel client asked, and the backend answered {status = busy}", log.inspect == 1
        and log.replies[1] ~= nil and log.replies[1].res ~= nil and log.replies[1].res.status == "busy", brief(log))
    restore()
  end
  function T.restart(lab)
    local done
    J.restart_kernel(buf, { on_done = function() done = true end })
    vim.wait(60000, function() return done and nb.kernel_started == true end, 50)
    chk(lab .. ": the kernel restarted (precondition)", nb.kernel_started == true)
    chk(lab .. ": the backend holds no run (precondition)", backend_idle(nb))
    T.joins(lab)
  end
  if up and kc then
    chk(L .. ": the backend holds no run (precondition)", backend_idle(nb))
    -- the kernel's completer loads on its first ask: asked here once, its answer waited for
    local warm
    J._live_client(nb):call("complete", { session_id = nb.session_id, code = "pri", cursor_pos = 3 },
      function() warm = true end)
    vim.wait(30000, function() return warm end, 20)
    body(T)
  end
  pcall(J.stop_kernel, buf)
  close_buf(buf)
end

-- a busy cell deleted, the delete undone after the run, a run deleted and undone while it is on, a restart
deleted_case("busy", function(T)
  local L, buf, nb = T.L, T.buf, T.nb
  do
    local lab = L .. " [dd]"
    CM.enter_command(buf)
    put(buf, "time.sleep(4)", 0)
    J.run_cell(buf)
    chk(lab .. ": e1 runs (precondition)", vim.wait(10000, function() return busy_cell(nb, "e1") end, 20))
    put(buf, "time.sleep(4)", 0)
    T.key("dd")
    chk(lab .. ": e1 is deleted while it runs, its state left busy (precondition)",
        nb:get_cell("e1") == nil and busy_cell(nb, "e1"), dump(T.ids_now()) .. " " .. dump(nb.cell_state))
    T.gate_answers(lab .. " [the run still on]")
    chk(lab .. ": the run ended (precondition)", backend_idle(nb))
    T.joins(lab .. " [the run ended]")
  end
  -- the delete undone (u): the cell comes back under a new id, its old run's state stays with the old id
  do
    local lab = L .. " [u after the run]"
    T.key("u")
    chk(lab .. ": the cell is back (precondition)", #nb.cells == 4 and buf_row(buf, "time.sleep(4)") ~= nil, dump(T.ids_now()))
    T.joins(lab)
    -- run it again, delete it while it runs and undo that at once, its run still on
    local lab2 = L .. " [dd then u while it runs]"
    local back = nb.cells[1].id
    CM.enter_command(buf)
    put(buf, "time.sleep(4)", 0)
    J.run_cell(buf)
    chk(lab2 .. ": the cell runs (precondition)", vim.wait(10000, function() return busy_cell(nb, back) end, 20))
    put(buf, "time.sleep(4)", 0)
    T.key("dd")
    chk(lab2 .. ": deleted (precondition)", nb:get_cell(back) == nil, dump(T.ids_now()))
    T.key("u")
    chk(lab2 .. ": back under a new id while its run is on (precondition)", #nb.cells == 4
        and nb.cells[1].id ~= back and busy_cell(nb, back), dump(T.ids_now()) .. " " .. dump(nb.cell_state))
    T.gate_answers(lab2 .. " [the run still on]")
    chk(lab2 .. ": the run ended (precondition)", backend_idle(nb))
    T.joins(lab2 .. " [the run ended]")
  end
  T.restart(L .. " [after a restart]")
end)

-- a queued cell deleted (e3 waits behind e2), a restart
deleted_case("queued", function(T)
  local L, buf, nb = T.L, T.buf, T.nb
  local lab = L .. " [dd]"
  CM.enter_command(buf)
  put(buf, "t0 = time.time()", 0)
  J.run_cell(buf)
  chk(lab .. ": e2 runs (precondition)", vim.wait(10000, function() return busy_cell(nb, "e2") end, 20))
  put(buf, "time.sleep(1)", 0)
  J.run_cell(buf)
  chk(lab .. ": e3 waits behind e2 (precondition)", vim.wait(5000, function()
    local st = nb.cell_state["e3"]
    return st ~= nil and st.exec_state == "queued"
  end, 20), dump(nb.cell_state["e3"]))
  put(buf, "time.sleep(1)", 0)
  T.key("dd")
  local st3 = nb.cell_state["e3"]
  chk(lab .. ": e3 is deleted while it waits, its state left queued (precondition)", nb:get_cell("e3") == nil
      and st3 ~= nil and st3.exec_state == "queued" and (st3.pending or 0) > 0, dump(T.ids_now()) .. " " .. dump(st3))
  T.release()
  chk(lab .. ": the runs ended (precondition)", backend_idle(nb))
  vim.wait(20000, function() return not busy_cell(nb, "e2") end, 50)
  T.joins(lab .. " [the runs ended]")
  T.restart(L .. " [after a restart]")
end)

vim.fn.delete(tmp, "rf")

if fails == 0 and #deferred > 0 then
  local f = assert(io.open(QUIET, "w"))
  f:write(("%d timing check(s) over their limit beside other sections: %s\n"):format(#deferred,
    table.concat(deferred, "; ")))
  f:close()
  io.write(("\n%d TIMING CHECK(S) DEFERRED: the suite runs this spec again alone\n"):format(#deferred))
  vim.cmd("qa!")
elseif fails == 0 then
  io.write("\nALL KERNEL-WAIT CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nKERNEL-WAIT: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
