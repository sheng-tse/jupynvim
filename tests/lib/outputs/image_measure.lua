-- The Lua side of tests/spec/outputs/image_measure.sh (the image pipeline's measured budgets).
--
-- Two uses:
--   * run with IM_CASE=before_after (headless Neovim, IM_ROOT the tree under test): the numbers of the
--     tree before the pipeline moved into the library, from exact copies of its functions, and the
--     numbers of the tree under test (IP-01, IP-11);
--   * dofile'd by the init file of a screen case: M.hooks_* put the clocks into the editor that
--     the case's checks read back (the time a plugin takes on the UI thread for one output, the jobs'
--     times, a mark of arrival in the terminal's stream, the open time).
--
-- A timing is decided the way tests/lib/vkitty/perfclock.py decides: a try is nine samples; a sample is
-- clean when the time its thread did not run (wall time minus the thread's CPU time) is at most 5 % of
-- its wall time plus 0.2 ms; a try's value is the median of its clean samples (of all of them when fewer
-- than five are clean, and then the try is not clean). A limit passes on any try within it, fails when a
-- clean try is beyond it, and is UNDECIDED when the host left no clean try; an undecided limit is
-- measured again (three tries at most), never relaxed. The limits are the ones of the plan.

local uv = vim.uv
local M = {}
-- the editor's clock when this file was loaded: the init file of a case loads it first, so this is the start of the
-- session as far as the plugin is concerned (the open that is timed from here is a cold one)
local LOADED_NS = uv.hrtime()
local unpack = table.unpack or unpack
local function pack(...) return { n = select("#", ...), ... } end

-- ----------------------------------------------------------------------------------- the old code
-- Exact copies of the functions of the tree before the pipeline moved into the library (lua/jupynvim/notebook/
-- image.lua at v0.4.6: `tmux_wrap`, `enc_transmit`, and the Lua reader's concatenation in lua/jupynvim/rpc.lua).
-- Nothing here is edited; they are the "before" of the numbers and the reference of the byte-for-byte checks.
local KITTY_CHUNK = 4096

local function old_tmux_wrap(s)
  local doubled = s:gsub("\27", "\27\27")
  return "\27Ptmux;" .. doubled .. "\27\\"
end

local function old_enc_transmit(first_header, b64)
  local out, pos, total, first = {}, 1, #b64, true
  while pos <= total do
    local stop = math.min(pos + KITTY_CHUNK - 1, total)
    local chunk = b64:sub(pos, stop)
    local more = (stop < total) and 1 or 0
    if first then
      table.insert(out, string.format(first_header, more, chunk))
      first = false
    else
      table.insert(out, string.format("\x1b_Gm=%d,q=2;%s\x1b\\", more, chunk))
    end
    pos = stop + 1
  end
  return table.concat(out)
end

-- The reader's work for one message of `len` bytes that arrives in reads of `read` bytes: what
-- `stdout:read_start` did with each (`c.buf = c.buf .. chunk`, then `_drain`'s header test), and the two
-- copies it makes when the message is whole (`payload = buf:sub(...)`, `buf = buf:sub(...)`).
local function old_rpc_receive(len, read)
  local piece = string.rep("x", read)
  local frame = len + 4
  local buf, got = "", 0
  while got < frame do
    local chunk = piece
    if frame - got < read then chunk = piece:sub(1, frame - got) end
    buf = buf .. chunk
    got = got + #chunk
    if #buf >= 4 then
      local b1, b2, b3, b4 = string.byte(buf, 1, 4)
      local _ = b1 * 0x1000000 + b2 * 0x10000 + b3 * 0x100 + b4
    end
  end
  local payload = buf:sub(5, 4 + len)
  buf = buf:sub(5 + len)
  return #payload + #buf
end

M.old = { tmux_wrap = old_tmux_wrap, enc_transmit = old_enc_transmit, rpc_receive = old_rpc_receive }

-- --------------------------------------------------------------------------------------- the clock
local function cpu_ns()
  local r = uv.getrusage_thread()
  return (r.utime.sec + r.stime.sec) * 1e9 + (r.utime.usec + r.stime.usec) * 1e3
end
M.cpu_ns = cpu_ns

-- cpu_state(pid): where a process has run so far, from the system's counters (macOS only: proc_pid_rusage flavor 6,
-- rusage_info_v6, every thread of the process; the 64-bit words as tests/lib/vkitty/perfclock.py's _V6_FIELDS list
-- them: user 2, system 3, user on the performance cores 38, system on them 39, their cycles 41; times in mach ticks):
-- { cpu = ms on any core, ecore = ms on the efficiency cores (cpu minus the performance cores' time), ptime = ms on the
-- performance cores, pcyc = cycles of the performance cores }. nil on another system, without LuaJIT's FFI, for no pid
-- or when the call fails. The difference of two readings says how a window ran: its time on the efficiency cores and the
-- performance cores' clock (pcyc / ptime).
local CS = { pid = uv.os_getpid() }   -- (the FFI's state, read once: CS.ok, CS.C, CS.buf, CS.tick)
local function cpu_state(pid)
  if CS.ok == nil then
    CS.ok = false
    local okf, ffi = pcall(require, "ffi")
    if okf and jit and jit.os == "OSX" then
      for _, decl in ipairs({ "int proc_pid_rusage(int pid, int flavor, void *buffer);",
          "typedef struct { uint32_t numer; uint32_t denom; } jnv_im_timebase;",
          "int mach_timebase_info(jnv_im_timebase *);", "int getpid(void);" }) do
        pcall(ffi.cdef, decl)
      end
      CS.ok = pcall(function()
        local tb = ffi.new("jnv_im_timebase[1]")
        assert(ffi.C.mach_timebase_info(tb) == 0 and tb[0].denom ~= 0)
        CS.tick = tonumber(tb[0].numer) / tonumber(tb[0].denom) / 1e6
        CS.buf = ffi.new("uint64_t[64]")
        CS.C = ffi.C
        assert(CS.C.proc_pid_rusage(CS.pid, 6, CS.buf) == 0)
      end)
    end
  end
  if not CS.ok or type(pid) ~= "number" then return nil end
  local b = CS.buf
  if CS.C.proc_pid_rusage(pid, 6, b) ~= 0 then return nil end
  local cpu = tonumber(b[2] + b[3]) * CS.tick
  local p = tonumber(b[38] + b[39]) * CS.tick
  return { cpu = cpu, ecore = cpu - p, ptime = p, pcyc = tonumber(b[41]) }
end
M.cpu_state = cpu_state

-- state_now(): the counters of the editor (e) and of its backend (b, the plugin's client, when there is one)
local function state_now()
  local J = package.loaded["jupynvim"]
  local c = type(J) == "table" and J.client or nil
  return { e = cpu_state(CS.pid), b = type(c) == "table" and cpu_state(c.pid) or nil }
end
M.state_now = state_now

-- state_diff(a, b): the field-wise difference of two readings of one process (b minus a), nil when either is unknown
local function state_diff(a, b)
  if not a or not b then return nil end
  return { cpu = b.cpu - a.cpu, ecore = b.ecore - a.ecore, ptime = b.ptime - a.ptime, pcyc = b.pcyc - a.pcyc }
end
M.state_diff = state_diff

-- one sample of fn: wall ms and whether the host left the thread alone
local function sample(fn)
  local c0, t0 = cpu_ns(), uv.hrtime()
  fn()
  local t1, c1 = uv.hrtime(), cpu_ns()
  local wall, cpu = t1 - t0, c1 - c0
  return wall / 1e6, math.max(0, wall - cpu) <= 0.05 * wall + 200000
end
M.sample = sample

local function median(list)
  local c = vim.deepcopy(list)
  table.sort(c)
  return c[math.floor((#c + 1) / 2)]
end

-- one try: nine samples of fn; (value ms, clean)
local function try_of(fn, n)
  local all, clean = {}, {}
  for i = 1, n or 9 do
    local ms, ok = sample(fn)
    all[#all + 1] = ms
    if ok then clean[#clean + 1] = ms end
  end
  if #clean >= 5 then return median(clean), true, all end
  return median(all), false, all
end
M.try_of = try_of

-- decide(name, limit_ms, fn): "ok", "FAIL" or "UNDECIDED" (printed by the caller with its numbers)
local function decide(limit_ms, fn, samples, name)
  -- the limit is held at the machine factor; on a GitHub runner a clean miss within 3 times it is reported, not
  -- failed (tests/lib/suite/machine_factor.lua), when the caller names the check
  local repo = os.getenv("JNV_REPO") or (os.getenv("IM_ROOT") and os.getenv("IM_ROOT"):gsub("/core/?$", "")) or "."
  local okmf, MF = pcall(dofile, repo .. "/tests/lib/suite/machine_factor.lua")
  if okmf then limit_ms = MF.limit(limit_ms) end
  local tries = {}
  for k = 1, 3 do
    local v, clean = try_of(fn, samples)
    tries[#tries + 1] = { v, clean }
    if v <= limit_ms or clean then break end
  end
  local best, best_clean = math.huge, false
  for _, t in ipairs(tries) do
    if t[1] < best then best, best_clean = t[1], t[2] end
  end
  local state
  if best <= limit_ms then state = "ok" elseif best_clean then state = "FAIL" else state = "UNDECIDED" end
  if state == "FAIL" and name and okmf and MF.report(name, best, limit_ms, { unit = " ms" }) then state = "ok" end
  return state, best, #tries, best_clean
end
M.decide = decide

-- ------------------------------------------------------------------------------------ before_after
local fails = 0
local function say(...) io.write(string.format(...), "\n") end
local function report(state, what, detail)
  if state == "ok" then
    say("ok before_after: %s%s", what, detail ~= "" and (" (" .. detail .. ")") or "")
  else
    fails = fails + 1
    say("FAIL before_after: %s%s%s", what, detail ~= "" and (" (" .. detail .. ")") or "",
      state == "UNDECIDED" and "  [UNDECIDED: the host never left the thread alone in three tries]" or "")
  end
end

local function payload(mb)
  -- base64 text of random bytes, `mb` MiB of text, the weight of a PNG output as the model keeps it
  math.randomseed(1000 + math.floor(mb * 10))
  local parts, want = {}, math.floor(mb * 1024 * 1024)
  local raw = {}
  for i = 1, 3 * 4096 do raw[i] = string.char(math.random(0, 255)) end
  local block = vim.base64.encode(table.concat(raw))
  local n = math.ceil(want / #block)
  for i = 1, n do parts[i] = block end
  return table.concat(parts):sub(1, want)
end

-- ImageMagick and chafa, per call, with the commands of the tree before (frame count, delays, `-coalesce`
-- of a GIF; the first frame of a JPEG or an SVG as a PNG; chafa's block characters), on this repository's
-- fixtures, when the programs are installed. Printed, not asserted: they are the "before" of IP-01.
local function old_tools(fix)
  local tmp = vim.fn.tempname()
  vim.fn.mkdir(tmp, "p")
  local calls = {
    { "magick", "identify -format '%n ' {gif}", "GIF frame count" },
    { "magick", "identify -format '%T\\n' {gif}", "GIF delays" },
    { "magick", "{gif} -coalesce " .. tmp .. "/f_%04d.png", "GIF frames (-coalesce)" },
    { "magick", "{jpg}[0] " .. tmp .. "/j.png", "JPEG as PNG" },
    { "magick", "{svg}[0] " .. tmp .. "/s.png", "SVG as PNG" },
    { "chafa", "--format symbols --symbols block --animate=off --size 48x16 --colors=16 {png}", "chafa plot" },
    { "chafa", "--format symbols --symbols block --animate=off --size 48x16 --colors=16 {jpg}", "chafa photo" },
  }
  local files = {
    gif = fix .. "/demo.gif", jpg = fix .. "/photo.jpg", svg = fix .. "/shapes.svg", png = fix .. "/plot.png",
  }
  local total_ms, n, shown = 0, 0, false
  for _, c in ipairs(calls) do
    if vim.fn.executable(c[1]) == 1 then
      if not shown then say("  per call, with the programs installed here:"); shown = true end
      local args = c[2]:gsub("{(%w+)}", function(k) return vim.fn.shellescape(files[k]) end)
      local ms = try_of(function() vim.fn.system(c[1] .. " " .. args .. " 2>/dev/null") end, 3)
      say("    %-24s %7.1f ms", c[3], ms)
      total_ms, n = total_ms + ms, n + 1
    end
  end
  if shown then say("    %d calls, %.0f ms in all", n, total_ms) else say("  ImageMagick and chafa are not installed here") end
  vim.fn.delete(tmp, "rf")
end

local function run_before_after()
  local root = assert(os.getenv("IM_ROOT"), "IM_ROOT")
  vim.opt.runtimepath:prepend(root)
  package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
  local Image = require("jupynvim.notebook.image")
  local Native = require("jupynvim.native")
  pcall(function() Native.load() end)

  -- the "before": what the tree before the pipeline did with one output of this weight, per image
  say("before (the functions of the tree before the pipeline, exact copies; this machine):")
  say("  %-8s %-18s %-18s %-24s", "size", "escape chunking", "tmux wrapping", "RPC receive (concat)")
  local first_header = "\x1b_Ga=t,f=100,i=1,q=2,m=%d;%s\x1b\\"
  local before = {}
  for _, mb in ipairs({ 0.5, 2, 5 }) do
    local b64 = payload(mb)
    local transmit = old_enc_transmit(first_header, b64)
    local c = try_of(function() old_enc_transmit(first_header, b64) end, 7)
    local w = try_of(function() old_tmux_wrap(transmit) end, 7)
    local r = try_of(function() old_rpc_receive(#b64, 32768) end, 7)
    before[mb] = { chunk = c, wrap = w, rpc = r }
    say("  %-8s %-18s %-18s %-24s", mb .. " MB", string.format("%.2f ms", c), string.format("%.1f ms", w),
      string.format("%.1f ms", r))
  end
  old_tools(os.getenv("IM_FIX") or (root .. "/tests/fixtures/images"))
  -- the before is what the budgets are measured against: it must be beyond them, or there is nothing
  -- that moved
  if before[5].wrap > 1.0 then
    report("ok", "the old wrapping of 5 MB reproduces beyond the budget", string.format("%.1f ms against 1 ms", before[5].wrap))
  else
    report("FAIL", "the old wrapping of 5 MB reproduces beyond the budget", string.format("%.2f ms: nothing to improve on", before[5].wrap))
  end

  -- the "after": the tree under test
  say("after (the tree under test, %s):", root)
  local mode = type(Image._lib_mode) == "function" and Image._lib_mode() or "none"
  if mode == "lib" then
    report("ok", "the tree wraps and chunks in libjupynvim", "mode lib")
  else
    report("FAIL", "the tree wraps and chunks in libjupynvim",
      string.format("image._lib_mode() is %s: the wrapping and chunking of a transmit are Lua (the numbers above are what it does)", tostring(mode)))
  end
  -- what the tree does for a 5 MB transmit: its own wrapping when it exports one (the library's), else the
  -- tree before, whose wrapping is the function copied above
  local wrap = Image._tmux_wrap or old_tmux_wrap
  local b5 = payload(5)
  local t5 = old_enc_transmit(first_header, b5)
  wrap(t5) -- warm: the first call loads and maps
  local state, best, tries, clean = decide(1.0, function() wrap(t5) end, 9, "tmux wrapping of a 5 MB transmit")
  report(state, "tmux wrapping of a 5 MB transmit under 1 ms",
    string.format("%.3f ms, %d tr%s, %s", best, tries, tries == 1 and "y" or "ies", clean and "clean" or "host busy"))

  -- byte for byte against the old wrapping, on the transmit and on text with ESC at its edges
  local vectors = {
    t5, "", "\27", "\27\27\27", "a\27", "\27a", old_enc_transmit(first_header, payload(0.5)),
    string.rep("\27_Gm=1,q=2;AAAA\27\\", 500), "no escape at all",
  }
  local same, bad = 0, nil
  for i, v in ipairs(vectors) do
    local got = wrap(v)
    if got == old_tmux_wrap(v) then same = same + 1 elseif not bad then bad = i end
  end
  if same == #vectors then
    report("ok", "the wrapping is byte for byte the old wrapping", same .. " inputs, the 5 MB transmit among them")
  else
    report("FAIL", "the wrapping is byte for byte the old wrapping",
      string.format("%d of %d inputs equal, input %d differs", same, #vectors, bad))
  end
  return fails
end

-- ----------------------------------------------------------------------------- hooks for the screens
-- M.hooks{ out = DIR }: installed by the init file of a screen case, before the plugin's setup. What it puts
-- into the editor:
--   __sync(n), __state(name)    the barrier of screen_lib.sh and the library's state (as image_screen.sh's)
--   the prepare log             OUT/prepare.jsonl: one line for each PREPARE the pipeline submits, with the
--                               ms from the submit to the answer on the loop, the kind of the answer, the
--                               number of its frames and whether it is text
--   __align(i)                  a mark in the relay's recording (o.ctl names its control file) and the editor's clock
--                               at that moment (OUT/align.json): the two clocks are then read against each other
--   __arm(n, settled)           the next image/png display_data to arrive in the editor is run n of big_png (settled: the
--                               garbage of the reader's concatenation is collected before the clock starts):
--                               at its arrival (the entry of the handler of the cell event) the editor notes its clock
--                               (hrtime, the same clock as the harness's time.monotonic) and the thread's CPU time, and
--                               counts the time of the Lua calls that follow in OUT/big_<n>.json 400 ms later:
--                               lua_ms (the calls of the pipeline: the handler, the render, the image request,
--                               the sync, the answers of the library, outermost call only) and window_cpu_ms
--                               (all of the thread's CPU in those 400 ms), rpc_ms (the reads of the backend's
--                               pipe since __arm: the Lua reader's concatenation and decoding of the frame)
--   o.open                      OUT/open.json for the open of the notebook given on the command line: the editor's time
--                               from the start of the session and from the read of the file to the first render and to
--                               the last one of the first second, and what the backend's pipe cost until the first
--   o.edit                      with o.open, a second notebook the running editor opens with :edit once the first has
--                               settled: OUT/edit.json, the same clock from its read
--   o.late_redraw_ms            with o.open, the loop held that long right after the redraw that draws the first
--                               render of each open (the clock's own check)
--   o.keys                      __keys(on): the editor's clock for each key it takes (OUT/keys.json when switched off),
--                               and OUT/status.json every 300 ms (the images the library holds, written by the
--                               editor's own timer, which a slow link in front of the TUI does not hold up)
--   __redraws(on)               OUT/redraws.json: how many redraws the editor started and the longest pause between two
--   IM_DIAG=1 in the environment adds where the calls of the pipeline spend their time (the nested calls of Neovim's
--   API they make: OUT/big_<n>.json "by", OUT/open_by.json); IM_PROFILE=1 samples the open with LuaJIT's profiler.
function M.hooks(o)
  local out = assert(o.out)
  cpu_state(CS.pid)   -- (the counters' FFI state is made here, before any clock runs)
  local function write_file(name, text, append)
    local f = assert(io.open(out .. "/" .. name .. (append and "" or ".tmp"), append and "a" or "w"))
    f:write(text)
    f:close()
    if not append then os.rename(out .. "/" .. name .. ".tmp", out .. "/" .. name) end
  end
  _G.__sync = function(n) write_file("sync", tostring(n)) end

  local function try(f, ...)
    local ok, v = pcall(f, ...)
    if ok then return v end
  end
  _G.__state = function(name)
    local I = require("jupynvim.notebook.image")
    local st = { stats = try(I.stats) or vim.empty_dict(), anims = {}, swap_ticks = I._swap_ticks,
                 modified = vim.bo.modified, lines = vim.api.nvim_buf_line_count(0),
                 swaps_offscreen = I._swaps_offscreen, medium = try(I.medium), renderer = try(I.renderer),
                 magick = vim.fn.exepath("magick"), convert = vim.fn.exepath("convert"), chafa = vim.fn.exepath("chafa") }
    local R = I._registry or { entries = {}, imgs = {} }
    for _, img in pairs(R.imgs) do
      local a = img.anim
      if a then st.anims[#st.anims + 1] = { ids = a.ids, shown = a.shown, n = a.n } end
    end
    write_file("state_" .. name .. ".tmp2", vim.json.encode(st))
    os.rename(out .. "/state_" .. name .. ".tmp2", out .. "/state_" .. name .. ".json")
  end

  -- the prepare log
  local okj, Job = pcall(require, "jupynvim.notebook.image_job")
  if okj and type(Job) == "table" and Job.prepare then
    local orig = Job.prepare
    Job.prepare = function(src, r, cb, opts)
      local t0 = uv.hrtime()
      return orig(src, r, function(res, err)
        local ms = (uv.hrtime() - t0) / 1e6
        local line = vim.json.encode({ ms = ms, kind = res and res.kind or nil, frames = res and res.frames and #res.frames or 0,
                                       text = res and res.text or false, err = err, mime = r.mime, bytes = #src })
        write_file("prepare.jsonl", line .. "\n", true)
        return cb(res, err)
      end, opts)
    end
  end

  -- The backend's pipe as the editor reads it, timed: rd.ms is the time inside the reads (the reader's copies, the
  -- decoding of each whole message and its dispatch), rd.reads and rd.bytes what came. What is timed is the editor's
  -- own reader: a client whose class reads through a method (Client:_on_bytes) has that method wrapped on the
  -- instance; a client that reads in the closure it gave read_start (c.buf = c.buf .. chunk, then c:_drain(), as
  -- lua/jupynvim/rpc.lua of this tree does) gets that closure's body back, timed. Every client is timed from its first
  -- read (rpc.spawn is wrapped before setup() runs). With o.reader "linear" a client of the second kind reads with a
  -- linear copy of that body instead (below): the figure the open is judged by once the reader is linear, the as-is one
  -- printed beside it (rd.linear says which ran).
  -- rd.open_ms is the time of the editor's waits for the backend's answer to "open" (its read of the file, the
  -- message on the pipe and the reads above), a figure the open's report prints beside the pipe's.
  -- rd.count_ms and rd.render_ms (the open's clock only) are the time of the read's line count (BufReadCmd's
  -- linecount.count) and of the synchronous renders (render.refresh_sync), the stages the open's report prints.
  local rd = { ms = 0, reads = 0, bytes = 0, open_ms = 0, count_ms = 0, render_ms = 0 }
  M.reader = rd
  local function time_reader(c)
    if type(c) ~= "table" or c._im_timed or not c.stdout then return end
    c._im_timed = true
    local mt = getmetatable(c)
    local cls = mt and mt.__index
    if type(cls) == "table" and type(rawget(cls, "call_sync")) == "function" and not rawget(cls, "_im_call_sync") then
      local call_sync = rawget(cls, "call_sync")
      cls._im_call_sync = call_sync
      cls.call_sync = function(self, method, ...)
        if method ~= "open" then return call_sync(self, method, ...) end
        local t0 = uv.hrtime()
        local r = pack(pcall(call_sync, self, method, ...))
        rd.open_ms = rd.open_ms + (uv.hrtime() - t0) / 1e6
        if not r[1] then error(r[2], 0) end
        return unpack(r, 2, r.n)
      end
    end
    local own = type(cls) == "table" and rawget(cls, "_on_bytes")
    if type(own) == "function" then
      c._on_bytes = function(self, chunk)
        local t0 = uv.hrtime()
        local r = pack(pcall(own, self, chunk))
        rd.ms = rd.ms + (uv.hrtime() - t0) / 1e6
        rd.reads, rd.bytes = rd.reads + 1, rd.bytes + #chunk
        if not r[1] then error(r[2], 0) end
        return unpack(r, 2, r.n)
      end
      return
    end
    rd.linear = o.reader == "linear"
    c.stdout:read_stop()
    if not rd.linear then
      c.stdout:read_start(function(err, chunk)
        if err or not chunk then return end
        local t0 = uv.hrtime()
        c.buf = c.buf .. chunk
        c:_drain()
        rd.ms = rd.ms + (uv.hrtime() - t0) / 1e6
        rd.reads, rd.bytes = rd.reads + 1, rd.bytes + #chunk
      end)
      return
    end
    -- o.reader "linear": the reader as it reads once its concatenation is linear (a separate change to
    -- lua/jupynvim/rpc.lua): the reads of a message wait in a list and are joined once, when the message is whole,
    -- then _drain takes it as the editor does. c.buf holds what _drain left (less than a message).
    local parts, have, need = {}, 0, nil
    local function need_of(s) local b1, b2, b3, b4 = s:byte(1, 4); return 4 + ((b1 * 256 + b2) * 256 + b3) * 256 + b4 end
    c.stdout:read_start(function(err, chunk)
      if err or not chunk then return end
      local t0 = uv.hrtime()
      if need == nil then
        c.buf = c.buf .. chunk
        if #c.buf >= 4 then need = need_of(c.buf) end
      else
        parts[#parts + 1] = chunk
        have = have + #chunk
      end
      if need and #c.buf + have >= need then
        if #parts > 0 then
          c.buf = c.buf .. table.concat(parts)
          parts, have = {}, 0
        end
        c:_drain()
        need = #c.buf >= 4 and need_of(c.buf) or nil
      end
      rd.ms = rd.ms + (uv.hrtime() - t0) / 1e6
      rd.reads, rd.bytes = rd.reads + 1, rd.bytes + #chunk
    end)
  end
  do
    local okr, RPC = pcall(require, "jupynvim.rpc")
    if okr and type(RPC) == "table" and type(RPC.spawn) == "function" and not RPC._im_spawn then
      local spawn = RPC.spawn
      RPC._im_spawn = true
      RPC.spawn = function(...)
        local c = spawn(...)
        pcall(time_reader, c)
        return c
      end
    end
  end

  -- the arrival of a 5 MB output
  local J = require("jupynvim")
  local armed, run, acc, depth, rpc0, settle = false, 0, nil, 0, 0, false
  -- big_png's state of the UI thread (acc.st, the fields of cpu_state): the editor's counters read around each outermost
  -- counted call (outside its timed part) and their differences summed, so that each run says whether its Lua time ran
  -- on the efficiency cores or at a lowered clock (printed by image_measure.py big-report; the open's IM_DIAG clock has
  -- no acc.st and reads nothing)
  local function st_add(a, s0)
    local s1 = s0 and cpu_state(CS.pid)
    local d = state_diff(s0, s1)
    if not d or not a.st then return end
    for k, v in pairs(d) do a.st[k] = a.st[k] + v end
  end
  -- counted(mod, name, diag): a call of mod[name] while the clock runs; with diag the time goes to `by` only (a
  -- nested call that says where a call of the pipeline spends its time), and never to the sum
  local function counted(mod, name, diag)
    local orig = mod[name]
    if type(orig) ~= "function" then return end
    mod[name] = function(...)
      if not acc then return orig(...) end
      if diag then
        -- (the clock this call started under: a call may outlast it, the open of a notebook its first render)
        local a = acc
        local t0 = uv.hrtime()
        local r = pack(pcall(orig, ...))
        a.by["~" .. name] = (a.by["~" .. name] or 0) + (uv.hrtime() - t0) / 1e6
        if name == "nvim_buf_get_extmarks" and r[1] and type(r[2]) == "table" then
          local rows, chunks, bytes = 0, 0, 0
          for _, m in ipairs(r[2]) do
            local det = m[4]
            if type(det) == "table" and type(det.virt_lines) == "table" then
              rows = rows + #det.virt_lines
              for _, row in ipairs(det.virt_lines) do
                chunks = chunks + #row
                for _, ch in ipairs(row) do bytes = bytes + #ch[1] end
              end
            end
          end
          a.by["#marks"] = math.max(a.by["#marks"] or 0, #r[2])
          a.by["#vrows"] = math.max(a.by["#vrows"] or 0, rows)
          a.by["#chunks"] = math.max(a.by["#chunks"] or 0, chunks)
          a.by["#bytes"] = math.max(a.by["#bytes"] or 0, bytes)
        end
        if not r[1] then error(r[2], 0) end
        return unpack(r, 2, r.n)
      end
      acc.calls[name] = (acc.calls[name] or 0) + 1
      local s0 = depth == 0 and acc.st and cpu_state(CS.pid) or nil
      depth = depth + 1
      local t0 = uv.hrtime()
      local r = pack(pcall(orig, ...))
      depth = depth - 1
      if acc then
        local dt = (uv.hrtime() - t0) / 1e6
        acc.by[name] = (acc.by[name] or 0) + dt
        if depth == 0 then acc.lua = acc.lua + dt; st_add(acc, s0) end
      end
      if not r[1] then error(r[2], 0) end
      return unpack(r, 2, r.n)
    end
  end
  -- the arrival: the entry of the handler of a cell event that carries a PNG
  local orig_handle = J._handle_cell_event
  J._handle_cell_event = function(p, from)
    local ev = type(p) == "table" and p.event
    if armed and ev and ev.kind == "display_data" and type(ev.data) == "table" and ev.data["image/png"] then
      armed = false
      local n = run
      -- a settled run pays the collection the Lua reader's concatenation owes (it allocates a copy of the growing
      -- frame at every read: hundreds of MB of garbage for a 5 MB output, which the allocations that follow pay
      -- for in steps) before the clock starts, so that the clock reads what the pipeline itself costs
      if settle then collectgarbage("collect") end
      acc = { lua = 0, cpu0 = cpu_ns(), n = n, calls = {}, by = {}, arrive_ns = uv.hrtime(), kb0 = collectgarbage("count"),
              settled = settle, st = cpu_state(CS.pid) and { cpu = 0, ecore = 0, ptime = 0, pcyc = 0 } or nil }
      local timer = uv.new_timer()
      timer:start(400, 0, function()
        local cpu = (cpu_ns() - acc.cpu0) / 1e6
        local a = acc
        acc = nil
        a.by["#heap_kb"] = a.kb0
        write_file("big_" .. n .. ".json", vim.json.encode({ n = n, lua_ms = a.lua, window_cpu_ms = cpu, rpc_ms = rd.ms - rpc0, calls = a.calls, by = a.by, arrive_ns = a.arrive_ns, settled = a.settled, state = a.st }))
        timer:close()
      end)
    end
    if not acc then return orig_handle(p, from) end
    local s0 = depth == 0 and acc.st and cpu_state(CS.pid) or nil
    depth = depth + 1
    local t0 = uv.hrtime()
    local r = pack(pcall(orig_handle, p, from))
    depth = depth - 1
    if acc then
      local dt = (uv.hrtime() - t0) / 1e6
      acc.by._handle_cell_event = (acc.by._handle_cell_event or 0) + dt
      if depth == 0 then acc.lua = acc.lua + dt; st_add(acc, s0) end
    end
    if not r[1] then error(r[2], 0) end
    return unpack(r, 2, r.n)
  end
  -- __align(i): the clock of this editor (hrtime, the loop's monotonic clock) against the relay's recording: the
  -- editor notes its time and asks the relay for the mark align<i> in the same call; the harness reads the
  -- offset of the two clocks from the first marks (the least delay between the two is the offset)
  local aligns = {}
  _G.__align = function(i)
    aligns[#aligns + 1] = { i = i, ns = uv.hrtime() }
    local f = io.open(o.ctl, "w")
    f:write("mark align" .. i .. "\n")
    f:close()
    write_file("align.json", vim.json.encode(aligns))
  end
  _G.__arm = function(n, settled)
    armed, run, rpc0, settle = true, n, rd.ms, settled and true or false
    -- (a client made before the hooks, if any, is timed from here)
    pcall(time_reader, require("jupynvim").client)
  end
  -- The open time: from the read of the notebook (BufReadCmd, before the plugin's own handler runs) and, for the first
  -- notebook of the session, from the start of the session (a cold open, `nvim notebook.ipynb`), to the first render
  -- that is drawn and to the last one of the first second after it: OUT/open.json {first_ms, last_ms, renders,
  -- cpu_ms, cold_first_ms, cold_last_ms, reader_ms, reader_reads, reader_bytes, open_rpc_ms, reader_linear, clock}.
  -- The first render is drawn at the end of Neovim's redraw that follows it (a decoration provider's on_end: clock
  -- "redraw"). The loop's timer is no clock for it: it runs after that redraw and after whatever else the loop takes
  -- first (the follow-up renders and their redraws, the UI's flush), 4 to 12 ms in steps of about 4 on Linux, which
  -- split a GitHub runner's sessions into two groups about 14 ms apart and moved the medians of a first render of
  -- about 40 ms across its limit. The last render is the timer's (it sees a render when the one that ran has
  -- returned): it is often one that draws nothing of Neovim's grid (the images' rows and transmissions go to the
  -- terminal outside the redraw), and those few ms are small against its few hundred. With no UI attached, where
  -- Neovim does not redraw, or a UI that drew no render, the first render is the timer's too (clock "loop").
  -- loop_first_ms is when the timer first saw a render, for the clock's own check.
  -- With o.edit (a path), once that open has settled the running editor opens o.edit with :edit in the same window
  -- (the first notebook stays, hidden) and the same clock times it into OUT/edit.json. reader_* is what the backend's pipe cost the UI thread from the read to the first render, and
  -- open_rpc_ms the wait for the answer to "open" in that time (M.reader). The stages of that window, beside them:
  -- count_ms (the read's line count), render_ms (the synchronous renders up to the first, the open's early render),
  -- image_ms (with IM_DIAG: the pipeline's calls the accounting counts, its `lua` total), and from the backend's own
  -- log (core.log in JUPYNVIM_LOG_DIR, the lines written after the read) core_open_ms (its open: the read of the file,
  -- the parse and the answer), core_fill_ms (its fill of the model after the answer, D34) and core_stand_ins.
  if o.open then
    local pending = "open"   -- the clock the next read of a notebook starts
    -- the backend's log: its size at the read, then the lines of this notebook's open and fill after it
    local log_dir = os.getenv("JUPYNVIM_LOG_DIR")
    local log_path = log_dir and log_dir ~= "" and (log_dir .. "/core.log") or nil
    local function log_size()
      local st = log_path and uv.fs_stat(log_path)
      return st and st.size or nil
    end
    local function core_lines(from, file)
      if not from or not file then return {} end
      local f = io.open(log_path, "rb")
      if not f then return {} end
      f:seek("set", from)
      local text = f:read("*a") or ""
      f:close()
      local base = vim.fs.basename(file)
      local got = {}
      for line in text:gmatch("[^\n]+") do
        local p, cells, n, ms = line:match(" open (.-): (%d+) cells, (%d+) stand%-ins in ([%d%.]+) ms")
        if p and vim.fs.basename(p) == base and not got.open_ms then
          got.open_ms, got.cells, got.stand_ins = tonumber(ms), tonumber(cells), tonumber(n)
        end
        local q, k, fms = line:match(" fill (.-): (%d+) strings in ([%d%.]+) ms")
        if q and vim.fs.basename(q) == base and not got.fill_ms then got.fill_ms, got.filled = tonumber(fms), tonumber(k) end
      end
      return got
    end
    -- the clock of the first render: the end of the first redraw of Neovim after a render of this open (the counters of
    -- the window are read at it)
    local drawn = nil
    local Rdraw = require("jupynvim.notebook.render")
    vim.api.nvim_set_decoration_provider(vim.api.nvim_create_namespace("jnv_im_drawn"), { on_end = function()
      local w = drawn
      local n = w and (Rdraw._render_n or 0) or 0
      if w and not w.first and n > w.seen then
        w.first = uv.hrtime()
        w.at_first()
      end
    end })
    -- o.late_redraw_ms (the clock's own check, image_measure.sh case 5): the loop is held that long right after the
    -- first redraw that draws a render of each open, behind the clock's provider (made after it, so called after it),
    -- as the work the loop can take after a redraw and before its timer. The first render must be timed before it.
    local late_base = nil
    if o.late_redraw_ms then
      vim.api.nvim_set_decoration_provider(vim.api.nvim_create_namespace("jnv_im_late"), { on_end = function()
        if late_base and (Rdraw._render_n or 0) > late_base then
          late_base = nil
          local th = uv.hrtime()
          while uv.hrtime() - th < o.late_redraw_ms * 1e6 do end
        end
      end })
    end
    local function start_clock(tag, file)
      local t0 = uv.hrtime()
      -- (a log the backend has not made yet at the read holds only lines written after it)
      local log0 = log_path and (log_size() or 0) or nil
      -- the counters of the editor and the backend over the window from here to the first render (D36's state of the
      -- session: the time on the efficiency cores and the performance cores' clock, judged by image_measure.py)
      local s0, s1 = state_now(), nil
      local cpu0 = cpu_ns()
      local rd0, reads0, bytes0, open0 = rd.ms, rd.reads, rd.bytes, rd.open_ms
      local count0, render0 = rd.count_ms, rd.render_ms
      if os.getenv("IM_DIAG") then
        acc = { lua = 0, cpu0 = cpu0, calls = {}, by = {}, arrive_ns = t0 }
        rd.trace = {}   -- (and who asks for the renders before the first: OUT/<tag>_by.json "trace")
      end
      local R = require("jupynvim.notebook.render")
      local base = R._render_n or 0
      local seen, first, last, at_first, stuck_at = base, nil, nil, nil, nil
      local by_first = nil
      -- (the counters of the window at the first render: read when it is drawn, or with no UI when the timer sees it)
      local function take_first()
        s1 = state_now()
        at_first = { ms = rd.ms - rd0, reads = rd.reads - reads0, bytes = rd.bytes - bytes0, open = rd.open_ms - open0,
                     count = rd.counted and rd.count_ms - count0 or nil, render = rd.render_ms - render0,
                     image = acc and acc.lua or nil }
        -- (IM_DIAG: the calls up to this moment, written once the timer runs)
        if acc then by_first = { by = vim.deepcopy(acc.by), calls = vim.deepcopy(acc.calls), lua = acc.lua, trace = rd.trace } end
      end
      local w = #vim.api.nvim_list_uis() > 0 and { seen = base, at_first = take_first } or nil
      late_base = o.late_redraw_ms and base or nil
      drawn = w
      local handled = false   -- the first render's diagnostics written
      local tfirst = nil      -- when the timer first saw a render
      -- (IM_PROFILE: where the time of the first open of the session goes, LuaJIT's sampler at 1 ms from the read to
      -- the first render, the top frames of the stacks with their counts, into OUT/open_profile.txt; LuaJIT's
      -- profiler is not started twice in one editor here)
      local prof, counts
      if os.getenv("IM_PROFILE") and tag == "open" then
        prof, counts = require("jit.profile"), {}
        prof.start("i1", function(th, samples)
          local st = prof.dumpstack(th, "l@F;", 4)
          counts[st] = (counts[st] or 0) + samples
        end)
      end
      local timer = uv.new_timer()
      timer:start(1, 1, function()
        local now = uv.hrtime()
        local n = R._render_n or 0
        if n > seen then
          seen, last = n, now
          if not tfirst then
            tfirst = now
            if not w then take_first() end
          end
        end
        first = (w and w.first) or (not w and tfirst) or nil
        if first and not handled then
          handled = true
          if by_first then
            write_file(tag .. "_by.json", vim.json.encode(by_first))
            acc, rd.trace = nil, nil
          end
          if prof then
            prof.stop()
            local rows = {}
            for k, v in pairs(counts) do rows[#rows + 1] = { v, k } end
            table.sort(rows, function(a, b) return a[1] > b[1] end)
            local f = io.open(out .. "/" .. tag .. "_profile.txt", "a")
            for i = 1, math.min(#rows, 30) do f:write(rows[i][1], " ", rows[i][2]:gsub("\n", " < "), "\n") end
            f:write("--\n")
            f:close()
            prof = nil
          end
        end
        -- (an open that has not settled in 20 s says what keeps drawing it: the last refreshes asked, with their
        -- callers, into OUT/<tag>_stuck.json, which the case prints)
        if not stuck_at and now - t0 > 20e9 then
          stuck_at = now
          rd.trace = {}
        elseif stuck_at and now - stuck_at > 3e9 and rd.trace then
          write_file(tag .. "_stuck.json", vim.json.encode({ renders = seen - base, first = first ~= nil,
            trace = rd.trace }))
          rd.trace = nil
        end
        if last and now - last > 1.0e9 then
          timer:stop()
          timer:close()
          drawn = nil
          -- (a UI that drew no render in all that time: the timer's moments, as with no UI)
          local clock = "redraw"
          if not (w and w.first) then
            clock = "loop"
            if not first then
              first = tfirst
              take_first()
            end
          end
          local row = { first_ms = (first - t0) / 1e6, last_ms = (last - t0) / 1e6, renders = seen - base, clock = clock,
                        loop_first_ms = (tfirst - t0) / 1e6,
                        cpu_ms = (cpu_ns() - cpu0) / 1e6, reader_ms = at_first.ms, reader_reads = at_first.reads,
                        reader_bytes = at_first.bytes, open_rpc_ms = at_first.open, reader_linear = rd.linear == true,
                        count_ms = at_first.count, render_ms = at_first.render, image_ms = at_first.image }
          local core = core_lines(log0, file)
          row.core_open_ms, row.core_fill_ms, row.core_stand_ins = core.open_ms, core.fill_ms, core.stand_ins
          row.state = { e = state_diff(s0.e, s1.e), b = state_diff(s0.b, s1.b) }
          if tag == "open" then
            row.cold_first_ms, row.cold_last_ms = (first - LOADED_NS) / 1e6, (last - LOADED_NS) / 1e6
          end
          write_file(tag .. ".json", vim.json.encode(row))
          if tag == "open" and o.edit then
            -- typed, as a user types it: the keys are read in Normal mode, never inside a wait of the plugin (a
            -- command run from a timer can land inside the vim.wait of a request still in flight)
            vim.schedule(function()
              vim.defer_fn(function()
                pending = "edit"
                -- The warm-up (D36): the editor has idled for a second (the settle above), and a thread woken from
                -- idle runs on the efficiency cores, or on a performance core at about half its clock, for tens of ms:
                -- the whole window of the :edit's first render. So the editor works for IM_EDIT_WARM_MS (300) first,
                -- and the backend's thread follows it onto the warmed cores; the cold open never idles. IM_DIAG runs
                -- keep it off (0), so that the first render's image calls stay measured as plan section 2 set them.
                local w = tonumber(os.getenv("IM_EDIT_WARM_MS") or "") or (os.getenv("IM_DIAG") and 0 or 300)
                if w > 0 then
                  local tw = uv.hrtime()
                  while uv.hrtime() - tw < w * 1e6 do end
                end
                vim.api.nvim_input(":edit " .. vim.fn.fnameescape(o.edit) .. "<CR>")
              end, 100)
            end)
          end
        end
      end)
    end
    do
      local Rn = require("jupynvim.notebook.render")
      local Im = require("jupynvim.notebook.image")
      for _, spec in ipairs({ { Rn, "refresh" }, { Rn, "refresh_sync" }, { Im, "_refresh_all" }, { Im, "_wake_waiting" } }) do
        local mod, name = spec[1], spec[2]
        local orig = mod[name]
        local timed = name == "refresh_sync"
        mod[name] = function(nb, ...)
          local tr = rd.trace
          if tr and #tr < 40 then
            tr[#tr + 1] = { name = name, buf = type(nb) == "table" and nb.buf or -1, ms = uv.hrtime() / 1e6,
                            tb = debug.traceback("", 2):sub(1, 900) }
          end
          if not timed then return orig(nb, ...) end
          local t0 = uv.hrtime()
          local r = pack(pcall(orig, nb, ...))
          rd.render_ms = rd.render_ms + (uv.hrtime() - t0) / 1e6
          if not r[1] then error(r[2], 0) end
          return unpack(r, 2, r.n)
        end
      end
      -- the read's line count (BufReadCmd, notebook/linecount.lua), one call a read (rd.counted: a tree without that
      -- module counts its lines another way, which this clock does not see, so its count_ms is unknown, never 0)
      local okc, LC = pcall(require, "jupynvim.notebook.linecount")
      if okc and type(LC) == "table" and type(LC.count) == "function" then
        rd.counted = true
        local count = LC.count
        LC.count = function(...)
          local t0 = uv.hrtime()
          local r = pack(pcall(count, ...))
          rd.count_ms = rd.count_ms + (uv.hrtime() - t0) / 1e6
          if not r[1] then error(r[2], 0) end
          return unpack(r, 2, r.n)
        end
      end
    end
    vim.api.nvim_create_autocmd("BufReadCmd", {
      pattern = "*.ipynb",
      callback = function(args)
        if not pending then return end
        local tag = pending
        pending = nil
        start_clock(tag, args.match)
      end,
    })
  end

  -- the redraws of the editor: __redraws(true) starts the count (a decoration provider notes the start of each redraw),
  -- __redraws(false) writes OUT/redraws.json {n, max_gap_ms, quiet_gaps}: how many redraws there were and the longest time
  -- between two (a quiet gap is one of 150 ms or more, the time the 0.11 writer waits for)
  do
    local on, last, n, max_gap, quiet = false, nil, 0, 0, 0
    vim.api.nvim_set_decoration_provider(vim.api.nvim_create_namespace("im_redraws"), {
      on_start = function()
        if on then
          local now = uv.hrtime()
          if last then
            local gap = (now - last) / 1e6
            if gap > max_gap then max_gap = gap end
            if gap >= 150 then quiet = quiet + 1 end
          end
          last, n = now, n + 1
        end
        return false
      end,
    })
    _G.__redraws = function(want)
      if want then on, last, n, max_gap, quiet = true, nil, 0, 0, 0
      else on = false; write_file("redraws.json", vim.json.encode({ n = n, max_gap_ms = max_gap, quiet_gaps = quiet })) end
    end
  end

  -- the keys typed: __keys(true) from now on, __keys(false) writes OUT/keys.json, the clock (hrtime) of each
  -- single typed key at the moment the editor took it
  if o.keys then
    local on, log = false, {}
    vim.on_key(function(_, typed)
      if on and typed and #typed == 1 then log[#log + 1] = { k = typed, ns = uv.hrtime() } end
    end, vim.api.nvim_create_namespace("im_keys"))
    -- OUT/status.json every 300 ms, written by the editor itself (a command typed to a TUI that is busy writing to a
    -- slow link is not taken until the writes are out): the images the library holds in the terminal
    local st = uv.new_timer()
    st:start(300, 300, function()
      local okI, I = pcall(require, "jupynvim.notebook.image")
      local stt = okI and try(I.stats) or nil
      local imgs = {}
      if okI and I._registry then
        for _, img in pairs(I._registry.imgs) do imgs[#imgs + 1] = { state = img.state, anim = img.anim and img.anim.n or false, cls = img.cls } end
      end
      write_file("status.json", vim.json.encode({ images = stt and stt.images or 0, uploads = stt and stt.uploads or 0,
        swap_ticks = okI and I._swap_ticks or nil, imgs = imgs, acks = okI and try(I._acks_info) or nil,
        frames_sent = okI and I._frames_sent or nil, held = okI and I._held_n or nil, medium = okI and try(I.medium) or nil }))
    end)
    _G.__keys = function(want)
      on = want
      if not want then write_file("keys.json", vim.json.encode(log)) end
    end
  end

  -- the pipeline's calls the accounting counts (outermost call only): installed once the modules exist (at once for
  -- the open, which reads the notebook before the loop first runs)
  local function install()
    for _, spec in ipairs({
      { "jupynvim.notebook.render", "refresh" }, { "jupynvim.notebook.image", "request" },
      { "jupynvim.notebook.image", "sync_view" }, { "jupynvim.notebook.image", "_on_prepared" },
      { "jupynvim.notebook.image", "_drain_upload_q" },
    }) do
      local ok, mod = pcall(require, spec[1])
      if ok and type(mod) == "table" then counted(mod, spec[2]) end
    end
    if os.getenv("IM_DIAG") then
      for _, spec in ipairs({ { vim.fn, "line" }, { vim.api, "nvim_win_text_height" }, { vim.api, "nvim_buf_get_extmarks" },
          { vim.fn, "screenpos" }, { vim.fn, "winsaveview" }, { vim.api, "nvim_win_call" },
          { require("jupynvim.notebook.cellmode"), "ranges" }, { require("jupynvim.notebook.render"), "output_on_screen" },
          { require("jupynvim.notebook.render"), "output_view" },
          { require("jupynvim.notebook.image"), "rows" }, { require("jupynvim.notebook.image"), "box" },
          { require("jupynvim.notebook.image_job"), "probe" }, { vim.api, "nvim_buf_set_extmark" },
          { vim.api, "nvim_buf_set_lines" }, { require("jupynvim"), "open" }, { require("jupynvim"), "_populate_buffer" },
          { require("jupynvim.notebook"), "create" }, { vim.fn, "sha256" }, { require("jupynvim.notebook.render"), "place_images" },
          { require("jupynvim.notebook.image"), "sync_view" } }) do
        counted(spec[1], spec[2], true)
      end
    end
  end
  if o.open then install() else vim.defer_fn(install, 0) end
end

if os.getenv("IM_CASE") == "before_after" then
  local f = run_before_after()
  io.write(f == 0 and "BEFORE_AFTER: ok\n" or ("BEFORE_AFTER: " .. f .. " FAILED\n"))
  vim.cmd(f == 0 and "qa!" or "cquit 1")
end

return M
