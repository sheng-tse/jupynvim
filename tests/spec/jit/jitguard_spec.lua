-- The LuaJIT machine-code guard (lua/jupynvim/startup/jitguard.lua).
--
-- Some Neovim 0.11.5 processes (macOS arm64, LuaJIT 2.1.1741730670) cannot
-- allocate machine code near LuaJIT's own code: every trace aborts with
-- "failed to allocate mcode memory", LuaJIT flushes all traces after each
-- abort, and hot Lua in the process runs about thirty times slower than
-- without the JIT. The guard turns the JIT off and flushes, once, when K of
-- those aborts come in a row with no trace stopped between them. What is
-- checked, by rule:
--   J1  the decision, on synthetic trace events with jit.off, jit.flush and
--       jit.attach stubbed: bursts of aborts with a stop between never trip;
--       K in a row trip once (the JIT off and flushed on the next tick and
--       never from inside the compiler, detached, one log line naming the
--       count); other abort codes and other events count nothing; no LuaJIT
--       trace events or no jit.vmdef leaves it off; the healthy path
--       allocates nothing; M.setup installs it first
--   J2  K is above the longest run seen in healthy processes, as measured and
--       recorded in the module (K = max(32, 4 x longest)), and in healthy
--       processes of this Neovim right now
--   J3  a process starved of machine code (tests/lib/jit/mcode_starve.lua),
--       with the guard installed by the plugin's own setup, put through a
--       storm of hot loops: the guard trips within K aborts, the JIT is off on
--       the next tick, and the loops run as fast as with jit.off() (thirty
--       times slower without the guard). A LuaJIT that is not held to a
--       range near its own code (Neovim 0.12 and later) cannot be starved:
--       the helper then proves that (traces compiled outside the filled
--       range), and the case checks that the guard stays quiet there
--   J4  the same starved process running tests/spec/cells/cellops_spec.lua:
--       every budget holds
--   J5  :checkhealth jupynvim says it, in the three states
-- Run from the repo root through tests/lib/suite/test_env.sh.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local REPO = vim.fn.getcwd()
local NAME = "jupynvim.startup.jitguard"
local MESSAGE = "failed to allocate mcode memory"

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
local function note(fmt, ...) io.write("  # " .. string.format(fmt, ...) .. "\n") end

local function wait_for(ms, fn) return vim.wait(ms, fn, 2) end

-- the code of the abort in this LuaJIT's own table of trace errors
local CODE
for i, text in pairs(require("jit.vmdef").traceerr) do
  if text == MESSAGE then CODE = i end
end
chk("J0 this LuaJIT names the abort in jit.vmdef.traceerr", CODE ~= nil)
if not CODE then
  io.write("\nJIT GUARD: 1 CHECK(S) FAILED\n")
  vim.cmd("cquit 1")
  return
end

local function read_file(p)
  local f = io.open(p, "r")
  if not f then return "" end
  local t = f:read("*a")
  f:close()
  return t
end

-- ── J1: the decision, on synthetic events ────────────────
-- jit.off, jit.flush and jit.attach are stubs while a case runs, so that
-- nothing real is turned off or attached; the module is loaded fresh for each.
local function with_stubs(label, fn)
  local saved = { off = jit.off, flush = jit.flush, attach = jit.attach }
  local rec = { off = 0, flush = 0, attach = {} }
  jit.off = function() rec.off = rec.off + 1 end
  jit.flush = function() rec.flush = rec.flush + 1 end
  jit.attach = function(f, ev) rec.attach[#rec.attach + 1] = { f = f, ev = ev } end
  package.loaded[NAME] = nil
  local okm, G = pcall(require, NAME)
  local ok, err
  if okm then ok, err = pcall(fn, G, rec) else ok, err = false, "the module does not load: " .. tostring(G):match("^[^\n]*") end
  jit.off, jit.flush, jit.attach = saved.off, saved.flush, saved.attach
  package.loaded[NAME] = nil
  if not ok then chk(label .. " ran", false, err) end
end

local Log = require("jupynvim.log")
local function log_lines()
  local n = 0
  for _ in read_file(Log.path()):gmatch("LuaJIT could not allocate machine code[^\n]*") do n = n + 1 end
  return n
end

with_stubs("J1 install", function(G, rec)
  chk("J1 install returns true", G.install() == true)
  chk("J1 it attaches one callback, for the trace events",
      #rec.attach == 1 and rec.attach[1].ev == "trace" and rec.attach[1].f == G._on_trace, #rec.attach)
  chk("J1 a second install attaches nothing more", G.install() == true and #rec.attach == 1)
  local st = G.state()
  chk("J1 state: installed, not tripped, nothing counted",
      st.installed == true and st.tripped == nil and st.total == 0 and st.run == 0 and st.K == G.K)
  chk("J1 K is at least 32", G.K >= 32, G.K)
end)

with_stubs("J1 bursts", function(G, rec)
  G.install()
  for _ = 1, 1000 do
    for _ = 1, 8 do G._on_trace("abort", 1, 1, 1, CODE) end
    G._on_trace("stop", 1)
  end
  local st = G.state()
  chk("J1 1000 bursts of 8 aborts with a stop between never trip",
      st.tripped == nil and rec.off == 0 and rec.flush == 0 and #rec.attach == 1, vim.inspect(st))
  chk("J1 they are all counted, and a stop ends the run", st.total == 8000 and st.run == 0, vim.inspect(st))
  for _ = 1, G.K - 1 do G._on_trace("abort", 1, 1, 1, CODE) end
  G._on_trace("stop", 1)
  for _ = 1, G.K - 1 do G._on_trace("abort", 1, 1, 1, CODE) end
  chk("J1 K-1 in a row, a stop, K-1 in a row do not trip", G.state().tripped == nil and G.state().run == G.K - 1)
end)

with_stubs("J1 trip", function(G, rec)
  G.install()
  local before = log_lines()
  for _ = 1, G.K - 1 do G._on_trace("abort", 1, 1, 1, CODE) end
  chk("J1 K-1 aborts in a row do not trip", G.state().tripped == nil and #rec.attach == 1)
  G._on_trace("abort", 1, 1, 1, CODE)
  local st = G.state()
  chk("J1 the K-th trips: stamped now", st.tripped ~= nil and math.abs(os.time() - st.tripped) <= 2, vim.inspect(st))
  chk("J1 it detaches the callback it attached (no event)",
      #rec.attach == 2 and rec.attach[2].f == rec.attach[1].f and rec.attach[2].ev == nil, #rec.attach)
  chk("J1 the JIT is not touched from inside the compiler's callback", rec.off == 0 and rec.flush == 0,
      ("off %d flush %d"):format(rec.off, rec.flush))
  chk("J1 on the next tick the JIT is turned off and flushed, once",
      wait_for(200, function() return rec.off > 0 and rec.flush > 0 end) and rec.off == 1 and rec.flush == 1,
      ("off %d flush %d"):format(rec.off, rec.flush))
  local text = read_file(Log.path())
  chk("J1 one log line names the count",
      log_lines() == before + 1 and text:find(("(%d aborts in a row); the JIT is off for this session"):format(G.K), 1, true) ~= nil,
      ("%d new lines"):format(log_lines() - before))
  for _ = 1, 5 * G.K do G._on_trace("abort", 1, 1, 1, CODE) end
  G._on_trace("stop", 1)
  for _ = 1, 5 * G.K do G._on_trace("abort", 1, 1, 1, CODE) end
  wait_for(100, function() return false end)
  chk("J1 more aborts after it tripped trip nothing a second time",
      rec.off == 1 and rec.flush == 1 and #rec.attach == 2 and log_lines() == before + 1,
      ("off %d flush %d attach %d lines %d"):format(rec.off, rec.flush, #rec.attach, log_lines() - before))
end)

with_stubs("J1 other", function(G, rec)
  G.install()
  for i = 1, 10 * G.K do
    G._on_trace("abort", 1, 1, 1, CODE + 1)
    G._on_trace("abort", 1, 1, 1, CODE - 1)
    G._on_trace("abort", 1, 1, 1, 0)
    G._on_trace("abort", 1, 1, 1, nil)
    -- the fifth argument of a start is the parent trace: it may equal the code
    G._on_trace("start", 1, 1, 1, CODE)
    G._on_trace("flush")
    G._on_trace("bc")
  end
  local st = G.state()
  chk("J1 other codes and other events count nothing, however many",
      st.tripped == nil and st.total == 0 and st.run == 0 and rec.off == 0, vim.inspect(st))
end)

with_stubs("J1 allocation", function(G)
  G.install()
  local function events(n)
    for _ = 1, n do
      G._on_trace("start", 1, 1, 1, 0)
      G._on_trace("abort", 1, 1, 1, CODE)
      G._on_trace("abort", 1, 1, 1, CODE + 1)
      G._on_trace("stop", 1)
      G._on_trace("flush")
    end
  end
  -- the loop is compiled in the first pass; the compiler's own trace objects are not the callback's
  events(100000)
  collectgarbage("collect")
  collectgarbage("stop")
  local a = collectgarbage("count")
  events(100000)
  local b = collectgarbage("count")
  collectgarbage("restart")
  chk("J1 the healthy path allocates nothing (500,000 events)", b - a < 0.5, ("%.3f KB"):format(b - a))
end)

do -- the abort is found by its text: another LuaJIT may number it otherwise
  local saved = package.loaded["jit.vmdef"]
  with_stubs("J1 by text", function(G, rec)
    package.loaded["jit.vmdef"] = { traceerr = { [0] = "error thrown or hook called during recording", "trace too long", "a",
      "b", "c", MESSAGE, "d" } }
    chk("J1 a table that numbers the abort 5 installs", G.install() == true and #rec.attach == 1)
    for _ = 1, 3 * G.K do G._on_trace("abort", 1, 1, 1, CODE) end
    chk("J1 and the number of this LuaJIT (" .. CODE .. ") counts nothing there", G.state().total == 0 and G.state().tripped == nil)
    for _ = 1, G.K do G._on_trace("abort", 1, 1, 1, 5) end
    chk("J1 where it counts and trips", G.state().tripped ~= nil and G.state().total == G.K, vim.inspect(G.state()))
    -- the tick that turns the JIT off must come while the stubs are in, never after
    wait_for(200, function() return rec.off > 0 end)
  end)
  package.loaded["jit.vmdef"] = saved
end

do -- no LuaJIT trace events, or no table of trace errors: nothing watches, and nothing fails
  local saved_loaded, saved_preload = package.loaded["jit.vmdef"], package.preload["jit.vmdef"]
  with_stubs("J1 no jit.vmdef", function(G, rec)
    package.loaded["jit.vmdef"] = nil
    package.preload["jit.vmdef"] = function() error("no jit.vmdef here") end
    chk("J1 without jit.vmdef install returns false and attaches nothing",
        G.install() == false and #rec.attach == 0 and G.state().installed == false)
    package.preload["jit.vmdef"] = nil
    package.loaded["jit.vmdef"] = { traceerr = { [0] = "error thrown or hook called during recording", "trace too long" } }
    chk("J1 a jit.vmdef that does not name the abort leaves it off", G.install() == false and #rec.attach == 0)
    package.loaded["jit.vmdef"] = "not a table"
    chk("J1 a jit.vmdef that is no table leaves it off", G.install() == false and #rec.attach == 0)
    package.loaded["jit.vmdef"] = saved_loaded
    local attach = jit.attach
    jit.attach = nil
    local r = G.install()
    jit.attach = attach
    chk("J1 without jit.attach install returns false", r == false and G.state().installed == false)
    local j = _G.jit
    _G.jit = nil
    local okj, rj = pcall(G.install)
    _G.jit = j
    chk("J1 without a jit table install returns false and raises nothing", okj and rj == false, rj)
    chk("J1 and with everything back it installs", G.install() == true and #rec.attach == 1)
  end)
  package.loaded["jit.vmdef"], package.preload["jit.vmdef"] = saved_loaded, saved_preload
end

do -- M.setup installs it first
  local saved_attach = jit.attach
  local calls, before_hl = {}, nil
  jit.attach = function(f, ev) calls[#calls + 1] = ev end
  package.loaded[NAME] = nil
  local J = require("jupynvim")
  local Render = require("jupynvim.notebook.render")
  local real_hl = Render.setup_highlights
  Render.setup_highlights = function(...)
    before_hl = before_hl or #calls
    return real_hl(...)
  end
  local ok, err = pcall(J.setup, { log_level = "warn" })
  Render.setup_highlights = real_hl
  local first = #calls
  pcall(J.setup, { log_level = "warn" })
  jit.attach = saved_attach
  chk("J1 M.setup runs", ok, err)
  chk("J1 M.setup installs the guard before anything else of its own runs", before_hl == 1 and calls[1] == "trace",
      ("attached before setup_highlights: %s"):format(tostring(before_hl)))
  chk("J1 a second M.setup attaches nothing again", #calls == first and first == 1, #calls)
  package.loaded[NAME] = nil
end

-- ── J2: K against what healthy processes do ──────────────
package.loaded[NAME] = nil
local okg2, G2 = pcall(require, NAME)
if not okg2 then
  chk("J2 the module loads", false, tostring(G2):match("^[^\n]*"))
  G2 = { MEASURED = {}, K = 0 }
end
do
  local longest = 0
  local ok_shape = true
  for ver, kinds in pairs(G2.MEASURED) do
    for kind, runs in pairs(kinds) do
      ok_shape = ok_shape and #runs == 10
      for _, n in ipairs(runs) do
        if n > longest then longest = n end
      end
      note("measured %s %s: longest run per process %s", ver, kind, table.concat(runs, " "))
    end
  end
  local n = 0
  for _ in pairs(G2.MEASURED) do n = n + 1 end
  chk("J2 the module records 10 healthy processes of each of 0.12.6 and 0.11.5, each for the probe and for cellops_spec",
      ok_shape and n == 2 and G2.MEASURED["0.12.6"] and G2.MEASURED["0.11.5"]
        and G2.MEASURED["0.12.6"].probe and G2.MEASURED["0.12.6"].cellops
        and G2.MEASURED["0.11.5"].probe and G2.MEASURED["0.11.5"].cellops)
  chk("J2 K is above the longest recorded run", G2.K > longest, ("K %d, longest %d"):format(G2.K, longest))
  chk("J2 K = max(32, 4 x longest)", G2.K == math.max(32, 4 * longest), ("K %d, longest %d"):format(G2.K, longest))
end

local function nvim_child(args, env, timeout)
  local cmd = { vim.v.progpath, "--headless", "-u", "NONE" }
  for _, a in ipairs(args) do cmd[#cmd + 1] = a end
  local res = vim.system(cmd, { cwd = REPO, text = true, env = env, timeout = timeout or 120000 }):wait()
  return res.code, (res.stdout or "") .. (res.stderr or ""), res
end

do -- healthy processes of this Neovim, now
  local healthy, tries, worst = 0, 0, 0
  while healthy < 3 and tries < 8 do
    tries = tries + 1
    local _, out = nvim_child({ "-c", "luafile tests/lib/jit/mcode_probe.lua", "-c", "qa!" })
    local stops, longest = out:match("(%d+) trace stops.-longest run (%d+)")
    stops, longest = tonumber(stops), tonumber(longest)
    if stops and stops >= 1000 then
      healthy = healthy + 1
      worst = math.max(worst, longest)
      note("probe %d: %d stops, longest run %d", tries, stops, longest)
    else
      -- the bug itself, in a process of its own: it is not a healthy one
      note("probe %d: not a healthy process (%s)", tries, tostring(out):gsub("\n", " "):sub(1, 120))
    end
  end
  chk("J2 three healthy processes of this Neovim were seen", healthy == 3, ("%d in %d tries"):format(healthy, tries))
  chk("J2 and their longest run is below K", worst < G2.K, ("longest %d, K %d"):format(worst, G2.K))
end
package.loaded[NAME] = nil

-- ── J3: a starved process, a storm, the guard ────────────
do
  -- its own log: the one of this process holds the lines J1 made
  local rc, out = nvim_child({ "-c", "luafile tests/lib/jit/storm_child.lua", "-c", "qa!" },
    { XDG_CACHE_HOME = vim.fn.tempname() })
  local json = out:match("JNV_J3 (%b{})")
  local ok, res = pcall(vim.json.decode, json or "null")
  if not (ok and type(res) == "table") then
    chk("J3 the child reported", false, ("rc %s: %s"):format(tostring(rc), out:sub(-400)))
  else
    chk("J3 the starvation took, or the LuaJIT cannot be starved and says why", res.mode == "starved" or res.mode == "immune",
        res.err)
    local g = res.guard
    if res.mode == "starved" then
      note("starved: %d mappings, %d aborts after them; storm %.0f ms", res.starve.fills, res.starve.aborts_after, res.storm_ms or -1)
      chk("J3 the storm happens (the precondition)", res.starve.aborts_after >= 1)
      chk("J3 the plugin's setup has installed a guard", g ~= nil and g.installed == true, vim.inspect(g))
      chk("J3 the guard tripped within K aborts of the storm",
          g ~= nil and g.tripped ~= nil and g.run == g.K and g.total == g.K, vim.inspect(g))
      chk("J3 jit.status() is off on the next tick", res.jit_on == false and res.status_ms ~= nil and res.status_ms < 100,
          ("jit on: %s, %s ms"):format(tostring(res.jit_on), tostring(res.status_ms)))
      chk("J3 the log holds the guard's line", res.log == true)
      note("loops after the trip %.1f ms, the same with jit.off() %.1f ms", res.probe_ms or -1, res.off_ms or -1)
      chk("J3 the probe loop runs within twice its jit.off() time",
          res.probe_ms ~= nil and res.off_ms ~= nil and res.probe_ms <= 2 * res.off_ms,
          ("%.1f ms against %.1f ms"):format(res.probe_ms or -1, res.off_ms or -1))
    elseif res.mode == "immune" then
      note("immune: %s", res.immune.message)
      chk("J3 the proof of immunity: traces compiled outside the filled range",
          res.immune.compiled > 0 and res.immune.far > 0, vim.inspect(res.immune))
      chk("J3 the plugin's setup has installed a guard", g ~= nil and g.installed == true, vim.inspect(g))
      chk("J3 the guard stays quiet: it never tripped, and the JIT is on",
          g ~= nil and g.tripped == nil and g.total < g.K and res.jit_on == true and res.log == false,
          vim.inspect({ g, res.jit_on, res.log }))
    end
  end
end

-- ── J4: the starved process runs cellops_spec ────────────
do
  local rc, out = nvim_child({ "-c", "luafile tests/lib/jit/starved_run.lua", "-c", "qa!" },
    { JNV_STARVE_SPEC = "tests/spec/cells/cellops_spec.lua" }, 900000)
  local mode, detail = out:match("JNV_J4 mode=(%a+) ([^\n]*)")
  note("cellops_spec in a %s process: %s", tostring(mode), tostring(detail))
  chk("J4 the starvation took, or the LuaJIT cannot be starved and says why", mode == "starved" or mode == "immune", detail)
  local bad = {}
  for line in out:gmatch("[^\n]+") do
    if line:find("^FAIL ") then bad[#bad + 1] = line end
  end
  chk("J4 every check and budget of cellops_spec holds",
      rc == 0 and out:find("ALL CELL-OPS CHECKS PASSED", 1, true) ~= nil and #bad == 0,
      ("rc %s; %s"):format(tostring(rc), table.concat(bad, " | "):sub(1, 400)))
end

-- ── J5: :checkhealth jupynvim ────────────────────────────
do
  local function health(case)
    local _, out = nvim_child({ "-c", "luafile tests/lib/jit/health_child.lua", "-c", "qa!" }, { JNV_HEALTH_CASE = case })
    local json = out:match("JNV_JIT_HEALTH (%b{})")
    local ok, res = pcall(vim.json.decode, json or "null")
    if not (ok and type(res) == "table") then return nil, out:sub(-300) end
    local line
    for _, l in ipairs(res.lines) do
      if l:find("LuaJIT machine code", 1, true) then line = l end
    end
    return line, res
  end
  -- a process of Neovim 0.11.5 that is the bug itself trips the guard of its own accord, and is
  -- not the one this case is about: it is counted and the case goes on to the next
  local line, res, natural, tries = nil, nil, 0, 0
  repeat
    tries = tries + 1
    line, res = health("ok")
    if line and line:find("could not be allocated", 1, true) then
      natural = natural + 1
      line = nil
    end
  until line or tries >= 6
  note("J5 ok: %d of %d processes tripped the guard of their own accord (the bug itself)", natural, tries)
  chk("J5 a watching guard: `LuaJIT machine code: ok`", line ~= nil and line:find("LuaJIT machine code: ok", 1, true) ~= nil,
      line or res)
  line, res = health("tripped")
  chk("J5 a tripped guard: could not be allocated, JIT off since the time",
      line ~= nil and line:find("LuaJIT machine code: could not be allocated, JIT off since %d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d") ~= nil
        and type(res) == "table" and res.status == false,
      line or res)
  line, res = health("unwatched")
  chk("J5 no setup: not watched", line ~= nil and line:find("LuaJIT machine code: not watched", 1, true) ~= nil, line or res)
end

if fails == 0 then
  io.write("\nALL JIT GUARD CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nJIT GUARD: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
