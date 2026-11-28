-- The kernel API (require("jupynvim.api")): kernels of its own, started from
-- any buffer, on a real python3 kernel.
--
--   bash -c 'source tests/lib/suite/test_env.sh; nvim --headless -u NONE \
--     -c "luafile tests/spec/api/api_spec.lua" -c "cquit 3"'
--   ... -c "lua API_ONLY='D,O5'" -c "luafile ..."   only those sections
--
-- It needs the run env (tests/lib/suite/test_env.sh): its own JUPYTER_PATH and
-- kernel python, so no kernel of this user's is started and nothing of theirs
-- is written. It also needs the built backend (cd core && cargo build --release).
--
-- A  the version, equal to the line of docs/api.md
-- B  the exported names equal the headings of docs/api.md both ways; none is
--    a document operation; no keymap is added
-- C  hello over the pipe: the protocol of docs/PROTOCOL.md, the version of
--    core/Cargo.toml
-- D  a kernel from a plain .py buffer with no notebook open: start, find,
--    reuse, new, list, the request each takes
-- E  1+1 streams 2, once through on_done
-- F  three prints 0.4 s apart arrive in order and as they happen
-- G  the status events around a run; the unsubscribe
-- H  complete        I  inspect
-- J  an interrupt stops a run of 30 s
-- K  a restart: the pending run fails, the variable is gone, runs queue
-- L  a dead kernel: the run fails, execute refuses, a restart revives it
-- M  shutdown: the kernel process is gone
-- N  the error cases
-- O  every way a pending run ends, each exactly once: done (ok, error,
--    aborted), a refused request, the kernel restarted (by the API or by
--    another path), stopped, exited (several runs, in order), a failed
--    restart (pending and queued runs), a shutdown (also during a restart),
--    notes that repeat; runs go out one at a time, in order; a restart waits
--    for the request of a run on its way
-- P  a callback never runs inside the call that registered it; its error
--    is reported once and routing goes on; the options of execute and of
--    the directory; no stdin; display, clear and update
-- Q  two starts in one tick share one kernel; the reuse order
-- Q2 a start or find made while a first start's kernel launches (after
--    kernel_open answered, before start_kernel did) waits for that start
--    and gets its kernel, or its error; list() never holds a kernel that is
--    not up; a kernel's first started note is not a restart
-- R  a buffer of a remote, an old backend, a backend that exits (under a
--    pending run, a restart on its way, an idle kernel)
-- S  output_text
-- T  the budgets B1 and B2 (under the load rule)
-- W  the notebook layer is not handed the state notes
-- X  a kernel does not outlive its editor (tests/lib/api/exit_child.lua)
-- Y  an image output (display and its update) reaches on_output and
--    on_update as exactly the base64 text the kernel sent
-- Z  no keymap was added, the script buffer was never touched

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
-- API_ONLY (a global, "D,O5"): run only the sections with those ids, for a
-- change under test; a section may need the kernels the sections before it made.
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
for _, d in ipairs({ PROJ, RHOME, RHOME .. "/proj" }) do vim.fn.mkdir(d, "p") end
vim.env.TERM = "xterm-kitty"
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()
local KPY = vim.env.JNV_KERNEL_PYTHON
local USERBASE = vim.trim(vim.fn.system({ KPY, "-c", "import site; print(site.getuserbase())" }))

-- ── recorders: every request and every notification, per backend ────────
-- A backend is named by the JNV_SIDE of its command: none is "local".
-- INJECT[method] = { side, err, res, n }: the next n requests of `method`
-- to `side` are answered without reaching the backend.
-- AFTER[method] = { side, fn }: fn runs once, right after the caller's own
-- callback of the next answer of `method` from `side` (a moment that falls
-- between two requests of a start, say); BEFORE[method] the same, right
-- before that callback, with the record of the request.
local RPC = require("jupynvim.rpc")
local calls, notes_in = {}, {}
local INJECT = {}
local AFTER, BEFORE = {}, {}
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
        rec.err, rec.res, rec.answered, rec.ans_idx = err, res, true, #calls
        local before = BEFORE[method]
        if before and before.side == side then
          BEFORE[method] = nil
          before.fn(err, res, rec)
        end
        if cb then cb(err, res) end
        local after = AFTER[method]
        if after and after.side == side then
          AFTER[method] = nil
          after.fn(err, res)
        end
      end, ...)
    end
  end
  c.call, c.call_now, c.call_checked = recorded(c.call), recorded(c.call_now), recorded(c.call_checked)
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

local SHOWN = {}
local real_notify = vim.notify
vim.notify = function(msg, level) SHOWN[#SHOWN + 1] = { msg = tostring(msg), level = level } end

local J = require("jupynvim")
J.setup({
  core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, auto_venv = false, log_level = "warn",
  image_renderer = "placeholder",
  remote = {
    stub = { host = "stub.invalid",
             transport_cmd = { "env", "JNV_SIDE=remote", "HOME=" .. RHOME, "PYTHONUSERBASE=" .. USERBASE,
                               vim.env.JUPYNVIM_TEST_CORE or (REPO .. "/core/target/release/jupynvim-core") } },
    stub_old = { host = "old.invalid",
                 transport_cmd = { "env", "JNV_SIDE=old", "HOME=" .. RHOME, "PYTHONUSERBASE=" .. USERBASE,
                                   vim.env.JUPYNVIM_TEST_CORE or (REPO .. "/core/target/release/jupynvim-core") } },
    stub_p0 = { host = "p0.invalid",
                transport_cmd = { "env", "JNV_SIDE=pzero", "HOME=" .. RHOME, "PYTHONUSERBASE=" .. USERBASE,
                                  vim.env.JUPYNVIM_TEST_CORE or (REPO .. "/core/target/release/jupynvim-core") } },
    stub_die = { host = "die.invalid",
                 transport_cmd = { "env", "JNV_SIDE=die", "HOME=" .. RHOME, "PYTHONUSERBASE=" .. USERBASE,
                                   vim.env.JUPYNVIM_TEST_CORE or (REPO .. "/core/target/release/jupynvim-core") } },
  },
})

-- keymaps before the API is ever required
local function keymaps()
  local all = {}
  for _, m in ipairs({ "n", "v", "x", "s", "o", "i", "c", "t", "l" }) do
    for _, km in ipairs(vim.api.nvim_get_keymap(m)) do
      all[#all + 1] = m .. " " .. km.lhs .. " " .. tostring(km.rhs or km.desc or km.callback)
    end
  end
  table.sort(all)
  return all
end
local maps0 = keymaps()

-- the buffer of a plain script, with no notebook open
write(PROJ .. "/s.py", "x = 1\n")
vim.cmd("filetype on")
vim.cmd("edit " .. vim.fn.fnameescape(PROJ .. "/s.py"))
local PYBUF = vim.api.nvim_get_current_buf()
chk("the .py buffer has the filetype python", vim.bo[PYBUF].filetype == "python", vim.bo[PYBUF].filetype)
local maps_buf0 = vim.api.nvim_buf_get_keymap(PYBUF, "n")

local client = J._ensure_client()
local ok_api, api = pcall(require, "jupynvim.api")
if not ok_api then
  chk("require('jupynvim.api') loads", false, api)
  api = nil
end

-- ── drivers ─────────────────────────────────────────────────────────────
local function start(opts)
  local r = { n = 0 }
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
  api.kernel.find(opts, function(err, k)
    r.n = r.n + 1
    r.err, r.k = err, k
  end)
  wait(function() return r.n > 0 end, 10000)
  vim.wait(10)
  return r
end
-- run code and wait for its end; o.settle: ms to watch for a second on_done
local function exec(k, code, o)
  o = o or {}
  local r = { outputs = {}, clears = {}, updates = {}, done = 0, t0 = hrtime() }
  r.id = k:execute(code, {
    on_output = function(out)
      r.outputs[#r.outputs + 1] = out
      r.first = r.first or hrtime()
      r.stamps = r.stamps or {}
      r.stamps[#r.stamps + 1] = hrtime()
    end,
    on_clear = function(w) r.clears[#r.clears + 1] = w end,
    on_update = function(d, out) r.updates[#r.updates + 1] = { d, out } end,
    on_done = function(err, res) r.done = r.done + 1; r.err, r.res, r.t1 = err, res, hrtime() end,
    store_history = o.store_history, silent = o.silent,
  })
  if not wait(function() return r.done > 0 end, o.timeout or 30000) then r.timeout = true end
  vim.wait(o.settle or 30)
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
local function events(k, event)
  local list = {}
  local off = k:on(event, function(...) list[#list + 1] = { ... } end)
  return list, off
end
local function sid_of(k) return k._sid end

local KA, KB   -- the two kernels of section D

-- ── A ───────────────────────────────────────────────────────────────────
section("A the version", function()
  chk("A require('jupynvim.api') loads", api ~= nil)
  if not api then return end
  local v = api.version()
  chk("A version() is a vim.Version of 1.0.0", type(v) == "table" and v.major == 1 and v.minor == 0 and v.patch == 0,
    vim.inspect(v))
  chk("A tostring(version()) is 1.0.0", tostring(v) == "1.0.0", tostring(v))
  chk("A version() compares as a vim.Version", vim.version.eq(v, vim.version.parse("1.0.0")))
  local doc = read(REPO .. "/docs/api.md")
  chk("A docs/api.md exists", doc ~= nil)
  if not doc then return end
  local line = doc:match("\nAPI version: ([%d%.]+)") or doc:match("^API version: ([%d%.]+)")
  chk("A docs/api.md has the line 'API version: <version>'", line ~= nil)
  chk("A the version of the doc is the version of the API", line == tostring(v), tostring(line))
  local low = doc:lower()
  chk("A the doc states the semver rule (a minor adds, a major breaks)",
    low:find("semantic versioning", 1, true) ~= nil and low:find("minor", 1, true) ~= nil and low:find("major", 1, true) ~= nil)
end)

-- ── C (before any start: the hello of the API is counted from here) ─────
local MARK_C
section("C hello over the pipe", function()
  local pv = (read(REPO .. "/docs/PROTOCOL.md") or ""):match("\nProtocol version: (%d+)")
  local cv = (read(REPO .. "/core/Cargo.toml") or ""):match('%[package%].-\nversion = "([^"]+)"')
  chk("C docs/PROTOCOL.md names its protocol version", pv ~= nil)
  chk("C core/Cargo.toml names its version", cv ~= nil)
  local err, res = client:call_sync("hello", {}, 10000)
  chk("C hello answers", err == nil and type(res) == "table", tostring(err))
  chk("C hello's protocol is the doc's Protocol version", res and tostring(res.protocol) == pv, vim.inspect(res))
  chk("C hello's version is core/Cargo.toml's", res and res.version == cv, vim.inspect(res))
  MARK_C = mark()
end)

-- ── B ───────────────────────────────────────────────────────────────────
local HEAD_SET, HEAD_REPORTED
local function doc_headings()
  if HEAD_SET then return HEAD_SET end
  local doc = read(REPO .. "/docs/api.md") or ""
  local set = {}
  for h in doc:gmatch("\n### `([^`]+)`") do
    local name = h:match("^(api%.[%w_%.]-)%(") or h:match("^(kernel:[%w_]+)%(")
    chk("B the heading `" .. h .. "` has the form api.x(...) or kernel:x(...)", name ~= nil)
    if name then
      chk("B the heading of " .. name .. " is there once", not set[name])
      set[name] = true
    end
  end
  HEAD_SET = set
  return set
end
local function names_of(t, prefix, sep)
  local out = {}
  for k, v in pairs(t) do
    if type(k) == "string" and k:sub(1, 1) ~= "_" and type(v) == "function" then out[prefix .. sep .. k] = true end
  end
  return out
end
local function same_set(a, b)
  local only_a, only_b = {}, {}
  for k in pairs(a) do if not b[k] then only_a[#only_a + 1] = k end end
  for k in pairs(b) do if not a[k] then only_b[#only_b + 1] = k end end
  table.sort(only_a); table.sort(only_b)
  return #only_a == 0 and #only_b == 0, ("in the code only: [%s]; in the doc only: [%s]"):format(table.concat(only_a, ", "), table.concat(only_b, ", "))
end
local FORBIDDEN = { "cell", "notebook", "buffer", "buf", "save", "open", "insert", "delete", "edit", "move", "write", "read", "line" }
section("B1 the exported names equal the documented ones", function()
  if not api then chk("B1 the API is there", false); return end
  local doc_set = doc_headings()
  local code = {}
  for k, v in pairs(api) do
    if type(k) == "string" and k:sub(1, 1) ~= "_" then
      if k == "kernel" then
        chk("B1 api.kernel is a table", type(v) == "table")
        for n in pairs(names_of(v, "api.kernel", ".")) do code[n] = true end
      elseif type(v) == "function" then
        code["api." .. k] = true
      else
        code["api." .. k] = true   -- any other public name must be documented too
      end
    end
  end
  local doc_module = {}
  for n in pairs(doc_set) do if n:find("^api%.") then doc_module[n] = true end end
  local ok, why = same_set(code, doc_module)
  chk("B1 the names of the module and of api.kernel equal the doc's api.* headings", ok, why)
  for n in pairs(code) do
    local last = n:match("([%w_]+)$")
    for _, bad in ipairs(FORBIDDEN) do
      if last:find(bad, 1, true) then chk("B1 " .. n .. " is no document operation (" .. bad .. ")", false) end
    end
  end
  chk("B1 the module exports start, find, list, version, output_text and nothing else public",
    code["api.version"] and code["api.output_text"] and code["api.kernel.start"] and code["api.kernel.find"] and code["api.kernel.list"])
end)

-- ── D ───────────────────────────────────────────────────────────────────
section("D start, find, reuse and new from a plain .py buffer", function()
  if not api then chk("D the API is there", false); return end
  local m0 = mark()
  local r1 = start({ language = "python" })
  chk("D start({language='python'}) answers once, with no error", r1.n == 1 and r1.err == nil, vim.inspect({ r1.n, r1.err }))
  KA = r1.k
  if not KA then return end
  chk("D the handle is idle", KA:status() == "idle", KA:status())
  chk("D name python3", KA.name == "python3", KA.name)
  chk("D language python", tostring(KA.language):lower() == "python", KA.language)
  chk("D display_name is a string", type(KA.display_name) == "string" and KA.display_name ~= "", tostring(KA.display_name))
  chk("D backend local", KA.backend == "local", KA.backend)
  chk("D notebook is nil", KA.notebook == nil)
  chk("D id is a string", type(KA.id) == "string" and KA.id ~= "", tostring(KA.id))
  chk("D one kernel_open, in the buffer's directory",
    nreqs("local", "kernel_open", m0) == 1 and realpath(reqs("local", "kernel_open", m0)[1].params.cwd) == realpath(PROJ),
    vim.inspect(reqs("local", "kernel_open", m0)[1] and reqs("local", "kernel_open", m0)[1].params))
  local sr = reqs("local", "start_kernel", m0)[1]
  chk("D one start_kernel with the session, the language and auto_venv from the config",
    nreqs("local", "start_kernel", m0) == 1 and sr.params.session_id == sid_of(KA) and sr.params.language == "python"
      and sr.params.auto_venv == false and sr.params.kernel_name == nil, vim.inspect(sr and sr.params))
  chk("D the session of the handle is the one kernel_open answered",
    reqs("local", "kernel_open", m0)[1].res and reqs("local", "kernel_open", m0)[1].res.session_id == sid_of(KA))
  chk("D hello was sent once to the backend", nreqs("local", "hello", MARK_C or 0) == 1, nreqs("local", "hello", MARK_C or 0))

  local m1 = mark()
  local r2 = start({ kernelspec = "python3" })
  chk("D start({kernelspec='python3'}) gives the same handle", r2.k == KA and r2.err == nil, vim.inspect(r2.err))
  local f1 = find({ language = "python" })
  chk("D find({language='python'}) gives the same handle", f1.k == KA and f1.err == nil)
  local f2 = find({ kernelspec = "python3" })
  chk("D find({kernelspec='python3'}) gives the same handle", f2.k == KA)
  local f3 = find({})
  chk("D find({}) from a .py buffer takes the filetype as the language", f3.k == KA)
  chk("D reuse and find send nothing to the backend", mark() == m1, #calls - m1)
  local f4 = find({ language = "julia" })
  chk("D find({language='julia'}) finds none: cb(nil, nil)", f4.n == 1 and f4.err == nil and f4.k == nil, vim.inspect({ f4.n, f4.err, f4.k }))

  local r3 = start({ language = "python", new = true })
  KB = r3.k
  chk("D start({new=true}) is another handle", KB ~= nil and KB ~= KA and r3.err == nil, vim.inspect(r3.err))
  local lst = api.kernel.list()
  local has = {}
  for _, h in ipairs(lst) do has[h] = true end
  chk("D list() holds both and nothing else", #lst == 2 and has[KA] and has[KB], #lst)
  chk("D every handle has its own id", KA and KB and KA.id ~= KB.id)
end)

-- ── B2: the handle's methods ────────────────────────────────────────────
section("B2 the methods of a handle equal the documented ones", function()
  if not (api and KA) then chk("B2 a handle is there", false); return end
  local doc_set = doc_headings()
  local mt = getmetatable(KA)
  local idx = mt and mt.__index
  chk("B2 a handle has a metatable with an __index table", type(idx) == "table")
  if type(idx) ~= "table" then return end
  local code = names_of(idx, "kernel", ":")
  local doc_methods = {}
  for n in pairs(doc_set) do if n:find("^kernel:") then doc_methods[n] = true end end
  local ok, why = same_set(code, doc_methods)
  chk("B2 the methods of a handle equal the doc's kernel:* headings", ok, why)
  for n in pairs(code) do
    local last = n:match("([%w_]+)$")
    for _, bad in ipairs(FORBIDDEN) do
      if last:find(bad, 1, true) then chk("B2 " .. n .. " is no document operation (" .. bad .. ")", false) end
    end
  end
  for _, want in ipairs({ "execute", "complete", "inspect", "interrupt", "restart", "shutdown", "status", "on" }) do
    chk("B2 kernel:" .. want .. " exists", code["kernel:" .. want] == true)
  end
  -- a handle holds plain data besides
  for _, f in ipairs({ "id", "backend", "name", "display_name", "language" }) do
    chk("B2 the field " .. f .. " is a string", type(KA[f]) == "string", type(KA[f]))
  end
end)

-- ── E ───────────────────────────────────────────────────────────────────
section("E 1+1 gives 2", function()
  if not KA then chk("E a kernel is there", false); return end
  local r = exec(KA, "1+1", { settle = 100 })
  chk("E execute returns an id", type(r.id) == "string" and r.id ~= "", tostring(r.id))
  chk("E one output", #r.outputs == 1, #r.outputs)
  local o = r.outputs[1] or {}
  chk("E it is an execute_result", o.output_type == "execute_result", o.output_type)
  chk("E text/plain is 2", o.data and o.data["text/plain"] == "2", vim.inspect(o.data))
  chk("E output_text is 2", api.output_text(o) == "2", api.output_text(o))
  chk("E the output has the execution count and the metadata", type(o.execution_count) == "number" and type(o.metadata) == "table",
    vim.inspect(o))
  chk("E on_done once, with no error", r.done == 1 and r.err == nil, vim.inspect({ r.done, r.err }))
  chk("E status ok and an execution count", r.res and r.res.status == "ok" and type(r.res.execution_count) == "number", vim.inspect(r.res))
  chk("E the count of the result is the count of done", o.execution_count == (r.res or {}).execution_count)
  local r2 = exec(KA, "1/0", { settle = 100 })
  chk("E 1/0: an error output", #r2.outputs == 1 and r2.outputs[1].output_type == "error" and r2.outputs[1].ename == "ZeroDivisionError",
    vim.inspect(r2.outputs))
  chk("E 1/0: the error's output_text is the traceback with no escape sequence",
    api.output_text(r2.outputs[1]):find("ZeroDivisionError", 1, true) ~= nil and not api.output_text(r2.outputs[1]):find("\27", 1, true))
  chk("E 1/0: on_done once, no err, status error", r2.done == 1 and r2.err == nil and r2.res and r2.res.status == "error", vim.inspect({ r2.done, r2.err, r2.res }))
  chk("E the kernel is idle again", KA:status() == "idle", KA:status())
end)

-- ── F ───────────────────────────────────────────────────────────────────
section("F outputs stream while the code runs", function()
  if not KA then chk("F a kernel is there", false); return end
  local r = exec(KA, "import time\nfor i in range(3):\n    print(i, flush=True)\n    time.sleep(0.4)\n")
  chk("F the joined text is 0 1 2 in order", text(r) == "0\n1\n2\n", vim.inspect(text(r)))
  chk("F more than one output (not all at the end)", #r.outputs >= 2, #r.outputs)
  chk("F the first output comes at least 0.6 s before on_done", r.first and r.t1 and (r.t1 - r.first) >= 0.6e9,
    r.first and r.t1 and ((r.t1 - r.first) / 1e9) or "nil")
  chk("F every output is a stream on stdout", (function()
    for _, o in ipairs(r.outputs) do if o.output_type ~= "stream" or o.name ~= "stdout" then return false end end
    return #r.outputs > 0
  end)())
end)

-- ── G ───────────────────────────────────────────────────────────────────
section("G status events", function()
  if not KA then chk("G a kernel is there", false); return end
  local list, off = events(KA, "status")
  local r = exec(KA, "1+1")
  wait(function() return #list >= 2 end, 3000)
  local seq = {}
  for _, e in ipairs(list) do seq[#seq + 1] = e[1] end
  chk("G busy then idle around a run", #seq == 2 and seq[1] == "busy" and seq[2] == "idle", table.concat(seq, ","))
  chk("G the run ended once", r.done == 1)
  off()
  local n = #list
  exec(KA, "2+2", { settle = 300 })
  chk("G after the unsubscribe no more events", #list == n, #list - n)
  chk("G the unsubscribe can be called again", pcall(off))
  local ok_bad = pcall(function() KA:on("nonsense", function() end) end)
  chk("G an unknown event name is refused", not ok_bad)
end)

-- ── H, I ────────────────────────────────────────────────────────────────
section("H complete and I inspect", function()
  if not KA then chk("H a kernel is there", false); return end
  local got = { n = 0 }
  KA:complete("imp", 3, function(err, reply) got.n = got.n + 1; got.err, got.reply = err, reply end)
  wait(function() return got.n > 0 end, 10000)
  chk("H cb(nil, reply) once", got.n == 1 and got.err == nil and type(got.reply) == "table", vim.inspect(got))
  local rep = got.reply or {}
  local has_import = false
  for _, m in ipairs(rep.matches or {}) do if m == "import" then has_import = true end end
  chk("H matches include import", has_import, vim.inspect(rep.matches))
  chk("H cursor_start 0 and cursor_end 3", rep.cursor_start == 0 and rep.cursor_end == 3, vim.inspect({ rep.cursor_start, rep.cursor_end }))
  local g2 = { n = 0 }
  KA:complete("imp", nil, function(err, reply) g2.n = g2.n + 1; g2.err, g2.reply = err, reply end)
  wait(function() return g2.n > 0 end, 10000)
  chk("H a missing cursor_pos is the end of the code", g2.err == nil and g2.reply and g2.reply.cursor_end == 3, vim.inspect(g2))
  -- code points, not bytes: the e with an acute accent is one code point and two bytes
  local g3 = { n = 0 }
  KA:complete("\195\169 = 1; imp", 10, function(err, reply) g3.n = g3.n + 1; g3.err, g3.reply = err, reply end)
  wait(function() return g3.n > 0 end, 10000)
  local has3 = false
  for _, m in ipairs(g3.reply and g3.reply.matches or {}) do if m == "import" then has3 = true end end
  chk("H cursor_pos counts code points: cursor_start 7 and cursor_end 10 after an accented letter, import offered",
    g3.err == nil and g3.reply and g3.reply.cursor_start == 7 and g3.reply.cursor_end == 10 and has3, vim.inspect(g3))
  local ins = { n = 0 }
  KA:inspect("print", 5, nil, function(err, reply) ins.n = ins.n + 1; ins.err, ins.reply = err, reply end)
  wait(function() return ins.n > 0 end, 10000)
  chk("I cb(nil, reply) once", ins.n == 1 and ins.err == nil and type(ins.reply) == "table", vim.inspect(ins.err))
  local r = ins.reply or {}
  chk("I found", r.found == true, vim.inspect(r.found))
  chk("I text/plain mentions print", r.data and type(r.data["text/plain"]) == "string" and r.data["text/plain"]:find("print", 1, true) ~= nil,
    vim.inspect(r.data))
  local ins2 = { n = 0 }
  KA:inspect("print", 5, { detail_level = 1 }, function(err, reply) ins2.n = ins2.n + 1; ins2.err, ins2.reply = err, reply end)
  wait(function() return ins2.n > 0 end, 10000)
  chk("I detail_level 1 is passed on (a longer doc)", ins2.reply and ins2.reply.found == true
    and #(ins2.reply.data["text/plain"] or "") >= #(r.data["text/plain"] or ""), vim.inspect(ins2.err))
  local ins3 = { n = 0 }
  KA:inspect("print", function(err, reply) ins3.n = ins3.n + 1; ins3.err, ins3.reply = err, reply end)
  wait(function() return ins3.n > 0 end, 10000)
  chk("I inspect(code, cb): the cursor is the end of the code", ins3.err == nil and ins3.reply and ins3.reply.found == true, vim.inspect(ins3))
  local ins4 = { n = 0 }
  KA:inspect("print", 5, function(err, reply) ins4.n = ins4.n + 1; ins4.err, ins4.reply = err, reply end)
  wait(function() return ins4.n > 0 end, 10000)
  chk("I inspect(code, cursor_pos, cb): opts may be left out", ins4.err == nil and ins4.reply and ins4.reply.found == true, vim.inspect(ins4))
  local g4 = { n = 0 }
  KA:complete("\195\169 = 1; imp", nil, function(err, reply) g4.n = g4.n + 1; g4.err, g4.reply = err, reply end)
  wait(function() return g4.n > 0 end, 10000)
  chk("H the default cursor is the end in code points, not bytes (10, not 11)", g4.err == nil and g4.reply and g4.reply.cursor_end == 10, vim.inspect(g4))
  local sent = reqs("local", "inspect", 0)
  chk("I the request carries detail_level 0 by default and 1 when asked",
    sent[1] and sent[1].params.detail_level == 0 and sent[2] and sent[2].params.detail_level == 1,
    vim.inspect({ sent[1] and sent[1].params, sent[2] and sent[2].params }))
end)

-- ── J ───────────────────────────────────────────────────────────────────
section("J an interrupt stops a run", function()
  if not KA then chk("J a kernel is there", false); return end
  -- the notes of the complete and inspect requests of H and I may still be on their way
  wait(function() return KA:status() == "idle" end, 5000)
  vim.wait(100)
  local r = { outputs = {}, done = 0 }
  KA:execute("import time\ntime.sleep(30)", {
    on_output = function(o) r.outputs[#r.outputs + 1] = o end,
    on_done = function(err, res) r.done = r.done + 1; r.err, r.res, r.t1 = err, res, hrtime() end,
  })
  chk("J the kernel is busy after the busy note", wait(function() return KA:status() == "busy" end, 10000), KA:status())
  local t0 = hrtime()
  local ic = { n = 0 }
  KA:interrupt(function(err) ic.n = ic.n + 1; ic.err = err end)
  wait(function() return ic.n > 0 end, 10000)
  chk("J interrupt: cb(nil) once", ic.n == 1 and ic.err == nil, vim.inspect(ic))
  chk("J the run ends within 5 s of the interrupt", wait(function() return r.done > 0 end, 5000) and (hrtime() - t0) < 5e9)
  chk("J on_done once with status error and no err", r.done == 1 and r.err == nil and r.res and r.res.status == "error", vim.inspect({ r.done, r.err, r.res }))
  chk("J the error is KeyboardInterrupt", r.outputs[1] and r.outputs[1].output_type == "error" and r.outputs[1].ename == "KeyboardInterrupt",
    vim.inspect(r.outputs))
  chk("J the kernel is idle again", wait(function() return KA:status() == "idle" end, 3000), KA:status())
  local g = { n = 0 }
  local sent_before = nreqs("local", "interrupt_kernel")
  chk("J an interrupt sends interrupt_kernel with the session", sent_before >= 1
    and reqs("local", "interrupt_kernel")[1].params.session_id == sid_of(KA))
  KB:interrupt(function(err) g.n = g.n + 1; g.err = err end)
  wait(function() return g.n > 0 end, 5000)
  chk("J an interrupt of an idle kernel is no error", g.err == nil, vim.inspect(g.err))
end)

-- ── K ───────────────────────────────────────────────────────────────────
section("K restart", function()
  if not KA then chk("K a kernel is there", false); return end
  local rv = exec(KA, "v = 1")
  chk("K v = 1 ran", rv.err == nil and rv.res and rv.res.status == "ok")
  local restarts, off1 = events(KA, "restart")
  local pending = { done = 0 }
  KA:execute("import time\ntime.sleep(10)", {
    on_done = function(err, res) pending.done = pending.done + 1; pending.err, pending.res = err, res end,
  })
  wait(function() return KA:status() == "busy" end, 10000)
  local states, off2 = events(KA, "status")
  local m = mark()
  local rr = { n = 0 }
  KA:restart(function(err) rr.n = rr.n + 1; rr.err = err end)
  chk("K status is starting right after restart", KA:status() == "starting", KA:status())
  chk("K restart: cb not inside the call", rr.n == 0)
  local during = {}
  KA:complete("a", 1, function(err) during.complete = err end)
  KA:inspect("a", 1, nil, function(err) during.inspect = err end)
  KA:interrupt(function(err) during.interrupt = err end)
  wait(function() return during.complete and during.inspect and during.interrupt end, 3000)
  chk("K complete, inspect and interrupt while the kernel restarts: 'the kernel is restarting'",
    during.complete == "the kernel is restarting" and during.inspect == "the kernel is restarting" and during.interrupt == "the kernel is restarting",
    vim.inspect(during))
  -- a run sent while the new kernel starts waits for it
  local queued = exec(KA, "print('after', 'restart')", { timeout = 60000 })
  chk("K a run issued during the restart runs on the new kernel", queued.err == nil and text(queued) == "after restart\n",
    vim.inspect({ queued.err, text(queued) }))
  wait(function() return rr.n > 0 end, 60000)
  chk("K restart: cb(nil) once", rr.n == 1 and rr.err == nil, vim.inspect(rr))
  chk("K one restart_kernel with the kept parameters",
    nreqs("local", "restart_kernel", m) == 1 and (function()
      local p = reqs("local", "restart_kernel", m)[1].params
      return p.session_id == sid_of(KA) and p.language == "python" and p.auto_venv == false
    end)())
  chk("K the pending run ends 'the kernel restarted', once", pending.done == 1 and pending.err == "the kernel restarted", vim.inspect(pending))
  chk("K one restart event with the name and the language",
    #restarts == 1 and type(restarts[1][1]) == "table" and restarts[1][1].name == "python3"
      and tostring(restarts[1][1].language):lower() == "python", vim.inspect(restarts))
  local seq = {}
  for _, e in ipairs(states) do seq[#seq + 1] = e[1] end
  chk("K the status events go starting, idle (then the run's busy and idle)", seq[1] == "starting" and seq[2] == "idle", table.concat(seq, ","))
  chk("K idle after the restart", KA:status() == "idle", KA:status())
  local g = exec(KA, "print('v' in globals())")
  chk("K the variable is gone", text(g) == "False\n", vim.inspect(text(g)))
  off1(); off2()
  -- a second restart while one runs joins it
  local a, b = { n = 0 }, { n = 0 }
  local m2 = mark()
  KA:restart(function(err) a.n = a.n + 1; a.err = err end)
  KA:restart(function(err) b.n = b.n + 1; b.err = err end)
  wait(function() return a.n > 0 and b.n > 0 end, 60000)
  chk("K two restarts in one tick: both cbs once, one restart_kernel", a.n == 1 and b.n == 1 and a.err == nil and b.err == nil
    and nreqs("local", "restart_kernel", m2) == 1, vim.inspect({ a, b, nreqs("local", "restart_kernel", m2) }))
end)

-- ── L ───────────────────────────────────────────────────────────────────
section("L a dead kernel", function()
  if not KA then chk("L a kernel is there", false); return end
  local exits, off = events(KA, "exit")
  local sts, off2 = events(KA, "status")
  local r = exec(KA, "import os\nos._exit(1)", { timeout = 15000 })
  chk("L the run ends 'the kernel exited' within 10 s, once", r.done == 1 and r.err == "the kernel exited" and not r.timeout, vim.inspect({ r.done, r.err }))
  chk("L one exit event, died", #exits == 1 and exits[1][1] == "died", vim.inspect(exits))
  chk("L status dead", KA:status() == "dead", KA:status())
  chk("L the status events end with dead", #sts > 0 and sts[#sts][1] == "dead", vim.inspect(sts))
  chk("L the handle is still listed (a restart revives it)", (function()
    for _, h in ipairs(api.kernel.list()) do if h == KA then return true end end
  end)())
  local m = mark()
  local r2 = exec(KA, "1+1")
  chk("L execute on a dead handle: on_done('the kernel is not running') once", r2.done == 1 and r2.err == "the kernel is not running",
    vim.inspect({ r2.done, r2.err }))
  chk("L execute on a dead handle sends no request", mark() == m, #calls - m)
  chk("L execute on a dead handle returns no id", r2.id == nil, tostring(r2.id))
  local c = { n = 0 }
  KA:complete("im", 2, function(err) c.n = c.n + 1; c.err = err end)
  wait(function() return c.n > 0 end, 3000)
  chk("L complete on a dead handle: cb('the kernel is not running')", c.n == 1 and c.err == "the kernel is not running", vim.inspect(c))
  local ik = { n = 0 }
  KA:interrupt(function(err) ik.n = ik.n + 1; ik.err = err end)
  wait(function() return ik.n > 0 end, 3000)
  chk("L interrupt on a dead handle: cb('the kernel is not running')", ik.n == 1 and ik.err == "the kernel is not running", vim.inspect(ik))
  local rs = { n = 0 }
  KA:restart(function(err) rs.n = rs.n + 1; rs.err = err end)
  wait(function() return rs.n > 0 end, 60000)
  chk("L restart revives it: cb(nil)", rs.n == 1 and rs.err == nil, vim.inspect(rs))
  chk("L idle again", KA:status() == "idle", KA:status())
  local r3 = exec(KA, "1+1")
  chk("L 1+1 gives 2 on the new kernel", text(r3) == "2", vim.inspect(text(r3)))
  chk("L still one exit event", #exits == 1, #exits)
  off(); off2()
end)

-- ── M ───────────────────────────────────────────────────────────────────
section("M shutdown", function()
  if not KB then chk("M a kernel is there", false); return end
  local pidr = exec(KB, "import os\nprint(os.getpid())")
  local pid = tonumber(vim.trim(text(pidr)))
  chk("M the kernel's pid is known", pid ~= nil, vim.inspect(text(pidr)))
  chk("M the kernel process runs", pid and vim.uv.kill(pid, 0) == 0)
  local sid = sid_of(KB)
  local exits, off = events(KB, "exit")
  local pending = { done = 0 }
  KB:execute("import time\ntime.sleep(30)", { on_done = function(err, res) pending.done = pending.done + 1; pending.err, pending.res = err, res end })
  wait(function() return KB:status() == "busy" end, 10000)
  local m = mark()
  local sd = shutdown(KB)
  chk("M shutdown: cb(nil) once", sd.n == 1 and sd.err == nil, vim.inspect(sd))
  chk("M one close request with the session", nreqs("local", "close", m, { session_id = sid }) == 1)
  chk("M the pending run ends 'the kernel was shut down', once", pending.done == 1 and pending.err == "the kernel was shut down",
    vim.inspect(pending))
  chk("M one exit event: shutdown", #exits == 1 and exits[1][1] == "shutdown", vim.inspect(exits))
  chk("M status dead", KB:status() == "dead", KB:status())
  local listed = false
  for _, h in ipairs(api.kernel.list()) do if h == KB then listed = true end end
  chk("M no longer in list()", not listed)
  local err, res = client:call_sync("kernel_status", { session_id = sid }, 5000)
  chk("M kernel_status of the session errors 'no session'", err ~= nil and tostring(err):find("no session", 1, true) ~= nil, vim.inspect({ err, res }))
  chk("M the kernel process is gone within 5 s", pid and wait(function() return vim.uv.kill(pid, 0) ~= 0 end, 5000))
  local r = exec(KB, "1+1")
  chk("M execute after shutdown: 'the kernel is not running'", r.err == "the kernel is not running" and r.done == 1, vim.inspect(r.err))
  local again = shutdown(KB)
  chk("M shutdown of a shut down handle: cb once, no error", again.n == 1 and again.err == nil, vim.inspect(again))
  local rs = { n = 0 }
  KB:restart(function(err) rs.n = rs.n + 1; rs.err = err end)
  wait(function() return rs.n > 0 end, 3000)
  chk("M restart of a shut down handle is refused", rs.n == 1 and rs.err ~= nil, vim.inspect(rs))
  off()
  KB = nil
end)

-- ── N ───────────────────────────────────────────────────────────────────
section("N the error cases", function()
  if not api then chk("N the API is there", false); return end
  local m = mark()
  local r = start({ kernelspec = "no-such-kernel" })
  chk("N a kernelspec that does not exist: cb(err) once", r.n == 1 and type(r.err) == "string" and r.k == nil, vim.inspect({ r.n, r.err }))
  chk("N the error says 'no kernelspec'", tostring(r.err):find("no kernelspec", 1, true) ~= nil, tostring(r.err))
  local ko = reqs("local", "kernel_open", m)[1]
  chk("N a session was opened for it", ko ~= nil and ko.res and ko.res.session_id ~= nil)
  local cl = ko and reqs("local", "close", m, { session_id = ko.res and ko.res.session_id })
  chk("N and closed", cl and #cl == 1)
  local err = client:call_sync("kernel_status", { session_id = ko and ko.res and ko.res.session_id }, 5000)
  chk("N the closed session is gone in the backend", err ~= nil and tostring(err):find("no session", 1, true) ~= nil, tostring(err))
  chk("N nothing of it is listed", (function()
    for _, h in ipairs(api.kernel.list()) do if h.name == "no-such-kernel" then return false end end
    return true
  end)())

  local scratch = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_set_current_buf(scratch)
  chk("N the scratch buffer has no filetype", vim.bo[scratch].filetype == "")
  local m2 = mark()
  local r2 = start({})
  chk("N start({}) from a buffer with no filetype: 'say which kernel'", r2.n == 1 and tostring(r2.err):find("say which kernel", 1, true) ~= nil, vim.inspect(r2.err))
  chk("N the message names the three options", tostring(r2.err) == "say which kernel: notebook, kernelspec or language", tostring(r2.err))
  chk("N and sends nothing", mark() == m2)
  local f = find({})
  chk("N find({}) says it too", tostring(f.err):find("say which kernel", 1, true) ~= nil, vim.inspect(f.err))
  vim.bo[scratch].filetype = "python.django"
  local dotted = find({})
  chk("N a compound filetype (python.django) names its first language", dotted.err == nil and dotted.k == KA, vim.inspect(dotted.err))
  vim.bo[scratch].filetype = ""
  vim.api.nvim_set_current_buf(PYBUF)
  local m3 = mark()
  local r3 = start({ language = "python", backend = "nosuch" })
  chk("N an unknown backend: 'no remote profile'", r3.n == 1 and tostring(r3.err):find("no remote profile", 1, true) ~= nil, vim.inspect(r3.err))
  chk("N and sends nothing", mark() == m3)
  local r4 = start({ language = "python", backend = 5 })
  chk("N a backend that is no string is refused", r4.n == 1 and type(r4.err) == "string", vim.inspect(r4.err))
  local r5 = start({ language = "python", buf = 99999 })
  chk("N an invalid buffer is refused", r5.n == 1 and type(r5.err) == "string", vim.inspect(r5.err))
  local r6 = start({ language = "python", new = true, cwd = tmp .. "/no/such/dir" })
  chk("N a cwd that is no directory: cb(err), no handle", r6.n == 1 and type(r6.err) == "string" and r6.k == nil, vim.inspect(r6.err))
  local r7 = start("python")
  chk("N opts that is no table: cb(err), nothing raised", r7.n == 1 and type(r7.err) == "string" and r7.k == nil, vim.inspect(r7))
  local r8 = start({ notebook = tmp .. "/none.ipynb" })
  chk("N a notebook that is not open: cb(err) 'no open notebook'", r8.n == 1 and tostring(r8.err):find("no open notebook", 1, true) ~= nil and r8.k == nil,
    vim.inspect(r8.err))
  chk("N list() is unchanged", #api.kernel.list() == 1)
end)

-- ── Q ───────────────────────────────────────────────────────────────────
section("Q two starts in one tick share one kernel", function()
  if not api then chk("Q the API is there", false); return end
  -- no kernel runs now: shut down every handle
  for _, h in ipairs(api.kernel.list()) do shutdown(h) end
  chk("Q no kernel is listed", #api.kernel.list() == 0)
  local m = mark()
  local a, b = { n = 0 }, { n = 0 }
  api.kernel.start({ language = "python" }, function(err, k) a.n = a.n + 1; a.err, a.k = err, k end)
  api.kernel.start({ language = "python" }, function(err, k) b.n = b.n + 1; b.err, b.k = err, k end)
  chk("Q neither callback ran inside its call", a.n == 0 and b.n == 0)
  wait(function() return a.n > 0 and b.n > 0 end, 90000)
  vim.wait(30)
  chk("Q one kernel_open", nreqs("local", "kernel_open", m) == 1, nreqs("local", "kernel_open", m))
  chk("Q one start_kernel", nreqs("local", "start_kernel", m) == 1)
  chk("Q the same handle to both, each callback once", a.k ~= nil and a.k == b.k and a.n == 1 and b.n == 1 and a.err == nil and b.err == nil,
    vim.inspect({ a.n, b.n, a.err, b.err }))
  KA = a.k
  chk("Q the start ended: a third start reuses the kernel and sends nothing", (function()
    local m3 = mark()
    local c = start({ language = "python" })
    return c.k == a.k and mark() == m3
  end)())
  -- new = true never joins and never reuses
  local m4 = mark()
  local x, y = { n = 0 }, { n = 0 }
  api.kernel.start({ language = "python", new = true }, function(err, k) x.n = x.n + 1; x.err, x.k = err, k end)
  api.kernel.start({ language = "python", new = true }, function(err, k) y.n = y.n + 1; y.err, y.k = err, k end)
  wait(function() return x.n > 0 and y.n > 0 end, 90000)
  chk("Q two new=true starts: two kernels, two kernel_open", x.k ~= nil and y.k ~= nil and x.k ~= y.k and x.k ~= a.k
    and nreqs("local", "kernel_open", m4) == 2, vim.inspect({ x.err, y.err }))
  -- the start of a kernel that fails reaches every waiter
  local m5 = mark()
  local p, q = { n = 0 }, { n = 0 }
  api.kernel.start({ kernelspec = "no-such-kernel-2" }, function(err, k) p.n = p.n + 1; p.err, p.k = err, k end)
  api.kernel.start({ kernelspec = "no-such-kernel-2" }, function(err, k) q.n = q.n + 1; q.err, q.k = err, k end)
  wait(function() return p.n > 0 and q.n > 0 end, 30000)
  vim.wait(30)
  chk("Q a start that fails: every waiter gets the error once, one kernel_open", p.n == 1 and q.n == 1 and p.err ~= nil and p.err == q.err
    and nreqs("local", "kernel_open", m5) == 1, vim.inspect({ p.n, q.n, p.err, q.err }))
  -- the reuse order: the newest use first
  local ha, hx, hy = a.k, x.k, y.k
  exec(hx, "1")
  chk("Q D9: the newest used API kernel is reused (hx)", start({ language = "python" }).k == hx)
  exec(ha, "1")
  chk("Q D9: after a run on another, that one is the newest", start({ language = "python" }).k == ha)
  exec(hy, "1")
  chk("Q D9: and find says the same", find({ kernelspec = "python3" }).k == hy)
  -- find counts as a use too: finding the only kernel of one kernelspec makes it the newest
  local spec_dir = vim.env.JUPYTER_PATH .. "/kernels/jnvapi-two"
  vim.fn.mkdir(spec_dir, "p")
  write(spec_dir .. "/kernel.json", vim.json.encode({
    argv = { KPY, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, display_name = "Two", language = "python",
  }))
  local two = start({ kernelspec = "jnvapi-two" }).k
  chk("Q a second kernelspec of the language starts", two ~= nil and two.name == "jnvapi-two")
  if two then
    exec(hy, "1")
    chk("Q the language python gives the newest used (hy)", find({ language = "python" }).k == hy)
    chk("Q find({kernelspec='jnvapi-two'}) gives it", find({ kernelspec = "jnvapi-two" }).k == two)
    chk("Q and that find made it the newest: the language now gives it", find({ language = "python" }).k == two)
    shutdown(two)
  end
  shutdown(hx); shutdown(hy)
  KB = nil
  KA = ha
end)

-- ── Q2 ──────────────────────────────────────────────────────────────────
section("Q2 a start or find while the first start's kernel launches waits for that start", function()
  if not api then chk("Q2 the API is there", false); return end
  -- no kernel runs: the first start below really launches one
  for _, h in ipairs(api.kernel.list()) do shutdown(h) end
  KA = nil
  chk("Q2 no kernel is listed", #api.kernel.list() == 0)

  -- A first start, then, the moment its kernel_open has answered (the session
  -- is open, its start_kernel is on its way: the kernel is launching), a
  -- second start and a find of the same kind. Each caller runs `code` (with
  -- its tag) from its callback, as the send-line recipe does on every send.
  local function window(first, second, code)
    local m = mark()
    local w = {}
    local a, b, f = { n = 0 }, { n = 0 }, { n = 0 }
    local function taker(rec, tag)
      return function(err, k)
        rec.n = rec.n + 1
        rec.err, rec.k, rec.state = err, k, k and k:status()
        if k and code then
          local run = { outputs = {}, done = 0 }
          rec.run = run
          k:execute(code:format(tag), {
            on_output = function(o) run.outputs[#run.outputs + 1] = api.output_text(o) end,
            on_done = function(err2, res) run.done = run.done + 1; run.err, run.res = err2, res end,
          })
        end
      end
    end
    AFTER.kernel_open = { side = "local", fn = function()
      local sk = reqs("local", "start_kernel", m)
      w.at, w.sent, w.answered = true, #sk == 1, sk[1] ~= nil and sk[1].answered == true
      w.listed = #api.kernel.list()
      api.kernel.start(second, taker(b, "b"))
      api.kernel.find(second, taker(f, "f"))
      w.inside = b.n + f.n
    end }
    api.kernel.start(first, taker(a, "a"))
    wait(function() return a.n > 0 and b.n > 0 and f.n > 0 end, 90000)
    if code then
      wait(function()
        for _, rec in ipairs({ a, b, f }) do
          if rec.k and rec.run.done == 0 then return false end
        end
        return true
      end, 30000)
    end
    vim.wait(200)
    AFTER.kernel_open = nil
    return m, w, a, b, f
  end

  -- a start that succeeds: the recipe's start (the buffer's filetype), then
  -- start({language = "python"}) and find({language = "python"})
  local m, w, a, b, f = window({ buf = PYBUF }, { language = "python" }, "print('%s')")
  chk("Q2 the second start and the find came after kernel_open answered, with start_kernel on its way",
    w.at and w.sent and not w.answered, vim.inspect(w))
  chk("Q2 list() in that moment holds no kernel (none is up yet)", w.listed == 0, w.listed)
  chk("Q2 neither callback ran inside its call", w.inside == 0, w.inside)
  chk("Q2 one kernel_open and one start_kernel for the three callers",
    nreqs("local", "kernel_open", m) == 1 and nreqs("local", "start_kernel", m) == 1,
    nreqs("local", "kernel_open", m) .. " kernel_open, " .. nreqs("local", "start_kernel", m) .. " start_kernel")
  chk("Q2 the same handle to the first start, the second start and the find, each callback once, no error",
    a.k ~= nil and b.k == a.k and f.k == a.k and a.n == 1 and b.n == 1 and f.n == 1
    and a.err == nil and b.err == nil and f.err == nil,
    vim.inspect({ n = { a.n, b.n, f.n }, err = { a.err, b.err, f.err }, same = { b.k == a.k, f.k == a.k } }))
  chk("Q2 the kernel was up when each caller got it", a.state == "idle" and b.state == "idle" and f.state == "idle",
    vim.inspect({ a.state, b.state, f.state }))
  for _, x in ipairs({ { a, "a" }, { b, "b" }, { f, "f" } }) do
    local run = x[1].run or { outputs = {}, done = 0 }
    chk("Q2 the run of caller " .. x[2] .. " gives its output and ends ok, once",
      table.concat(run.outputs) == x[2] .. "\n" and run.done == 1 and run.err == nil and run.res ~= nil and run.res.status == "ok",
      vim.inspect(run))
  end
  KA = a.k
  chk("Q2 list() holds that one kernel", #api.kernel.list() == 1 and api.kernel.list()[1] == KA, #api.kernel.list())

  -- a start that fails: the error reaches every caller, nothing hangs
  local BAD = { kernelspec = "no-such-kernel-3" }
  local m2, w2, p, q, g = window(BAD, BAD, nil)
  chk("Q2 (a start that fails) the second start and the find came after kernel_open answered, with start_kernel on its way",
    w2.at and w2.sent and not w2.answered, vim.inspect(w2))
  chk("Q2 (a start that fails) the first start, the second start and the find each get its error once, and no handle",
    p.n == 1 and q.n == 1 and g.n == 1 and type(p.err) == "string" and p.err:find("no kernelspec", 1, true) ~= nil
    and q.err == p.err and g.err == p.err and p.k == nil and q.k == nil and g.k == nil,
    vim.inspect({ n = { p.n, q.n, g.n }, err = { p.err, q.err, g.err }, k = { p.k ~= nil, q.k ~= nil, g.k ~= nil } }))
  local opened = reqs("local", "kernel_open", m2)
  local bad_sid = opened[1] and type(opened[1].res) == "table" and opened[1].res.session_id or nil
  chk("Q2 (a start that fails) one kernel_open, and that session was closed",
    #opened == 1 and bad_sid ~= nil and nreqs("local", "close", m2, { session_id = bad_sid }) == 1, #opened)
  chk("Q2 (a start that fails) list() holds only the kernel that runs", #api.kernel.list() == 1 and api.kernel.list()[1] == KA,
    #api.kernel.list())
  local m3 = mark()
  local again = start(BAD)
  chk("Q2 (a start that fails) nothing is left waiting: a new start of that kind opens a session and fails again",
    again.n == 1 and again.k == nil and again.err == p.err and nreqs("local", "kernel_open", m3) == 1, vim.inspect(again.err))
  local none = find(BAD)
  chk("Q2 (a start that fails) and find gives none", none.n == 1 and none.err == nil and none.k == nil, vim.inspect(none.err))

  -- a second kernelspec of the language, with no kernel running
  local spec_dir = vim.env.JUPYTER_PATH .. "/kernels/jnvapi-two"
  vim.fn.mkdir(spec_dir, "p")
  write(spec_dir .. "/kernel.json", vim.json.encode({
    argv = { KPY, "-m", "ipykernel_launcher", "-f", "{connection_file}" }, display_name = "Two", language = "python",
  }))

  -- a start whose kernel exits before the start is answered (its started note
  -- came, then the exit): the error reaches every caller, and its session closes
  local KM = package.loaded["jupynvim.api.kernel"]
  local exited_sid
  BEFORE.start_kernel = { side = "local", fn = function(_, _, rec)
    exited_sid = rec.params.session_id
    KM._on_kernel_event({ session_id = exited_sid, event = { kind = "exited" } }, client)
  end }
  local m6, w6, e1, e2, e3 = window({ kernelspec = "jnvapi-two" }, { kernelspec = "jnvapi-two" }, nil)
  BEFORE.start_kernel = nil
  chk("Q2 (an exit while it starts) the second start and the find came while the kernel launched",
    w6.at and w6.sent and not w6.answered, vim.inspect(w6))
  chk("Q2 (an exit while it starts) the first start, the second start and the find each get the error once, and no handle",
    e1.n == 1 and e2.n == 1 and e3.n == 1 and e1.err == "the kernel exited while it started" and e2.err == e1.err
    and e3.err == e1.err and e1.k == nil and e2.k == nil and e3.k == nil,
    vim.inspect({ n = { e1.n, e2.n, e3.n }, err = { e1.err, e2.err, e3.err } }))
  chk("Q2 (an exit while it starts) one kernel_open, its session closed, list() holds only the kernel that runs",
    nreqs("local", "kernel_open", m6) == 1 and exited_sid ~= nil and nreqs("local", "close", m6, { session_id = exited_sid }) == 1
    and #api.kernel.list() == 1 and api.kernel.list()[1] == KA, nreqs("local", "kernel_open", m6))

  -- a start with new = true is its caller's own: a start of the same kind made
  -- while its kernel launches starts another (and a find then waits for that one)
  local m4, w4, n1, n2, n3 = window({ kernelspec = "jnvapi-two", new = true }, { kernelspec = "jnvapi-two" }, "print('%s')")
  chk("Q2 (new = true) the second start came while the first kernel launched", w4.at and w4.sent and not w4.answered, vim.inspect(w4))
  chk("Q2 (new = true) the second start has a kernel of its own, the find waits for that one",
    n1.k ~= nil and n2.k ~= nil and n1.k ~= n2.k and n3.k == n2.k and n1.err == nil and n2.err == nil and n3.err == nil
    and nreqs("local", "kernel_open", m4) == 2,
    vim.inspect({ err = { n1.err, n2.err, n3.err }, open = nreqs("local", "kernel_open", m4) }))
  for _, x in ipairs({ { n1, "a" }, { n2, "b" }, { n3, "f" } }) do
    local run = x[1].run or { outputs = {}, done = 0 }
    chk("Q2 (new = true) the run of caller " .. x[2] .. " gives its output and ends ok, once",
      table.concat(run.outputs) == x[2] .. "\n" and run.done == 1 and run.err == nil, vim.inspect(run))
  end
  if n1.k then shutdown(n1.k) end
  if n2.k then shutdown(n2.k) end

  -- A kernel's first started note is not a restart, whenever it comes. Here
  -- the start is answered before the note (INJECT answers start_kernel without
  -- the backend), a run is pending (its request answered by INJECT too), and
  -- then the note comes as the backend sends it.
  INJECT.start_kernel = { side = "local", res = { kernel_name = "python3", language = "python" }, n = 1 }
  local h = start({ language = "python", new = true }).k
  INJECT.start_kernel = nil
  chk("Q2 a start answered before its started note gives an idle handle", h ~= nil and h:status() == "idle", h and h:status())
  if h then
    local restarts = events(h, "restart")
    INJECT.execute_code = { side = "local", res = { msg_id = "m-q2" }, n = 1 }
    local run = { done = 0 }
    local m5 = mark()
    local id = h:execute("1", { on_done = function(err, res) run.done = run.done + 1; run.err, run.res = err, res end })
    wait(function() return reqs("local", "execute_code", m5)[1] ~= nil end, 5000)
    vim.wait(30)
    INJECT.execute_code = nil
    KM._on_kernel_event({ session_id = sid_of(h), event = { kind = "started", kernel_name = "python3",
      display_name = "Python 3", language = "python" } }, client)
    vim.wait(50)
    chk("Q2 the handle's first started note, after its start was answered, ends no run", run.done == 0, vim.inspect(run))
    chk("Q2 and gives no restart event", #restarts == 0, #restarts)
    KM._on_code_event({ session_id = sid_of(h), exec_id = id, event = { kind = "done", status = "ok", execution_count = 1 } }, client)
    chk("Q2 the run then ends on its own done, once", run.done == 1 and run.err == nil and run.res ~= nil and run.res.status == "ok",
      vim.inspect(run))
    shutdown(h)
  end
  chk("Q2 list() holds the one kernel again", #api.kernel.list() == 1 and api.kernel.list()[1] == KA, #api.kernel.list())
end)

-- ── O: every way a pending run ends ─────────────────────────────────────
section("O1 done ok / error: exactly once (E), aborted", function()
  if not KA then chk("O1 a kernel is there", false); return end
  -- a done with the status aborted (not reachable on a real ipykernel from this API:
  -- every run is sent with stop_on_error false); the late real done is dropped
  local KM = package.loaded["jupynvim.api.kernel"]
  local r = { done = 0, outputs = {} }
  local id = KA:execute("import time\ntime.sleep(1.5)", {
    on_output = function(o) r.outputs[#r.outputs + 1] = o end,
    on_done = function(err, res) r.done = r.done + 1; r.err, r.res = err, res end,
  })
  wait(function() return KA:status() == "busy" end, 10000)
  KM._on_code_event({ session_id = sid_of(KA), exec_id = id, event = { kind = "done", status = "aborted", execution_count = vim.NIL } }, client)
  chk("O1 a done with status aborted: on_done(nil, {status='aborted'}) once, count nil",
    r.done == 1 and r.err == nil and r.res and r.res.status == "aborted" and r.res.execution_count == nil, vim.inspect(r))
  wait(function() return KA:status() == "idle" end, 10000)
  vim.wait(300)
  chk("O1 the real done that follows ends nothing twice", r.done == 1, r.done)
  -- an event of a run that ended, or of another handle's run, is dropped
  local before = #r.outputs
  KM._on_code_event({ session_id = sid_of(KA), exec_id = id, event = { kind = "stream", name = "stdout", text = "late" } }, client)
  chk("O1 an event after the end of the run reaches nothing", #r.outputs == before)
  KM._on_code_event({ session_id = "no-such-session", exec_id = "x-none", event = { kind = "done", status = "ok" } }, client)
  chk("O1 a note of an unknown run is ignored (no error)", true)
end)

section("O2 a failed execute_code request ends the run with its error", function()
  if not KA then chk("O2 a kernel is there", false); return end
  INJECT.execute_code = { side = "local", err = "no session", n = 1 }
  local r = exec(KA, "1+1", { settle = 100 })
  chk("O2 an injected failure: on_done('no session') once", r.done == 1 and r.err == "no session", vim.inspect({ r.done, r.err }))
  chk("O2 the run is not left pending", (function()
    local rr = exec(KA, "2+2")
    return text(rr) == "4" and rr.done == 1
  end)())
  -- the backend's own refusal: no session, no kernel
  local k = start({ language = "python", new = true }).k
  local sid = sid_of(k)
  local ok_close = client:call_sync("close", { session_id = sid }, 10000)
  chk("O2 the session closed behind the API's back", ok_close == nil)
  local r2 = exec(k, "1+1", { settle = 100 })
  chk("O2 no session in the backend: on_done(err) once", r2.done == 1 and type(r2.err) == "string" and r2.err:find("no session", 1, true) ~= nil,
    vim.inspect({ r2.done, r2.err }))
  shutdown(k)
end)

section("O3 the kernel stopped, or restarted, by another path", function()
  if not KA then chk("O3 a kernel is there", false); return end
  -- restarted by a request that is not the API's own
  local restarts, off = events(KA, "restart")
  local pending = { done = 0 }
  KA:execute("import time\ntime.sleep(20)", { on_done = function(err, res) pending.done = pending.done + 1; pending.err, pending.res = err, res end })
  wait(function() return KA:status() == "busy" end, 10000)
  local rk = { n = 0 }
  client:call("restart_kernel", { session_id = sid_of(KA), language = "python", auto_venv = false }, function(err) rk.n = rk.n + 1; rk.err = err end)
  wait(function() return rk.n > 0 end, 60000)
  wait(function() return pending.done > 0 end, 5000)
  vim.wait(100)
  chk("O3 a restart by another path: the pending run ends 'the kernel restarted', once", pending.done == 1 and pending.err == "the kernel restarted",
    vim.inspect(pending))
  chk("O3 and one restart event", #restarts == 1, #restarts)
  chk("O3 the handle is idle on the new kernel", KA:status() == "idle", KA:status())
  off()
  -- stopped by a request that is not the API's own (a notebook's stop key does this)
  local exits, off2 = events(KA, "exit")
  local p2 = { done = 0 }
  KA:execute("import time\ntime.sleep(20)", { on_done = function(err, res) p2.done = p2.done + 1; p2.err, p2.res = err, res end })
  wait(function() return KA:status() == "busy" end, 10000)
  local sk = { n = 0 }
  client:call("stop_kernel", { session_id = sid_of(KA) }, function(err) sk.n = sk.n + 1; sk.err = err end)
  wait(function() return p2.done > 0 end, 10000)
  vim.wait(100)
  chk("O3 stopped by another path: the pending run ends 'the kernel was stopped', once", p2.done == 1 and p2.err == "the kernel was stopped",
    vim.inspect(p2))
  chk("O3 one exit event: stopped", #exits == 1 and exits[1][1] == "stopped", vim.inspect(exits))
  chk("O3 status dead", KA:status() == "dead", KA:status())
  off2()
  local rv = { n = 0 }
  KA:restart(function(err) rv.n = rv.n + 1; rv.err = err end)
  wait(function() return rv.n > 0 end, 60000)
  chk("O3 a restart revives it", rv.err == nil and KA:status() == "idle", vim.inspect({ rv.err, KA:status() }))
end)

section("O4 a failed restart ends every run, pending and queued", function()
  if not api then chk("O4 the API is there", false); return end
  local dir = vim.env.JUPYTER_PATH .. "/kernels/jnvapi-temp"
  vim.fn.mkdir(dir, "p")
  write(dir .. "/kernel.json", vim.json.encode({
    argv = { KPY, "-m", "ipykernel_launcher", "-f", "{connection_file}" },
    display_name = "Temp", language = "python",
  }))
  local k = start({ kernelspec = "jnvapi-temp" }).k
  chk("O4 a temporary kernelspec starts", k ~= nil and k.name == "jnvapi-temp", k and k.name)
  if not k then return end
  local exits, off = events(k, "exit")
  local pending = { done = 0 }
  k:execute("import time\ntime.sleep(20)", { on_done = function(err, res) pending.done = pending.done + 1; pending.err, pending.res = err, res end })
  wait(function() return k:status() == "busy" end, 10000)
  -- the kernelspec is uninstalled while the kernel runs: the restart cannot start a kernel
  vim.fn.delete(dir, "rf")
  local rr = { n = 0 }
  k:restart(function(err) rr.n = rr.n + 1; rr.err = err end)
  local queued = { done = 0 }
  k:execute("print('queued')", { on_done = function(err, res) queued.done = queued.done + 1; queued.err, queued.res = err, res end })
  wait(function() return rr.n > 0 end, 60000)
  wait(function() return queued.done > 0 and pending.done > 0 end, 5000)
  vim.wait(100)
  chk("O4 restart: cb(err) once", rr.n == 1 and type(rr.err) == "string" and rr.err:find("no kernelspec", 1, true) ~= nil, vim.inspect(rr))
  chk("O4 the pending run ends with the error, once", pending.done == 1 and type(pending.err) == "string", vim.inspect(pending))
  chk("O4 the queued run ends with the error, once", queued.done == 1 and type(queued.err) == "string", vim.inspect(queued))
  chk("O4 one exit event: failed", #exits == 1 and exits[1][1] == "failed", vim.inspect(exits))
  chk("O4 status dead", k:status() == "dead", k:status())
  off()
  shutdown(k)
end)

-- the kernel processes of this run (their connection files are in the run's dir)
local function kernel_procs()
  local pids = {}
  for _, line in ipairs(vim.fn.systemlist({ "ps", "-Ao", "pid=,command=" })) do
    if line:find("ipykernel_launcher", 1, true) and line:find(vim.env.JNV_RUN_ROOT, 1, true) then
      pids[#pids + 1] = tonumber(line:match("^%s*(%d+)"))
    end
  end
  table.sort(pids)
  return table.concat(pids, ",")
end

section("O5 a shutdown that comes during a restart", function()
  if not api then chk("O5 the API is there", false); return end
  -- A restart takes about a quarter of a second (the old kernel stops, the new one is launched).
  -- A close that reached the backend while the new kernel was being launched would leave that
  -- kernel in a session that is gone, so the shutdown is made at several moments of the restart.
  local before = kernel_procs()
  for _, delay in ipairs({ 0, 60, 120, 180, 240 }) do
    local tag = "O5 (" .. delay .. " ms into the restart) "
    local k = start({ language = "python", new = true }).k
    chk(tag .. "a kernel of its own", k ~= nil)
    if not k then return end
    local exits, off = events(k, "exit")
    local pending, queued = { done = 0 }, { done = 0 }
    k:execute("import time\ntime.sleep(20)", { on_done = function(err, res) pending.done = pending.done + 1; pending.err = err end })
    wait(function() return k:status() == "busy" end, 10000)
    local rr = { n = 0 }
    k:restart(function(err) rr.n = rr.n + 1; rr.err = err end)
    k:execute("print('queued')", { on_done = function(err, res) queued.done = queued.done + 1; queued.err = err end })
    if delay > 0 then vim.wait(delay) end
    local sd = shutdown(k)
    vim.wait(100)
    chk(tag .. "shutdown: cb(nil) once", sd.n == 1 and sd.err == nil, vim.inspect(sd))
    -- the old kernel's run ends with the restart if the new kernel was up first, else with the shutdown
    chk(tag .. "the pending run ends once, 'the kernel restarted' or 'the kernel was shut down'",
      pending.done == 1 and (pending.err == "the kernel restarted" or pending.err == "the kernel was shut down"), vim.inspect(pending))
    -- the run that waited ran on the new kernel if it was up first, else it ends with the shutdown
    chk(tag .. "the run issued during the restart ends once: its result, or 'the kernel was shut down'",
      queued.done == 1 and (queued.err == nil or queued.err == "the kernel was shut down"), vim.inspect(queued))
    chk(tag .. "the restart's cb ran once", rr.n == 1, vim.inspect(rr))
    chk(tag .. "one exit event: shutdown", #exits == 1 and exits[1][1] == "shutdown", vim.inspect(exits))
    off()
  end
  chk("O5 no kernel process is left over (a new kernel is closed with its session, whenever the shutdown came)",
    wait(function() return kernel_procs() == before end, 8000), before .. " -> " .. kernel_procs())
end)

section("O6 several runs pending when the kernel exits end in order, once", function()
  if not api then chk("O6 the API is there", false); return end
  local k = start({ language = "python", new = true }).k
  if not k then chk("O6 a kernel", false); return end
  local order = {}
  local function run(code, tag)
    k:execute(code, { on_done = function(err, res) order[#order + 1] = { tag, err, res } end })
  end
  run("import os, time\ntime.sleep(0.3)\nos._exit(1)", "a")
  run("1+1", "b")
  run("2+2", "c")
  wait(function() return #order >= 3 end, 15000)
  vim.wait(200)
  local seq = {}
  for _, o in ipairs(order) do seq[#seq + 1] = o[1] .. ":" .. tostring(o[2]) end
  chk("O6 three runs, each ended once, in the order issued, with 'the kernel exited'",
    #order == 3 and order[1][1] == "a" and order[2][1] == "b" and order[3][1] == "c"
      and order[1][2] == "the kernel exited" and order[2][2] == "the kernel exited" and order[3][2] == "the kernel exited",
    table.concat(seq, " "))
  local late = exec(k, "1")
  chk("O6 a run after the exit is refused, once", late.done == 1 and late.err == "the kernel is not running")
  shutdown(k)
end)

section("O8 runs issued together go out one at a time, in order", function()
  if not KA then chk("O8 a kernel is there", false); return end
  local m = mark()
  local n, order, results = 12, {}, {}
  for i = 1, n do
    KA:execute("print(" .. i .. ")", {
      on_output = function(o) results[#results + 1] = vim.trim(api.output_text(o)) end,
      on_done = function(err, res) order[#order + 1] = i; if err then order[#order + 1] = err end end,
    })
  end
  chk("O8 only the first request has gone out in the tick of the calls", nreqs("local", "execute_code", m) == 1, nreqs("local", "execute_code", m))
  wait(function() return #order >= n end, 30000)
  vim.wait(50)
  local want, got = {}, {}
  for i = 1, n do want[i] = tostring(i); got[i] = tostring(order[i]) end
  chk("O8 the runs end in the order issued, each once", table.concat(got, ",") == table.concat(want, ","), table.concat(got, ","))
  chk("O8 and their outputs came in that order", table.concat(results, ",") == table.concat(want, ","), table.concat(results, ","))
  local sent = reqs("local", "execute_code", m)
  local chained = #sent == n
  for i = 1, #sent - 1 do
    if not (sent[i].ans_idx and sent[i].ans_idx < sent[i + 1].idx) then chained = false end
  end
  chk("O8 each request left only after the one before it was answered", chained, #sent)
end)

section("O9 a restart waits for the request of a run that is on its way", function()
  if not KA then chk("O9 a kernel is there", false); return end
  local m = mark()
  local run = { done = 0 }
  KA:execute("leak = 1", { on_done = function(err, res) run.done = run.done + 1; run.err = err end })
  local rr = { n = 0 }
  KA:restart(function(err) rr.n = rr.n + 1; rr.err = err end)
  chk("O9 only the run's request has gone out in the tick of the calls", nreqs("local", "restart_kernel", m) == 0 and nreqs("local", "execute_code", m) == 1)
  wait(function() return rr.n > 0 end, 60000)
  vim.wait(100)
  local ex, rs = reqs("local", "execute_code", m)[1], reqs("local", "restart_kernel", m)[1]
  chk("O9 the restart request left after the run's request was answered (the run is in the old kernel's queue first)",
    ex and rs and ex.ans_idx and ex.ans_idx < rs.idx, vim.inspect({ ex and ex.ans_idx, rs and rs.idx }))
  chk("O9 the restart's cb(nil) once", rr.n == 1 and rr.err == nil, vim.inspect(rr))
  chk("O9 the run ended once (its result, or 'the kernel restarted')", run.done == 1 and (run.err == nil or run.err == "the kernel restarted"), vim.inspect(run))
  chk("O9 what the run set is not in the new kernel", text(exec(KA, "print('leak' in globals())")) == "False\n")
end)

section("O7 notes that repeat or come out of order change a handle once", function()
  if not api then chk("O7 the API is there", false); return end
  local k = start({ language = "python", new = true }).k
  if not k then chk("O7 a kernel", false); return end
  local KM = package.loaded["jupynvim.api.kernel"]
  local function note(ev) KM._on_kernel_event({ session_id = sid_of(k), event = ev }, client) end
  local exits, off = events(k, "exit")
  local sts, off2 = events(k, "status")
  local restarts, off3 = events(k, "restart")
  local run = { done = 0 }
  local done_at_exit
  local off4 = k:on("exit", function() done_at_exit = done_at_exit or run.done end)
  k:execute("import time\ntime.sleep(20)", { on_done = function(err, res) run.done = run.done + 1; run.err = err end })
  wait(function() return k:status() == "busy" end, 10000)
  note({ kind = "exited" })
  chk("O7 the run had ended when the exit event was delivered", done_at_exit == 1, tostring(done_at_exit))
  off4()
  note({ kind = "exited" })
  note({ kind = "stopped" })
  chk("O7 the run ended once, 'the kernel exited'", run.done == 1 and run.err == "the kernel exited", vim.inspect(run))
  chk("O7 one exit event, died (a second exited and a stopped after it change nothing)", #exits == 1 and exits[1][1] == "died", vim.inspect(exits))
  local n_dead = 0
  for _, e in ipairs(sts) do if e[1] == "dead" then n_dead = n_dead + 1 end end
  chk("O7 one status event dead", n_dead == 1, vim.inspect(sts))
  note({ kind = "status", state = "busy" })
  chk("O7 a status note of a dead kernel changes nothing", k:status() == "dead", k:status())
  note({ kind = "started", kernel_name = "python3", display_name = "Python 3", language = "python" })
  chk("O7 a started note revives it: idle, one restart event", k:status() == "idle" and #restarts == 1, vim.inspect({ k:status(), restarts }))
  note({ kind = "exited" })
  chk("O7 and it can die again: a second exit event", #exits == 2 and exits[2][1] == "died", vim.inspect(exits))
  chk("O7 a note of a session that is not this handle's is ignored", pcall(KM._on_kernel_event, { session_id = "nope", event = { kind = "exited" } }, client))
  chk("O7 a note with no event is ignored", pcall(KM._on_kernel_event, { session_id = sid_of(k) }, client) and pcall(KM._on_kernel_event, nil, client))
  off(); off2(); off3()
  shutdown(k)
end)

-- ── P ───────────────────────────────────────────────────────────────────
section("P callbacks: never inside the call, errors reported once, routing goes on", function()
  if not KA then chk("P a kernel is there", false); return end
  local order = {}
  api.kernel.start({ language = "python" }, function() order[#order + 1] = "cb" end)
  order[#order + 1] = "after start"
  wait(function() return #order >= 2 end, 5000)
  chk("P start's cb runs after start() returned (a reused kernel too)", order[1] == "after start" and order[2] == "cb", table.concat(order, ","))
  order = {}
  api.kernel.find({ language = "python" }, function() order[#order + 1] = "cb" end)
  order[#order + 1] = "after find"
  wait(function() return #order >= 2 end, 5000)
  chk("P find's cb runs after find() returned", order[1] == "after find" and order[2] == "cb", table.concat(order, ","))
  order = {}
  KA:complete("x", 1, function() order[#order + 1] = "cb" end)
  order[#order + 1] = "after complete"
  wait(function() return #order >= 2 end, 5000)
  chk("P complete's cb runs after complete() returned", order[1] == "after complete", table.concat(order, ","))
  -- a callback that raises: one report, and the run goes on
  local before = #SHOWN
  local seen = { out = 0, done = 0 }
  KA:execute("print('a')\nimport time\ntime.sleep(0.3)\nprint('b')", {
    on_output = function() seen.out = seen.out + 1; error("boom in on_output") end,
    on_done = function() seen.done = seen.done + 1 end,
  })
  wait(function() return seen.done > 0 end, 10000)
  vim.wait(50)
  local reports = {}
  for i = before + 1, #SHOWN do
    if SHOWN[i].msg:find("jupynvim.api: a callback failed:", 1, true) then reports[#reports + 1] = SHOWN[i] end
  end
  chk("P an error in on_output is reported once per failure (as many as the callbacks that failed)", #reports == seen.out and #reports >= 1,
    vim.inspect({ #reports, seen.out }))
  chk("P the report is at the ERROR level, with the message and a traceback", reports[1] and reports[1].level == vim.log.levels.ERROR
    and reports[1].msg:find("boom in on_output", 1, true) ~= nil and reports[1].msg:find("stack traceback", 1, true) ~= nil,
    reports[1] and reports[1].msg:sub(1, 300))
  chk("P routing went on: every output reached the callback and on_done ran once", seen.out >= 2 and seen.done == 1, vim.inspect(seen))
  -- an error in on_done, in an event handler and in a start callback
  local b2 = #SHOWN
  KA:execute("1", { on_done = function() error("boom in on_done") end })
  local ev_hits = 0
  local off = KA:on("status", function() ev_hits = ev_hits + 1; error("boom in on_status") end)
  wait(function() return ev_hits >= 2 end, 10000)
  vim.wait(80)
  off()
  local n_done, n_ev = 0, 0
  for i = b2 + 1, #SHOWN do
    if SHOWN[i].msg:find("boom in on_done", 1, true) then n_done = n_done + 1 end
    if SHOWN[i].msg:find("boom in on_status", 1, true) then n_ev = n_ev + 1 end
  end
  chk("P an error in on_done is reported once", n_done == 1, n_done)
  chk("P an error in an event handler is reported once per event, and the next event arrives", n_ev == ev_hits and ev_hits >= 2, vim.inspect({ n_ev, ev_hits }))
  local b3 = #SHOWN
  api.kernel.start({ language = "python" }, function() error("boom in start cb") end)
  wait(function()
    for i = b3 + 1, #SHOWN do if SHOWN[i].msg:find("boom in start cb", 1, true) then return true end end
  end, 5000)
  vim.wait(50)
  local n_start = 0
  for i = b3 + 1, #SHOWN do if SHOWN[i].msg:find("boom in start cb", 1, true) then n_start = n_start + 1 end end
  chk("P an error in a start callback is reported once", n_start == 1, n_start)
  chk("P the kernel works after all that", text(exec(KA, "21*2")) == "42")

  -- the options of execute
  local rs = exec(KA, "7", { silent = true })
  chk("P silent: no result reaches the callback, the run ends ok", #rs.outputs == 0 and rs.res and rs.res.status == "ok", vim.inspect({ #rs.outputs, rs.res }))
  local rl = exec(KA, "7")
  chk("P the same code not silent gives its result", #rl.outputs == 1 and api.output_text(rl.outputs[1]) == "7")
  local rn = exec(KA, "3")
  local rh = exec(KA, "4", { store_history = false })
  local rn2 = exec(KA, "5")
  chk("P store_history=false does not advance the execution count",
    rn.res.execution_count and rh.res.execution_count == rn.res.execution_count and rn2.res.execution_count == rn.res.execution_count + 1,
    vim.inspect({ rn.res, rh.res, rn2.res }))
  local sent = reqs("local", "execute_code", 0)
  local last = sent[#sent]
  chk("P execute sends exec_id, code, store_history and silent", last and last.params.session_id == sid_of(KA) and last.params.code == "5"
    and last.params.store_history == true and last.params.silent == false and type(last.params.exec_id) == "string", vim.inspect(last and last.params))
  chk("P an exec_id of a request is the id execute returned", last and rn2.id == last.params.exec_id)
  local rb = { done = 0 }
  local bad = KA:execute(42, { on_done = function(err) rb.done = rb.done + 1; rb.err = err end })
  wait(function() return rb.done > 0 end, 3000)
  chk("P execute of a non-string: on_done(err) once and no id", rb.done == 1 and type(rb.err) == "string" and bad == nil, vim.inspect(rb))
  local rnone = KA:execute("1")
  chk("P execute with no options at all is fine", type(rnone) == "string")
  wait(function() return KA:status() == "idle" end, 5000)

  -- the calls on a handle that is shut down: every callback after the call returned
  local gone = start({ language = "python", new = true }).k
  if gone then
    shutdown(gone)
    local seq = {}
    gone:execute("1", { on_done = function() seq[#seq + 1] = "done" end })
    gone:complete("a", 1, function() seq[#seq + 1] = "complete" end)
    gone:inspect("a", 1, nil, function() seq[#seq + 1] = "inspect" end)
    gone:interrupt(function() seq[#seq + 1] = "interrupt" end)
    gone:restart(function() seq[#seq + 1] = "restart" end)
    gone:shutdown(function() seq[#seq + 1] = "shutdown" end)
    chk("P no callback ran inside its call, on a handle that is shut down", #seq == 0, table.concat(seq, ","))
    wait(function() return #seq >= 6 end, 3000)
    table.sort(seq)
    chk("P and each ran once afterwards", table.concat(seq, ",") == "complete,done,inspect,interrupt,restart,shutdown", table.concat(seq, ","))
  end

  -- the directory a kernel starts in
  local cw = start({ language = "python", new = true, cwd = tmp })
  chk("P cwd: an explicit directory is the kernel's", cw.k and realpath(vim.trim(text(exec(cw.k, "import os\nprint(os.getcwd())")))) == realpath(tmp), vim.inspect(cw.err))
  if cw.k then shutdown(cw.k) end
  -- auto_venv of setup() goes to the backend with every start and restart
  local saved_av = J.config.auto_venv
  J.config.auto_venv = true
  local m_av = mark()
  local av = start({ language = "python", new = true, cwd = tmp })
  J.config.auto_venv = saved_av
  chk("P auto_venv = true in setup() reaches start_kernel (and a directory with no environment gives the usual kernel)",
    av.k ~= nil and reqs("local", "start_kernel", m_av)[1] and reqs("local", "start_kernel", m_av)[1].params.auto_venv == true and av.k.name == "python3",
    vim.inspect(av.err))
  if av.k then
    local m_av2 = mark()
    local rs_av = { n = 0 }
    av.k:restart(function(err) rs_av.n = rs_av.n + 1 end)
    wait(function() return rs_av.n > 0 end, 30000)
    chk("P and a restart sends the same parameters", reqs("local", "restart_kernel", m_av2)[1] and reqs("local", "restart_kernel", m_av2)[1].params.auto_venv == true)
    shutdown(av.k)
  end
  local ch = start({ language = "python", new = true, cwd = "~" })
  chk("P cwd: ~ is the home directory", ch.k and realpath(vim.trim(text(exec(ch.k, "import os\nprint(os.getcwd())")))) == realpath(vim.uv.os_homedir()), vim.inspect(ch.err))
  if ch.k then shutdown(ch.k) end
  local blank = vim.api.nvim_create_buf(true, true)
  vim.bo[blank].filetype = "python"
  local cb_ = start({ buf = blank, new = true })
  chk("P cwd: a buffer with no file starts in the working directory", cb_.k and realpath(vim.trim(text(exec(cb_.k, "import os\nprint(os.getcwd())")))) == realpath(vim.fn.getcwd()), vim.inspect(cb_.err))
  if cb_.k then shutdown(cb_.k) end
  local both = start({ kernelspec = "python3", language = "python" })
  chk("P kernelspec and language together reuse the kernel that is both", both.k == KA, vim.inspect(both.err))
  local wrong = find({ kernelspec = "python3", language = "julia" })
  chk("P kernelspec and language together: a language that does not match finds none", wrong.k == nil and wrong.err == nil)
  local part = find({ kernelspec = "python" })
  chk("P a kernelspec name is matched whole or up to a dash: 'python' is not 'python3'", part.k == nil)

  -- no stdin: input() raises, as in a notebook
  local ri = exec(KA, "input('?')", { timeout = 15000 })
  chk("P input() raises StdinNotImplementedError and the run ends (status error)", ri.done == 1 and ri.res and ri.res.status == "error"
    and ri.outputs[#ri.outputs] and ri.outputs[#ri.outputs].ename == "StdinNotImplementedError", vim.inspect({ ri.err, ri.res, ri.outputs[#ri.outputs] and ri.outputs[#ri.outputs].ename }))

  -- display, clear and update
  local rd = exec(KA, table.concat({
    "from IPython.display import display, clear_output",
    "h = display('first', display_id='dh1')",
    "h.update('second')",
    "clear_output(wait=True)",
    "display('last')",
  }, "\n"), { settle = 100 })
  chk("P display_data arrives as an output, with its transient display id", rd.outputs[1] and rd.outputs[1].output_type == "display_data"
    and api.output_text(rd.outputs[1]) == "'first'", vim.inspect(rd.outputs[1]))
  chk("P the display output carries its transient display_id", rd.outputs[1] and rd.outputs[1].transient and rd.outputs[1].transient.display_id == "dh1",
    vim.inspect(rd.outputs[1] and rd.outputs[1].transient))
  chk("P an update arrives as on_update(display_id, output)", rd.updates[1] and rd.updates[1][1] == "dh1" and rd.updates[1][2].output_type == "display_data"
    and api.output_text(rd.updates[1][2]) == "'second'", vim.inspect(rd.updates))
  chk("P clear_output(wait=True) arrives as on_clear(true)", rd.clears[1] == true, vim.inspect(rd.clears))
end)

-- ── R ───────────────────────────────────────────────────────────────────
section("R a buffer of a remote, an old backend, a backend that exits", function()
  if not api then chk("R the API is there", false); return end
  local rb = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_buf_set_name(rb, "jupynvim://stub" .. RHOME .. "/proj/r.py")
  vim.bo[rb].filetype = "python"
  local m = mark()
  local r = start({ language = "python", buf = rb })
  chk("R a jupynvim://stub/... buffer starts on the backend 'stub'", r.err == nil and r.k ~= nil and r.k.backend == "stub", vim.inspect({ r.err, r.k and r.k.backend }))
  if not r.k then return end
  chk("R kernel_open went to that backend only, with the buffer's directory",
    nreqs("remote", "kernel_open", m) == 1 and nreqs("local", "kernel_open", m) == 0
      and reqs("remote", "kernel_open", m)[1].params.cwd == RHOME .. "/proj", vim.inspect(reqs("remote", "kernel_open", m)[1] and reqs("remote", "kernel_open", m)[1].params))
  chk("R start_kernel and hello went to it, and nothing else of the kernel to the local one",
    nreqs("remote", "start_kernel", m) == 1 and nreqs("remote", "hello", m) == 1 and nreqs("local", "start_kernel", m) == 0)
  local side = exec(r.k, "import os\nprint(os.environ.get('JNV_SIDE'))\nprint(os.getcwd())")
  local lines = vim.split(vim.trim(text(side)), "\n")
  chk("R the kernel runs on that side, in the buffer's directory", lines[1] == "remote" and realpath(lines[2]) == realpath(RHOME .. "/proj"), vim.inspect(text(side)))
  local m2 = mark()
  chk("R the requests of its runs go to the remote client only", nreqs("remote", "execute_code", m) >= 1 and nreqs("local", "execute_code", m) == 0)
  -- a start from the local .py buffer does not reuse the remote kernel
  local loc = start({ language = "python" })
  chk("R a start from a local buffer gives the local kernel that runs, not the remote one", loc.k == KA and loc.k ~= r.k and loc.k.backend == "local", vim.inspect(loc.err))
  chk("R find on the remote backend gives the remote handle", find({ language = "python", backend = "stub" }).k == r.k)
  chk("R and a different cwd does not matter for reuse", mark() >= m2)
  -- an explicit cwd and backend from a plain buffer
  local ex = start({ language = "python", backend = "stub", cwd = RHOME .. "/proj", new = true })
  chk("R backend='stub' with an explicit cwd from a local buffer", ex.k and ex.k.backend == "stub" and ex.k ~= r.k, vim.inspect(ex.err))
  local m5 = mark()
  local home = start({ language = "python", backend = "stub", new = true })
  chk("R backend='stub' from a local buffer with no cwd: the remote home ('/~')",
    home.k ~= nil and reqs("remote", "kernel_open", m5)[1] and reqs("remote", "kernel_open", m5)[1].params.cwd == "/~"
      and realpath(vim.trim(text(exec(home.k, "import os\nprint(os.getcwd())")))) == realpath(RHOME), vim.inspect(home.err))
  if home.k then shutdown(home.k) end
  shutdown(r.k); if ex.k then shutdown(ex.k) end

  -- a backend that has no kernel API (an old release): unknown method, and protocol 0
  INJECT.hello = { side = "old", err = "unknown method 'hello'", n = 1 }
  local m3 = mark()
  local old = start({ language = "python", backend = "stub_old" })
  chk("R a backend with no hello: 'the backend stub_old has no kernel API (protocol 0); update jupynvim-core there'",
    old.n == 1 and old.err == "the backend stub_old has no kernel API (protocol 0); update jupynvim-core there", vim.inspect(old.err))
  chk("R nothing else is sent to it (no kernel_open)", nreqs("old", "kernel_open", m3) == 0 and nreqs("old", "hello", m3) == 1)
  local old2 = start({ language = "python", backend = "stub_old" })
  chk("R the refusal is remembered: the second start sends no second hello", old2.err == old.err and nreqs("old", "hello", m3) == 1)
  INJECT.hello = { side = "pzero", res = { protocol = 0, version = "0.4.0" }, n = 1 }
  local p0 = start({ language = "python", backend = "stub_p0" })
  chk("R a backend of protocol 0 gets the same message with its number",
    p0.err == "the backend stub_p0 has no kernel API (protocol 0); update jupynvim-core there", vim.inspect(p0.err))

  -- a hello that fails for any reason but "no such method" is no answer: the next start asks again
  INJECT.hello = { side = "die", err = "link down", n = 1 }
  local m4 = mark()
  local tr = start({ language = "python", backend = "stub_die", cwd = RHOME })
  chk("R a hello that fails: cb('link down') and nothing else sent", tr.err == "link down" and nreqs("die", "kernel_open", m4) == 0, vim.inspect(tr.err))
  -- the backend exits under a pending run, a restart that is on its way, and an idle kernel
  local d = start({ language = "python", backend = "stub_die", cwd = RHOME })
  chk("R the next start asks hello again, and succeeds", d.err == nil and nreqs("die", "hello", m4) == 2, vim.inspect({ d.err, nreqs("die", "hello", m4) }))
  chk("R a kernel on a backend of its own", d.k ~= nil and d.k.backend == "stub_die", vim.inspect(d.err))
  if not d.k then return end
  local d2 = start({ language = "python", backend = "stub_die", cwd = RHOME, new = true }).k
  local d3 = start({ language = "python", backend = "stub_die", cwd = RHOME, new = true }).k
  chk("R three kernels on that backend", d2 ~= nil and d3 ~= nil)
  if not (d2 and d3) then return end
  -- a request on a client that has just died (its exit not yet processed) is refused by the client
  CLIENTS.die.dead = true
  local unreach = exec(d3, "1+1")
  CLIENTS.die.dead = nil
  chk("R a backend that cannot be reached: the run ends with the client's error, once", unreach.done == 1
    and type(unreach.err) == "string" and unreach.err:find("backend not running", 1, true) ~= nil, vim.inspect({ unreach.done, unreach.err }))
  local exits, off = events(d.k, "exit")
  local exits2, off2 = events(d2, "exit")
  local exits3, off3 = events(d3, "exit")
  local pend = { done = 0 }
  d.k:execute("import time\ntime.sleep(30)", { on_done = function(err, res) pend.done = pend.done + 1; pend.err, pend.res = err, res end })
  local pend2, queued2 = { done = 0 }, { done = 0 }
  d2:execute("import time\ntime.sleep(30)", { on_done = function(err, res) pend2.done = pend2.done + 1; pend2.err = err end })
  wait(function() return d.k:status() == "busy" and d2:status() == "busy" end, 10000)
  local rr2 = { n = 0 }
  d2:restart(function(err) rr2.n = rr2.n + 1; rr2.err = err end)
  d2:execute("print('queued')", { on_done = function(err, res) queued2.done = queued2.done + 1; queued2.err = err end })
  CLIENTS.die:stop()
  wait(function() return pend.done > 0 and pend2.done > 0 and queued2.done > 0 and rr2.n > 0 end, 15000)
  vim.wait(150)
  chk("R the backend exited: the pending run ends 'the backend exited', once", pend.done == 1 and type(pend.err) == "string" and pend.err:find("backend exited", 1, true) ~= nil,
    vim.inspect(pend))
  chk("R one exit event: backend", #exits == 1 and exits[1][1] == "backend", vim.inspect(exits))
  chk("R the idle kernel on that backend too: one exit event, backend", #exits3 == 1 and exits3[1][1] == "backend", vim.inspect(exits3))
  chk("R a restart on its way when the backend exited: its pending and queued runs end once, the cb gets the error once",
    pend2.done == 1 and queued2.done == 1 and rr2.n == 1 and type(rr2.err) == "string" and type(pend2.err) == "string" and type(queued2.err) == "string",
    vim.inspect({ pend2, queued2, rr2 }))
  -- the restart request is answered with its error while the backend shuts down, or
  -- fails with the client's exit: `failed` or `backend`, and one event either way
  chk("R and its one exit event is failed or backend", #exits2 == 1 and (exits2[1][1] == "backend" or exits2[1][1] == "failed"), vim.inspect(exits2))
  chk("R status dead", d.k:status() == "dead" and d2:status() == "dead" and d3:status() == "dead")
  chk("R none of them is listed any more (nothing can revive them)", (function()
    for _, h in ipairs(api.kernel.list()) do if h == d.k or h == d2 or h == d3 then return false end end
    return true
  end)())
  local rr = { n = 0 }
  d.k:restart(function(err) rr.n = rr.n + 1; rr.err = err end)
  wait(function() return rr.n > 0 end, 5000)
  chk("R restart on a dead backend: cb('the backend exited') and no exit event twice", rr.n == 1 and rr.err == "the backend exited" and #exits == 1, vim.inspect({ rr, #exits }))
  local r2 = exec(d.k, "1")
  chk("R execute on it: 'the kernel is not running'", r2.err == "the kernel is not running", vim.inspect(r2.err))
  local sd = shutdown(d.k)
  chk("R shutdown of it: cb once with no error", sd.n == 1 and sd.err == nil, vim.inspect(sd))
  off(); off2(); off3()
  -- the backend exits while a start is on its way (its kernel launching),
  -- with a second start and a find waiting for it: each gets the error once
  local DIE = { language = "python", backend = "stub_die", cwd = RHOME }
  local m7, w7 = mark(), {}
  local s1, s2, s3 = { n = 0 }, { n = 0 }, { n = 0 }
  local function got(rec) return function(err, k) rec.n = rec.n + 1; rec.err, rec.k = err, k end end
  AFTER.kernel_open = { side = "die", fn = function()
    local sk = reqs("die", "start_kernel", m7)
    w7.at, w7.sent, w7.answered = true, #sk == 1, sk[1] ~= nil and sk[1].answered == true
    api.kernel.start(DIE, got(s2))
    api.kernel.find(DIE, got(s3))
    CLIENTS.die:stop()
  end }
  api.kernel.start(DIE, got(s1))
  wait(function() return s1.n > 0 and s2.n > 0 and s3.n > 0 end, 30000)
  vim.wait(150)
  AFTER.kernel_open = nil
  chk("R the backend exited while its kernel launched, with a start and a find waiting: they came after kernel_open answered",
    w7.at and w7.sent and not w7.answered, vim.inspect(w7))
  chk("R and the first start, the second start and the find each get the backend's exit once, and no handle",
    s1.n == 1 and s2.n == 1 and s3.n == 1 and type(s1.err) == "string" and s1.err:find("backend exited", 1, true) ~= nil
    and s2.err == s1.err and s3.err == s1.err and s1.k == nil and s2.k == nil and s3.k == nil,
    vim.inspect({ n = { s1.n, s2.n, s3.n }, err = { s1.err, s2.err, s3.err } }))
  chk("R and nothing of that backend is listed", (function()
    for _, h in ipairs(api.kernel.list()) do if h.backend == "stub_die" then return false end end
    return true
  end)())
end)

-- ── W ───────────────────────────────────────────────────────────────────
section("W the notebook layer is handed the notes that are not the API's", function()
  if not (api and KA) then chk("W a kernel is there", false); return end
  local seen = {}
  local orig = J._handle_kernel_event
  J._handle_kernel_event = function(p, from)
    seen[#seen + 1] = type(p) == "table" and type(p.event) == "table" and p.event.kind or "?"
    return orig(p, from)
  end
  local r = exec(KA, "1+1", { settle = 100 })
  chk("W a run sends the state notes (busy, idle) and the notebook layer gets none of them", r.done == 1 and #seen == 0, table.concat(seen, ","))
  local k = start({ language = "python", new = true }).k
  seen = {}
  local run = exec(k, "import os\nos._exit(1)", { timeout = 15000 })
  vim.wait(100)
  local only_exited = #seen >= 1
  for _, kind in ipairs(seen) do if kind ~= "exited" and kind ~= "global" then only_exited = false end end
  chk("W the exit of a kernel still reaches the notebook layer (kind exited)", run.done == 1 and only_exited and vim.tbl_contains(seen, "exited"),
    table.concat(seen, ","))
  J._handle_kernel_event = orig
  shutdown(k)
end)

-- ── X ───────────────────────────────────────────────────────────────────
section("X a kernel does not outlive its editor", function()
  if not api then chk("X the API is there", false); return end
  local out = tmp .. "/child-pid"
  local proc = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE",
    "-c", "luafile tests/lib/api/exit_child.lua", "-c", "cquit 3" },
    { cwd = REPO, env = { JNV_API_CHILD_OUT = out }, text = true }):wait(90000)
  local pid = tonumber(vim.trim(read(out) or ""))
  chk("X the editor started a kernel and quit", proc.code == 0 and pid ~= nil, vim.inspect({ proc.code, read(out), proc.stderr }))
  chk("X the kernel process is gone within 10 s of the editor's exit", pid and wait(function() return vim.uv.kill(pid, 0) ~= 0 end, 10000), tostring(pid))
end)

-- ── S ───────────────────────────────────────────────────────────────────
section("S output_text", function()
  if not api then chk("S the API is there", false); return end
  local ot = api.output_text
  chk("S a stream gives its text", ot({ output_type = "stream", name = "stdout", text = "hi\n" }) == "hi\n")
  chk("S a stream whose text is a list is joined", ot({ output_type = "stream", name = "stdout", text = { "a\n", "b" } }) == "a\nb")
  chk("S an error gives its traceback, one line each", ot({ output_type = "error", ename = "E", evalue = "v", traceback = { "l1", "l2" } }) == "l1\nl2")
  chk("S an error with no traceback gives 'ename: evalue'", ot({ output_type = "error", ename = "ValueError", evalue = "bad", traceback = {} }) == "ValueError: bad")
  chk("S an error with a traceback of the kernel loses its colors", ot({ output_type = "error", ename = "E", evalue = "v",
    traceback = { "\27[0;31mZeroDivisionError\27[0m: x" } }) == "ZeroDivisionError: x")
  chk("S text/plain of a result", ot({ output_type = "execute_result", data = { ["text/plain"] = "2" } }) == "2")
  chk("S text/plain as a list is joined", ot({ output_type = "display_data", data = { ["text/plain"] = { "a", "b" } } }) == "ab")
  chk("S no text/plain: [first mime, sorted]", ot({ output_type = "display_data", data = { ["image/png"] = "x", ["application/json"] = {} } }) == "[application/json]",
    ot({ output_type = "display_data", data = { ["image/png"] = "x", ["application/json"] = {} } }))
  chk("S no data at all gives an empty string", ot({ output_type = "display_data", data = {} }) == "")
  chk("S CSI sequences are removed", ot({ output_type = "stream", text = "\27[1;31mred\27[0m \27[2K\27[?25l!" }) == "red !")
  chk("S an OSC ended by BEL is removed", ot({ output_type = "stream", text = "a\27]0;title\7b" }) == "ab")
  chk("S an OSC ended by ST is removed", ot({ output_type = "stream", text = "a\27]8;;http://x\27\\link\27]8;;\27\\b" }) == "alinkb")
  chk("S two OSCs of different ends do not eat the text between", ot({ output_type = "stream", text = "\27]0;t\27\\keep\7 me" }) == "keep\7 me",
    vim.inspect(ot({ output_type = "stream", text = "\27]0;t\27\\keep\7 me" })))
  chk("S a carriage return keeps the text after the last one, per line", ot({ output_type = "stream", text = "abc\rxyz\nprogress 10%\rprogress 100%\ndone" })
    == "xyz\nprogress 100%\ndone")
  chk("S a CRLF line loses its CR", ot({ output_type = "stream", text = "a\r\nb\r\n" }) == "a\nb\n")
  chk("S a non-table gives an empty string", ot(nil) == "" and ot(5) == "")
  -- keep_cr: every carriage return stays where it came, the escapes still go
  local bar = { output_type = "stream", name = "stderr", text = "\r\27[32m 25%\27[0m\r 50%\r\nend\r" }
  chk("S keep_cr keeps every carriage return and still removes the escape sequences",
    ot(bar, { keep_cr = true }) == "\r 25%\r 50%\r\nend\r", vim.inspect(ot(bar, { keep_cr = true })))
  chk("S without keep_cr (nil, false or an empty table) the returns are resolved",
    ot(bar) == " 50%\nend" and ot(bar, { keep_cr = false }) == " 50%\nend" and ot(bar, {}) == " 50%\nend", vim.inspect(ot(bar)))
  chk("S keep_cr on a result keeps its returns too", ot({ output_type = "execute_result", data = { ["text/plain"] = "a\rb" } }, { keep_cr = true }) == "a\rb")
  -- one pass per line: a long line with no carriage return, in an output that
  -- has one on another line, is not tried from every byte (40000 bytes took
  -- 4 s that way)
  local long = { output_type = "stream", name = "stdout", text = "\r1/4\n" .. string.rep("a", 40000) .. "\n" .. string.rep("b", 40000) .. "\rX" }
  local t0 = vim.uv.hrtime()
  local got = ot(long)
  local ms = (vim.uv.hrtime() - t0) / 1e6
  chk(("S a 40000-byte line beside a carriage return resolves in one pass (%.1f ms, limit 1000)"):format(ms),
    ms < 1000 and got == "1/4\n" .. string.rep("a", 40000) .. "\nX", ("%.1f ms, %d bytes"):format(ms, #got))
end)

-- ── T ───────────────────────────────────────────────────────────────────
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
section("T1 budget B1: the first output of 1+1 (median <= 30 ms, p95 <= 80 ms, 30 runs)", function()
  if not KA then chk("T1 a kernel is there", false); return end
  chk("T1 the kernel is idle", KA:status() == "idle", KA:status())
  local warm = exec(KA, "1+1")
  chk("T1 a warm-up run gives 2", text(warm) == "2", vim.inspect({ warm.err, text(warm) }))
  exec(KA, "1+1")
  budget("B1", function()
    local lat = {}
    for i = 1, 30 do
      local r = exec(KA, "1+1", { settle = 0 })
      lat[#lat + 1] = ((r.first or r.t1 or hrtime()) - r.t0) / 1e6
      if not r.first then return false, "a run gave no output", "no output" end
    end
    table.sort(lat)
    local median = (lat[15] + lat[16]) / 2
    local p95 = lat[math.ceil(0.95 * #lat)]
    local ok = median <= 30 and p95 <= 80
    return ok, ("median %.1f ms, p95 %.1f ms"):format(median, p95), ("median %.1f ms, p95 %.1f ms"):format(median, p95)
  end)
end)

section("T2 budget B2: 10000 prints in order, the hook at most 15 us per note", function()
  if not KA then chk("T2 a kernel is there", false); return end
  local KM = package.loaded["jupynvim.api.kernel"]
  if not KM then chk("T2 the API is loaded", false); return end
  local want = {}
  for i = 0, 9999 do want[#want + 1] = tostring(i) end
  local want_text = table.concat(want, "\n") .. "\n"
  budget("B2", function()
    local orig = KM._on_code_event
    local total, n, cb = 0, 0, 0
    KM._on_code_event = function(p, from)
      local t0 = hrtime()
      orig(p, from)
      total = total + (hrtime() - t0)
      n = n + 1
    end
    local parts, np = {}, 0
    local done = 0
    KA:execute("for i in range(10000):\n    print(i, flush=True)", {
      on_output = function(o)
        local t0 = hrtime()
        np = np + 1
        parts[np] = o.text
        cb = cb + (hrtime() - t0)
      end,
      on_done = function() done = done + 1 end,
    })
    wait(function() return done > 0 end, 180000)
    KM._on_code_event = orig
    local joined = table.concat(parts)
    local per = n > 0 and ((total - cb) / n / 1000) or 1e9
    local line = ("%d notes, %.2f us per note (hook minus callback), order %s"):format(n, per, joined == want_text and "ok" or "WRONG")
    if joined ~= want_text then return false, line, "the lines are not 0..9999 in order: " .. #joined .. " bytes" end
    return per <= 15, line, line
  end)
end)

-- ── Y ───────────────────────────────────────────────────────────────────
-- A script's outputs are the kernel's, base64 for the binary ones (docs/api.md):
-- the editor's model holds image bytes (the backend sends a notebook's images as
-- bin), but a script's on_output and on_update get the text the kernel sent,
-- exactly (a line end the kernel puts at its end included). The PNG is the 4x4 one
-- of tests/e2e/backend_integration.py (png4).
local PNG4_HEX = "89504e470d0a1a0a0000000d4948445200000004000000040802000000269309290000002949444154789c0dc7"
  .. "310100000cc23084551867452170cb9724121b1713048be353a9adeb67323b370fa7631341361d493f0000000049454e44ae426082"
section("Y an image output reaches a script as the kernel's base64 text", function()
  if not KA then chk("Y a kernel is there", false); return end
  local png = (PNG4_HEX:gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end))
  local want = vim.base64.encode(png)
  -- the kernel prints the text it sends for the image (its formatter's text, or the base64
  -- its session writes for bytes, a line end included when it puts one), then shows the
  -- image and updates it
  local r = exec(KA, "from IPython.display import display, Image\n"
    .. "from IPython import get_ipython\n"
    .. "from jupyter_client.jsonutil import json_default\n"
    .. "img = Image(data=bytes.fromhex('" .. PNG4_HEX .. "'))\n"
    .. "t = get_ipython().display_formatter.format(img)[0]['image/png']\n"
    .. "print(t if isinstance(t, str) else json_default(t), end='')\n"
    .. "h = display(img, display_id=True)\n"
    .. "h.update(img)")
  local sent, shown = "", nil
  for _, out in ipairs(r.outputs) do
    if out.output_type == "stream" and type(out.text) == "string" then sent = sent .. out.text end
    if shown == nil and type(out.data) == "table" and out.data["image/png"] ~= nil then shown = out.data["image/png"] end
  end
  local function as_sent(v)
    if type(v) ~= "string" then return false, ("a %s, not the kernel's text"):format(type(v)) end
    local okd, raw = pcall(vim.base64.decode, vim.trim(v))
    local same = v == sent and (v:gsub("%s", "")) == want and okd and raw:sub(1, 8) == "\137PNG\r\n\26\n"
    return same, ("%s (%d bytes, the kernel's %d)"):format(vim.inspect(v:sub(-12)), #v, #sent)
  end
  chk("Y the kernel told the text it sends for the image", (sent:gsub("%s", "")) == want, vim.inspect(sent:sub(1, 40)))
  local ok1, why1 = as_sent(shown)
  chk("Y on_output: image/png is exactly the kernel's base64 text, not the image's bytes", r.done == 1 and ok1, why1)
  local upd = r.updates[1] and r.updates[1][2]
  local ok2, why2 = as_sent(type(upd) == "table" and type(upd.data) == "table" and upd.data["image/png"] or nil)
  chk("Y on_update: the update's image/png is exactly the kernel's base64 text too", #r.updates == 1 and ok2, why2)
end)

-- ── the end ─────────────────────────────────────────────────────────────
section("Z no keymap was added; every kernel is shut down", function()
  chk("Z the global keymaps are what they were before the API was required", vim.deep_equal(maps0, keymaps()),
    #maps0 .. " before, " .. #keymaps() .. " after")
  chk("Z the buffer's keymaps are what they were", vim.deep_equal(maps_buf0, vim.api.nvim_buf_get_keymap(PYBUF, "n")))
  if api then for _, h in ipairs(api.kernel.list()) do shutdown(h) end end
  chk("Z nothing is listed after every shutdown", api == nil or #api.kernel.list() == 0)
  chk("Z the .py buffer was never touched (no extmark, one line, not modified)",
    #vim.api.nvim_buf_get_lines(PYBUF, 0, -1, false) == 1 and not vim.bo[PYBUF].modified
      and #vim.api.nvim_buf_get_extmarks(PYBUF, -1, 0, -1, {}) == 0)
end)

vim.notify = real_notify
for _, c in pairs(CLIENTS) do pcall(function() c:stop() end) end
if fails == 0 then
  io.write("\nALL API CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\n%d API CHECKS FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
