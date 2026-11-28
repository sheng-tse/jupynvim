-- One case of tests/spec/native/native_spec.lua in a fresh Neovim, because the library
-- loads once per process:
--
--   nvim --headless -u NONE -l tests/lib/native/child_case.lua <repo> <case>
--
-- Prints one JSON line { available, status, notes, loaded_after_setup,
-- extra } and quits. notes are the vim.notify calls the case made (a
-- recorder replaces vim.notify), extra.require_ms is what
-- require("jupynvim.native") cost.
--
-- Cases:
--   plain    available() three times (one notice at most, whatever the state)
--   setup    require("jupynvim").setup({}) first: is jupynvim.native loaded
--            after it? Then available()
--   cfg_off  setup({ native = { enabled = false } }), then available()
--   noffi    a Neovim without LuaJIT: no ffi module and no jit table
--            ($JNV_TEST_NOFFI=1 does the same before any other case)
--   fast     the first available() and a submit from inside a luv callback
--   cfg_path setup({ native = { path = "$JNV_TEST_LIB" } }), first used from a
--            luv callback
--   setup_json require("jupynvim").setup(opts), opts the JSON object in
--            $JNV_TEST_SETUP (default {}), then available()
--   health   require("jupynvim").setup(opts), opts the JSON object in
--            $JNV_TEST_SETUP (default {}), then :checkhealth jupynvim;
--            extra.health is the report's text, extra.config_native the
--            merged native config, extra.bg_starts the background installs
--            it asked for (install.lua's run_lib_background is replaced by
--            a counter, so none ever runs). $JNV_TEST_LIB_TARGET stands in for the
--            installer's answer to "which library prebuilt is made here":
--            "none", or "<target>:<ext>"; with it, $JNV_TEST_LIB_REFUSED is
--            the reason a refused library prebuilt was recorded with.
--   wanted   setup(opts) as setup_json, then plugin_lib_wanted() only
--            (extra.wanted, extra.why, extra.clibs); nothing loads. With
--            $JNV_TEST_CONFIG_THROWS=1 the main module throws on every read
--            after setup(), as a config that cannot be read would
--   ready    when_ready(cb) with a 2 ms timer running; $JNV_TEST_FAST=1
--            calls it from a luv callback; extra.call_ms, extra.max_gap_ms,
--            extra.ready = { ok, state, fast, before_return, ms (from the
--            call to the callback) }, extra.warm = { started, done, ms, err,
--            killed, late, fallback, how, pid and exited (the probe's) }; right after
--            the call (not with $JNV_TEST_FAST) the main thread's own
--            library loads are timed: extra.ts_ms, Neovim's bundled lua
--            parser by its path (false when there is none), and
--            extra.ffi_c_ms, a first ffi.C lookup. It waits for the
--            callback up to $JNV_TEST_READY_WAIT_MS (default 10000) ms
--   heal     setup(opts) as setup_json; install.lua's run_lib_background
--            replaced by a counter; then when_ready twice ($JNV_TEST_SYNC=1:
--            available() once instead); extra.bg_starts, extra.bg_dir,
--            extra.bg_state, extra.fix, extra.bg_starts_at_cb (the count
--            when the first callback ran)
--   (health) with $JNV_TEST_BG set, the main module's _lib_bg_state is that
--            value right after setup(), as during a background install
--   await_nested await (native.lua) inside callbacks on private contexts:
--            in a pump callback and in an inline callback inside an await,
--            on new jobs and on completions a batch below it holds (up to
--            three levels deep), an inner await that polls more records
--            than the outer batch has handled, and the poll order such an
--            await keeps; the case makes its checks and
--            reports them in extra.checks ({ name, ok, detail } each), with
--            extra.await_done once every scenario ran
--
-- Every case: extra.log_path, the file jupynvim.log writes to, and
-- extra.columns and extra.echospace, the screen width the notices met and
-- the room a message has there without a hit-enter prompt (v:echospace).
-- $JNV_TEST_COLUMNS sets 'columns' first (headless: 80); $JNV_TEST_PROBE_MS
-- sets the loader's limit for its probe (native.lua _probe_ms).
local repo, case = arg[1], arg[2]
if not repo or not case then
  io.stderr:write("usage: nvim --headless -u NONE -l child_case.lua <repo> <case>\n")
  vim.cmd("cquit 2")
  return
end
vim.opt.runtimepath:prepend(repo)
package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path

local notes = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(msg, level) notes[#notes + 1] = { msg = tostring(msg), level = level } end
local out = { notes = notes, extra = {} }
if (vim.env.JNV_TEST_COLUMNS or "") ~= "" then vim.o.columns = tonumber(vim.env.JNV_TEST_COLUMNS) end
if (vim.env.JNV_TEST_PROBE_MS or "") ~= "" then
  require("jupynvim.native")._probe_ms = tonumber(vim.env.JNV_TEST_PROBE_MS)
end

if case == "noffi" or vim.env.JNV_TEST_NOFFI == "1" then
  package.loaded.ffi = nil
  package.preload.ffi = function() error("module 'ffi' not found") end
  _G.jit = nil
end

local function require_native()
  local t0 = vim.uv.hrtime()
  local N = require("jupynvim.native")
  out.extra.require_ms = (vim.uv.hrtime() - t0) / 1e6
  return N
end

-- run fn inside a luv timer callback (a fast event), then wait for it and
-- for done() (optional) on the main loop
local function in_fast(fn, done)
  local timer = vim.uv.new_timer()
  local fired = false
  timer:start(0, 0, function()
    fn()
    timer:close()
    fired = true
  end)
  vim.wait(3000, function() return fired and (not done or done()) end, 1)
  vim.wait(50)
end

local N
if case == "plain" or case == "noffi" then
  N = require_native()
  out.available = N.available()
  N.available()
  N.available()
elseif case == "fast" then
  -- the first use comes from a fast event (a luv callback), where vim.fn
  -- (most of it), vim.env and nvim_create_autocmd are not allowed
  N = require_native()
  in_fast(function()
    out.extra.in_fast = vim.in_fast_event()
    local ok, avail = pcall(N.available)
    out.extra.load_ok, out.extra.load_err = ok, (not ok) and tostring(avail) or nil
    out.available = ok and avail or false
    if out.available then
      out.extra.submitted = N.submit(N.KIND.ECHO, "from a fast event", {}, function(_, v)
        out.extra.echo, out.extra.echo_fast = v, vim.in_fast_event()
      end) ~= nil
    end
  end, function() return out.extra.echo ~= nil or not out.available end)
  local okh, hooks = pcall(vim.api.nvim_get_autocmds, { group = "jupynvim_native", event = "VimLeavePre" })
  out.extra.leave_hooks = okh and #hooks or 0
elseif case == "cfg_path" then
  -- setup({ native = { path } }) with an environment variable in it, first
  -- used from a fast event
  require("jupynvim").setup({ native = { path = "$JNV_TEST_LIB" } })
  N = require_native()
  in_fast(function()
    local ok, avail = pcall(N.available)
    out.extra.load_ok, out.extra.load_err = ok, (not ok) and tostring(avail) or nil
    out.available = ok and avail or false
  end)
elseif case == "setup_json" then
  local opts = {}
  if (vim.env.JNV_TEST_SETUP or "") ~= "" then opts = vim.json.decode(vim.env.JNV_TEST_SETUP) end
  require("jupynvim").setup(opts)
  N = require_native()
  out.available = N.available()
elseif case == "wanted" then
  -- whether the background install would fetch the plugin's own library:
  -- settings only, so nothing below may load the library either
  local opts = {}
  if (vim.env.JNV_TEST_SETUP or "") ~= "" then opts = vim.json.decode(vim.env.JNV_TEST_SETUP) end
  require("jupynvim").setup(opts)
  if vim.env.JNV_TEST_CONFIG_THROWS == "1" then
    package.loaded["jupynvim"] = setmetatable({}, { __index = function() error("test: config exploded") end })
  end
  N = require_native()
  local w, why = N.plugin_lib_wanted()
  out.extra.wanted, out.extra.why = w, why
  local clibs = 0
  for _ in pairs(debug.getregistry().jupynvim_native.clibs) do clibs = clibs + 1 end
  out.extra.clibs = clibs
  out.available = false
elseif case == "ready" then
  N = require_native()
  local okffi, cffi = pcall(require, "ffi")
  if okffi and vim.env.JNV_TEST_NOFFI ~= "1" then cffi.cdef("int getppid(void);") end
  -- the largest gap between the runs of a 2 ms timer, from just before
  -- the call until the callback
  local maxgap, last = 0, vim.uv.hrtime()
  local timer = vim.uv.new_timer()
  timer:start(2, 2, function()
    local t = vim.uv.hrtime()
    if t - last > maxgap then maxgap = t - last end
    last = t
  end)
  local got, returned, t_call = nil, false, nil
  local function cb(ok, st)
    got = { ok = ok, state = st.state, fast = vim.in_fast_event(), before_return = not returned,
            ms = (vim.uv.hrtime() - t_call) / 1e6 }
  end
  local function call()
    local t0 = vim.uv.hrtime()
    t_call = t0
    N.when_ready(cb)
    out.extra.call_ms = (vim.uv.hrtime() - t0) / 1e6
    returned = true
  end
  if vim.env.JNV_TEST_FAST == "1" then
    in_fast(call)
  else
    call()
    -- right away, while a first open may still run: the main thread's own
    -- library loads must not wait for it (on macOS a dlopen holds dyld's
    -- lock). Neovim's own parser, by its path: one that other processes
    -- opened before, so its own first open is quick.
    local parser = vim.fs.normalize(vim.fs.dirname(vim.fs.dirname(vim.v.progpath)) .. "/lib/nvim/parser/lua.so")
    out.extra.ts_ms = false
    if vim.uv.fs_stat(parser) then
      local t0 = vim.uv.hrtime()
      pcall(vim.treesitter.language.add, "lua", { path = parser })
      out.extra.ts_ms = (vim.uv.hrtime() - t0) / 1e6
    end
    if okffi and vim.env.JNV_TEST_NOFFI ~= "1" then
      local t0 = vim.uv.hrtime()
      local _ = cffi.C.getppid
      out.extra.ffi_c_ms = (vim.uv.hrtime() - t0) / 1e6
    end
  end
  vim.wait(tonumber(vim.env.JNV_TEST_READY_WAIT_MS) or 10000, function() return got ~= nil end, 1)
  local t = vim.uv.hrtime()
  if t - last > maxgap then maxgap = t - last end
  timer:stop()
  timer:close()
  out.extra.max_gap_ms = maxgap / 1e6
  out.extra.ready = got
  local w = debug.getregistry().jupynvim_native.warm
  -- a probe that ended, or was stopped at the limit, has exited by now or
  -- within moments: its exit callback marks it
  if got and w and w.proc and not w.exited then vim.wait(3000, function() return w.exited == true end, 5) end
  out.extra.warm = { started = w ~= nil, done = w and w.done, ms = w and w.ms, err = w and w.err,
                     killed = w and w.killed, late = w and w.late, fallback = w and w.fallback, how = w and w.how,
                     pid = w and w.proc and w.proc.pid, exited = w and w.exited }
  out.available = got and got.ok or false
elseif case == "heal" then
  -- a first use that finds the plugin's own library missing or stale asks
  -- for the background install a notebook open starts; available() never
  local opts = {}
  if (vim.env.JNV_TEST_SETUP or "") ~= "" then opts = vim.json.decode(vim.env.JNV_TEST_SETUP) end
  require("jupynvim").setup(opts)
  local I = require("jupynvim.backend.install")
  local starts = 0
  I.run_lib_background = function(dir)
    starts = starts + 1
    out.extra.bg_dir = dir
    return true
  end
  N = require_native()
  if vim.env.JNV_TEST_SYNC == "1" then
    N.available()
  else
    for i = 1, 2 do
      local got
      N.when_ready(function()
        got = true
        if i == 1 then out.extra.bg_starts_at_cb = starts end
      end)
      vim.wait(10000, function() return got end, 1)
    end
  end
  vim.wait(300) -- the ask is scheduled
  out.extra.bg_starts = starts
  out.extra.bg_state = require("jupynvim")._lib_bg_state
  out.extra.fix = N.status().fix
  out.available = N.status().state == "ok"
elseif case == "setup" or case == "cfg_off" then
  require("jupynvim").setup(case == "cfg_off" and { native = { enabled = false } } or {})
  out.loaded_after_setup = package.loaded["jupynvim.native"] ~= nil
  N = require_native()
  out.available = N.available()
elseif case == "health" then
  local opts = {}
  if (vim.env.JNV_TEST_SETUP or "") ~= "" then opts = vim.json.decode(vim.env.JNV_TEST_SETUP) end
  local J = require("jupynvim")
  J.setup(opts)
  if (vim.env.JNV_TEST_BG or "") ~= "" then J._lib_bg_state = vim.env.JNV_TEST_BG end
  out.loaded_after_setup = package.loaded["jupynvim.native"] ~= nil
  out.extra.config_native = vim.deepcopy(J.config.native)
  local I = require("jupynvim.backend.install")
  out.extra.bg_starts = 0
  I.run_lib_background = function()
    out.extra.bg_starts = out.extra.bg_starts + 1
    return true
  end
  local lt = vim.env.JNV_TEST_LIB_TARGET
  if lt and lt ~= "" then
    local target, ext = lt:match("^([^:]+):(.+)$")
    I._lib_target = function() return target and { target = target, ext = ext } or nil end
    local refused, known_bad = vim.env.JNV_TEST_LIB_REFUSED, I.known_bad
    I.known_bad = function(tag, t)
      if refused and refused ~= "" and t == "lib-" .. tostring(target) then return refused end
      return known_bad(tag, t)
    end
  end
  vim.cmd("checkhealth jupynvim")
  out.extra.health = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  N = require("jupynvim.native")
  out.available = N.available()
elseif case == "await_nested" then
  -- await inside callbacks (native.lua Ctx:await): the checks are made here,
  -- each reported in extra.checks as { name, ok, detail }, and
  -- extra.await_done is set once every scenario ran, so a crash or an
  -- error on the way leaves it out
  N = require_native()
  out.available = N.available()
  local checks = {}
  out.extra.checks = checks
  local function chk(name, cond, detail)
    checks[#checks + 1] = { name = name, ok = cond and true or false, detail = detail ~= nil and tostring(detail) or nil }
  end
  local function ms_since(t0) return (vim.uv.hrtime() - t0) / 1e6 end
  local function idle(ctx, what)
    chk(what .. ": nothing is pending and the stash is empty", ctx:pending_count() == 0 and #ctx.stash == 0,
      ("%d pending, %d stashed"):format(ctx:pending_count(), #ctx.stash))
  end
  local function ran_once(seen, names)
    local count = {}
    for _, name in ipairs(seen) do count[name] = (count[name] or 0) + 1 end
    for _, name in ipairs(names) do
      if count[name] ~= 1 then return false end
    end
    return #seen == #names
  end
  local function index_of(seen, name)
    for i, v in ipairs(seen) do if v == name then return i end end
  end
  if out.available then
    local E = N.KIND.ECHO
    -- 1. an await in a pump callback, on jobs submitted there, while the
    -- pump's batch still holds the records after this one
    local p1 = N._new_context({ workers = 2 })
    local seen, at_return = {}, nil
    local r1
    local function note(name) return function() seen[#seen + 1] = name end end
    p1:submit(E, "a", nil, function()
      seen[#seen + 1] = "a"
      local did = p1:submit(E, "d", { inline = true }, note("inline"))
      local eid = p1:submit(E, "e", nil, note("plain"))
      vim.uv.sleep(50) -- both complete
      r1 = p1:await({ [did] = true, [eid] = true }, 1000)
      at_return = table.concat(seen, ",")
    end)
    for _, k in ipairs({ "b", "c", "f", "g", "h" }) do p1:submit(E, k, nil, note(k)) end
    vim.uv.sleep(150) -- the loop is blocked: every job completes, none is dispatched
    vim.wait(3000, function() return #seen >= 8 end, 2)
    vim.wait(50)
    local s = table.concat(seen, ",")
    chk("1 an await in a pump callback returns true", r1 == true, r1)
    chk("1 the inline job's callback ran inside the await, the plain one's did not",
      at_return ~= nil and at_return:find("inline", 1, true) ~= nil and at_return:find("plain", 1, true) == nil, at_return)
    chk("1 every callback ran exactly once (the pump's batch stayed intact)",
      ran_once(seen, { "a", "b", "c", "f", "g", "h", "inline", "plain" }), s)
    local last = index_of(seen, "plain") or 0
    local after = true
    for _, k in ipairs({ "a", "b", "c", "f", "g", "h" }) do
      if (index_of(seen, k) or math.huge) > last then after = false end
    end
    chk("1 the plain job's callback ran from the pump, after the whole batch", after, s)
    idle(p1, "1")
    p1:close()

    -- 2. an await in an inline callback inside an await, on a job submitted there
    local p2 = N._new_context({ workers = 2 })
    local order = {}
    local x2
    local x1 = p2:submit(E, "x1", { inline = true }, function()
      order[#order + 1] = "x1"
      x2 = p2:submit(E, "x2", { inline = true }, function() order[#order + 1] = "x2" end)
      local r = p2:await({ [x2] = true }, 1000)
      order[#order + 1] = "x1 after " .. tostring(r)
    end)
    local r2 = p2:await({ [x1] = true }, 2000)
    chk("2 an await in an inline callback inside an await: x1, x2, then x1 after true",
      r2 == true and table.concat(order, ",") == "x1,x2,x1 after true", table.concat(order, ","))
    idle(p2, "2")
    p2:close()

    -- 3. an await in a pump callback on jobs whose completions that pump's
    -- batch already holds (one worker: the batch is A, B, C)
    local p3 = N._new_context({ workers = 1 })
    local s3, ms3, r3 = {}, nil, nil
    local B, C
    p3:submit(E, "A", nil, function()
      s3[#s3 + 1] = "A"
      local t0 = vim.uv.hrtime()
      r3 = p3:await({ [B] = true, [C] = true }, 1000)
      ms3 = ms_since(t0)
      s3[#s3 + 1] = "A after " .. tostring(r3)
    end)
    B = p3:submit(E, "B", { inline = true }, function() s3[#s3 + 1] = "B" end)
    C = p3:submit(E, "C", nil, function() s3[#s3 + 1] = "C" end)
    vim.uv.sleep(150)
    vim.wait(3000, function() return #s3 >= 4 end, 2)
    vim.wait(50)
    chk("3 an await on completions its pump's batch holds returns true at once (under 100 ms of 1000)",
      r3 == true and ms3 ~= nil and ms3 < 100, ("%s after %s ms"):format(tostring(r3), tostring(ms3)))
    chk("3 the held inline job ran inside the await, the held plain one after it, from its batch, once",
      table.concat(s3, ",") == "A,B,A after true,C", table.concat(s3, ","))
    idle(p3, "3")
    p3:close()

    -- 4. an await in an inline callback on jobs whose completions the outer
    -- await's batch already holds (one worker: the batch is x1, x2, p)
    local p4 = N._new_context({ workers = 1 })
    local s4, ms4, r4 = {}, nil, nil
    local X2, P
    local X1 = p4:submit(E, "x1", { inline = true }, function()
      s4[#s4 + 1] = "x1"
      local t0 = vim.uv.hrtime()
      r4 = p4:await({ [X2] = true, [P] = true }, 1000)
      ms4 = ms_since(t0)
      s4[#s4 + 1] = "x1 after " .. tostring(r4)
    end)
    X2 = p4:submit(E, "x2", { inline = true }, function() s4[#s4 + 1] = "x2" end)
    P = p4:submit(E, "p", nil, function() s4[#s4 + 1] = "p" end)
    vim.uv.sleep(150)
    local r4o = p4:await({ [X1] = true }, 2000)
    local at4 = table.concat(s4, ",")
    vim.wait(1000, function() return #s4 >= 4 end, 2)
    vim.wait(50)
    chk("4 an await on completions the outer await's batch holds returns true at once (under 100 ms of 1000)",
      r4o == true and r4 == true and ms4 ~= nil and ms4 < 100, ("%s %s after %s ms"):format(tostring(r4o), tostring(r4), tostring(ms4)))
    chk("4 the held inline job ran inside the inner await, the held plain one waits for the pump",
      at4 == "x1,x2,x1 after true", at4)
    chk("4 each ran once, the plain one from the pump", table.concat(s4, ",") == "x1,x2,x1 after true,p", table.concat(s4, ","))
    idle(p4, "4")
    p4:close()

    -- 5. the poll order when an await in a pump callback stashes and the
    -- pump's batch is full (one worker: 200 completions in submit order;
    -- the batch is 64, the await stashes the next 64)
    local p5 = N._new_context({ workers = 1 })
    local s5, ids5, r5 = {}, {}, nil
    for i = 1, 200 do
      ids5[i] = p5:submit(E, tostring(i), nil, function()
        s5[#s5 + 1] = i
        if i == 1 then r5 = p5:await({ [ids5[70]] = true }, 1000) end
      end)
    end
    vim.uv.sleep(300)
    vim.wait(3000, function() return #s5 >= 200 end, 2)
    vim.wait(50)
    local inorder, firstbad = #s5 == 200, nil
    for i = 1, 200 do
      if s5[i] ~= i then
        inorder, firstbad = false, ("at %d: %s"):format(i, tostring(s5[i]))
        break
      end
    end
    chk("5 the await returns true", r5 == true, r5)
    chk("5 all 200 callbacks ran in poll order, the stashed ones before anything polled after them", inorder,
      firstbad or #s5)
    idle(p5, "5")
    p5:close()

    -- 6. the poll order when an inline callback inside an await stashes
    -- while the outer await's batch still holds plain records (one worker:
    -- the batch is p1, x, p2; p3 is submitted in x's callback)
    local p6 = N._new_context({ workers = 1 })
    local s6 = {}
    p6:submit(E, "p1", nil, function() s6[#s6 + 1] = "p1" end)
    local X = p6:submit(E, "x", { inline = true }, function()
      s6[#s6 + 1] = "x"
      local P3 = p6:submit(E, "p3", nil, function() s6[#s6 + 1] = "p3" end)
      p6:await({ [P3] = true }, 1000)
    end)
    p6:submit(E, "p2", nil, function() s6[#s6 + 1] = "p2" end)
    vim.uv.sleep(150)
    local r6 = p6:await({ [X] = true }, 2000)
    vim.wait(1000, function() return #s6 >= 4 end, 2)
    vim.wait(50)
    chk("6 the stash keeps the poll order: x, then p1, p2, p3 from the pump",
      r6 == true and table.concat(s6, ",") == "x,p1,p2,p3", table.concat(s6, ","))
    idle(p6, "6")
    p6:close()

    -- 7. an await in an inline callback inside an await that polls more
    -- records than the outer await has handled, while the outer await's
    -- batch still holds inline records nobody awaits (one worker: the outer
    -- batch is x1, y1, y2, y3; z1 to z4 are submitted in x1's callback and
    -- complete before the inner await polls). The inner await polls into an
    -- array of its own, so y1 to y3 stay intact and run once, when the outer
    -- batch reaches them
    local p7 = N._new_context({ workers = 1 })
    local s7, r7in = {}, nil
    local function note7(name) return function() s7[#s7 + 1] = name end end
    local X7 = p7:submit(E, "x1", { inline = true }, function()
      s7[#s7 + 1] = "x1"
      local want = {}
      for k = 1, 4 do want[p7:submit(E, "z" .. k, { inline = true }, note7("z" .. k))] = true end
      vim.uv.sleep(60) -- z1 to z4 complete
      r7in = p7:await(want, 1000)
      s7[#s7 + 1] = "x1 after " .. tostring(r7in)
    end)
    for k = 1, 3 do p7:submit(E, "y" .. k, { inline = true }, note7("y" .. k)) end
    vim.uv.sleep(150) -- x1 and y1 to y3 complete, none is dispatched
    local r7 = p7:await({ [X7] = true }, 2000)
    -- taken before any vim.wait: what ran inside the outer await, not what
    -- the pump ran after it (an inline completion the await polls runs
    -- inside it whether or not the await waits for it)
    local at7 = table.concat(s7, ",")
    vim.wait(500, function() return #s7 >= 9 end, 2)
    vim.wait(50)
    local o7 = table.concat(s7, ",")
    chk("7 both awaits return true", r7 == true and r7in == true, ("%s %s"):format(tostring(r7), tostring(r7in)))
    chk("7 every callback ran exactly once (the outer await's batch stayed intact)",
      ran_once(s7, { "x1", "z1", "z2", "z3", "z4", "x1 after true", "y1", "y2", "y3" }), o7)
    chk("7 the inner await's own completions ran inside it, y1 to y3 when the outer batch reached them",
      o7 == "x1,z1,z2,z3,z4,x1 after true,y1,y2,y3", o7)
    chk("7 y1 to y3 ran inside the outer await (the order at its return is the whole order)",
      at7 == "x1,z1,z2,z3,z4,x1 after true,y1,y2,y3", at7)
    idle(p7, "7")
    p7:close()

    -- 8. three levels: a pump callback awaits an inline job whose callback
    -- awaits a record the pump's batch holds, two frames below it (one
    -- worker: the pump's batch is A, B, C; Q is submitted in A's callback
    -- and completes before A's await polls)
    local p8 = N._new_context({ workers = 1 })
    local s8, r8mid, r8in, ms8 = {}, nil, nil, nil
    local B8
    p8:submit(E, "A", nil, function()
      s8[#s8 + 1] = "A"
      local Q = p8:submit(E, "Q", { inline = true }, function()
        s8[#s8 + 1] = "Q"
        local t0 = vim.uv.hrtime()
        r8in = p8:await({ [B8] = true }, 1000)
        ms8 = ms_since(t0)
        s8[#s8 + 1] = "Q after " .. tostring(r8in)
      end)
      vim.uv.sleep(30) -- Q completes
      r8mid = p8:await({ [Q] = true }, 2000)
    end)
    B8 = p8:submit(E, "B", { inline = true }, function() s8[#s8 + 1] = "B" end)
    p8:submit(E, "C", nil, function() s8[#s8 + 1] = "C" end)
    vim.uv.sleep(150) -- A, B and C complete, none is dispatched
    vim.wait(4000, function() return #s8 >= 5 end, 2)
    vim.wait(50)
    chk("8 the innermost await sees the record two frames below it: true at once (under 100 ms of 1000)",
      r8in == true and ms8 ~= nil and ms8 < 100, ("%s after %s ms"):format(tostring(r8in), tostring(ms8)))
    chk("8 the middle await returns true", r8mid == true, r8mid)
    chk("8 B ran inside the innermost await, C after it from the pump's batch, each once",
      table.concat(s8, ",") == "A,Q,B,Q after true,C", table.concat(s8, ","))
    idle(p8, "8")
    p8:close()
    out.extra.await_done = true
  end
else
  io.stderr:write("unknown case " .. tostring(case) .. "\n")
  vim.cmd("cquit 2")
  return
end

-- the notice is scheduled; let it land
vim.wait(100)
out.status = N.status()
if not out.available and case ~= "wanted" and case ~= "ready" and case ~= "heal" then
  local r, e = N.submit(N.KIND.NOP, "", {}, nil)
  out.extra.submit_nil, out.extra.submit_err = r == nil, e
  local ok, msg = N.call(N.KIND.NOP, "")
  out.extra.call_ok, out.extra.call_msg = ok, msg
end
local okl, Lg = pcall(require, "jupynvim.log")
if okl and type(Lg) == "table" and type(Lg.path) == "function" then out.extra.log_path = Lg.path() end
out.extra.columns, out.extra.echospace = vim.o.columns, vim.v.echospace
-- on a line of its own: :checkhealth writes progress to stdout with no newline
io.stdout:write("\n", vim.json.encode(out), "\n")
vim.cmd("qa!")
