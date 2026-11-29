-- The offscreen web engine seen from Lua: lua/jupynvim/web/init.lua and the web
-- side of lua/jupynvim/native.lua, on the real helper (jupynvim-web) and
-- the real library, with the helper's test engine (fake).
--
--   nvim --headless -u NONE -c "luafile tests/spec/web/web_spec.lua" -c "cquit 3"
--
-- W1  nothing starts and no folder is made at require or setup(): no
--     jupynvim-web process below this Neovim (WG-27)
-- W2  a render: its size, its pixels, and the cache folder made before the
--     helper's log is opened
-- W3  the same render again is a cache hit that needs no helper
-- W4  two renders share one helper
-- W5  a live view: on_open, on_frame after a change, eval, post and its
--     message, a call queued before the open completes, load and input
-- W6  view:close(); a call queued before a failed open is still answered
--     when the view was closed while opening (in W10)
-- W7  the helper killed (SIGKILL by pid): an open view is lost and refuses
--     calls, and the next render runs on a new helper; W7b killed until
--     restarts pause: failing, its notice, status line and note, cache hits
--     still answered, and configuring again ends the pause
-- W8  JUPYNVIM_WEB=off; W9 setup({ web = { enabled = false } }); W8b
--     libjupynvim turned off or missing (a fresh Neovim): no notice of ours
-- W10 a helper path that does not exist: requests fail `failing` naming it,
--     one notice per session (from an error code or an event alone), none
--     for cache hits, and no install starts
-- W11 B2: what a render of 1 MiB costs the UI thread
-- W12 B3 and B4: the pump to the callback of a frame reply, the pre-pass
--     over a batch of 64, and a cache hit's round trip (each budget of W11
--     and W12 read by the load factor, Load below)
-- W13 web.stop() with a view open calls its on_lost("stopped"); idle_exit
--     stops an idle helper (stopped, reason idle, no crash)
-- W14 Neovim's exit (native.shutdown) ends the helper within 1 s (last)
-- W15 :JupynvimWeb status, stop (and stop with nothing running) and
--     install (headless Chrome, its notices, the hello's Chrome list);
--     through the real background job, the outcome says whether the build
--     started once with the configured sandbox (a stub whose sandbox
--     cannot start: kept, and the notice says so)
-- W16 :checkhealth's web engine section (a stub vim.health): a line for
--     every engine whatever the preference, then the preference's pick or
--     a warning with advice that fits it (a stub helper for the advice)
-- W17 the same spec on Neovim 0.11 (run it with that binary too)
-- W18 the library's symbol list equals the functions of its declarations
-- W19 three replies in one batch with no cache, and a callback that runs
--     the event loop: the other two still get their own frames
-- W20 a frame event of a live view carries its frame
-- W21 a frame is lent to the callback that gets it and freed when that
--     returns: a live view's frames, handled or not, never wait for the
--     garbage collector (it runs stopped here); web.keep(info) keeps one,
--     web.release frees it, and a callback that frees info.buf itself does
--     no harm
-- W22 the hello's sandbox: "sandbox":true by default, false with
--     web.sandbox = false (the config text the library gets); on Linux
--     :checkhealth starts each WebKit engine once with that sandbox and
--     shows a sandbox reason with its advice
-- W24 (WG-25) macOS with the defaults: the system WebKit renders, nothing
--     is fetched (no headless Chrome install, no curl, no folder for it)
-- W25 (RM-10) no web engine: web.note() and the one notice offer
--     :JupynvimWeb install where Google builds headless Chrome (macOS,
--     Linux x86_64 and aarch64), name the packages where it does not
--     (Linux riscv64); :checkhealth's headless Chrome line and its advice,
--     the fetched build started once (a warning when its sandbox cannot
--     start here, the OK line with web.sandbox = false)
-- W26 a helper missing from the plugin's own place is installed in the
--     background once a session (requests fail `failing` meanwhile, the
--     note says so), and the next request uses it; a download the install
--     refused (its signature, or the release base) is one notice that
--     fits the message line at 80 and at 50 columns, the whole line in
--     :messages and the log
-- W27 web.render_svg: an SVG drawn as an image and handed back as a PNG
--     of the size asked, cached the second time; nothing when the engine
--     is turned off (cb on a later tick); bad arguments are errors
-- W28 setup() registers render_svg with Image.set_svg_renderer (when the
--     image module has it) and starts nothing; the function it registers
--     gives a PNG (a fresh Neovim)
-- W23 web_send's head and body are read in place by the library, so the
--     default context's pending entry holds both (the very strings) until
--     the callback and not after; only when that holds, a render runs
--     through five full collections of the garbage collector while it waits
--     for a helper's start, and the helper received its exact bytes (the
--     FNV-1a 64 the test engine's hello "sums" adds to its reply)
--
-- Every pixel check reads info.buf inside its callback: that is the only
-- time it is valid.
--
-- It needs the library and the helper, which section 1 of tests/run_all.sh
-- builds (cd core && cargo build --release). A missing one is a failure.

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
local function section(title) io.write("\n-- " .. title .. "\n") end

local REPO = vim.fn.getcwd()
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
local ffi = require("ffi")
local EXT = jit.os == "OSX" and "dylib" or "so"
local LIB = REPO .. "/core/target/release/libjupynvim." .. EXT
local HELPER = REPO .. "/core/target/release/jupynvim-web"
local FIX = REPO .. "/tests/fixtures/web/"

-- The spec owns the web engine's environment: the test engine, and none
-- of the caller's settings.
vim.env.JUPYNVIM_WEB_ENGINE = "fake"
vim.env.JUPYNVIM_WEB = nil
vim.env.JUPYNVIM_CHROME = nil
vim.env.JUPYNVIM_WEB_LOG = nil

local function now() return vim.uv.hrtime() end
local function ms_since(t0) return (vim.uv.hrtime() - t0) / 1e6 end
local function has(s, sub) return type(s) == "string" and s:find(sub, 1, true) ~= nil end
local function exists(p) return vim.uv.fs_stat(p) ~= nil end
local function wait(cond, ms) return vim.wait(ms or 5000, cond, 2) end
-- The load factor the wall-clock budgets here are read by: max(1, L / N),
-- L the 1-minute load average, N the logical CPUs. CPU-bound work with L
-- runnable threads on N CPUs runs about L / N times slower; at rest the
-- factor is 1.00, so the budget itself is checked. (One table: the main
-- chunk is near Lua's limit of 200 locals.)
local Load = {}
function Load.factor()
  local l = vim.uv.loadavg()
  local n = vim.uv.available_parallelism and vim.uv.available_parallelism() or #vim.uv.cpu_info()
  return math.max(1, l / math.max(n, 1))
end
-- A gauge of the largest load factor read: at its start, then by sample()
-- (after the series it covers).
function Load.gauge()
  local g = { f = Load.factor() }
  function g.sample() g.f = math.max(g.f, Load.factor()) end
  return g
end
-- `value` (ms) against `budget` read by the gauge (sampled once more):
-- whether it holds, and "<value> ms (budget <b> ms, load factor <f>, limit <l> ms)".
function Load.within(value, budget, g)
  g.sample()
  local lim = budget * g.f
  return value < lim, ("%.4f ms (budget %s ms, load factor %.2f, limit %.4f ms)"):format(value, budget, g.f, lim)
end
local function p95(t)
  local s = vim.deepcopy(t)
  table.sort(s)
  return s[math.max(1, math.ceil(#s * 0.95))] or 0
end
local function read(name)
  local f = assert(io.open(FIX .. name, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end
local function manifest_version(dir)
  for line in io.lines(dir .. "/core/Cargo.toml") do
    local v = line:match('^version%s*=%s*"([^"]+)"')
    if v then return v end
  end
end
local VERSION = manifest_version(REPO)

-- Every vim.notify, kept (the notices are counted). Neovim's own stays in
-- notes.nvim, for the checks of what the message line and :messages get.
local notes = { nvim = vim.notify }
vim.notify = function(msg, level) notes[#notes + 1] = { msg = tostring(msg), level = level } end
local function warns()
  local out = {}
  for _, n in ipairs(notes) do
    if n.level == vim.log.levels.WARN then out[#out + 1] = n.msg end
  end
  return out
end

-- Engine events through the User autocmd.
local engine_events = {}
vim.api.nvim_create_autocmd("User", {
  pattern = "JupynvimWebEngine",
  callback = function(a) engine_events[#engine_events + 1] = a.data end,
})
local function saw_engine(state)
  for _, e in ipairs(engine_events) do
    if type(e) == "table" and e.state == state then return e end
  end
end

-- Pixels: RGBA rows of width x 4 bytes, read in place.
local BLUE_RGBA = { 122, 162, 247, 255 }   -- #7aa2f7
local GREEN_RGBA = { 158, 206, 106, 255 }  -- #9ece6a
local RED_RGBA = { 247, 118, 142, 255 }    -- #f7768e
local PURPLE_RGBA = { 187, 154, 247, 255 } -- #bb9af7
local function colors(buf, w, h, want)
  if buf == nil then return false, "no frame buffer" end
  if type(w) ~= "number" or type(h) ~= "number" then return false, "no size" end
  local len = tonumber(buf.len)
  if len ~= w * h * 4 then return false, ("%d bytes for %d x %d"):format(len, w, h) end
  local p = buf.ptr
  for _, xy in ipairs({ { 0, 0 }, { w - 1, 0 }, { 0, h - 1 }, { math.floor(w / 2), math.floor(h / 2) } }) do
    local o = (xy[2] * w + xy[1]) * 4
    local got = { p[o], p[o + 1], p[o + 2], p[o + 3] }
    for k = 1, 4 do
      if got[k] ~= want[k] then
        return false, ("pixel (%d, %d) is %d %d %d %d"):format(xy[1], xy[2], got[1], got[2], got[3], got[4])
      end
    end
  end
  return true
end

local N, web, J
local pids = {}
-- web.keep and web.release through these, so a tree without them fails
-- their checks instead of stopping the spec
local function keep(info)
  if type(web.keep) ~= "function" then return nil end
  return web.keep(info)
end
local function release(buf)
  if type(web.release) == "function" then return web.release(buf) end
  if buf ~= nil then N.free(buf) end
end
local function state()
  local s = web.state()
  if type(s.pid) == "number" then pids[s.pid] = true end
  return s
end

-- Shut the library down (the helper goes with it) and leave with the verdict.
local function finish()
  if N then pcall(N.shutdown) end
  if fails == 0 then
    io.write("\nALL WEB CHECKS PASSED\n")
    vim.cmd("qa!")
  else
    io.write(("\nWEB: %d CHECK(S) FAILED\n"):format(fails))
    vim.cmd("cquit 1")
  end
end

-- A render, waited for: { ok, info, err } (or ok false and why when it was
-- refused at once). With want (RGBA), the frame's pixels are checked inside
-- the callback, the only time info.buf is valid: pix (true, or false and
-- why), and had_buf.
local function render_sync(html, opts, want, ms)
  local res
  local id, why = web.render(html, opts, function(ok, info, err)
    res = { ok = ok, info = info or {}, err = err, had_buf = info ~= nil and info.buf ~= nil }
    if want and ok then
      local cok, cwhy = colors(info.buf, info.width, info.height, want)
      res.pix, res.pix_why = cok, cwhy
    end
  end)
  if not id then return { ok = false, info = {}, refused = why } end
  wait(function() return res ~= nil end, ms or 10000)
  return res or { ok = false, info = {}, timeout = true }
end

io.write(("Neovim %s, %s\n"):format(tostring(vim.version()), jit.version))

section("files the spec needs")
chk("the library is built (" .. LIB .. ")", exists(LIB), "build it: cd core && cargo build --release")
chk("the helper is built (" .. HELPER .. ")", exists(HELPER), "build it: cd core && cargo build --release")
chk("the fixtures are there", exists(FIX .. "fake_blue.html") and exists(FIX .. "fake_live.html"))
chk("core/Cargo.toml names a version", VERSION ~= nil)

-- ── W18 the symbol list ──────────────────────────────────────────────────
section("W18 the library's symbol list and its declarations")
local okn, Nm = pcall(require, "jupynvim.native")
chk("W18 require(\"jupynvim.native\") works", okn and type(Nm) == "table", tostring(Nm))
if not okn then finish() return end
N = Nm
do
  local declared, listed = {}, {}
  for name in N._CDEF:gmatch("(jnv_[%w_]+)%s*%(") do declared[#declared + 1] = name end
  local syms = N._SYMBOLS
  chk("W18 native._SYMBOLS is a list", type(syms) == "table" and #syms > 0, tostring(syms))
  syms = type(syms) == "table" and syms or {}
  for _, s in ipairs(syms) do listed[s] = true end
  local missing, extra = {}, {}
  local dset = {}
  for _, d in ipairs(declared) do
    dset[d] = true
    if not listed[d] then missing[#missing + 1] = d end
  end
  for _, s in ipairs(syms) do
    if not dset[s] then extra[#extra + 1] = s end
  end
  chk("W18 every function declared in _CDEF is in _SYMBOLS", #missing == 0, table.concat(missing, ", "))
  chk("W18 every entry of _SYMBOLS is declared in _CDEF", #extra == 0, table.concat(extra, ", "))
  local web_at
  for i, s in ipairs(syms) do
    if s == "jnv_web_config" then web_at = i end
  end
  chk("W18 the five web exports follow jnv_text_free in header order", web_at ~= nil and syms[web_at - 1] == "jnv_text_free"
      and syms[web_at + 1] == "jnv_web_send" and syms[web_at + 2] == "jnv_web_frame"
      and syms[web_at + 3] == "jnv_web_state" and syms[web_at + 4] == "jnv_web_stop", table.concat(syms, " "))
end

-- ── W1 nothing at require or setup() ─────────────────────────────────────
section("W1 nothing starts and no folder is made at require or setup()")
-- jupynvim.log makes stdpath("cache")/jupynvim once, when it is first
-- required, at the path of that moment. So the plugin loads under a cache
-- home of its own first, and every later check uses a fresh one, where
-- only the web engine could make that folder.
do
  local XDG_A = vim.fn.tempname() .. "-xdg-a"
  vim.fn.mkdir(XDG_A, "p")
  vim.env.XDG_CACHE_HOME = XDG_A
end
local okj, Jm = pcall(require, "jupynvim")
chk("W1 require(\"jupynvim\") works", okj and type(Jm) == "table", tostring(Jm))
if not okj then finish() return end
J = Jm
local XDG_B = vim.fn.tempname() .. "-xdg-b"
vim.fn.mkdir(XDG_B, "p")
vim.env.XDG_CACHE_HOME = XDG_B
local CACHE_DIR = vim.fn.stdpath("cache") .. "/jupynvim"
chk("W1 the fresh cache home has no jupynvim folder", not exists(CACHE_DIR), CACHE_DIR)
local okw, Wm = pcall(require, "jupynvim.web")
chk("W1 require(\"jupynvim.web\") works", okw and type(Wm) == "table", tostring(Wm))
if not okw or type(Wm) ~= "table" then finish() return end
web = Wm
chk("W1 the module has keep and release (a frame outliving its callback)", type(web.keep) == "function"
    and type(web.release) == "function")
chk("W1 the require made no cache folder", not exists(CACHE_DIR))
chk("W1 the require loaded no library", N.status().state == "unloaded", N.status().state)
do
  local okset, serr = pcall(J.setup, {})
  chk("W1 setup({}) works", okset, serr)
end
chk("W1 setup() made no cache folder", not exists(CACHE_DIR))
chk("W1 setup() loaded no library", N.status().state == "unloaded", N.status().state)
chk("W1 web.state() has no pid", state().pid == nil, vim.inspect(state()))
-- The children of process p, those of each of its threads. Linux keeps a
-- child under the thread that started it, and nvim_get_proc_children reads
-- the main thread's list alone there (/proc/<p>/task/<p>/children), while
-- the library starts the helper from a thread of its own; so where /proc
-- has the thread lists they are all read. Other systems list a process's
-- children whole.
local function children_of(p)
  if not vim.uv.fs_stat("/proc/self/task") then return vim.api.nvim_get_proc_children(p) or {} end
  local out = {}
  for tid in vim.fs.dir("/proc/" .. p .. "/task") do
    local f = io.open(("/proc/%d/task/%s/children"):format(p, tid), "r")
    if f then
      for c in f:read("*a"):gmatch("%d+") do out[#out + 1] = tonumber(c) end
      f:close()
    end
  end
  return out
end
chk("W1 this Neovim has no child process", #children_of(vim.fn.getpid()) == 0, vim.inspect(children_of(vim.fn.getpid())))
-- WG-27: no engine process before the first use. By name, at any depth
-- below this Neovim (W4 checks that the same scan sees a running helper).
local function descendants_named(name)
  local found, queue = {}, { vim.fn.getpid() }
  while #queue > 0 do
    local p = table.remove(queue)
    for _, c in ipairs(children_of(p)) do
      local info = vim.api.nvim_get_proc(c)
      if type(info) == "table" and type(info.name) == "string" and info.name:find(name, 1, true) then
        table.insert(found, c)
      end
      table.insert(queue, c)
    end
  end
  return found
end
do
  local named = descendants_named("jupynvim-web")
  chk("W1 no jupynvim-web process descends from this Neovim after require and setup()", #named == 0, vim.inspect(named))
end
chk("W1 setup() put the web defaults in the config", type(J.config.web) == "table" and J.config.web.enabled == true
    and J.config.web.engine == "auto" and J.config.web.cache_mb == 96 and J.config.web.idle_exit == 600
    and J.config.web.max_fps == 30 and J.config.web.network == false and J.config.web.render_views == 2,
    vim.inspect(J.config.web))

-- ── W2 a render ──────────────────────────────────────────────────────────
section("W2 a render on the fake engine")
local BLUE = read("fake_blue.html")
local GREEN = read("fake_green.html")
local RED = read("fake_red.html")
local YELLOW = read("fake_yellow.html")
local LIVE = read("fake_live.html")
local INPUT = read("fake_input.html")
local W2_OPTS = { width = 80, scale = 2 }
local r2 = render_sync(BLUE, W2_OPTS, BLUE_RGBA)
chk("W2 the callback says ok", r2.ok, vim.inspect(r2.err or r2))
local i2 = r2.info
chk("W2 160 x 40 pixels (80 x 20 CSS at scale 2)", i2.width == 160 and i2.height == 40,
    tostring(i2.width) .. " x " .. tostring(i2.height))
chk("W2 info.buf holds 122 162 247 255 at four places", r2.pix, r2.pix_why)
chk("W2 info.buf is nil once the callback returned (it was lent)", r2.had_buf and i2.buf == nil, tostring(i2.buf))
local fb2 = type(i2.frame) == "number" and web.frame(i2.frame) or nil
chk("W2 web.frame(info.frame) reads the same", colors(fb2, 160, 40, BLUE_RGBA))
release(fb2)
chk("W2 not cached, from the fake engine", i2.cached == false and i2.engine == "fake", vim.inspect(i2))
chk("W2 the cache folder exists now", exists(CACHE_DIR), CACHE_DIR)
chk("W2 the helper's log is in it", exists(CACHE_DIR .. "/web.log"))
local s2 = state()
chk("W2 one helper runs", s2.state == "running" and s2.starts == 1 and type(s2.pid) == "number", vim.inspect(s2))
chk("W2 a User JupynvimWebEngine autocmd said started, with the pid and engine",
    saw_engine("started") ~= nil and saw_engine("started").pid == s2.pid and saw_engine("started").engine == "fake",
    vim.inspect(engine_events))

-- ── W3 a cache hit ───────────────────────────────────────────────────────
section("W3 the same render again is a cache hit that needs no helper")
web.stop()
wait(function() return state().pid == nil end)
local s3a = state()
chk("W3 web.stop() stopped the helper", s3a.pid == nil and s3a.state == "stopped", vim.inspect(s3a))
local r3 = render_sync(BLUE, W2_OPTS, BLUE_RGBA)
chk("W3 ok and cached", r3.ok and r3.info.cached == true, vim.inspect(r3.err or r3.info))
chk("W3 the frame of W2", r3.info.frame == i2.frame, tostring(r3.info.frame) .. " vs " .. tostring(i2.frame))
chk("W3 its pixels", r3.pix, r3.pix_why)
local s3b = state()
chk("W3 no helper started: the same starts, no pid", s3b.starts == s3a.starts and s3b.pid == nil, vim.inspect(s3b))

-- ── W4 one helper for two renders ────────────────────────────────────────
section("W4 two renders share one helper")
local g4 = render_sync(GREEN, { width = 80, scale = 2, cache = false }, GREEN_RGBA)
local pid4a = state().pid
local r4 = render_sync(RED, { width = 80, scale = 2, cache = false }, RED_RGBA)
local s4 = state()
chk("W4 both ok with their own colors", g4.ok and r4.ok and g4.pix and r4.pix,
    vim.inspect({ g4.err, r4.err, g4.pix_why, r4.pix_why }))
chk("W4 one pid for both", type(pid4a) == "number" and pid4a == s4.pid, tostring(pid4a) .. " " .. tostring(s4.pid))
do
  local named = descendants_named("jupynvim-web")
  chk("W4 W1's scan finds the running helper, and only it", #named == 1 and named[1] == s4.pid,
      vim.inspect({ named, s4.pid }))
end
chk("W4 one start for both", s4.starts == s3b.starts + 1, vim.inspect(s4))
local slow = '<!--jnv-fake {"w":80,"h":20,"color":"#7aa2f7","load_ms":1500}-->'
local c4
local id4 = web.render(slow, { width = 80, cache = false }, function(ok, info, err) c4 = { ok = ok, err = err } end)
local t4 = now()
chk("W4 web.cancel(id) of a render in flight is accepted", type(id4) == "number" and web.cancel(id4) == true, tostring(id4))
wait(function() return c4 ~= nil end, 3000)
chk("W4 its callback fails cancelled, before the page would have loaded", c4 and c4.ok == false and c4.err
    and c4.err.code == "cancelled" and ms_since(t4) < 1400, vim.inspect(c4) .. (" %.0f ms"):format(ms_since(t4)))
chk("W4 web.cancel of an unknown id is false", web.cancel(987654321) == false)

-- ── W5 and W20 a live view ───────────────────────────────────────────────
section("W5 a live view (and W20 its frame event)")
local ev5 = { frames = {}, msgs = {}, lost = {} }
local view, vwhy = web.open(LIVE, { width = 80, scale = 2 }, {
  on_open = function(ok, info, err)
    ev5.open = { ok = ok, info = info or {}, err = err }
    if ok then ev5.open.pix, ev5.open.pix_why = colors(info.buf, 160, 40, BLUE_RGBA) end
  end,
  on_frame = function(info)
    info.pix, info.pix_why = colors(info.buf, info.width, info.height, GREEN_RGBA)
    ev5.frames[#ev5.frames + 1] = info
  end,
  on_message = function(data) ev5.msgs[#ev5.msgs + 1] = data end,
  on_lost = function(reason) ev5.lost[#ev5.lost + 1] = reason end,
})
chk("W5 web.open gives a view with an id", type(view) == "table" and type(view.id) == "number", vwhy)
if type(view) ~= "table" then finish() return end
local q5 = view:post({ early = true })
chk("W5 a post before the open completes is accepted (queued)", q5 ~= nil and ev5.open == nil, tostring(q5))
wait(function() return ev5.open ~= nil end)
chk("W5 on_open(true, info) with the first frame", ev5.open and ev5.open.ok and ev5.open.pix,
    vim.inspect(ev5.open and (ev5.open.err or ev5.open.pix_why)))
wait(function() return #ev5.msgs >= 1 end)
chk("W5 the queued post came back after the open (echo)", type(ev5.msgs[1]) == "table" and ev5.msgs[1].early == true,
    vim.inspect(ev5.msgs))
wait(function() return #ev5.frames >= 1 end)
-- the page changes once: a second frame must not come
vim.wait(600, function() return #ev5.frames > 1 end, 5)
chk("W5 on_frame once after the page's change", #ev5.frames == 1, #ev5.frames)
local f20 = ev5.frames[1] or {}
chk("W20 the frame event carries info.buf with the new color", f20.pix == true,
    vim.inspect({ width = f20.width, height = f20.height, frame = f20.frame, why = f20.pix_why }))
chk("W20 and its info.buf is nil once on_frame returned", ev5.frames[1] ~= nil and f20.buf == nil, tostring(f20.buf))
chk("W20 the frame event names its view, frame and seq", f20.view == view.id and type(f20.frame) == "number"
    and type(f20.seq) == "number")
local e5
view:eval("1 + 1", function(ok, value, err) e5 = { ok = ok, value = value, err = err } end)
wait(function() return e5 ~= nil end)
chk("W5 view:eval gives eval_value", e5 and e5.ok and type(e5.value) == "table" and e5.value.answer == 42, vim.inspect(e5))
view:post({ hello = "x" })
wait(function() return #ev5.msgs >= 2 end)
chk("W5 view:post with echo calls on_message", type(ev5.msgs[2]) == "table" and ev5.msgs[2].hello == "x",
    vim.inspect(ev5.msgs))
local l5
view:load(INPUT, { width = 80, scale = 2 }, function(ok, info, err)
  l5 = { ok = ok, info = info or {}, err = err }
  if ok then l5.pix, l5.pix_why = colors(info.buf, 160, 40, PURPLE_RGBA) end
end)
wait(function() return l5 ~= nil end)
chk("W5 view:load answers with the new page's frame", l5 and l5.ok and l5.pix, vim.inspect(l5 and (l5.err or l5.pix_why)))
view:input({ type = "click", x = 5, y = 5 })
local e5b
view:eval("inputs", function(ok, value, err) e5b = { ok = ok, value = value, err = err } end)
wait(function() return e5b ~= nil end)
-- First the focus the click gives the view (the helper's focus rule), then
-- the click.
local in1 = e5b and e5b.ok and type(e5b.value) == "table" and type(e5b.value.inputs) == "table" and e5b.value.inputs
chk("W5 view:input, then view:eval lists the focus and the click", type(in1) == "table" and type(in1[1]) == "table"
    and in1[1].type == "focus" and type(in1[2]) == "table" and in1[2].type == "click" and in1[2].x == 5
    and in1[2].y == 5, vim.inspect(e5b))
chk("W5 nothing lost", #ev5.lost == 0, vim.inspect(ev5.lost))

-- ── W6 close ─────────────────────────────────────────────────────────────
section("W6 view:close()")
chk("W6 the library had the view open", state().views == 1, state().views)
view:close()
wait(function() return state().views == 0 end)
chk("W6 web.state().views is 0 after view:close()", state().views == 0, state().views)
local c6, c6why = view:eval("1", function() end)
chk("W6 a closed view refuses calls", c6 == nil and c6why == "closed", tostring(c6) .. " " .. tostring(c6why))

-- ── W7 crash recovery ────────────────────────────────────────────────────
section("W7 the helper killed by its pid")
local ev7 = { lost = {} }
local v7 = web.open(LIVE, { width = 80, scale = 2 }, {
  on_open = function(ok) ev7.open = ok end,
  on_lost = function(reason) ev7.lost[#ev7.lost + 1] = reason end,
})
wait(function() return ev7.open ~= nil end)
local s7 = state()
chk("W7 a view is open on a running helper", ev7.open == true and type(s7.pid) == "number", vim.inspect(s7))
if type(s7.pid) == "number" then vim.uv.kill(s7.pid, 9) end
wait(function() return #ev7.lost >= 1 end)
chk("W7 the open view is lost (engine restarted)", ev7.lost[1] == "engine restarted", vim.inspect(ev7.lost))
local c7, c7why = v7:eval("1", function() end)
chk("W7 the lost view refuses calls: nil, \"lost\"", c7 == nil and c7why == "lost", tostring(c7) .. " " .. tostring(c7why))
local r7 = render_sync(BLUE, { width = 80, scale = 2, cache = false }, BLUE_RGBA)
local s7b = state()
chk("W7 a render after the kill succeeds", r7.ok and r7.pix, vim.inspect(r7.err or r7.pix_why))
chk("W7 on a new helper: one more start, one crash, another pid", s7b.starts == s7.starts + 1
    and s7b.crashes == (s7.crashes or 0) + 1 and type(s7b.pid) == "number" and s7b.pid ~= s7.pid, vim.inspect(s7b))
chk("W7 an engine event said crashed", saw_engine("crashed") ~= nil, vim.inspect(engine_events))

-- ── W8 and W9 turned off ─────────────────────────────────────────────────
section("W8 JUPYNVIM_WEB=off")
vim.env.JUPYNVIM_WEB = "off"
web._reset()
local s8 = state()
local id8, why8 = web.render(BLUE, { width = 80, scale = 2, cache = false }, function() end)
chk("W8 render returns nil, \"disabled\"", id8 == nil and why8 == "disabled", tostring(id8) .. " " .. tostring(why8))
local v8, v8why = web.open(LIVE, { width = 80 }, {})
chk("W8 open returns nil, \"disabled\"", v8 == nil and v8why == "disabled", tostring(v8why))
chk("W8 available() is false", web.available() == false)
chk("W8 note() says it is turned off", has(web.note(), "turned off"), tostring(web.note()))
chk("W8 the state says disabled", has(state().config.disabled, "JUPYNVIM_WEB=off"), vim.inspect(state().config))
vim.wait(100)
chk("W8 nothing started", state().starts == s8.starts, vim.inspect(state()))
vim.env.JUPYNVIM_WEB = nil
web._reset()

section("W9 setup({ web = { enabled = false } })")
J.setup({ web = { enabled = false } })
local id9, why9 = web.render(BLUE, { width = 80, scale = 2, cache = false }, function() end)
chk("W9 render returns nil, \"disabled\"", id9 == nil and why9 == "disabled", tostring(id9) .. " " .. tostring(why9))
chk("W9 available() is false", web.available() == false)
chk("W9 the reason names the setting", has(state().config.disabled, "web.enabled = false"), vim.inspect(state().config))
chk("W9 nothing started", state().starts == s8.starts)
J.setup({ web = { enabled = true } })
local r9 = render_sync(GREEN, { width = 80, scale = 2, cache = false })
chk("W9 turned on again, a render works", r9.ok, vim.inspect(r9.err or r9.refused))

section("W8b libjupynvim turned off or missing (a fresh Neovim each)")
-- The library's loader gives its own notice when one is due (none when it
-- was turned off); the web engine adds none, and a consumer gets note().
local function child_nolib(native_env)
  local r = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-l", FIX .. "child_no_library.lua", REPO },
    { env = { JUPYNVIM_NATIVE = native_env }, text = true }):wait(30000)
  local line
  for l in (r.stdout or ""):gmatch("[^\n]+") do
    if l:sub(1, 1) == "{" then line = l end
  end
  local ok, j = pcall(vim.json.decode, line or "", { luanil = { object = true } })
  if not ok or type(j) ~= "table" then
    return nil, ("exit %s, stdout %q, stderr %q"):format(tostring(r.code), r.stdout or "", r.stderr or "")
  end
  return j, vim.inspect(j)
end
for _, case in ipairs({
  { env = "off", why = "turned off by JUPYNVIM_NATIVE=off" },
  { env = vim.fn.tempname() .. "-nowhere/libjupynvim." .. EXT, why = "not found at" },
}) do
  local j, d = child_nolib(case.env)
  local name = case.env == "off" and "turned off" or "missing"
  j = j or { first = {}, notes = {} }
  local first = j.first or {}
  chk(("W8b %s: the first render waited for the loader (a negative id)"):format(name),
      type(j.first_id) == "number" and j.first_id < 0, d)
  chk(("W8b %s: its callback fails unavailable with the library's reason"):format(name), first.ok == false
      and type(first.err) == "table" and first.err.code == "unavailable" and has(first.err.error, case.why), d)
  chk(("W8b %s: the next render is refused at once, unavailable"):format(name), j.second_id == nil
      and has(j.second_why, "unavailable: libjupynvim") and has(j.second_why, case.why), d)
  chk(("W8b %s: no notice at all"):format(name), type(j.notes) == "table" and #j.notes == 0, d)
  chk(("W8b %s: available() false, the state unavailable, note() names libjupynvim"):format(name),
      j.available == false and j.state == "unavailable" and has(j.note, "needs libjupynvim"), d)
end

-- ── W10 a missing helper ─────────────────────────────────────────────────
section("W10 a helper path that does not exist")
local installs = 0
local Install = require("jupynvim.backend.install")
local orig_run, orig_fetch = Install.run, J._maybe_fetch_lib
Install.run = function() installs = installs + 1 end
J._maybe_fetch_lib = function() installs = installs + 1 end
web.stop()
wait(function() return state().pid == nil end)
local MISSING = vim.fn.tempname() .. "-nowhere/jupynvim-web"
J.setup({ web = { path = MISSING } })
local w0 = #warns()
local h10 = render_sync(BLUE, W2_OPTS)
vim.wait(100)
chk("W10 a cache hit is answered", h10.ok and h10.info.cached == true, vim.inspect(h10.err or h10.info))
chk("W10 the cache hit raised no notice", #warns() == w0, vim.inspect(warns()))
local m10 = render_sync(GREEN, { width = 80, scale = 2, cache = false })
chk("W10 a render that needs the helper fails with code failing", not m10.ok and type(m10.err) == "table"
    and m10.err.code == "failing", vim.inspect(m10))
chk("W10 the reason names the path", has(m10.err and m10.err.error, MISSING), vim.inspect(m10.err))
wait(function() return #warns() > w0 end, 2000)
vim.wait(100)
local wl = warns()
chk("W10 exactly one WARN notice", #wl == w0 + 1, vim.inspect(wl))
local note10 = wl[#wl] or ""
chk("W10 the notice is one line that fits 80 columns and names :checkhealth jupynvim",
    not note10:find("\n") and #note10 <= 68 and has(note10, ":checkhealth jupynvim") and has(note10, "web engine"), note10)
local m10b = render_sync(RED, { width = 80, scale = 2, cache = false })
chk("W10 the next render fails at once the same way", not m10b.ok and m10b.err and m10b.err.code == "failing",
    vim.inspect(m10b))
local h10b = render_sync(BLUE, W2_OPTS)
chk("W10 a cache hit while unavailable is answered", h10b.ok and h10b.info.cached == true, vim.inspect(h10b.err))
vim.wait(200)
chk("W10 still one notice in this session", #warns() == w0 + 1, vim.inspect(warns()))
local s10 = state()
chk("W10 the state is unavailable and names the path", s10.state == "unavailable" and has(s10.reason, MISSING),
    vim.inspect(s10))
chk("W10 available() is false and note() says why", web.available() == false and type(web.note()) == "string",
    tostring(web.note()))
local sl10 = web.status_line()
chk("W10 the status line says unavailable and where to look, in 80 columns", has(sl10, "unavailable")
    and has(sl10, ":checkhealth jupynvim") and #sl10 <= 80, sl10)
-- A view closed while it opens, whose open then fails: the call queued on
-- it still gets its answer (a failure), never left waiting.
local o10, q10
local v10 = web.open(LIVE, { width = 80, scale = 2 }, {
  on_open = function(ok, _, err) o10 = { ok = ok, code = err and err.code } end,
})
local q10id = type(v10) == "table" and v10:eval("1", function(ok, _, err) q10 = { ok = ok, code = err and err.code } end)
local c10 = type(v10) == "table" and v10:close()
wait(function() return o10 ~= nil and q10 ~= nil end, 3000)
chk("W10 a view closed while it opens, whose open fails: on_open(false)", type(v10) == "table" and q10id == true
    and o10 ~= nil and o10.ok == false, vim.inspect({ o10, q10id, c10 }))
chk("W10 the call queued on it is answered: it fails, lost", q10 ~= nil and q10.ok == false and q10.code == "lost",
    vim.inspect(q10))
chk("W10 no install started", installs == 0 and J._lib_bg_state == nil, installs)
-- Either way in alone raises the notice: an error code (the engine is
-- unavailable already, so no event comes), then an engine event alone.
-- The once-per-session mark is cleared for each (only a spec does that).
local WREG = debug.getregistry().jupynvim_web
WREG.notified = false
local wb = #warns()
local m10c = render_sync(RED, { width = 80, scale = 2, cache = false })
wait(function() return #warns() > wb end, 2000)
chk("W10 a failing error code alone raises the notice", not m10c.ok and m10c.err and m10c.err.code == "failing"
    and #warns() == wb + 1 and has(warns()[#warns()], "unavailable"), vim.inspect(warns()))
WREG.notified = false
local handler = debug.getregistry().jupynvim_native.event_handlers[N.KIND.WEB_EVENT]
chk("W10 web/init.lua handles the web events", type(handler) == "function")
if type(handler) == "function" then
  handler(0, '{"event":"engine","state":"failing","pid":1,"engine":"fake","reason":"a test"}', nil)
end
wait(function() return #warns() > wb + 1 end, 2000)
chk("W10 a failing engine event alone raises the notice", #warns() == wb + 2
    and has(warns()[#warns()], "keeps crashing"), vim.inspect(warns()))
WREG.notified = true
Install.run, J._maybe_fetch_lib = orig_run, orig_fetch
J.setup({ web = { path = false } })
local r10 = render_sync(GREEN, { width = 80, scale = 2, cache = false })
chk("W10 with the path removed a render works again", r10.ok, vim.inspect(r10.err or r10.refused))

section("W7b the helper killed until restarts pause (crash_limit 3 a minute)")
-- W10 saw the session's one notice; the mark is cleared so this one can
-- be seen too (only a spec does that).
debug.getregistry().jupynvim_web.notified = false
local w7b = #warns()
local failed7b, kills7b = nil, 0
for _ = 1, 4 do
  local p = state().pid
  if type(p) ~= "number" then break end
  vim.uv.kill(p, 9)
  kills7b = kills7b + 1
  wait(function() return state().pid ~= p end)
  local r = render_sync(GREEN, { width = 80, scale = 2, cache = false })
  if not r.ok then
    failed7b = r
    break
  end
end
chk("W7b a render fails with code failing once restarts pause", failed7b ~= nil and failed7b.err
    and failed7b.err.code == "failing" and has(failed7b.err.error, "crashed"), vim.inspect(failed7b))
chk("W7b the third death in a minute pauses restarts (W10's config cleared the earlier ones)", kills7b == 3, kills7b)
chk("W7b the state is failing", state().state == "failing", vim.inspect(state()))
local sl7b = web.status_line()
chk("W7b the status line says so in one line and names :checkhealth jupynvim", has(sl7b, "crashing")
    and has(sl7b, ":checkhealth jupynvim") and #sl7b <= 68, sl7b)
chk("W7b note() says it keeps crashing", has(web.note(), "keeps crashing"), tostring(web.note()))
chk("W7b available() is still true (a pause, not unavailable)", web.available() == true)
wait(function() return #warns() > w7b end, 2000)
chk("W7b one notice: the web engine keeps crashing", #warns() == w7b + 1 and has(warns()[#warns()], "keeps crashing"),
    vim.inspect(warns()))
local hit7b = render_sync(BLUE, W2_OPTS)
chk("W7b a cache hit is answered while restarts pause", hit7b.ok and hit7b.info.cached == true, vim.inspect(hit7b.err))
debug.getregistry().jupynvim_web.notified = true
web._reset() -- the next request configures the library again, which ends the pause
local r7c = render_sync(GREEN, { width = 80, scale = 2, cache = false })
chk("W7b configured again, a render works", r7c.ok and state().state == "running", vim.inspect(r7c.err or state()))

-- ── W11 B2 ───────────────────────────────────────────────────────────────
section("W11 B2: a render of 1 MiB on the UI thread")
local BIG = BLUE .. "<p>" .. string.rep("x", 1048576 - #BLUE - 3)
chk("W11 the document is 1 MiB", #BIG == 1048576, #BIG)
local warm11 = render_sync(BIG, { width = 80, scale = 2, cache = false }, BLUE_RGBA)
chk("W11 a 1 MiB render works", warm11.ok and warm11.pix, vim.inspect(warm11.err or warm11.pix_why))
local t11, ok11 = {}, 0
Load.g11 = Load.gauge()
for i = 1, 50 do
  local t0 = now()
  web.render(BIG, { width = 80, scale = 2, cache = false }, function(ok) if ok then ok11 = ok11 + 1 end end)
  t11[i] = ms_since(t0)
end
wait(function() return ok11 == 50 end, 30000)
do
  local ok, says = Load.within(p95(t11), 0.5, Load.g11)
  io.write(("  B2 web.render of 1 MiB: p95 %s, max %.3f ms\n"):format(says, math.max(unpack(t11))))
  chk("W11 B2: p95 within 0.5 ms (read by the load)", ok, says)
end
chk("W11 all 50 completed ok", ok11 == 50, ok11)

-- ── W12 B3 and B4 ────────────────────────────────────────────────────────
section("W12 B3 and B4")
local X_OPTS = { width = 60, scale = 1 }
local x12 = render_sync(BLUE, X_OPTS)
chk("W12 a render for the cache", x12.ok and x12.info.width == 60 and x12.info.height == 20, vim.inspect(x12.err or x12.info))
local starts12 = state().starts
local rt, cached12 = {}, true
Load.g12 = Load.gauge()
for i = 1, 50 do
  local t1
  local t0 = now()
  web.render(BLUE, X_OPTS, function(ok, info)
    t1 = now()
    if not (ok and info.cached == true and info.buf ~= nil) then cached12 = false end
  end)
  wait(function() return t1 ~= nil end, 2000)
  rt[i] = t1 and (t1 - t0) / 1e6 or 1e9
end
do
  local ok, says = Load.within(p95(rt), 2, Load.g12)
  io.write(("  B4 cache hit, send to callback: p95 %s\n"):format(says))
  chk("W12 B4: a cache hit's round trip p95 within 2 ms (read by the load)", ok, says)
end
chk("W12 every one was a cache hit with its frame, and no helper started", cached12 and state().starts == starts12)

local S = debug.getregistry().jupynvim_native
local Ctx = S.ctx and getmetatable(S.ctx)
chk("W12 the default context and its pre-pass are there", Ctx and type(Ctx._prefetch) == "function"
    and type(Ctx._finish) == "function")
if Ctx and Ctx._prefetch then
  local orig_pre, orig_fin = Ctx._prefetch, Ctx._finish
  local runs, t_fin, d12, got12 = {}, nil, {}, 0
  Ctx._prefetch = function(self, buf, n)
    local t0 = now()
    local r = orig_pre(self, buf, n)
    runs[#runs + 1] = { n = n, ms = ms_since(t0) }
    return r
  end
  Ctx._finish = function(self, rec, pre)
    t_fin = now()
    return orig_fin(self, rec, pre)
  end
  local g3 = Load.gauge()
  for _ = 1, 64 do
    web.render(BLUE, X_OPTS, function(ok, info)
      d12[#d12 + 1] = (now() - t_fin) / 1e6
      if ok and info.buf ~= nil then got12 = got12 + 1 end
    end)
  end
  vim.uv.sleep(300)
  wait(function() return #d12 == 64 end)
  Ctx._prefetch, Ctx._finish = orig_pre, orig_fin
  local big
  for _, r in ipairs(runs) do
    if r.n == 64 then big = r end
  end
  chk("W12 the 64 replies came in one batch", big ~= nil, vim.inspect(runs))
  big = big or { ms = 1e9 }
  io.write(("  pre-pass over 64 web records: %.3f ms, %.4f ms a record\n"):format(big.ms, big.ms / 64))
  io.write(("  B3 _finish to callback p95 %.4f ms\n"):format(p95(d12)))
  local ok_pre, says_pre = Load.within(big.ms / 64, 0.3, g3)
  local ok_b3, says_b3 = Load.within(p95(d12) + big.ms / 64, 0.3, g3)
  io.write(("  B3 pre-pass a record %s; pump to callback p95 %s\n"):format(says_pre, says_b3))
  chk("W12 the pre-pass adds at most B3 (0.3 ms, read by the load) a record", ok_pre, says_pre)
  chk("W12 B3: pump to callback of a frame reply p95 within 0.3 ms (read by the load)", ok_b3, says_b3)
  chk("W12 every reply had its frame", got12 == 64, got12)
end

-- ── W13 stop with a view open ────────────────────────────────────────────
section("W13 web.stop() with a view open")
local ev13 = { lost = {} }
local v13 = web.open(LIVE, { width = 80, scale = 2 }, {
  on_open = function(ok) ev13.open = ok end,
  on_lost = function(reason) ev13.lost[#ev13.lost + 1] = reason end,
})
wait(function() return ev13.open ~= nil end)
chk("W13 the view opened", ev13.open == true)
web.stop()
wait(function() return #ev13.lost >= 1 end)
chk("W13 on_lost(\"stopped\")", ev13.lost[1] == "stopped", vim.inspect(ev13.lost))
local c13, c13why = v13:post(1)
chk("W13 the view refuses calls after", c13 == nil and c13why == "lost", tostring(c13why))
chk("W13 an engine event said stopped (reason stop)", saw_engine("stopped") ~= nil and saw_engine("stopped").reason == "stop",
    vim.inspect(engine_events))
-- idle_exit (seconds) reaches the library: a helper with nothing to do
-- stops by itself, which is no crash
J.setup({ web = { idle_exit = 1 } })
local n13 = #engine_events
local r13 = render_sync(GREEN, { width = 80, scale = 2, cache = false })
local s13 = state()
chk("W13 with idle_exit = 1 a render starts a helper", r13.ok and type(s13.pid) == "number", vim.inspect(s13))
local function idle_stop()
  for i = n13 + 1, #engine_events do
    local e = engine_events[i]
    if type(e) == "table" and e.state == "stopped" and e.reason == "idle" then return e end
  end
end
local t13 = now()
wait(function() return idle_stop() ~= nil end, 5000)
local idle_ms = ms_since(t13)
chk("W13 it stops by itself after a second idle: engine event stopped, reason idle, its pid",
    idle_stop() ~= nil and idle_stop().pid == s13.pid and idle_ms > 500, ("%.0f ms %s"):format(idle_ms, vim.inspect(engine_events)))
chk("W13 no helper runs then, and it counted no crash", state().pid == nil and state().crashes == s13.crashes, vim.inspect(state()))
J.setup({ web = { idle_exit = 600 } })

-- ── W15 the command ──────────────────────────────────────────────────────
section("W15 :JupynvimWeb")
local r15 = render_sync(GREEN, { width = 80, scale = 2, cache = false })
chk("W15 a helper runs", r15.ok and state().state == "running")
local ok15, out15 = pcall(function() return vim.api.nvim_exec2("JupynvimWeb status", { output = true }).output end)
chk("W15 :JupynvimWeb status runs", ok15, out15)
out15 = ok15 and out15 or ""
chk("W15 it echoes one line with the state", out15 ~= "" and not out15:find("\n") and has(out15, "running"), out15)
chk("W15 the line fits 80 columns", #out15 <= 80, #out15)
local comp = vim.fn.getcompletion("JupynvimWeb ", "cmdline")
chk("W15 completion offers status, stop and install", vim.tbl_contains(comp, "status") and vim.tbl_contains(comp, "stop")
    and vim.tbl_contains(comp, "install"), vim.inspect(comp))
local out15s = vim.api.nvim_exec2("JupynvimWeb stop", { output = true }).output
chk("W15 :JupynvimWeb stop says so in one line", out15s == "jupynvim web: stopped", out15s)
wait(function() return state().pid == nil end)
local out15b = vim.api.nvim_exec2("JupynvimWeb status", { output = true }).output
chk("W15 :JupynvimWeb stop stopped it; status says stopped", state().pid == nil and has(out15b, "stopped")
    and not out15b:find("\n"), out15b)
local out15n = vim.api.nvim_exec2("JupynvimWeb stop", { output = true }).output
chk("W15 :JupynvimWeb stop with no helper running says not running", out15n == "jupynvim web: not running", out15n)
local out15x = vim.api.nvim_exec2("JupynvimWeb nonsense", { output = true }).output
local w15 = warns()
chk("W15 an unknown subcommand names the three", has(w15[#w15], ":JupynvimWeb status") and has(w15[#w15], "stop")
    and has(w15[#w15], "install"), out15x .. " " .. vim.inspect(w15))
table.remove(notes) -- that notice is this check's own
-- :JupynvimWeb install fetches headless Chrome in the background (here a
-- stand-in that answers at once): a notice when it starts, naming the
-- version, the size and the checksum, and one with the outcome. (Each new
-- section runs in a function of its own: the main chunk is near Lua's 200
-- locals.)
;(function()
  local okc, C = pcall(require, "jupynvim.web.chrome")
  chk("W15 jupynvim.web.chrome loads", okc and type(C) == "table", tostring(C))
  if okc and type(C) == "table" then
    local calls, real_install, real_path = {}, C.install, C.path
    local fetched
    C.install = function(opts, on_done)
      calls[#calls + 1] = opts
      fetched = "/stub/fetched/chrome-headless-shell"
      vim.schedule(function() on_done(true, fetched) end)
      return true
    end
    C.path = function() return fetched end
    local n0 = #notes
    local ok15i, out15i = pcall(function() return vim.api.nvim_exec2("JupynvimWeb install", { output = true }).output end)
    wait(function() return #notes >= n0 + 2 end, 2000)
    local mine = {}
    for i = n0 + 1, #notes do mine[#mine + 1] = notes[i] end
    local plat = C.platform()
    local pin = plat and C.PINS[plat]
    local mb = pin and math.floor(pin.bytes / 1e6 + 0.5)
    local start = ("jupynvim: fetching headless Chrome %s (%d MB); SHA-256 checked first"):format(C.PINS.version, mb or -1)
    local want_start = #start <= vim.v.echospace and start or ("jupynvim: fetching headless Chrome " .. C.PINS.version)
    chk("W15 :JupynvimWeb install runs and is no unknown subcommand", ok15i and not has(tostring(out15i), "status, stop")
        and #calls == 1, tostring(out15i) .. vim.inspect(mine))
    chk("W15 its first notice: fetching headless Chrome, the version, the size, SHA-256 first (one line)",
        mine[1] ~= nil and mine[1].msg == want_start and #start <= 80 and mine[1].level == vim.log.levels.INFO,
        vim.inspect(mine) .. " / want " .. want_start)
    chk("W15 then the outcome", mine[2] ~= nil and has(mine[2].msg, "headless Chrome " .. C.PINS.version .. " installed")
        and #mine[2].msg <= 68, vim.inspect(mine))
    chk("W15 and the hello's Chrome list names the fetched build", vim.tbl_contains(web.state().config.chrome or {}, fetched),
        vim.inspect(web.state().config.chrome))
    chk("W15 the install is given the configured sandbox (true by default)", calls[1] ~= nil and calls[1].sandbox == true,
        vim.inspect(calls[1]))
    for i = #notes, n0 + 1, -1 do table.remove(notes, i) end
    C.install, C.path = real_install, real_path
    web._reset()
  end
end)()

-- :JupynvimWeb install through the real background job (install_web_job.lua
-- chrome), from a file:// base serving a stub build in this machine's
-- layout; the job loads a copy of web/chrome.lua whose pin for this
-- platform is the stub zip's SHA-256 (the real pins refuse any other zip).
-- After the install the job starts the build once, as the helper starts
-- it, with the configured sandbox, and the outcome says what it found: a
-- build whose sandbox cannot start here (Chrome's zygote: No usable
-- sandbox!, exit 1) is kept, and the notice says so and how to render with
-- it; one that starts gets the plain outcome; with web.sandbox = false the
-- start runs without the sandbox.
;(function()
  local okc, C = pcall(require, "jupynvim.web.chrome")
  local plat = okc and type(C) == "table" and C.platform() or nil
  if not plat then
    io.write("  skip W15 job: Google builds no headless Chrome for this machine\n")
    return
  end
  local V = C.PINS.version
  local base, copy, root = vim.fn.tempname() .. "-cft15", vim.fn.tempname() .. "-plugin15", vim.fn.tempname() .. "-chrome15"
  local runs = vim.fn.tempname() .. "-runs15"
  local zip = ("%s/%s/%s/chrome-headless-shell-%s.zip"):format(base, V, plat, plat)
  vim.fn.mkdir(vim.fn.fnamemodify(zip, ":h"), "p")
  vim.fn.mkdir(copy .. "/lua/jupynvim/backend", "p")
  vim.fn.mkdir(copy .. "/lua/jupynvim/web", "p")
  local function slurp(p)
    local f = assert(io.open(p, "rb"))
    local s = f:read("*a")
    f:close()
    return s
  end
  local function spit(p, s)
    local f = assert(io.open(p, "wb"))
    f:write(s)
    f:close()
  end
  spit(copy .. "/lua/jupynvim/backend/install_web_job.lua", slurp(REPO .. "/lua/jupynvim/backend/install_web_job.lua"))
  local chrome_src = slurp(REPO .. "/lua/jupynvim/web/chrome.lua")
  local function digest(p)
    for _, cmd in ipairs({ { "shasum", "-a", "256", p }, { "sha256sum", p } }) do
      local okr, r = pcall(function() return vim.system(cmd, { text = true }):wait(20000) end)
      local hex = okr and r.code == 0 and (r.stdout or ""):match("^(%x+)")
      if hex and #hex == 64 then return hex end
    end
  end
  -- the zip of a build running `body` (the --version answer first), and
  -- the job's copy of web/chrome.lua pinned to it
  local function serve(body)
    local script = "#!/bin/sh\necho \"$*\" >> '" .. runs .. "'\n"
      .. "case \" $* \" in *' --version '*) echo 'Google Chrome for Testing " .. V .. "'; exit 0;; esac\n" .. body .. "\n"
    local r = vim.system({ "python3", "-I", "-c", [[
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    info = zipfile.ZipInfo(sys.argv[2] + "/chrome-headless-shell", (2026, 11, 2, 12, 0, 0))
    info.external_attr = 0o100644 << 16
    z.writestr(info, sys.argv[3])
]], zip, "chrome-headless-shell-" .. plat, script }, { text = true }):wait(20000)
    assert(r.code == 0, r.stderr)
    local d = assert(digest(zip), "no SHA-256 tool")
    local src, hits = chrome_src:gsub(C.PINS[plat].sha256, d)
    assert(hits == 1, "the pin of " .. plat .. " was not found once in web/chrome.lua")
    spit(copy .. "/lua/jupynvim/web/chrome.lua", src)
  end
  local DOM = "echo '<html><head></head><body></body></html>'; exit 0"
  local ZYGOTE = "[1102/105829.274955:FATAL:zygote_host_impl_linux.cc(128)] No usable sandbox! If you are running on Ubuntu "
    .. "23.10+ or another Linux distro that has disabled unprivileged user namespaces with AppArmor, see "
    .. "https://chromium.googlesource.com/chromium/src/+/main/docs/security/apparmor-userns-restrictions.md. Otherwise see "
    .. "https://chromium.googlesource.com/chromium/src/+/main/docs/linux/suid_sandbox_development.md for more information "
    .. "on developing with the (older) SUID sandbox. If you want to live dangerously and need an immediate workaround, you "
    .. "can try using --no-sandbox."
  local NO_SANDBOX = "case \" $* \" in *' --no-sandbox '*) " .. DOM .. ";; esac\necho '" .. ZYGOTE .. "' >&2\nexit 1"
  local real_install, real_path, prev_base = C.install, C.path, vim.env.JUPYNVIM_CHROME_BASE
  local prev_sb = J.config.web and J.config.web.sandbox
  C.install = function(opts, on_done)
    local o = vim.deepcopy(opts or {})
    o.plugin_dir, o.root = copy, root
    return real_install(o, on_done)
  end
  C.path = function() return real_path(root) end
  vim.env.JUPYNVIM_CHROME_BASE = "file://" .. base
  local cols = vim.o.columns
  -- :JupynvimWeb install of a build running `body`, at `width` columns,
  -- with web.sandbox = `sandbox`: the outcome notice (or nil) and the
  -- arguments of the runs that were not --version
  local function install(body, width, sandbox)
    vim.fn.delete(root, "rf")
    os.remove(runs)
    serve(body)
    J.setup({ web = { sandbox = sandbox } })
    web._reset()
    vim.o.columns = width
    local n0 = #notes
    vim.cmd("JupynvimWeb install")
    wait(function() return #notes >= n0 + 2 end, 60000)
    local out = notes[n0 + 2]
    for i = #notes, n0 + 1, -1 do table.remove(notes, i) end
    local starts = {}
    for l in (exists(runs) and slurp(runs) or ""):gmatch("[^\n]+") do
      if l ~= "--version" then starts[#starts + 1] = l end
    end
    return out, starts
  end
  local SANDBOX_FULL = ("jupynvim: headless Chrome %s installed; its sandbox cannot start here: "
    .. "web.sandbox = false renders without it"):format(V)
  local SANDBOX_SHORT = "jupynvim: headless Chrome installed; its sandbox cannot start here"
  local PLAIN = ("jupynvim: headless Chrome %s installed; the web engine can use it"):format(V)
  chk("W15 job: the outcome texts are one line each, the short one fits 80 columns (68)", #SANDBOX_SHORT <= 68
      and not SANDBOX_FULL:find("\n") and #PLAIN <= 80)
  local out, starts = install(NO_SANDBOX, 200, true)
  chk("W15 job: a build whose sandbox cannot start here: the outcome says so, and how to render with it (WARN)",
      out ~= nil and out.msg == SANDBOX_FULL and out.level == vim.log.levels.WARN, vim.inspect(out))
  chk("W15 job: it was started once after the install, with its sandbox, about:blank's DOM asked",
      #starts == 1 and has(starts[1], "--dump-dom about:blank") and not has(starts[1], "--no-sandbox"), vim.inspect(starts))
  chk("W15 job: and the install is kept: path() names it, the hello's Chrome list has it", C.path() ~= nil
      and vim.tbl_contains(web.state().config.chrome or {}, C.path()), tostring(C.path()))
  out = install(NO_SANDBOX, 80, true)
  chk("W15 job: at 80 columns the same outcome in its short form", out ~= nil and out.msg == SANDBOX_SHORT
      and #out.msg <= vim.v.echospace and out.level == vim.log.levels.WARN, vim.inspect(out))
  out, starts = install(DOM, 200, true)
  chk("W15 job: a build that starts here: the plain outcome (INFO)", out ~= nil and out.msg == PLAIN
      and out.level == vim.log.levels.INFO and #starts == 1, vim.inspect(out) .. vim.inspect(starts))
  out, starts = install(NO_SANDBOX, 200, false)
  chk("W15 job: with web.sandbox = false the start runs without the sandbox, and the outcome is the plain one",
      out ~= nil and out.msg == PLAIN and #starts == 1 and has(starts[1], "--no-sandbox"), vim.inspect(out) .. vim.inspect(starts))
  out = install("echo '[1:1:FATAL:gpu_init.cc(9)] Check failed: out of memory.' >&2\nexit 1", 200, true)
  chk("W15 job: a build that ends for another reason: kept, and the outcome names that reason",
      out ~= nil and has(out.msg, ("headless Chrome %s installed; it did not start here: "):format(V))
      and has(out.msg, "Check failed: out of memory.") and not has(out.msg, "web.sandbox") and out.level == vim.log.levels.WARN
      and C.path() ~= nil, vim.inspect(out))
  -- a start that never answered (the job's cap is 20 s): the outcome gives
  -- the job's words once, not wrapped in another reason
  C.install = function(_, on_done)
    vim.schedule(function() on_done(true, "/stub/fetched/chrome-headless-shell", "", { sandbox = false,
      words = "it gave no answer within 20 s" }) end)
    return true
  end
  C.path = function() return nil end
  vim.o.columns = 200
  local n0 = #notes
  vim.cmd("JupynvimWeb install")
  wait(function() return #notes >= n0 + 2 end, 5000)
  out = notes[n0 + 2]
  for i = #notes, n0 + 1, -1 do table.remove(notes, i) end
  chk("W15 job: a start that never answered: the outcome says so in one reason",
      out ~= nil and out.msg == ("jupynvim: headless Chrome %s installed; it did not start here: it gave no answer within 20 s")
      :format(V) and out.level == vim.log.levels.WARN, vim.inspect(out))
  C.install, C.path, vim.env.JUPYNVIM_CHROME_BASE = real_install, real_path, prev_base
  vim.o.columns = cols
  vim.fn.delete(root, "rf")
  J.setup({ web = { sandbox = prev_sb } })
  web._reset()
end)()

-- ── W16 :checkhealth ─────────────────────────────────────────────────────
section("W16 :checkhealth jupynvim, the web engine section")
local H = require("jupynvim.health")
chk("W16 health.lua has _web", type(H._web) == "function")
local function health_calls()
  local calls = {}
  local h = {}
  for _, lv in ipairs({ "start", "ok", "info", "warn", "error" }) do
    h[lv] = function(msg, adv) calls[#calls + 1] = { lv = lv, msg = tostring(msg), adv = adv } end
  end
  local okh, herr = pcall(H._web, h, J)
  if not okh then calls[#calls + 1] = { lv = "crash", msg = tostring(herr) } end
  return calls
end
local function line(calls, lv, sub)
  for _, c in ipairs(calls) do
    if c.lv == lv and has(c.msg, sub) then return c end
  end
end
if type(H._web) == "function" then
  local r16 = render_sync(GREEN, { width = 80, scale = 2, cache = false })
  local s16 = state()
  local calls = health_calls()
  local dump = vim.inspect(calls)
  chk("W16 a running helper first", r16.ok and s16.state == "running")
  chk("W16 the section is jupynvim: web engine", calls[1] and calls[1].lv == "start" and calls[1].msg == "jupynvim: web engine", dump)
  chk("W16 no crash, no error, no warning", not line(calls, "crash", "") and not line(calls, "error", "")
      and not line(calls, "warn", ""), dump)
  chk("W16 an OK line for the helper with its version and path", line(calls, "ok", "jupynvim-web v" .. VERSION .. " at " .. HELPER) ~= nil, dump)
  -- an engine that works here is an OK line, one that does not an info
  -- line with its reason: either is right for this check
  local function engine_line(sub) return line(calls, "ok", sub) or line(calls, "info", sub) end
  chk("W16 the probe ran: a line for each engine it lists",
      engine_line("chrome: ") ~= nil and (engine_line("wkwebview: ") or engine_line("webkitgtk: ")) ~= nil, dump)
  chk("W16 an OK line for the fake engine", line(calls, "ok", "fake") ~= nil, dump)
  local fakes = 0
  for _, c in ipairs(calls) do
    if c.msg:sub(1, 6) == "fake: " then fakes = fakes + 1 end
  end
  chk("W16 one line for the fake engine, not two", fakes == 1, dump)
  chk("W16 an OK line for the running helper with its engine and pid", line(calls, "ok", "running") ~= nil
      and has(line(calls, "ok", "running").msg, tostring(s16.pid)) and has(line(calls, "ok", "running").msg, "fake"), dump)
  chk("W16 the log path", line(calls, "info", CACHE_DIR .. "/web.log") ~= nil, dump)
  local s16b = state()
  chk("W16 the check started and stopped nothing", s16b.pid == s16.pid and s16b.starts == s16.starts)
  web.stop()
  wait(function() return state().pid == nil end)
  local s16c = state()
  calls = health_calls()
  vim.wait(100)
  chk("W16 with no helper running the check starts none", state().pid == nil and state().starts == s16c.starts,
      vim.inspect(state()))
  chk("W16 it says the helper is not running", line(calls, "info", "not running") ~= nil, vim.inspect(calls))
  -- The engine lines do not depend on the preference: the section lists
  -- every engine the helper could start here, then what the preference
  -- picks. On the real helper, with nothing running.
  for _, pref in ipairs({ "chrome", "webkit" }) do
    vim.env.JUPYNVIM_WEB_ENGINE = pref
    web._reset()
    local s0 = state()
    local pc = health_calls()
    local pd = vim.inspect(pc)
    local what = "W16 preference " .. pref .. ": "
    chk(what .. "the section says the preference", line(pc, "info", "engine preference " .. pref) ~= nil, pd)
    local function eline(sub) return line(pc, "ok", sub) or line(pc, "info", sub) end
    local ch, wk = eline("chrome: "), eline("wkwebview: ") or eline("webkitgtk: ")
    chk(what .. "a line for each engine, the one it rules out too", ch ~= nil and wk ~= nil, pd)
    local mine = pref == "chrome" and ch or wk
    -- on Linux the webkit preference is WebKitGTK, else WPE where that is
    -- installed and WebKitGTK cannot run (no display, for one)
    local wpe = eline("wpe: ")
    if pref == "webkit" and wk and wk.lv ~= "ok" and wpe and wpe.lv == "ok" then mine = wpe end
    local name = mine and mine.msg:match("^(%S+):")
    if mine and mine.lv == "ok" then
      chk(what .. "the helper picks " .. tostring(name), line(pc, "ok", "the helper picks " .. tostring(name)) ~= nil
          and not line(pc, "warn", ""), pd)
    else
      chk(what .. "not available here: a warning that names the preference", line(pc, "warn", pref) ~= nil
          and not line(pc, "warn", "no web engine is available here"), pd)
    end
    chk(what .. "no fake line", not line(pc, "ok", "fake: "), pd)
    chk(what .. "the check started nothing", state().pid == nil and state().starts == s0.starts, vim.inspect(state()))
  end
  -- The pick and the advice follow the preference. A stub helper answers
  -- --version and --probe as a machine where one engine cannot run would,
  -- and logs how it was called. It takes the probe's arguments as the
  -- helper does, Linux's --start and --sandbox among them.
  local STUB_DIR = vim.fn.tempname() .. "-stub"
  vim.fn.mkdir(STUB_DIR, "p")
  local STUB, ARGS = STUB_DIR .. "/jupynvim-web", STUB_DIR .. "/args"
  local function stub(wk_ok, ch_ok)
    local wk = { engine = "wkwebview", ok = wk_ok, why = wk_ok and "the system WebKit" or "no macOS desktop session here" }
    local ch = { engine = "chrome", ok = ch_ok, why = ch_ok and "an installed Chrome" or "no Chrome found" }
    if ch_ok then ch.path, ch.version = "/stub/chrome", "Stub Chrome 1" end
    local function out(list)
      local pick = vim.NIL
      for _, e in ipairs(list) do
        if e.ok then pick = e.engine break end
      end
      return vim.json.encode({ engines = list, pick = pick })
    end
    vim.fn.writefile({
      "#!/bin/sh",
      'echo "$*" >> ' .. vim.fn.shellescape(ARGS),
      'if [ "$1" = --version ]; then echo "jupynvim-web ' .. VERSION .. '"; exit 0; fi',
      '[ "$1" = --probe ] || exit 2',
      "shift; e=auto",
      'while [ $# -gt 0 ]; do case "$1" in --engine) e=$2; shift 2;; --chrome) shift 2;; --start) shift;;',
      '  --sandbox) case "$2" in true|false) shift 2;; *) exit 2;; esac;; *) exit 2;; esac; done',
      'case "$e" in',
      "auto) echo '" .. out({ wk, ch }) .. "';;",
      "webkit) echo '" .. out({ wk }) .. "';;",
      "chrome) echo '" .. out({ ch }) .. "';;",
      "*) exit 2;;",
      "esac",
    }, STUB)
    vim.uv.fs_chmod(STUB, 493)
    vim.fn.writefile({}, ARGS)
  end
  local function advised(c, sub)
    for _, a in ipairs(c and type(c.adv) == "table" and c.adv or {}) do
      if has(a, sub) then return true end
    end
    return false
  end
  vim.env.JUPYNVIM_WEB = STUB
  vim.env.JUPYNVIM_CHROME = "/stub/named-chrome"
  local cases = {
    -- preference, WebKit works, Chrome works, then what the section says
    { "webkit", false, true, function(pc, pd, w)
      local wn = line(pc, "warn", "")
      chk(w .. "a warning that names the preference", wn ~= nil and has(wn.msg, "webkit")
          and not has(wn.msg, "no web engine is available here"), pd)
      chk(w .. "advice: pick auto or chrome, since Chrome works here", advised(wn, '"auto" or "chrome"'), pd)
      chk(w .. "no advice to install Chrome, which is installed", wn ~= nil and not advised(wn, "Install"), pd)
      chk(w .. "the Chrome line", line(pc, "ok", "chrome: available (Stub Chrome 1) at /stub/chrome") ~= nil, pd)
      chk(w .. "the WebKit line with its reason", line(pc, "info", "wkwebview: no macOS desktop session here") ~= nil, pd)
      local args = table.concat(vim.fn.readfile(ARGS), "\n")
      chk(w .. "the engine lines come from --probe --engine auto with the configured Chrome",
          has(args, "--probe --engine auto --chrome /stub/named-chrome"), args)
    end },
    { "chrome", true, false, function(pc, pd, w)
      local wn = line(pc, "warn", "")
      chk(w .. "a warning that names the preference", wn ~= nil and has(wn.msg, "chrome")
          and not has(wn.msg, "no web engine is available here"), pd)
      chk(w .. "advice: install Chrome", advised(wn, "Install Google Chrome or Chromium"), pd)
      chk(w .. "advice: or pick auto, since WebKit works here", advised(wn, '"auto"') and advised(wn, "wkwebview works here"), pd)
    end },
    { "chrome", true, true, function(pc, pd, w)
      chk(w .. "the helper picks chrome, the preference's pick", line(pc, "ok", "the helper picks chrome") ~= nil
          and not line(pc, "warn", ""), pd)
    end },
    { "auto", false, false, function(pc, pd, w)
      local wn = line(pc, "warn", "no web engine is available here")
      chk(w .. "no web engine is available here, with the advice to install Chrome", wn ~= nil
          and advised(wn, "Install Google Chrome or Chromium"), pd)
    end },
    { "webkit", false, false, function(pc, pd, w)
      local wn = line(pc, "warn", "")
      chk(w .. "a warning that names the preference", wn ~= nil and has(wn.msg, "webkit"), pd)
      chk(w .. "advice: install Chrome and pick auto or chrome", advised(wn, "Install Google Chrome or Chromium")
          and advised(wn, '"auto" or "chrome"'), pd)
    end },
  }
  for _, k in ipairs(cases) do
    stub(k[2], k[3])
    vim.env.JUPYNVIM_WEB_ENGINE = k[1]
    web._reset()
    local pc = health_calls()
    k[4](pc, vim.inspect(pc), ("W16 stub, preference %s, WebKit %s, Chrome %s: "):format(k[1],
      k[2] and "works" or "cannot run", k[3] and "works" or "missing"))
  end
  vim.env.JUPYNVIM_WEB, vim.env.JUPYNVIM_CHROME, vim.env.JUPYNVIM_WEB_ENGINE = nil, nil, "fake"
  web._reset()
  vim.env.JUPYNVIM_WEB = "off"
  web._reset()
  calls = health_calls()
  chk("W16 JUPYNVIM_WEB=off: an info line says turned off", line(calls, "info", "turned off") ~= nil, vim.inspect(calls))
  chk("W16 and nothing else is checked", #calls == 2, vim.inspect(calls))
  vim.env.JUPYNVIM_WEB = nil
  web._reset()
end

-- ── W22 the hello's sandbox ──────────────────────────────────────────────
section("W22 web.sandbox reaches the helper's hello")
do
  -- The config text the library gets (jnv_web_config's): its hello line.
  local texts = {}
  local orig = N.web_config
  N.web_config = function(text)
    texts[#texts + 1] = text
    return orig(text)
  end
  local function hello_of(t)
    return type(t) == "string" and t:match("\nhello=([^\n]*)") or nil
  end
  J.setup({})
  web._reset()
  local r1 = render_sync(BLUE, { width = 80, scale = 2, cache = false }, BLUE_RGBA)
  local h1 = hello_of(texts[#texts])
  chk("W22 by default the hello holds \"sandbox\":true", r1.ok and has(h1, '"sandbox":true') and not has(h1, '"sandbox":false'),
    tostring(h1))
  J.setup({ web = { sandbox = false } })
  web._reset()
  local r2 = render_sync(GREEN, { width = 80, scale = 2, cache = false }, GREEN_RGBA)
  local h2 = hello_of(texts[#texts])
  chk("W22 with web.sandbox = false the hello holds \"sandbox\":false", r2.ok and has(h2, '"sandbox":false'), tostring(h2))
  chk("W22 and the helper started with it rendered", r2.ok and r2.pix == true, vim.inspect(r2))
  N.web_config = orig

  -- :checkhealth on Linux: the probe starts each WebKit engine once
  -- (--start, with the configured sandbox), and a reason that is the
  -- sandbox's comes with the advice. A stub helper stands in for it.
  local dir = vim.fn.tempname() .. "-stub22"
  vim.fn.mkdir(dir, "p")
  local stub, args = dir .. "/jupynvim-web", dir .. "/args"
  local why = "the webkitgtk engine ended at start (signal 5): bwrap: Creating new namespace failed: Operation not permitted;"
    .. " the browser sandbox cannot start here (unprivileged user namespaces are off or restricted);"
    .. " web.sandbox = false renders without it"
  local out = vim.json.encode({ engines = { { engine = "webkitgtk", ok = false, why = why },
    { engine = "chrome", ok = true, path = "/stub/chrome", version = "Stub Chrome 1", why = "an installed Chrome" } }, pick = "chrome" })
  vim.fn.writefile({
    "#!/bin/sh",
    'echo "$*" >> ' .. vim.fn.shellescape(args),
    'if [ "$1" = --version ]; then echo "jupynvim-web ' .. VERSION .. '"; exit 0; fi',
    '[ "$1" = --probe ] || exit 2',
    "echo '" .. out .. "'",
  }, stub)
  vim.uv.fs_chmod(stub, 493)
  local uname = vim.uv.os_uname
  vim.uv.os_uname = function()
    local u = uname()
    u.sysname = "Linux"
    return u
  end
  for _, sb in ipairs({ true, false }) do
    vim.fn.writefile({}, args)
    vim.env.JUPYNVIM_WEB = stub
    J.setup({ web = { sandbox = sb } })
    web._reset()
    local hc = health_calls()
    local a = table.concat(vim.fn.readfile(args), "\n")
    local w = ("W22 :checkhealth on Linux, web.sandbox = %s: "):format(tostring(sb))
    chk(w .. "the probe starts the engines with that sandbox", has(a, "--probe --engine auto --start --sandbox " .. tostring(sb)), a)
    local wl = line(hc, "info", "webkitgtk: the webkitgtk engine ended at start")
    chk(w .. "the engine's reason, its sandbox hint included", wl ~= nil and has(wl.msg, "web.sandbox = false renders without it"),
      vim.inspect(hc))
    local adv = wl and type(wl.adv) == "table" and table.concat(wl.adv, " ") or ""
    chk(w .. "and the advice names web.sandbox = false", has(adv, "web.sandbox = false"), adv)
  end
  vim.uv.os_uname = uname
  vim.env.JUPYNVIM_WEB = nil
  J.setup({})
  web._reset()
end

-- ── W23 web_send borrows its head and body ───────────────────────────────
section("W23 web_send's head and body stay anchored until the callback")
do
  local bit = require("bit")
  local S = debug.getregistry().jupynvim_native
  local function fnv1a64(str)
    local h, prime = 0xcbf29ce484222325ULL, 0x100000001b3ULL
    for i = 1, #str do
      h = bit.bxor(h, str:byte(i)) * prime
    end
    return bit.tohex(h, 16)
  end
  -- A test engine document of n bytes that no other string equals.
  local function doc23(tag, n)
    local d = '<!--jnv-fake {"w":4,"h":4,"color":"#00aa00"}--><!--' .. tag .. ":" .. tostring(vim.uv.hrtime()) .. " "
    return d .. string.rep("w", n - #d - 3) .. "-->"
  end
  -- The spec's config hook: the hello asks the helper for each reply's sum
  -- of the bytes it received, and its start waits 300 ms (the test
  -- engine's delay_ms), so a request waits in the library meanwhile.
  local orig_config = N.web_config
  N.web_config = function(text)
    return orig_config((text:gsub("(\nhello=[^\n]*)}", '%1,"sums":true,"delay_ms":300}', 1)))
  end
  -- What web.render hands native.web_send.
  local sent, orig_send = {}, N.web_send
  N.web_send = function(op, view, flags, head, body, cb)
    local id, a, b = orig_send(op, view, flags, head, body, cb)
    if id then sent[id] = { head = head, body = body } end
    return id, a, b
  end
  J.setup({})
  web._reset()
  pcall(web.stop)
  wait(function() return state().pid == nil end)
  -- The default context, which holds the pending entries (the library is
  -- loaded by the sections before; this section also runs on its own).
  chk("W23 the library is loaded, with its default context", N.load() and S.ctx ~= nil, N.load_state())

  local html = doc23("first", 256 * 1024)
  local res, in_cb, id = nil, false, nil
  id = web.render(html, { width = 80, scale = 2, cache = false }, function(ok, info, err)
    res = { ok = ok, sum = info and info.sum, err = err }
    in_cb = S.ctx.pending[id]
  end)
  local sid = sent[id]
  local function holds()
    local e = id and S.ctx.pending[id]
    return e ~= nil and sid ~= nil and rawequal(e.head, sid.head) and rawequal(e.body, sid.body) and rawequal(e.body, html)
  end
  local e0 = id and S.ctx.pending[id]
  local seen0 = e0 and { head = type(e0.head), body = type(e0.body), body_len = type(e0.body) == "string" and #e0.body or nil } or "no entry"
  local held0, held_all, polls = holds(), true, 0
  wait(function()
    if res == nil then
      polls = polls + 1
      if not holds() then held_all = false end
    end
    return res ~= nil
  end, 10000)
  N.web_send = orig_send
  sent = nil
  chk("W23 once sent, the pending entry holds the head and body web_send got (rawequal)", held0, vim.inspect(seen0))
  chk("W23 and holds them until the callback (" .. polls .. " looks while it waited)", held_all and polls > 0, polls)
  chk("W23 the render succeeded, with the sum of its bytes", res ~= nil and res.ok == true and res.sum == fnv1a64(html),
    vim.inspect(res))
  chk("W23 the entry is gone when the callback runs and after", in_cb == nil and S.ctx.pending[id] == nil, vim.inspect(in_cb))
  local anchored = held0 and held_all and polls > 0 and in_cb == nil and S.ctx.pending[id] == nil
  html = nil

  if anchored then
    -- No helper runs, so the render waits for a start (300 ms) while the
    -- collector runs five times; only its anchor keeps the document.
    pcall(web.stop)
    wait(function() return state().pid == nil end)
    local want, res2
    do
      local d = doc23("second", 256 * 1024)
      want = fnv1a64(d)
      web.render(d, { width = 80, scale = 2, cache = false }, function(ok, info, err)
        res2 = { ok = ok, sum = info and info.sum, err = err }
      end)
    end
    local before = collectgarbage("count")
    for _ = 1, 5 do collectgarbage("collect") end
    local in_flight = res2 == nil
    wait(function() return res2 ~= nil end, 10000)
    chk("W23 five full collections ran while the render waited", in_flight, ("%.0f KiB before"):format(before))
    chk("W23 and the helper got the document's exact bytes (its sum)", res2 ~= nil and res2.ok == true and res2.sum == want,
      vim.inspect(res2) .. " want " .. want)
  else
    io.write("  (W23's collector part is not run: the anchor check failed)\n")
  end
  N.web_config = orig_config
  pcall(web.stop)
  wait(function() return state().pid == nil end)
  J.setup({})
  web._reset()
end

-- ── W19 a batch, no cache, and a callback that runs the event loop ───────
section("W19 three replies in one batch with cache_mb = 0")
J.setup({ web = { cache_mb = 0 } })
local warm19 = render_sync(YELLOW, { width = 80, scale = 2, cache = false })
chk("W19 a helper runs with no cache", warm19.ok and state().cache_budget == 0, vim.inspect(state()))
local outer, outer_n = 0, 0
N._on_batch = function(n, depth)
  if depth == 1 then
    outer = outer + 1
    outer_n = n
  end
end
local res19, nested19 = {}, {}
local want19 = { BLUE_RGBA, GREEN_RGBA, RED_RGBA }
local function cb19(i)
  return function(ok, info, err)
    local batch, n = outer, outer_n
    if i == 1 then
      -- A nested pump whose poll ends the holds of this batch, and a
      -- render stored after it: an eviction point with a budget of 0.
      local d4, d5
      web.render(YELLOW, { width = 80, scale = 2, cache = false }, function(o) d4 = o end)
      vim.wait(2000, function() return d4 ~= nil end, 1)
      web.render(YELLOW, { width = 40, scale = 2, cache = false }, function(o) d5 = o end)
      vim.wait(2000, function() return d5 ~= nil end, 1)
      nested19 = { d4, d5 }
    end
    info = info or {}
    local cok, cwhy = colors(info.buf, info.width, info.height, want19[i])
    res19[i] = { ok = ok, err = err, buf = info.buf ~= nil, colors = cok, why = cwhy, batch = batch, n = n }
  end
end
web.render(BLUE, { width = 80, scale = 2, cache = false }, cb19(1))
web.render(GREEN, { width = 80, scale = 2, cache = false }, cb19(2))
web.render(RED, { width = 80, scale = 2, cache = false }, cb19(3))
vim.uv.sleep(400)
wait(function() return res19[1] and res19[2] and res19[3] end, 8000)
N._on_batch = nil
local d19 = vim.inspect(res19)
chk("W19 the three replies came in one jnv_poll batch", res19[1] and res19[2] and res19[3]
    and res19[1].batch == res19[2].batch and res19[2].batch == res19[3].batch and res19[1].n >= 3, d19)
chk("W19 the first callback ran two nested renders", nested19[1] == true and nested19[2] == true, vim.inspect(nested19))
for i = 1, 3 do
  local r = res19[i] or {}
  chk(("W19 callback %d got info.buf with its own color"):format(i), r.ok and r.buf and r.colors, tostring(r.why))
end
J.setup({ web = { cache_mb = 96 } })

-- ── W21 frames are lent, never left to the garbage collector ─────────────
section("W21 frame buffers are freed when their callback returns")
-- The collector cannot see a frame's size (a pointer-sized cdata over a
-- mapping of megabytes), so a frame left to it stays mapped until some
-- unrelated allocation ends a cycle. Here it does not run at all: one
-- collection for a clean start, then it is stopped, so only the frees the
-- pump and web/init.lua make count.
local lib21 = N.lib()
local function live() return tonumber(lib21.jnv_live_buffers()) end
collectgarbage("collect")
collectgarbage("stop")
local live21 = live()
local ANIM = read("fake_anim.html")

-- a live view of 1600 x 800 pixels whose on_frame keeps and frees nothing
local ev21 = { frames = 0, bufs = 0, max_in = 0, stash = {} }
local v21 = web.open(ANIM, { width = 800, scale = 2 }, {
  on_open = function(ok) ev21.open = ok end,
  on_frame = function(info)
    ev21.frames = ev21.frames + 1
    if info.buf ~= nil and tonumber(info.buf.len) == 1600 * 800 * 4 then ev21.bufs = ev21.bufs + 1 end
    ev21.max_in = math.max(ev21.max_in, live() - live21)
    ev21.stash[#ev21.stash + 1] = info
  end,
})
local max21 = 0
local function frames_settled(t)
  local last, at = -1, now()
  return function()
    max21 = math.max(max21, live() - live21)
    if t.frames ~= last then last, at = t.frames, now() end
    return t.frames >= 20 and ms_since(at) > 400
  end
end
wait(frames_settled(ev21), 8000)
io.write(("  %d frames of 1600 x 800: at most %d buffers alive in on_frame, %d between\n"):format(ev21.frames,
  ev21.max_in, max21))
chk("W21 the view opened", ev21.open == true)
chk("W21 at least 20 frame events, each with its 1600 x 800 frame", ev21.frames >= 20 and ev21.bufs == ev21.frames,
    ("%d frames, %d with their buffer"):format(ev21.frames, ev21.bufs))
chk("W21 at most 3 frame buffers alive at any time, in on_frame or between", math.max(max21, ev21.max_in) <= 3,
    ("%d in on_frame, %d between, after %d frames"):format(ev21.max_in, max21, ev21.frames))
local stale21 = 0
for _, info in ipairs(ev21.stash) do
  if info.buf ~= nil then stale21 = stale21 + 1 end
end
chk("W21 a kept info has no buf once on_frame returned", stale21 == 0, stale21)
v21:close()
wait(function() return state().views == 0 end)

-- a live view with no on_frame: its frames are freed at once
local frames21b = 0
local REGN = debug.getregistry().jupynvim_native
local orig21 = REGN.event_handlers[N.KIND.WEB_EVENT]
REGN.event_handlers[N.KIND.WEB_EVENT] = function(st, text, frame)
  if type(text) == "string" and text:find('"event":"frame"', 1, true) and frame ~= nil then frames21b = frames21b + 1 end
  return orig21(st, text, frame)
end
local ev21b = { frames = 0 }
local open21b
local v21b = web.open(ANIM, { width = 800, scale = 2 }, { on_open = function(ok) open21b = ok end })
max21 = 0
local settle21b = frames_settled(ev21b)
wait(function() ev21b.frames = frames21b; return settle21b() end, 8000)
REGN.event_handlers[N.KIND.WEB_EVENT] = orig21
io.write(("  no on_frame, %d frames: at most %d buffers alive\n"):format(frames21b, max21))
chk("W21 a view with no on_frame: at least 20 frame events came", open21b == true and frames21b >= 20, frames21b)
chk("W21 and at most 3 frame buffers were alive at any time", max21 <= 3, ("%d after %d frames"):format(max21, frames21b))
v21b:close()
wait(function() return state().views == 0 end)

-- a render whose callback keeps nothing, one that keeps its frame with
-- web.keep, and one that frees info.buf itself
local base21 = live()
local in21, stash21
local r21 = render_sync(BLUE, { width = 80, scale = 2, cache = false }, BLUE_RGBA)
chk("W21 a render's callback that keeps nothing: its frame is freed when it returns", r21.ok and r21.pix
    and live() == base21, ("%d alive, %d before"):format(live(), base21))
local kept21, keep_in
local d21
web.render(RED, { width = 80, scale = 2, cache = false }, function(ok, info)
  kept21 = ok and keep(info) or nil
  keep_in = { buf = info and info.buf ~= nil, same = kept21 ~= nil and info.buf == kept21 }
  stash21 = info
  d21 = true
end)
wait(function() return d21 end)
chk("W21 web.keep(info) inside the callback gives the frame", kept21 ~= nil and keep_in.buf and keep_in.same, vim.inspect(keep_in))
chk("W21 the kept frame still reads its pixels after the callback", colors(kept21, 160, 40, RED_RGBA))
chk("W21 and it is the one buffer still alive", live() == base21 + 1, ("%d alive, %d before"):format(live(), base21))
chk("W21 a kept info keeps its buf", stash21 ~= nil and stash21.buf ~= nil)
chk("W21 web.keep after the callback gives nothing (info.buf is nil by then)", type(web.keep) == "function"
    and web.keep(r21.info) == nil)
release(kept21)
chk("W21 web.release(buf) frees it", live() == base21, ("%d alive, %d before"):format(live(), base21))
local f21
web.render(GREEN, { width = 80, scale = 2, cache = false }, function(ok, info)
  in21 = ok and info.buf ~= nil
  if ok then N.free(info.buf) end
  f21 = true
end)
wait(function() return f21 end)
chk("W21 a callback that frees info.buf itself: freed once, nothing left", in21 and live() == base21,
    ("%d alive, %d before"):format(live(), base21))

-- a frame event kept with web.keep
local ev21d = {}
local v21d = web.open(LIVE, { width = 80, scale = 2 }, {
  on_open = function(ok) ev21d.open = ok end,
  on_frame = function(info) ev21d.kept = keep(info); ev21d.n = (ev21d.n or 0) + 1 end,
})
wait(function() return ev21d.n ~= nil end)
chk("W21 a frame event kept with web.keep reads its new color after on_frame", ev21d.open == true
    and colors(ev21d.kept, 160, 40, GREEN_RGBA))
release(ev21d.kept)
v21d:close()
wait(function() return state().views == 0 end)
chk("W21 nothing left alive at the end", live() == live21, ("%d alive, %d at the start"):format(live(), live21))
collectgarbage("restart")

-- ── W24 (WG-25) macOS defaults: the system WebKit, nothing fetched ──────
section("W24 (WG-25) macOS with the defaults")
;(function()
  local okc, C = pcall(require, "jupynvim.web.chrome")
  chk("W24 jupynvim.web.chrome loads", okc and type(C) == "table", tostring(C))
  if jit.os ~= "OSX" then
    io.write("  skip W24: macOS only\n")
  elseif okc and type(C) == "table" then
    local installs, argvs = 0, {}
    local real_install, real_system = C.install, vim.system
    C.install = function() installs = installs + 1; return false, "W24 counts it, never runs it" end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(argv, ...)
      argvs[#argvs + 1] = table.concat(argv, " ")
      return real_system(argv, ...)
    end
    web.stop()
    wait(function() return state().pid == nil end)
    vim.env.JUPYNVIM_WEB_ENGINE = nil
    J.setup({})
    web._reset()
    local r24 = render_sync(read("solid.html"), { width = 64, scale = 2, cache = false }, nil, 15000)
    local s24 = state()
    web.stop()
    wait(function() return state().pid == nil end)
    vim.system, C.install = real_system, real_install
    vim.env.JUPYNVIM_WEB_ENGINE = "fake"
    J.setup({})
    web._reset()
    chk("W24 a render with the defaults works, by the system WebKit (wkwebview)", r24.ok and r24.info.engine == "wkwebview"
        and type(s24.hello) == "table" and s24.hello.engine == "wkwebview", vim.inspect(r24.err or r24.info))
    chk("W24 web.chrome.install was never called", installs == 0, installs)
    local curl = {}
    for _, a in ipairs(argvs) do
      if a:find("curl", 1, true) then curl[#curl + 1] = a end
    end
    chk("W24 no vim.system argv names curl", #curl == 0, table.concat(curl, "\n"))
    chk("W24 no headless Chrome folder in the data folder",
        not exists(vim.fn.stdpath("data") .. "/jupynvim/chrome-headless-shell"), vim.fn.stdpath("data"))
    chk("W24 nothing was being installed", web.note() == nil, tostring(web.note()))
  end
end)()

-- ── W25 (RM-10) no web engine: the offer, or the packages ────────────────
section("W25 (RM-10) no web engine")
;(function()
  local okc, C = pcall(require, "jupynvim.web.chrome")
  local WREG = debug.getregistry().jupynvim_web
  local handler = debug.getregistry().jupynvim_native.event_handlers[N.KIND.WEB_EVENT]
  chk("W25 jupynvim.web.chrome loads and web/init.lua handles the web events", okc and type(C) == "table"
      and type(handler) == "function", tostring(C))
  if okc and type(C) == "table" and type(handler) == "function" then
    -- the texts, each one line of at most 80 columns; each notice one
    -- text for every width from 80 columns on, where Neovim's message line
    -- holds 68 (showcmd and ruler on)
    local OFFER_NOTE = "no web engine; :JupynvimWeb install fetches headless Chrome (checksum verified)"
    local OFFER_NOTICE = "jupynvim: no web engine; :JupynvimWeb install gets headless Chrome"
    local PKG_NOTE = "no web engine; install chromium or WPE WebKit (see :checkhealth jupynvim)"
    local PKG_NOTICE = "jupynvim: no web engine; install chromium or WPE WebKit"
    for _, t in ipairs({ OFFER_NOTE, OFFER_NOTICE, PKG_NOTE, PKG_NOTICE }) do
      chk("W25 at most 80 columns: " .. t, #t <= 80 and not t:find("\n"), #t)
    end
    chk("W25 both notices fit the message line at 80 columns (68)", #OFFER_NOTICE <= 68 and #PKG_NOTICE <= 68)
    local hello = { error = 'no web engine is available for "auto"', code = "no_engine", reasons = {
      { engine = "webkitgtk", why = "no display here (DISPLAY and WAYLAND_DISPLAY are not set); WPE renders without one" },
      { engine = "wpe", why = "the WPE WebKit library is not installed" },
      { engine = "chrome", why = "no Chrome or Chromium found" } } }
    local ls, ws, un, cp = N.load_state, N.web_state, C._uname, C.path
    N.load_state = function() return "ok" end
    N.web_state = function()
      return vim.json.encode({ state = "unavailable", reason = "no web engine is available", hello = hello })
    end
    C.path = function() return nil end
    local cols = vim.o.columns
    local n0 = #notes
    for _, k in ipairs({ { "Darwin", "arm64", true }, { "Linux", "x86_64", true }, { "Linux", "aarch64", true },
                         { "Linux", "riscv64", false } }) do
      C._uname = function() return { sysname = k[1], machine = k[2] } end
      for _, width in ipairs({ 120, 80, 60 }) do
        vim.o.columns = width
        web._reset()
        WREG.notified = false
        local w0 = #warns()
        handler(0, '{"event":"engine","state":"unavailable","pid":1,"engine":"auto","reason":"no web engine is available"}', nil)
        wait(function() return #warns() > w0 end, 2000)
        -- a second event and a failed request add none (one a session)
        handler(0, '{"event":"engine","state":"unavailable","pid":1,"engine":"auto","reason":"no web engine is available"}', nil)
        vim.wait(60)
        local got = warns()
        -- each kind its own text; under 80 columns (no room for either)
        -- the generic pointer to :checkhealth
        local want = k[3] and OFFER_NOTICE or PKG_NOTICE
        if width < 80 then want = "jupynvim: see :checkhealth jupynvim" end
        local what = ("W25 %s %s at %d columns: "):format(k[1], k[2], width)
        chk(what .. "one notice: " .. want, #got == w0 + 1 and got[#got] == want, vim.inspect({ unpack(got, w0 + 1) }))
        chk(what .. "web.note() " .. (k[3] and "offers :JupynvimWeb install" or "names the packages"),
            web.note() == (k[3] and OFFER_NOTE or PKG_NOTE), tostring(web.note()))
        chk(what .. "platform() " .. (k[3] and "has a build" or "is nil"), (C.platform() ~= nil) == k[3], tostring(C.platform()))
      end
    end
    -- a fetched Chrome that still left no engine is not offered again
    C._uname = un
    C.path = function() return "/stub/fetched/chrome-headless-shell" end
    web._reset()
    chk("W25 with headless Chrome fetched the note offers no fetch", web.note() ~= OFFER_NOTE
        and has(web.note(), ":checkhealth jupynvim"), tostring(web.note()))
    vim.o.columns = cols
    N.load_state, N.web_state, C._uname, C.path = ls, ws, un, cp
    for i = #notes, n0 + 1, -1 do table.remove(notes, i) end
    WREG.notified = true
    web._reset()

    -- :checkhealth's headless Chrome line, with a stub helper whose probe
    -- finds no engine at all
    local dir = vim.fn.tempname() .. "-stub25"
    vim.fn.mkdir(dir, "p")
    local stub = dir .. "/jupynvim-web"
    local out = vim.json.encode({ engines = {
      { engine = "webkitgtk", ok = false, why = "no display here (DISPLAY and WAYLAND_DISPLAY are not set); WPE renders without one" },
      { engine = "wpe", ok = false, why = "the WPE WebKit library is not installed" },
      { engine = "chrome", ok = false, why = "no Chrome or Chromium found" } }, pick = vim.NIL })
    vim.fn.writefile({
      "#!/bin/sh",
      'if [ "$1" = --version ]; then echo "jupynvim-web ' .. VERSION .. '"; exit 0; fi',
      '[ "$1" = --probe ] || exit 2',
      "echo '" .. out .. "'",
    }, stub)
    vim.uv.fs_chmod(stub, 493)
    local uname = vim.uv.os_uname
    vim.env.JUPYNVIM_WEB, vim.env.JUPYNVIM_WEB_ENGINE = stub, "auto"
    local function hcheck(sys, mach, fetched)
      vim.uv.os_uname = function() local u = uname(); u.sysname, u.machine = sys, mach; return u end
      C._uname = function() return { sysname = sys, machine = mach } end
      C.path = function() return fetched end
      web._reset()
      local calls = health_calls()
      vim.uv.os_uname, C._uname, C.path = uname, un, cp
      return calls, vim.inspect(calls)
    end
    local plat_mb = math.floor(C.PINS["linux64"].bytes / 1e6 + 0.5)
    -- no desktop session (the WebKitGTK note's case), then a Wayland
    -- session without XWayland, where WebKitGTK runs and the note has no
    -- place
    local sess = { DISPLAY = vim.env.DISPLAY, WAYLAND_DISPLAY = vim.env.WAYLAND_DISPLAY }
    vim.env.DISPLAY, vim.env.WAYLAND_DISPLAY = nil, "wayland-0"
    local wc, wd = hcheck("Linux", "x86_64", nil)
    chk("W25 on a Wayland session the WebKitGTK line has no note of what it needs", line(wc, "info", "webkitgtk: ") ~= nil
        and not has(line(wc, "info", "webkitgtk: ").msg, "WebKitGTK needs"), wd)
    vim.env.DISPLAY, vim.env.WAYLAND_DISPLAY = nil, nil
    local hc, hd = hcheck("Linux", "x86_64", nil)
    vim.env.DISPLAY, vim.env.WAYLAND_DISPLAY = sess.DISPLAY, sess.WAYLAND_DISPLAY
    chk("W25 :checkhealth on Linux x86_64 with no engine: headless Chrome not fetched, what the install fetches",
        line(hc, "info", ("not fetched; :JupynvimWeb install fetches %s (about %d MB)"):format(C.PINS.version, plat_mb)) ~= nil, hd)
    local wn = line(hc, "warn", "no web engine is available here")
    local adv = wn and type(wn.adv) == "table" and table.concat(wn.adv, " | ") or ""
    chk("W25 and the advice offers :JupynvimWeb install", has(adv, ":JupynvimWeb install"), adv)
    chk("W25 the WebKitGTK line says it needs a desktop session", line(hc, "info", "webkitgtk: ") ~= nil
        and has(line(hc, "info", "webkitgtk: ").msg, "WebKitGTK needs a desktop session (X11 or Wayland)"), hd)
    hc, hd = hcheck("Linux", "riscv64", nil)
    chk("W25 :checkhealth on Linux riscv64: no build, the packages named",
        line(hc, "info", "chromium") ~= nil and has(line(hc, "info", "chromium").msg, "libwpewebkit-2.0-1")
        and has(line(hc, "info", "chromium").msg, "libwpewebkit-1.1-0")
        and has(line(hc, "info", "chromium").msg, "libwpebackend-fdo-1.0-1"), hd)
    wn = line(hc, "warn", "no web engine is available here")
    adv = wn and type(wn.adv) == "table" and table.concat(wn.adv, " | ") or ""
    chk("W25 and the advice names the packages, not :JupynvimWeb install", has(adv, "chromium")
        and not has(adv, ":JupynvimWeb install"), adv)
    -- a fetched build is started once by the check, as the helper starts it
    -- with the configured sandbox: one that starts (about:blank's DOM),
    -- one whose sandbox cannot start here (Chrome's zygote line, exit 1;
    -- with --no-sandbox it starts)
    local starts_bin, nosandbox_bin = dir .. "/starts/chrome-headless-shell", dir .. "/nosandbox/chrome-headless-shell"
    local hang_bin = dir .. "/hang/chrome-headless-shell"
    local hruns = dir .. "/runs"
    local DOM = "echo '<html><head></head><body></body></html>'; exit 0"
    for p, body in pairs({ [starts_bin] = DOM, [nosandbox_bin] = "case \" $* \" in *' --no-sandbox '*) " .. DOM .. ";; esac\n"
        .. "echo '[1102/105829.274955:FATAL:zygote_host_impl_linux.cc(128)] No usable sandbox! If you are running on Ubuntu "
        .. "23.10+ ... you can try using --no-sandbox.' >&2\nexit 1", [hang_bin] = "sleep 30 &\nwait" }) do
      vim.fn.mkdir(vim.fs.dirname(p), "p")
      -- one list item a line (writefile writes a newline inside an item as NUL)
      local lines = { "#!/bin/sh", "echo \"$*\" >> '" .. hruns .. "'" }
      vim.list_extend(lines, vim.split(body, "\n", { plain = true }))
      vim.fn.writefile(lines, p)
      vim.uv.fs_chmod(p, 493)
    end
    -- web.sandbox as set (setup() merges into the config: earlier sections
    -- leave theirs), restored after
    local prev_sb = J.config.web and J.config.web.sandbox
    J.setup({ web = { sandbox = true } })
    hc, hd = hcheck("Linux", "x86_64", starts_bin)
    local fl = line(hc, "ok", "headless Chrome " .. C.PINS.version)
    chk("W25 with headless Chrome fetched: its version and place", fl ~= nil and has(fl.msg, starts_bin), hd)
    local ran = exists(hruns) and vim.fn.readfile(hruns) or {}
    chk("W25 the check started it once, with its sandbox", #ran == 1 and has(ran[1], "--dump-dom about:blank")
        and not has(ran[1], "--no-sandbox"), vim.inspect(ran))
    hc, hd = hcheck("Linux", "x86_64", nosandbox_bin)
    local wl = line(hc, "warn", "headless Chrome " .. C.PINS.version)
    chk("W25 a fetched build whose sandbox cannot start here: a warning that says so, with its place",
        wl ~= nil and has(wl.msg, nosandbox_bin)
        and has(wl.msg, "installed; its sandbox cannot start here: web.sandbox = false renders without it")
        and has(wl.msg, "No usable sandbox!") and line(hc, "ok", "headless Chrome " .. C.PINS.version) == nil, hd)
    local wadv = wl and type(wl.adv) == "table" and table.concat(wl.adv, " | ") or ""
    chk("W25 and the advice: web.sandbox = false in setup(), and what that risks", has(wadv, "web.sandbox = false")
        and has(wadv, "risks"), wadv)
    -- one that never answers (the cap shortened): one reason, the words
    local prev_ms = C._start_ms
    C._start_ms = 1500
    hc, hd = hcheck("Linux", "x86_64", hang_bin)
    C._start_ms = prev_ms
    wl = line(hc, "warn", "headless Chrome " .. C.PINS.version)
    chk("W25 a fetched build that never answers: a warning, it did not start here, in one reason",
        wl ~= nil and has(wl.msg, hang_bin .. ": installed; it did not start here: it gave no answer within 2 s")
        and not has(wl.msg, "Chrome did not start") and not has(wl.msg, "web.sandbox"), hd)
    J.setup({ web = { sandbox = false } })
    hc, hd = hcheck("Linux", "x86_64", nosandbox_bin)
    J.setup({ web = { sandbox = prev_sb } })
    fl = line(hc, "ok", "headless Chrome " .. C.PINS.version)
    chk("W25 with web.sandbox = false the same build starts (without its sandbox): the OK line",
        fl ~= nil and has(fl.msg, nosandbox_bin) and line(hc, "warn", "headless Chrome " .. C.PINS.version) == nil, hd)
    -- the probe finds the fetched build (it never starts Chrome) and picks
    -- it, but the build does not start here (its sandbox): its engine line
    -- and the pick are info lines that point at the warning, not OK lines
    local stubc = dir .. "/picks/jupynvim-web"
    vim.fn.mkdir(dir .. "/picks", "p")
    local cver = "Google Chrome for Testing " .. C.PINS.version
    local outc = vim.json.encode({ engines = {
      { engine = "webkitgtk", ok = false, why = "no display here (DISPLAY and WAYLAND_DISPLAY are not set); WPE renders without one" },
      { engine = "wpe", ok = false, why = "the WPE WebKit library is not installed" },
      { engine = "chrome", ok = true, why = vim.NIL, path = nosandbox_bin, version = cver } }, pick = "chrome" })
    vim.fn.writefile({
      "#!/bin/sh",
      'if [ "$1" = --version ]; then echo "jupynvim-web ' .. VERSION .. '"; exit 0; fi',
      '[ "$1" = --probe ] || exit 2',
      "echo '" .. outc .. "'",
    }, stubc)
    vim.uv.fs_chmod(stubc, 493)
    vim.env.JUPYNVIM_WEB = stubc
    local real_sc = C.start_check
    local zyg = "[1102/105829.274955:FATAL:zygote_host_impl_linux.cc(128)] No usable sandbox! You can try --no-sandbox."
    C.start_check = function()
      return { sandbox = true, why = "Chrome ended at start: " .. zyg .. "; " .. C.SANDBOX_HINT, words = zyg }
    end
    J.setup({ web = { sandbox = true } })
    hc, hd = hcheck("Linux", "x86_64", nosandbox_bin)
    local avail = ("chrome: available (%s) at %s"):format(cver, nosandbox_bin)
    chk("W25 the fetched build picked but not starting: no OK line says chrome is available or picked",
        line(hc, "ok", "chrome: available") == nil and line(hc, "ok", "the helper picks chrome") == nil, hd)
    local ia = line(hc, "info", "chrome: available")
    chk("W25 its engine line is info: available, but it does not start here",
        ia ~= nil and ia.msg == avail .. ", but it does not start here; see the headless Chrome line", hd)
    local ip = line(hc, "info", "the helper picks chrome")
    chk("W25 and the pick is info: the fetched headless Chrome does not start here", ip ~= nil
        and ip.msg == "the helper picks chrome, but the fetched headless Chrome does not start here; see the headless Chrome line", hd)
    wl = line(hc, "warn", "headless Chrome " .. C.PINS.version)
    chk("W25 and the warning is the same", wl ~= nil and wl.msg == ("headless Chrome %s, fetched by :JupynvimWeb install, at %s: "
        .. "installed; its sandbox cannot start here: web.sandbox = false renders without it (Chrome ended at start: %s)")
        :format(C.version(), nosandbox_bin, zyg), hd)
    -- control: the same probe, the build starts: both stay OK lines
    C.start_check = function() return nil end
    hc, hd = hcheck("Linux", "x86_64", nosandbox_bin)
    C.start_check = real_sc
    J.setup({ web = { sandbox = prev_sb } })
    chk("W25 the fetched build picked and starting: chrome available and picked are OK lines",
        line(hc, "ok", avail) ~= nil and line(hc, "ok", "the helper picks chrome") ~= nil
        and line(hc, "info", "chrome: available") == nil and line(hc, "info", "the helper picks") == nil
        and line(hc, "warn", "headless Chrome") == nil, hd)
    vim.env.JUPYNVIM_WEB, vim.env.JUPYNVIM_WEB_ENGINE = nil, "fake"
    web._reset()
  end
end)()

-- ── W26 a helper missing from the plugin's own place ─────────────────────
section("W26 a missing helper is installed in the background")
;(function()
  local Install = require("jupynvim.backend.install")
  local root = vim.fn.tempname() .. "-plugin26"
  vim.fn.mkdir(root .. "/core/target/release", "p")
  vim.fn.writefile(vim.fn.readfile(REPO .. "/core/Cargo.toml"), root .. "/core/Cargo.toml")
  local real_root, real_bg = N._root, Install.run_web_background
  local starts, finish26 = 0, nil
  Install.run_web_background = function(dir, on_done)
    starts = starts + 1
    finish26 = function(ok)
      if ok then vim.uv.fs_symlink(HELPER, root .. "/core/target/release/jupynvim-web") end
      on_done(ok, ok and "jnv-web ok" or "jnv-web fail a test")
    end
    return dir == root
  end
  web.stop()
  wait(function() return state().pid == nil end)
  N._root = function() return root end
  J.setup({})
  web._reset()
  local s0 = state().starts
  local r1 = render_sync(GREEN, { width = 80, scale = 2, cache = false })
  chk("W26 a request finds the helper missing: it fails failing, the web engine is being installed", not r1.ok
      and type(r1.err) == "table" and r1.err.code == "failing" and r1.err.error == "the web engine is being installed",
      vim.inspect(r1))
  chk("W26 one background install of the plugin's own helper started", starts == 1, starts)
  chk("W26 the note says it is being installed", web.note() == "the web engine is being installed", tostring(web.note()))
  local r2 = render_sync(RED, { width = 80, scale = 2, cache = false })
  chk("W26 the next request fails the same way, no second install", not r2.ok and r2.err and r2.err.code == "failing"
      and starts == 1, vim.inspect(r2.err))
  chk("W26 the library never tried to start a helper meanwhile", state().starts == s0, vim.inspect(state()))
  if finish26 then finish26(true) end
  local r3 = render_sync(GREEN, { width = 80, scale = 2, cache = false }, GREEN_RGBA)
  chk("W26 once installed, the next render starts the helper and works", r3.ok and r3.pix == true
      and state().state == "running", vim.inspect(r3.err or r3.pix_why))
  chk("W26 and the note is clear", web.note() == nil, tostring(web.note()))
  web.stop()
  wait(function() return state().pid == nil end)
  -- auto_install = false: never installed, the library reports the missing helper
  os.remove(root .. "/core/target/release/jupynvim-web")
  debug.getregistry().jupynvim_web.web_install_tried = nil
  debug.getregistry().jupynvim_web.web_install = nil
  J.config.auto_install = false
  web._reset()
  local r4 = render_sync(GREEN, { width = 80, scale = 2, cache = false })
  chk("W26 with auto_install = false nothing is installed, the request fails as the missing helper",
      not r4.ok and r4.err and r4.err.code == "failing" and has(r4.err.error, root) and starts == 1, vim.inspect(r4.err))
  J.config.auto_install = true
  -- A refused download is a security matter the user has to see: the
  -- background install's last line gives one notice that fits the message
  -- line (the line itself at 80 columns, a shorter whole form at 50), the
  -- whole line in :messages and the whole story in the log, once. Any
  -- other failure stays in the log. Through Neovim's own vim.notify, as a
  -- user's session says it.
  ;(function()
    local Log = require("jupynvim.log")
    local WR = debug.getregistry().jupynvim_web
    local wt = Install._web_target()
    local asset = "jupynvim-web-" .. (wt and wt.target or "none")
    local TAGV = "v" .. VERSION
    local NOKEY = "ssh-keygen not found; it comes with OpenSSH 8.1 or newer"
    local REFUSED = { "jupynvim: jupynvim-web download refused", "jupynvim: jupynvim-web refused" }
    -- what the install's last line said, the line, its narrower forms
    -- (widest first) and what the log must hold
    local KINDS = {
      { "not checked here", "signature: cannot be checked here, " .. NOKEY,
        "jupynvim: jupynvim-web not checked here; build it or disable web",
        { "jupynvim: jupynvim-web not checked here", "jupynvim: jupynvim-web not checked" },
        { NOKEY, "cargo build --release -p jupynvim-web in " .. root .. "/core", "web = { enabled = false } in setup()",
          "A changed ssh-keygen or keys/allowed_signers is checked again at once" } },
      { "its signature could not be downloaded", "signature: " .. asset .. ".sig from " .. TAGV
          .. " could not be downloaded (curl: (6) Could not resolve host: mirror.example)",
        "jupynvim: jupynvim-web download refused: could not be checked", REFUSED, { "Could not resolve host: mirror.example" } },
      { "no signature published", "signature: " .. TAGV .. " publishes no signature for " .. asset,
        "jupynvim: jupynvim-web download refused: no signature", REFUSED, { "publishes no signature for " .. asset } },
      { "a bad signature", "signature: " .. asset .. " from " .. TAGV
          .. " failed its signature check (Could not verify signature.)",
        "jupynvim: jupynvim-web download refused: bad signature", REFUSED, { "failed its signature check (Could not verify signature.)" } },
      { "a release base that is not https or file", "JUPYNVIM_RELEASE_BASE must start with https:// or file://",
        "jupynvim: JUPYNVIM_RELEASE_BASE must start with https:// or file://", { "jupynvim: bad JUPYNVIM_RELEASE_BASE" },
        { "JUPYNVIM_RELEASE_BASE must start with https:// or file://" } },
    }
    local bg, spec_notify, cols0, grace0 = Install.run_web_background, vim.notify, vim.o.columns, J._notice_grace_ms
    local done26
    Install.run_web_background = function(dir, on_done)
      done26 = on_done
      return dir == root
    end
    local function slurp(p)
      local f = io.open(p, "rb")
      if not f then return "" end
      local s = f:read("*a")
      f:close()
      return s
    end
    -- a first request with the helper missing, whose background install
    -- ends with `fail` on a screen of `width` columns: every message it
    -- left, the room there was, and what it added to the log
    local function refused(width, fail)
      os.remove(root .. "/core/target/release/jupynvim-web")
      WR.web_install_tried, WR.web_install = nil, nil
      web._reset()
      done26 = nil
      vim.o.columns = width
      local room = vim.v.echospace
      local r = render_sync(GREEN, { width = 80, scale = 2, cache = false })
      local started = done26 ~= nil and not r.ok
      vim.cmd("messages clear")
      local log0 = #slurp(Log.path())
      vim.notify = notes.nvim
      if done26 then done26(false, "jupynvim: a notice of the install\njnv-web fail " .. fail) end
      vim.wait(80)
      vim.notify = spec_notify
      local said = {}
      for l in ((vim.api.nvim_exec2("messages", { output = true }).output or "") .. "\n"):gmatch("([^\n]*)\n") do
        if vim.trim(l) ~= "" then said[#said + 1] = vim.trim(l) end
      end
      -- a key ends the hold, so the next one starts with none
      J._notice_grace_ms = 0
      vim.api.nvim_feedkeys(" ", "tx", false)
      J._notice_grace_ms = grace0
      vim.o.columns = cols0
      return started, said, room, slurp(Log.path()):sub(log0 + 1)
    end
    local function count(list, s)
      local n = 0
      for _, l in ipairs(list) do if l == s then n = n + 1 end end
      return n
    end
    local ok26, err26 = pcall(function()
      for _, k in ipairs(KINDS) do
        local what, fail, line, forms, logged_want = k[1], k[2], k[3], k[4], k[5]
        for _, width in ipairs({ 80, 50 }) do
          local started, said, room, logged = refused(width, fail)
          -- the message line has the line when it fits, else the first of
          -- its forms that does, whole
          local shown = line
          if vim.fn.strdisplaywidth(line) > room then
            shown = nil
            for _, f in ipairs(forms) do
              if not shown and vim.fn.strdisplaywidth(f) <= room then shown = f end
            end
          end
          local head = ("W26 refused, %s, at %d columns: "):format(what, width)
          chk(head .. "a form of the notice fits the message line whole", started and shown ~= nil
              and vim.fn.strdisplaywidth(shown) <= room and (width ~= 80 or shown == line),
              ("room %d, line %d cells, forms %s"):format(room, vim.fn.strdisplaywidth(line), vim.inspect(forms)))
          chk(head .. "the message line has " .. tostring(shown), said[#said] == shown, vim.inspect(said))
          chk(head .. "the whole line is in :messages, once, and nothing else", count(said, line) == 1
              and #said == (shown == line and 1 or 2), vim.inspect(said))
          local missing = {}
          for _, want in ipairs(logged_want) do
            if not logged:find(want, 1, true) then missing[#missing + 1] = want end
          end
          chk(head .. "the log has the whole story", #missing == 0 and logged:find("jnv-web fail " .. fail, 1, true) ~= nil,
              "missing: " .. table.concat(missing, " | ") .. " in: " .. logged)
          chk(head .. "the install is failed, not running", web.install_state().helper == "failed",
              vim.inspect(web.install_state()))
        end
      end
      -- any other failure: nothing on the message line, the reason in the log
      local started, said, _, logged = refused(80, "not published in " .. TAGV)
      chk("W26 a failure that is no refusal says nothing, and its reason stays in the log", started and #said == 0
          and logged:find("jnv-web fail not published in " .. TAGV, 1, true) ~= nil, vim.inspect(said) .. " / " .. logged)
      -- without the main module's notice (the engine used on its own) the
      -- first form that fits is said through vim.notify, and the story logged
      local real_notice = J._notice
      J._notice = nil
      local okf, sf, saidf, _, loggedf = pcall(refused, 50, KINDS[1][2])
      J._notice = real_notice
      chk("W26 refused, with no notice function of the main module: the first form that fits, the story in the log",
          okf and sf == true and type(saidf) == "table" and #saidf == 1 and saidf[1] == "jupynvim: jupynvim-web not checked"
          and tostring(loggedf):find("cargo build --release -p jupynvim-web in " .. root .. "/core", 1, true) ~= nil,
          vim.inspect(saidf))
      -- A verdict kept with the identity of this plugin's own keys (the
      -- folder the helper belongs to, not the one the installer file sits
      -- in) is honoured: no install starts, and the request fails as the
      -- missing helper.
      local tag = Install._detect_tag(root)
      local kept0 = Install._failed_load()
      Install._failed_save({ [tostring(tag) .. "|web-" .. (wt and wt.target or "none")] = {
        reason = "signature: cannot be checked here, " .. NOKEY, ident = (Install._sig_identity(root)) } })
      os.remove(root .. "/core/target/release/jupynvim-web")
      WR.web_install_tried, WR.web_install = nil, nil
      web._reset()
      done26 = nil
      local rk = render_sync(GREEN, { width = 80, scale = 2, cache = false })
      Install._failed_save(kept0)
      chk("W26 a kept not-checked verdict of this plugin's own keys: no install starts, the request fails as the missing helper",
          (Install._sig_identity(root)) ~= (Install._sig_identity(REPO)) and done26 == nil and not rk.ok
          and type(rk.err) == "table" and rk.err.code == "failing" and has(rk.err.error, root), vim.inspect(rk.err))
    end)
    vim.notify, vim.o.columns, J._notice_grace_ms = spec_notify, cols0, grace0
    Install.run_web_background = bg
    chk("W26 the refusal checks ran to their end", ok26, tostring(err26))
    os.remove(root .. "/core/target/release/jupynvim-web")
    WR.web_install_tried, WR.web_install = nil, nil
  end)()
  N._root, Install.run_web_background = real_root, real_bg
  debug.getregistry().jupynvim_web.notified = true
  J.setup({})
  web._reset()
  local r5 = render_sync(GREEN, { width = 80, scale = 2, cache = false })
  chk("W26 back on the plugin's own helper, a render works", r5.ok, vim.inspect(r5.err))
  vim.fn.delete(root, "rf")
end)()

-- ── W27 render_svg ───────────────────────────────────────────────────────
-- (A function of its own: the main chunk is near Lua's limit of 200 locals.)
section("W27 web.render_svg: an SVG drawn as an image, as a PNG")
;(function()
  -- The size a PNG's IHDR names (big-endian, bytes 17 to 24).
  local function ihdr(png)
    if type(png) ~= "string" or #png < 24 then return nil end
    local function u32(i)
      local a, b, c, d = png:byte(i, i + 3)
      return ((a * 256 + b) * 256 + c) * 256 + d
    end
    return u32(17), u32(21), png:sub(13, 16)
  end
  local svg = read("svg_table.svg")
  local function svg_sync(...)
    local res
    local id, why = web.render_svg(svg, select(1, ...), select(2, ...), function(png, err, meta)
      res = { png = png, err = err, meta = meta }
    end)
    wait(function() return res ~= nil end, 15000)
    return res or { timeout = true }, id, why
  end
  chk("W27 web.render_svg is a function", type(web.render_svg) == "function", type(web.render_svg))
  if type(web.render_svg) == "function" then
    local r1, id1 = svg_sync(400, 200)
    local w1, h1, tag1 = ihdr(r1.png)
    chk("W27 it returns the request's id", type(id1) == "number", tostring(id1))
    chk("W27 cb gets a PNG (its signature)", type(r1.png) == "string" and r1.png:sub(1, 8) == "\137PNG\r\n\26\n",
        vim.inspect(r1.err) .. " " .. vim.inspect(r1.meta))
    chk("W27 whose IHDR says 400 x 200", tag1 == "IHDR" and w1 == 400 and h1 == 200, ("%s %s x %s"):format(tag1, w1, h1))
    chk("W27 the second argument is nil and the third the reply, without its buffer", r1.err == nil
        and type(r1.meta) == "table" and r1.meta.format == "png" and r1.meta.cached == false and r1.meta.buf == nil,
        vim.inspect(r1.meta))
    local r2 = svg_sync(400, 200)
    chk("W27 the same SVG again: the third argument's cached is true", type(r2.meta) == "table" and r2.meta.cached == true,
        vim.inspect(r2.meta))
    chk("W27 and the same PNG", r2.png ~= nil and r2.png == r1.png, #(r2.png or ""))
    -- Turned off: nil and "disabled", and cb(nil, "disabled") on a later tick.
    J.setup({ web = { enabled = false } })
    local called, args = false, nil
    local id3, why3 = web.render_svg(svg, 400, 200, function(...) called, args = true, { ... } end)
    chk("W27 with web = false: nil and \"disabled\" returned", id3 == nil and why3 == "disabled",
        tostring(id3) .. " " .. tostring(why3))
    chk("W27 and cb is not called before render_svg returns", called == false)
    wait(function() return called end, 2000)
    chk("W27 cb(nil, \"disabled\") on a later tick", called and args[1] == nil and args[2] == "disabled", vim.inspect(args))
    J.setup({ web = { enabled = true } })
    -- Bad arguments are errors, as render's are.
    for _, case in ipairs({
      { "a number for svg", function() web.render_svg(42, 400, 200, function() end) end, "svg must be a string" },
      { "width 0", function() web.render_svg(svg, 0, 200, function() end) end, "width_px must be a whole number" },
      { "width 1.5", function() web.render_svg(svg, 1.5, 200, function() end) end, "width_px must be a whole number" },
      { "height -3", function() web.render_svg(svg, 400, -3, function() end) end, "height_px must be a whole number" },
      { "no callback", function() web.render_svg(svg, 400, 200) end, "cb must be a function" },
    }) do
      local ok, err = pcall(case[2])
      chk("W27 " .. case[1] .. " is an error", not ok and has(tostring(err), case[3]), tostring(err))
    end
  end
end)()

-- ── W28 setup registers the SVG renderer ────────────────────────────────
section("W28 setup() registers the web engine as the SVG renderer, starting nothing")
;(function()
  -- A fresh Neovim: Image.set_svg_renderer is a recorder before
  -- require("jupynvim").setup({}); the function it gets is then called
  -- with svg_table.svg at 400 x 200. jupynvim.log makes
  -- stdpath("cache")/jupynvim when it is first required (as in W1), so
  -- setup() runs under a second, fresh cache home.
  local child = [[
local REPO = arg[1]
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
local Image = require("jupynvim.notebook.image")
local got = {}
Image.set_svg_renderer = function(fn) got[#got + 1] = fn end
local out = {}
local J = require("jupynvim")
vim.env.XDG_CACHE_HOME = os.getenv("W28_CACHE_B")
out.setup_ok, out.setup_err = pcall(J.setup, {})
out.registered = #got
out.kind = type(got[1])
-- every thread's children (as children_of in the spec: on Linux a child
-- is listed under the thread that started it)
local function children_of(p)
  if not vim.uv.fs_stat("/proc/self/task") then return vim.api.nvim_get_proc_children(p) or {} end
  local list = {}
  for tid in vim.fs.dir("/proc/" .. p .. "/task") do
    local f = io.open(("/proc/%d/task/%s/children"):format(p, tid), "r")
    if f then
      for c in f:read("*a"):gmatch("%d+") do list[#list + 1] = tonumber(c) end
      f:close()
    end
  end
  return list
end
out.children = #children_of(vim.fn.getpid())
out.cache = vim.uv.fs_stat(vim.fn.stdpath("cache") .. "/jupynvim") ~= nil
local N = require("jupynvim.native")
out.lib = N.status().state
out.pid0 = require("jupynvim.web").state().pid
if type(got[1]) == "function" then
  local f = io.open(REPO .. "/tests/fixtures/web/svg_table.svg", "rb")
  local svg = f:read("*a")
  f:close()
  local res
  out.ret = got[1](svg, 400, 200, function(png, why) res = { png = png, why = why } end)
  vim.wait(15000, function() return res ~= nil end, 5)
  res = res or {}
  out.why = res.why
  if type(res.png) == "string" then
    out.sig = res.png:sub(1, 8) == "\137PNG\r\n\26\n"
    local function u32(i)
      local a, b, c, d = res.png:byte(i, i + 3)
      return ((a * 256 + b) * 256 + c) * 256 + d
    end
    out.w, out.h = u32(17), u32(21)
  end
  out.pid = require("jupynvim.web").state().pid
end
pcall(N.shutdown)
io.write(vim.json.encode(out), "\n")
vim.cmd("qa!")
]]
  local script = vim.fn.tempname() .. "-w28.lua"
  local fh = assert(io.open(script, "w"))
  fh:write(child)
  fh:close()
  local cache, cache_b = vim.fn.tempname() .. "-w28-cache-a", vim.fn.tempname() .. "-w28-cache-b"
  vim.fn.mkdir(cache, "p")
  vim.fn.mkdir(cache_b, "p")
  local r = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-l", script, REPO },
    { env = { XDG_CACHE_HOME = cache, W28_CACHE_B = cache_b, JUPYNVIM_WEB_ENGINE = "fake" }, text = true }):wait(60000)
  local line
  for l in (r.stdout or ""):gmatch("[^\n]+") do
    if l:sub(1, 1) == "{" then line = l end
  end
  local okj, j = pcall(vim.json.decode, line or "", { luanil = { object = true } })
  if not okj or type(j) ~= "table" then
    j = {}
  end
  local d = okj and vim.inspect(j) or ("exit %s, stdout %q, stderr %q"):format(tostring(r.code), r.stdout or "", r.stderr or "")
  chk("W28 setup({}) works in a fresh Neovim", j.setup_ok == true, d)
  chk("W28 setup registered one function with Image.set_svg_renderer", j.registered == 1 and j.kind == "function", d)
  chk("W28 after setup no process is started, no cache folder made, no library loaded",
      j.children == 0 and j.cache == false and j.lib == "unloaded" and j.pid0 == nil, d)
  chk("W28 the registered function gives a PNG", j.sig == true, d)
  chk("W28 of 400 x 200", j.w == 400 and j.h == 200, d)
  chk("W28 it returns the request's id", type(j.ret) == "number", d)
  if type(j.pid) == "number" then
    pids[j.pid] = true
    chk("W28 the child's helper went with it", wait(function() return vim.uv.kill(j.pid, 0) ~= 0 end, 3000), j.pid)
  end
  os.remove(script)
  vim.fn.delete(cache, "rf")
  vim.fn.delete(cache_b, "rf")
end)()

-- ── W29 an await meets web records ─────────────────────────────────────
-- native.await (the output text builder waits with it on the main thread)
-- polls the library itself, so the web records of what it polls are its
-- to keep: a reply's frame is held by the library only until the next
-- poll, and an event belongs to no job. The await reads them as the pump
-- does and stashes them with their frames; the pump hands them over after,
-- in the order they were polled: the view's open with its first page, then
-- the frame event of the page's change.
-- A function of its own: the main chunk is near its 200 locals.
section("W29 a native.await while a live view opens and changes")
;(function()
  local warm = render_sync(YELLOW, { width = 80, scale = 2, cache = false })
  chk("W29 a helper runs", warm.ok == true, vim.inspect(warm.err or warm))
  local ev, order = { frames = {} }, {}
  local v29 = web.open(LIVE, { width = 80, scale = 2 }, {
    on_open = function(ok, info, err)
      ev.open = { ok = ok, err = err }
      if ok then ev.open.pix, ev.open.why = colors(info.buf, 160, 40, BLUE_RGBA) end
      order[#order + 1] = "open"
    end,
    on_frame = function(info)
      local pix, why = colors(info.buf, info.width, info.height, GREEN_RGBA)
      ev.frames[#ev.frames + 1] = { pix = pix, why = why }
      order[#order + 1] = "frame"
    end,
  })
  chk("W29 web.open gives a view", type(v29) == "table" and type(v29.id) == "number")
  -- A job of the library's own that ends after 1.5 s, awaited at once: the
  -- open's reply and the page's change (150 ms after it) come while the
  -- await polls, before any pump runs.
  local ctx = S.ctx
  local sid = N.submit(N.KIND.SLEEP, ffi.string(ffi.new("uint32_t[1]", 1500), 4), nil, function() end)
  local polls0 = ctx.stats.polls
  local done = N.await({ [sid] = true }, 5000)
  local kinds = {}
  for _, r in ipairs(ctx.stash) do
    if r then kinds[#kinds + 1] = tonumber(r.kind) end
  end
  local in_wait = { open = ev.open ~= nil, frames = #ev.frames, kinds = kinds }
  chk("W29 the await polled until the job ended", done == true and ctx.stats.polls > polls0, vim.inspect(in_wait))
  chk("W29 it handed nothing over inside the wait", not in_wait.open and in_wait.frames == 0, vim.inspect(in_wait))
  chk("W29 and stashed the open's reply and the frame event, in poll order",
    table.concat(kinds, " "):find("2304 2305", 1, true) ~= nil, vim.inspect(in_wait))
  wait(function() return ev.open ~= nil and #ev.frames >= 1 end, 5000)
  chk("W29 the pump then gave the open its frame (the first page's color)",
    ev.open ~= nil and ev.open.ok == true and ev.open.pix == true, vim.inspect(ev.open))
  chk("W29 and the frame event its frame (the page's new color)",
    #ev.frames == 1 and ev.frames[1].pix == true, vim.inspect(ev.frames))
  chk("W29 in the order they were polled", table.concat(order, " ") == "open frame", table.concat(order, " "))
  chk("W29 no frame is left lent", #S.lent == 0, #S.lent)
  if type(v29) == "table" then v29:close() end
end)()

-- ── W14 Neovim's exit (last: it closes the library) ──────────────────────
section("W14 VimLeavePre (native.shutdown) with a helper running")
local r14 = render_sync(BLUE, { width = 80, scale = 2, cache = false })
local p14 = state().pid
chk("W14 a helper runs", r14.ok and type(p14) == "number")
if type(p14) == "number" then
  local t14 = now()
  N.shutdown()
  local gone = wait(function() return vim.uv.kill(p14, 0) ~= 0 end, 1000)
  chk("W14 its pid is gone within 1 s", gone, ("%.0f ms"):format(ms_since(t14)))
end

section("no helper left")
local left = {}
for pid in pairs(pids) do
  if vim.uv.kill(pid, 0) == 0 then left[#left + 1] = pid end
end
chk("every helper this spec saw is gone", #left == 0, table.concat(left, " "))
chk("no WARN notice other than W7b's one and W10's three", #warns() == 4, vim.inspect(warns()))

finish()
