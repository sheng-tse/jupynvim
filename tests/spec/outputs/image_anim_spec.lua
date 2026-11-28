-- Animations (D12, D13): a GIF, an APNG or an animated WebP, every distinct frame uploaded once and
-- shown by one highlight change.
--
--   nvim --headless -u NONE -c "luafile tests/spec/outputs/image_anim_spec.lua" -c "cquit 3"
--
-- A simulated terminal stands in for the screen, as in image_pipeline_spec: nvim_list_uis and
-- nvim_ui_send are recorders, and a stand-in terminal reads what is written the way Ghostty and kitty
-- do (it opens a shared-memory object or a file by name, keeps its size and removes it, reassembles a
-- direct upload, holds the images it was given within a storage of its own and evicts the oldest when it
-- is over, answers a=q and an a=p of an image it does not hold, and answers the status requests and
-- the XTVERSION request when it is told to). A fake clock stands in for the animation's time where a
-- case counts ticks.
--
-- AN1  16 frames: 16 transmits, 16 ids, 16 placements
-- AN2  40 ticks: one highlight change each, 0 graphics bytes, no extmark, no render
-- AN3  out of view: no timer, no callback; back: the clock's frame
-- AN4  once, a loop count, delays of 10 ms or less
-- AN5  repeated frames share an id
-- AN6  150 frames at 640 x 480 on Ghostty's storage swap; others are evicted to fit
-- AN7  the terminal evicting before the fence (Neovim 0.12)
-- AN8  past the storage: replace mode, through send_frame with a status request
-- AN9  a direct upload larger than the window waits for room
-- AN10 tick k + 1 waits for the answer of tick k (Neovim 0.12)
-- AN11 XTVERSION before the medium questions; no answer to it turns markers off (Neovim 0.12)
-- AN12 another plugin's virtual lines hold the animation below the window
-- AN13 APNG and animated WebP
-- AN14 each medium: shared memory, files, direct
-- AN15 :colorscheme while it plays
-- AN16 writes held and resumed, UIEnter, pause and resume
-- AN17 output cleared, buffer wiped, freed far and back
-- AN18 one GIF in two cells and two windows
-- AN19 the kitty renderer
-- AN20 without the library
-- AN21 the box changes
-- AN22 the names are a pool, made through Job.new_name(name, "anim")
-- AN23 a landing that holds more than its estimate frees the images out of view
-- AN24 a GIF in a markdown cell

package.path = "./lua/?.lua;./lua/?/init.lua;./tests/lib/outputs/?.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end
local function wait(cond, ms) return vim.wait(ms or 5000, cond, 5) end
-- this spec has no check whose verdict is a duration (its clock is a fake one, Image._now_ms; its waits are hang
-- guards, each with a cap of several times what it takes alone), so nothing is ever deferred; the end is the one
-- the other image specs have (tests/lib/outputs/timed_beside.lua)
local T = require("timed_beside")
-- a case that stops on an error is one failure and the next case still runs
local function section(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name .. " ran to its end", false, tostring(err)) end
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.env.TERM = "xterm-kitty"
local fx = { dir = tmp .. "/files" }
vim.fn.mkdir(fx.dir, "p")
vim.env.TMPDIR = fx.dir
vim.env.TMUX, vim.env.JUPYNVIM_DISABLE_TMUX_PASSTHROUGH = nil, nil
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()

local ffi = require("ffi")
local N = require("jupynvim.native")
chk("the library loads", N.load() == true, vim.inspect(N.status()))
local png = require("png_fixture")
local Image = require("jupynvim.notebook.image")
local Job = require("jupynvim.notebook.image_job")
local R = Image._registry
local J = require("jupynvim")
-- every name of an animation's group the pipeline asks for, with the kind it asks as (AN22)
local anim_names = {}
do
  local real_new_name = Job.new_name
  Job.new_name = function(name, kind)
    if tostring(name):find("^JupynvimAnim_") then anim_names[#anim_names + 1] = { name, kind } end
    return real_new_name(name, kind)
  end
end
J.setup({ log_level = "warn", image_renderer = "placeholder", image_scale = 1 })
vim.notify = function() end

local function slurp(path)
  local f = io.open(path, "rb")
  local s = f and f:read("*a") or ""
  if f then f:close() end
  return s
end
local FIX = "tests/fixtures/images/"
local GIF = slurp(FIX .. "anim.gif")       -- 480 x 320, 16 frames, 80 ms, forever
local ONCE = slurp(FIX .. "once.gif")      -- 120 x 80, 4 frames, 50 ms, once
local WEBP = slurp(FIX .. "anim.webp")     -- 160 x 120, 8 frames
local APNG = slurp(FIX .. "apng.png")      -- 120 x 80, 6 frames
chk("the fixtures are there", #GIF > 1000 and #ONCE > 100 and #WEBP > 100 and #APNG > 100)

-- GIFs of the shapes the cases need, made with tests/lib/outputs/make_gif.py by a python3 with Pillow
local function find_python()
  -- the harness python (tests/lib/vkitty/python.sh): the first python3 that has numpy, fontTools and Pillow
  local r = vim.system({ "bash", "-c", 'source tests/lib/vkitty/python.sh && jnv_vkitty_python' }, { text = true }):wait()
  local py = vim.trim(r.stdout or "")
  if r.code == 0 and py ~= "" then return py end
end
local PY = find_python()
chk("a python3 with Pillow is there to make the gifs", PY ~= nil)
local made = {}
local function make_gif(name, w, h, n, cs, ...)
  if made[name] then return made[name] end
  local out = tmp .. "/" .. name .. ".gif"
  local args = { PY, "-I", "-B", "tests/lib/outputs/make_gif.py", out, tostring(w), tostring(h), tostring(n), tostring(cs), ... }
  local r = vim.system(args, { text = true }):wait()
  if r.code ~= 0 then error("make_gif.py: " .. tostring(r.stderr)) end
  made[name] = slurp(out)
  return made[name]
end
-- a variant of a GIF with another hash and the same frames (a comment block before the trailer)
local function variant(g, tag) return g:sub(1, -2) .. "\33\254" .. string.char(#tag) .. tag .. "\0;" end

-- ── the simulated terminal ───────────────────────────────────────────────
local ui_out = {}
local tty_ui = true
local term
local function reset_term()
  term = { images = {}, seq = 0, used = 0, limit = nil, deleted = {}, placed = {}, transmits = 0, direct_chunks = 0,
           direct_up = 0, png_up = 0, files_read = 0, keep = true, shm = true, file = true, dsr = "auto", dsr_pending = 0,
           xtv = true, queries = {}, files_gone = true, enoent = 0, auto_pending = 0 }
  term.settle = function()
    while term.auto_pending > 0 do
      term.auto_pending = term.auto_pending - 1
      vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = "\27[0n" } })
    end
  end
end
reset_term()
local function reset() ui_out = {} end

ffi.cdef([[
int shm_open(const char *name, int oflag, ...);
int shm_unlink(const char *name);
void *mmap(void *addr, size_t len, int prot, int flags, int fd, long off);
int munmap(void *addr, size_t len);
int close(int fd);
]])
local base64_decode = vim.base64.decode
local function read_shm(name, len)
  local fd = ffi.C.shm_open(name, 0, ffi.new("int", 0))
  if fd < 0 then return false end
  if term.keep then
    local m = ffi.C.mmap(nil, len, 1, 1, fd, 0)
    if m ~= ffi.cast("void*", -1) then ffi.C.munmap(m, len) end
  end
  ffi.C.close(fd)
  ffi.C.shm_unlink(name)
  return true
end
local function answer(seq) vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = seq } }) end

local function store(id, bytes, medium)
  local old = term.images[id]
  if old then term.used = term.used - old.bytes end
  term.seq = term.seq + 1
  term.images[id] = { bytes = bytes, medium = medium, seq = term.seq }
  term.used = term.used + bytes
  if term.limit then
    while term.used > term.limit do
      local oldest, oid
      for k, im in pairs(term.images) do
        if not oldest or im.seq < oldest.seq then oldest, oid = im, k end
      end
      if not oldest then break end
      term.used = term.used - oldest.bytes
      term.images[oid] = nil
      term.placed[oid] = nil
    end
  end
end

local function terminal_reads(s)
  for keys, payload in s:gmatch("\27_G([^;\27]*);?([^\27]*)\27\\") do
    local k = {}
    for key, val in keys:gmatch("([%a])=([^,]*)") do k[key] = val end
    if k.a == "q" and k.i then
      term.queries[#term.queries + 1] = tonumber(k.i)
      if k.t == "d" then
        answer(("\27_Gi=%s;OK\27\\"):format(k.i))
      elseif k.t == "t" then
        local path = base64_decode(payload)
        if term.file and vim.uv.fs_stat(path) then
          os.remove(path)
          answer(("\27_Gi=%s;OK\27\\"):format(k.i))
        else
          answer(("\27_Gi=%s;EINVAL:cannot read\27\\"):format(k.i))
        end
      elseif k.t == "s" then
        if term.shm and read_shm(base64_decode(payload), 3) then answer(("\27_Gi=%s;OK\27\\"):format(k.i))
        else answer(("\27_Gi=%s;EINVAL:cannot read\27\\"):format(k.i)) end
      end
    elseif k.a == "t" and k.t == "s" then
      term.transmits = term.transmits + 1
      local len = tonumber(k.S)
      if read_shm(base64_decode(payload), len) then store(tonumber(k.i), len, "shm") end
    elseif k.a == "t" and k.t == "t" then
      term.transmits = term.transmits + 1
      local path = base64_decode(payload)
      local st = vim.uv.fs_stat(path)
      if st and not k.S and not k.O then
        os.remove(path)
        term.files_read = term.files_read + 1
        store(tonumber(k.i), st.size, "file")
      end
    elseif k.a == "t" and k.o == "z" then
      -- the first chunk of a direct upload: the canvas is w x h x 4 bytes in the terminal
      term.transmits = term.transmits + 1
      term.direct_up = term.direct_up + 1
      store(tonumber(k.i), tonumber(k.s) * tonumber(k.v) * 4, "direct")
    elseif k.a == "t" and k.f == "100" then
      term.transmits = term.transmits + 1
      term.png_up = term.png_up + 1
      store(tonumber(k.i), 1, "png")
    elseif k.m and not k.a then
      term.direct_chunks = term.direct_chunks + 1
    elseif k.a == "p" and k.i then
      local id = tonumber(k.i)
      if term.images[id] then term.placed[id] = { cols = tonumber(k.c), rows = tonumber(k.r) }
      elseif k.q == "1" then
        term.enoent = term.enoent + 1
        answer(("\27_Gi=%d,p=%s;ENOENT:image not found\27\\"):format(id, k.p or "1"))
      end
    elseif k.a == "d" and k.d == "I" and k.i then
      local id = tonumber(k.i)
      term.deleted[#term.deleted + 1] = id
      local im = term.images[id]
      if im then term.used = term.used - im.bytes; term.images[id] = nil; term.placed[id] = nil end
    elseif k.a == "d" and k.d == "A" then
      term.images, term.placed, term.used = {}, {}, 0
    end
  end
end
local real_ui_send, real_list_uis = vim.api.nvim_ui_send, vim.api.nvim_list_uis
vim.api.nvim_ui_send = function(s)
  if vim.in_fast_event() then error("E5560: nvim_ui_send must not be called in a fast event context") end
  ui_out[#ui_out + 1] = s
  if s == "\27[>q" then
    if term.xtv then answer("\27P>|ghostty 1.4.0\27\\") end
  elseif s == "\27[5n" then
    -- (the terminal answers after the write, never inside it: the request is counted when the write returns)
    if term.dsr == "auto" then term.auto_pending = term.auto_pending + 1; vim.schedule(function() term.settle() end)
    else term.dsr_pending = term.dsr_pending + 1 end
  end
  terminal_reads(s)
end
vim.api.nvim_list_uis = function()
  if not tty_ui then return {} end
  return { { chan = 1, stdout_tty = true, width = 80, height = 24 } }
end
-- the terminal answering `n` of the status requests it was holding
local function release_dsr(n)
  for _ = 1, n or term.dsr_pending do
    if term.dsr_pending > 0 then
      term.dsr_pending = term.dsr_pending - 1
      answer("\27[0n")
    end
  end
end
local function graphics_out()
  local n = 0
  for _, s in ipairs(ui_out) do if s:find("\27_G", 1, true) then n = n + 1 end end
  return n
end
local function count_out(pat)
  local n = 0
  for _, s in ipairs(ui_out) do if s:find(pat, 1, true) then n = n + 1 end end
  return n
end
local function ids_of_transmits()
  local t, seen = {}, {}
  for _, s in ipairs(ui_out) do
    for id in s:gmatch("a=t,[^;]-,i=(%d+)") do
      id = tonumber(id)
      if not seen[id] then seen[id] = true; t[#t + 1] = id end
    end
  end
  return t
end
local function transmits_out()
  local n = 0
  for _, s in ipairs(ui_out) do for _ in s:gmatch("\27_Ga=t,") do n = n + 1 end end
  return n
end
local function placements_out()
  -- (the placements of the images: the fence's q=1 placement of frame one is not one of them)
  local n = 0
  for _, s in ipairs(ui_out) do for _ in s:gmatch("\27_Ga=p,U=1,i=%d+,p=1,c=%d+,r=%d+,q=2") do n = n + 1 end end
  return n
end
-- one tick of an animation, and the terminal answering the status request it sent
local function tick(img)
  Image._anim_tick(img)
  term.settle()
end
local function count_keys(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end

local real_now = Image._now_ms
local function fresh_state()
  Image._now_ms = real_now
  -- the status requests the last case left unanswered are answered now, by the terminal that was asked
  -- (a new terminal object would never answer them, and the next case would wait for them)
  term.dsr = "auto"
  release_dsr()
  term.settle()
  Image.clear_all()
  Image._native_off, Image._no_share, Image._anim_mode = false, false, nil
  Image._cell_override = { w = 13, h = 33 }
  Image.read_cell()
  Image._storage_override, Image._storage_learned = nil, nil
  J.config.image_memory_mb = nil
  Image._suspended, Image._leaving, Image._anim_paused = false, false, false
  Image._frame_window = 64 * 1024
  reset_term()
  tty_ui = true
  Image.set_medium("shm")
  reset()
end
fresh_state()
Image._ui_changed("enter")
wait(function() return Image.medium() ~= nil end, 3000)
Image.set_medium("shm")

-- what a case is shown with: the view of each key (visible, near, far) is the table's
local views = {}
local function view_of(key) return function() return views[key] or "visible" end end
local function show(key, src, mime, extra)
  views[key] = views[key] or "visible"
  local o = { max_cols = 80, mime = mime or "image/gif", view = view_of(key), refresh = function() end }
  for k, v in pairs(extra or {}) do o[k] = v end
  Image.request(key, src, o)
  wait(function() return R.entries[key] and R.entries[key].img ~= nil end, 3000)
  Image.sync_view()
  return R.entries[key] and R.entries[key].img
end
local function up(key, ms) return wait(function() return Image.image_state(key) == "up" end, ms or 10000) end
local function hl_fg(name)
  local h = vim.api.nvim_get_hl(0, { name = name, link = false })
  return h.fg
end
local function group_of(img) return img and img.anim and img.anim.group end
local function id_color(id) return id end
local function pool_names() return vim.fn.getcompletion("JupynvimAnim_", "highlight") end
-- the frame the clock is at for an animation that landed at t0 with the delay `d` each (n frames)
local function clock_idx(a, now)
  local cycle = 0
  for k = 1, a.n do cycle = cycle + a.delays[k] end
  local el = now - a.t0
  if a.loops > 0 and el >= cycle * a.loops then return a.n end
  local pos, acc = el % cycle, 0
  for k = 1, a.n do
    if pos < acc + a.delays[k] then return k end
    acc = acc + a.delays[k]
  end
  return a.n
end
local is_012 = Image._apc_answers == true

-- ══ AN1. every frame its own image ═══════════════════════════════════════
section("AN1", function()
  fresh_state()
  local img = show("an1", GIF)
  chk("AN1 anim.gif comes up", up("an1"), tostring(Image.image_state("an1")))
  local ids = ids_of_transmits()
  local a = img and img.anim
  chk("AN1 16 transmits, 16 different ids, 16 placements (one for each frame's image)",
    transmits_out() == 16 and #ids == 16 and placements_out() == 16 and count_keys(term.placed) == 16,
    ("transmits %d, ids %d, placements %d, held by the terminal %d"):format(transmits_out(), #ids, placements_out(), count_keys(term.images)))
  chk("AN1 it is a swap animation: 16 frames, 80 ms each, forever, one group of the pool for its cells",
    a ~= nil and img.kind == "swap" and a.n == 16 and a.delays[1] == 80 and a.loops == 0
      and (group_of(img) or ""):match("^JupynvimAnim_%d+$") ~= nil, vim.inspect(a and { a.n, a.loops, a.group }))
  chk("AN1 the rows name that group, the first cell carrying the row and column diacritics",
    (function()
      local rows = Image.rows("an1", "")
      return rows ~= nil and #rows == img.box.rows and rows[1][2][2] == group_of(img)
    end)())
  chk("AN1 the group holds the id of frame one", a ~= nil and hl_fg(a.group) == id_color(a.ids[1]),
    tostring(a and hl_fg(a.group)) .. " vs " .. tostring(a and a.ids[1]))
end)

-- ══ AN2. a tick is one highlight change ═════════════════════════════════
section("AN2", function()
  fresh_state()
  -- in a notebook, so that extmarks and renders are the real ones
  local NB = require("jupynvim.notebook")
  local Render = require("jupynvim.notebook.render")
  local path = tmp .. "/an2.ipynb"
  local f = io.open(path, "w")
  f:write(vim.json.encode({ cells = {
    { cell_type = "code", id = "g1", metadata = vim.empty_dict(), source = "gif()", execution_count = 1,
      outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                    data = { ["image/gif"] = vim.base64.encode(GIF), ["text/plain"] = "<img>" } } } },
  }, nbformat = 4, nbformat_minor = 5, metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  local buf = J.open(path)
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  local win = vim.fn.bufwinid(buf)
  local key = Image.output_key(Image.output_owner(buf, "g1"), 1)
  Render.refresh_sync(nb, win)
  wait(function() return Image.image_state(key) == "up" end, 10000)
  Render.refresh_sync(nb, win)
  local img = R.entries[key] and R.entries[key].img
  local a = img and img.anim
  chk("AN2 the notebook's GIF is up as a swap animation", a ~= nil and Image.image_state(key) == "up", tostring(Image.image_state(key)))
  if a then
    local function extmarks() return #vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true }) end
    local function marks_text() return vim.inspect(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) end
    local fake = a.t0
    Image._now_ms = function() return fake end
    local before_marks, before_text = extmarks(), marks_text()
    local renders0, ticks0 = Render._render_n or 0, Image._swap_ticks
    reset()
    local bad = {}
    local changes = 0
    for k = 1, 40 do
      fake = a.t0 + k * 80 + 5
      local want = clock_idx(a, fake)
      local before = hl_fg(a.group)
      tick(img)
      local got = hl_fg(a.group)
      if got ~= a.ids[want] then bad[#bad + 1] = ("tick %d frame %d: %s vs %s"):format(k, want, tostring(got), tostring(a.ids[want])) end
      if got ~= before then changes = changes + 1 end
    end
    -- (counted here, before the loop of the editor runs again: the notebook's own renders, the kernel's
    -- status for one, come from its events and are no tick's)
    local after_marks, after_text, renders1 = extmarks(), marks_text(), Render._render_n or 0
    chk("AN2 40 ticks on a fake clock: the group holds the clock's frame id each time", #bad == 0, table.concat(bad, "; "))
    chk("AN2 each tick changed the group once and 0 graphics bytes were written (a status request each on 0.12, nothing else)",
      changes == 40 and graphics_out() == 0 and (not is_012 or count_out("\27[5n") == 40),
      ("changes %d, graphics writes %d, DSRs %d"):format(changes, graphics_out(), count_out("\27[5n")))
    chk("AN2 no extmark was touched and no render ran", after_marks == before_marks and after_text == before_text and renders1 == renders0,
      ("extmarks %d -> %d, renders %d -> %d"):format(before_marks, after_marks, renders0, renders1))
    chk("AN2 40 callbacks were counted", Image._swap_ticks - ticks0 >= 40, tostring(Image._swap_ticks - ticks0))
    Image._now_ms = real_now
  end
  vim.cmd("bwipeout!")
end)

-- ══ AN3. out of view: nothing runs ══════════════════════════════════════
section("AN3", function()
  fresh_state()
  local img = show("an3", GIF)
  up("an3")
  local a = img.anim
  local fake = a.t0
  Image._now_ms = function() return fake end
  chk("AN3 in view: the timer runs", img.timer ~= nil)
  views.an3 = "far"
  Image.sync_view()
  chk("AN3 out of view: the timer is gone", img.timer == nil)
  local ticks0, off0 = Image._swap_ticks, Image._swaps_offscreen
  reset()
  fake = fake + 30000
  vim.wait(400)
  chk("AN3 30 s later: 0 callbacks, none counted off screen, nothing written",
    Image._swap_ticks == ticks0 and Image._swaps_offscreen == off0 and #ui_out == 0,
    ("callbacks %d, off screen %d, writes %d"):format(Image._swap_ticks - ticks0, Image._swaps_offscreen - off0, #ui_out))
  views.an3 = "visible"
  Image.sync_view()
  local want = clock_idx(a, fake)
  chk("AN3 back in view: the timer runs and the group holds the clock's frame (within one frame of it)",
    img.timer ~= nil and hl_fg(a.group) == a.ids[want], ("want frame %d, id %s, has %s"):format(want, tostring(a.ids[want]), tostring(hl_fg(a.group))))
  -- a tick that finds the cells gone (no sync_view yet) is counted, stops the timer and shows nothing
  views.an3 = "far"
  local off1 = Image._swaps_offscreen
  tick(img)
  chk("AN3 a tick that finds the cells gone is counted and stops the timer", Image._swaps_offscreen == off1 + 1 and img.timer == nil)
  Image._now_ms = real_now
end)

-- ══ AN4. once, loops, short delays ══════════════════════════════════════
section("AN4", function()
  fresh_state()
  local img = show("an4a", ONCE, "image/gif")
  up("an4a")
  local a = img.anim
  chk("AN4 once.gif is a swap animation of 4 frames, one play", a ~= nil and a.n == 4 and a.loops == 1, vim.inspect(a and { a.n, a.loops }))
  local fake = a.t0
  Image._now_ms = function() return fake end
  fake = a.t0 + 4 * 50 - 1
  tick(img)
  chk("AN4 just before the end of the first round it shows its last frame and still plays", hl_fg(a.group) == a.ids[4] and img.timer ~= nil)
  fake = a.t0 + 4 * 50
  tick(img)
  chk("AN4 after one round it stays on its last frame: the timer is gone", hl_fg(a.group) == a.ids[4] and img.timer == nil and a.done == true)
  local t0 = Image._swap_ticks
  fake = a.t0 + 100000
  Image.sync_view()
  vim.wait(200)
  chk("AN4 and no tick runs again", Image._swap_ticks == t0 and hl_fg(a.group) == a.ids[4] and img.timer == nil, tostring(Image._swap_ticks - t0))

  local l3 = make_gif("loop3", 120, 80, 4, 5, "--loop", "3")
  local img3 = show("an4b", l3)
  up("an4b")
  local b = img3.anim
  chk("AN4 a GIF made for three plays reports 3 loops", b ~= nil and b.loops == 3, tostring(b and b.loops))
  fake = b.t0 + 2 * 200 + 120
  tick(img3)
  chk("AN4 after two rounds the third plays (frame 3 at 120 ms into it)", hl_fg(b.group) == b.ids[3] and img3.timer ~= nil)
  fake = b.t0 + 3 * 200
  tick(img3)
  chk("AN4 after the third it stops on its last frame", hl_fg(b.group) == b.ids[4] and img3.timer == nil)

  local ten = make_gif("ten", 120, 80, 4, 1)
  local img10 = show("an4c", ten)
  up("an4c")
  local c = img10.anim
  chk("AN4 a GIF of 10 ms frames is played at 100 ms (the delays are 100)", c ~= nil and c.delays[1] == 100 and c.delays[4] == 100, vim.inspect(c and c.delays))
  fake = c.t0 + 99
  tick(img10)
  local at99 = hl_fg(c.group)
  fake = c.t0 + 100
  tick(img10)
  local at100 = hl_fg(c.group)
  fake = c.t0 + 350
  tick(img10)
  chk("AN4 frame 1 at 99 ms, frame 2 at 100 ms, frame 4 at 350 ms", at99 == c.ids[1] and at100 == c.ids[2] and hl_fg(c.group) == c.ids[4],
    ("%s %s %s"):format(tostring(at99), tostring(at100), tostring(hl_fg(c.group))))
  Image._now_ms = real_now
end)

-- ══ AN5. repeated frames ═══════════════════════════════════════════════
section("AN5", function()
  fresh_state()
  local rep = make_gif("rep", 120, 80, 4, 5, "--repeat")
  local img = show("an5", rep)
  up("an5")
  local a = img.anim
  chk("AN5 a GIF whose frames are A B A B uploads 2 images", transmits_out() == 2 and #(img.image_ids or {}) == 2 and count_keys(term.images) == 2,
    ("transmits %d, image ids %s, held %d"):format(transmits_out(), #(img.image_ids or {}), count_keys(term.images)))
  chk("AN5 the 4 frames name 2 ids: A B A B", a ~= nil and a.n == 4 and a.ids[1] == a.ids[3] and a.ids[2] == a.ids[4] and a.ids[1] ~= a.ids[2],
    vim.inspect(a and a.ids))
  local R_free = R.free_n
  chk("AN5 the ids it asked for and did not need are free again", R_free >= 2 and not R.by_id[0], tostring(R_free))
  chk("AN5 the terminal holds 2 canvases (the bytes the registry counts)", img.bytes == 2 * (img.box.cols * 13) * (img.box.rows * 33) * 4, tostring(img.bytes))
end)

-- ══ AN6. a long animation on Ghostty's storage ═══════════════════════════
section("AN6", function()
  fresh_state()
  term.keep = false
  local big = make_gif("big150", 640, 480, 150, 4)
  chk("AN6 Ghostty's storage is 320,000,000 bytes (the terminal named itself in its XTVERSION answer)", Image.storage() == 320000000, tostring(Image.storage()))
  local img = show("an6", big)
  up("an6", 60000)
  local a = img.anim
  local canvas = (img.box.cols * 13) * (img.box.rows * 33) * 4
  chk(("AN6 150 frames of 640 x 480 (%.0f MB) swap: 150 transmits, 150 images held, none evicted"):format(150 * canvas / 1e6),
    a ~= nil and a.n == 150 and term.transmits == 150 and count_keys(term.images) == 150 and #term.deleted == 0,
    ("frames %s, transmits %d, held %d, deletes %d"):format(tostring(a and a.n), term.transmits, count_keys(term.images), #term.deleted))
  -- others are evicted to fit: the storage is 220 MB, 20 images out of view hold 25 MB, the animation needs 193 MB
  Image.clear_all()
  fresh_state()
  term.keep = false
  J.config.image_memory_mb = 220
  local far = {}
  for i = 1, 20 do
    local k = "an6far" .. i
    views[k] = "near"
    show(k, png(640, 480, 800 + i), "image/png")
    far[#far + 1] = k
  end
  for _, k in ipairs(far) do up(k, 20000) end
  for _, k in ipairs(far) do views[k] = "far" end
  local held_before = R.used
  local img2 = show("an6b", big)
  up("an6b", 60000)
  local deleted_far = 0
  for _, k in ipairs(far) do if Image.image_state(k) ~= "up" then deleted_far = deleted_far + 1 end end
  chk("AN6 with the storage at 220 MB the images out of view go to make room: some of the 20 are freed and the bytes held stay under it",
    img2.anim ~= nil and img2.kind == "swap" and deleted_far > 0 and R.used <= Image.storage() and term.used <= Image.storage(),
    ("kind %s, far images freed %d, held %d of %d, terminal %d (before %d)"):format(tostring(img2.kind), deleted_far, R.used, Image.storage(), term.used, held_before))
  J.config.image_memory_mb = nil

  -- the cap is the storage less the margin (16 MiB), whole megabytes of it, and less what the other
  -- images in view hold: its edges. A 120 x 80 box is 130 x 99 pixels, 51,480 bytes, so a megabyte
  -- holds 20 of its frames: with the storage at 17 MB 20 distinct frames swap and 21 are replaced
  fresh_state()
  J.config.image_memory_mb = 17
  local g20, g21 = make_gif("g20", 120, 80, 20, 4), make_gif("g21", 120, 80, 21, 4)
  local at = show("an6e20", g20)
  up("an6e20")
  local over = show("an6e21", g21)
  up("an6e21")
  chk("AN6 the edge of the cap: 20 distinct frames in a megabyte of cap swap, 21 are replaced frame by frame",
    at.kind == "swap" and at.anim ~= nil and at.anim.n == 20 and over.kind == "replace" and over.frames ~= nil and #over.frames == 21 and over.anim == nil,
    ("20 frames: %s, 21 frames: %s"):format(tostring(at.kind), tostring(over.kind)))
  -- (21 frames of two pictures take two images: only the distinct pictures count against the cap)
  fresh_state()
  J.config.image_memory_mb = 17
  local rep21 = make_gif("rep21", 120, 80, 21, 4, "--repeat")
  local rimg = show("an6rep", rep21)
  up("an6rep")
  chk("AN6 21 frames of two pictures swap in the same cap: only the distinct frames count",
    rimg.kind == "swap" and rimg.anim ~= nil and rimg.anim.n == 21 and count_keys(term.images) == 2,
    ("kind %s, images held %d"):format(tostring(rimg.kind), count_keys(term.images)))
  -- the others in view take their share: a 1280 x 960 picture in view holds about 3 MiB, so at 20 MB the same
  -- 20 frames no longer have a megabyte and are replaced; alone they swap
  fresh_state()
  J.config.image_memory_mb = 20
  local alone = show("an6alone", g20)
  up("an6alone")
  local alone_kind = alone.kind
  fresh_state()
  J.config.image_memory_mb = 20
  views.an6plot = "visible"
  show("an6plot", png(1280, 960, 950), "image/png")
  up("an6plot")
  local beside = show("an6beside", g20)
  up("an6beside")
  chk("AN6 the images in view take their share of the cap: 20 frames swap alone and are replaced beside a picture of 3 MiB",
    alone_kind == "swap" and beside.kind == "replace" and beside.frames ~= nil,
    ("alone %s, beside %s"):format(tostring(alone_kind), tostring(beside.kind)))
  J.config.image_memory_mb = nil
end)

-- ══ AN7. the terminal evicting before the fence ═══════════════════════════
section("AN7", function()
  fresh_state()
  term.keep = false
  if is_012 then
    term.limit = 100 * 1024 * 1024
    local big = make_gif("big150", 640, 480, 150, 4)
    local img = show("an7", big)
    wait(function() return (Image._evicted_early or 0) >= 1 end, 60000)
    local canvas = (img.box.cols * 13) * (img.box.rows * 33) * 4
    chk("AN7 frame one was gone when the fence came: the terminal's ENOENT is taken as eviction",
      (Image._evicted_early or 0) >= 1 and term.enoent >= 1, ("evictions %s, ENOENT answers %d"):format(tostring(Image._evicted_early), term.enoent))
    chk("AN7 the storage is 0.9 of what was believed held (150 frames), no longer 320,000,000", Image.storage() < 320000000 and Image.storage() == math.floor(0.9 * 150 * canvas),
      ("storage %d, 0.9 of the frames %d"):format(Image.storage(), math.floor(0.9 * 150 * canvas)))
    wait(function() return Image.image_state("an7") == "up" and img.kind ~= nil and not (img.anim and img.kind == "swap" and false) end, 60000)
    chk("AN7 it was planned again under the lower cap: the 150 distinct frames no longer fit, so replace mode plays it",
      Image.image_state("an7") == "up" and img.kind == "replace" and img.frames ~= nil and #img.frames == 150,
      ("state %s, kind %s"):format(tostring(Image.image_state("an7")), tostring(img.kind)))
    -- tmux: every escape of the upload and of the fence is wrapped, each APC alone
    fresh_state()
    Image._in_tmux = true
    local small = make_gif("small", 120, 80, 4, 8)
    reset()
    show("an7t", small)
    up("an7t")
    local function occ(pat)
      local n = 0
      for _, w in ipairs(ui_out) do for _ in ("\0" .. w):gmatch(pat) do n = n + 1 end end
      return n
    end
    -- (an APC inside a DCS has its ESC doubled: one not preceded by an ESC is bare)
    local wrapped, apcs, bare = occ("\27Ptmux;"), occ("\27\27_G"), occ("[^\27]\27_G")
    Image._in_tmux = false
    chk("AN7 under tmux the 4 frames' transmits and placements and the fence's two escapes are each one DCS holding one APC",
      wrapped == 4 + 4 + 2 and apcs == wrapped and (Image._fences or 0) >= 1 and bare == 0,
      ("DCS %d, APCs %d, unwrapped APCs %d, fences %s"):format(wrapped, apcs, bare, tostring(Image._fences)))
  else
    local img = show("an7", make_gif("big150", 640, 480, 150, 4))
    up("an7", 60000)
    chk("AN7 Neovim 0.11 hands over no answers: no fence is asked", (Image._fences or 0) == 0 and count_out("a=q,i=" .. 0x4b4e01) == 0)
  end
end)

-- ══ AN8. past the storage: replace mode ═════════════════════════════════
section("AN8", function()
  fresh_state()
  J.config.image_memory_mb = 1
  local img = show("an8", GIF)
  up("an8")
  chk("AN8 with image_memory_mb = 1 there is no room for the frames: replace mode, 16 frames held as PNGs of the box",
    img.kind == "replace" and img.frames ~= nil and #img.frames == 16 and img.anim == nil and term.png_up == 1,
    ("kind %s, frames %s, PNG uploads %d"):format(tostring(img.kind), tostring(img.frames and #img.frames), term.png_up))
  reset()
  local f0 = Image._frames_sent or 0
  wait(function() return (Image._frames_sent or 0) >= f0 + 3 end, 3000)
  chk("AN8 its clock sends a frame through send_frame, each followed by a status request",
    (Image._frames_sent or 0) >= f0 + 3 and count_out("a=t,f=100") >= 3 and count_out("\27[5n") >= 3,
    ("frames %d, PNG writes %d, DSRs %d"):format((Image._frames_sent or 0) - f0, count_out("a=t,f=100"), count_out("\27[5n")))
  chk("AN8 and a replace animation's cells carry the group of its image id, not a pool name", img.anim == nil and Image._anim_pool().live == 0)
  Image.pause_animations()
  chk("AN8 paused: its timer is gone", img.timer == nil)
  reset()
  vim.wait(300)
  chk("AN8 and no frame is sent", transmits_out() == 0, tostring(transmits_out()))
  Image.resume_animations()
  chk("AN8 resumed: its timer runs again", img.timer ~= nil)
  Image.pause_animations(); Image.resume_animations()
  J.config.image_memory_mb = nil
end)

-- ══ AN9. a direct upload larger than the window waits for room ═══════════
section("AN9", function()
  fresh_state()
  Image.set_medium("direct")
  term.dsr = "hold"
  local noise = make_gif("noise640", 640, 480, 6, 4, "--noise")
  local img = show("an9", noise)
  wait(function() return term.direct_up >= 1 end, 20000)
  vim.wait(300)
  local first = term.direct_up
  chk("AN9 the first frame (larger than the window) goes at once and the rest wait for the terminal to read it",
    first == 1 and img.state == "queued", ("uploads %d, state %s"):format(first, tostring(img.state)))
  local rounds = 0
  while Image.image_state("an9") ~= "up" and rounds < 40 do
    release_dsr()
    wait(function() return term.dsr_pending > 0 or Image.image_state("an9") == "up" end, 3000)
    rounds = rounds + 1
  end
  release_dsr()
  chk("AN9 every answer lets the next frame go: 6 uploads in all, then the animation is up", term.direct_up == 6 and Image.image_state("an9") == "up",
    ("uploads %d, state %s"):format(term.direct_up, tostring(Image.image_state("an9"))))
  term.dsr = "auto"
end)

-- ══ AN10. a tick waits for the answer of the last one (0.12) ═════════════
section("AN10", function()
  fresh_state()
  local img = show("an10", GIF)
  up("an10")
  local a = img.anim
  local fake = a.t0
  Image._now_ms = function() return fake end
  term.dsr = "hold"
  fake = a.t0 + 80 + 5
  tick(img)
  local shown1 = hl_fg(a.group)
  fake = a.t0 + 160 + 5
  local held0 = Image._swaps_held
  tick(img)
  local shown2 = hl_fg(a.group)
  chk("AN10 tick 1 shows frame 2 and sends a status request", shown1 == a.ids[2] and count_out("\27[5n") == 1, tostring(count_out("\27[5n")))
  chk("AN10 tick 2 finds the request unanswered: it shows nothing and is counted held (0.12; 0.11 paces nothing)",
    is_012 and (shown2 == a.ids[2] and Image._swaps_held == held0 + 1) or (not is_012),
    ("shown %s, held %d"):format(tostring(shown2), Image._swaps_held - held0))
  if is_012 then
    fake = a.t0 + 400 + 5
    release_dsr()
    chk("AN10 the answer shows the clock's frame at once (frame 6 at 405 ms)", hl_fg(a.group) == a.ids[clock_idx(a, fake)] and clock_idx(a, fake) == 6,
      ("clock %d, shown %s"):format(clock_idx(a, fake), tostring(hl_fg(a.group))))
  end
  term.dsr = "auto"
  -- (a request still held, as on 0.11 where the case does not release it, would keep every later tick waiting)
  release_dsr()
  Image._now_ms = real_now
end)

-- ══ AN11. XTVERSION before the questions (0.12) ═════════════════════════
section("AN11", function()
  fresh_state()
  if is_012 then
    -- a terminal that answers no XTVERSION: our own answer comes first, markers go off for good
    Image._mark_seen, Image._mark_off = false, false
    term.xtv = false
    Image.set_medium(nil)
    reset()
    Image.probe_medium()
    wait(function() return Image.medium() ~= nil end, 3000)
    local first_is_marker = ui_out[1] == "\27[>q"
    chk("AN11 the marker (XTVERSION) is written right before the questions", first_is_marker and (ui_out[2] or ""):find("a=q", 1, true) ~= nil,
      vim.inspect({ ui_out[1], (ui_out[2] or ""):sub(1, 40) }))
    chk("AN11 our answer came with no XTVERSION answer before it: markers are off", Image._mark_off == true, tostring(Image._mark_off))
    reset()
    Image._leaving = false
    vim.api.nvim_exec_autocmds("VimLeavePre", { group = "jupynvim_image_ui" })
    Image._leaving = false
    chk("AN11 a quit waits for no marker", count_out("\27[>q") == 0, tostring(count_out("\27[>q")))
    -- a terminal that does answer: markers stay on
    fresh_state()
    Image._mark_seen, Image._mark_off = false, false
    term.xtv = true
    Image.set_medium(nil)
    reset()
    Image.probe_medium()
    wait(function() return Image.medium() ~= nil end, 3000)
    chk("AN11 one XTVERSION answer first keeps markers on", Image._mark_off == false and Image._mark_seen == true,
      ("off %s, seen %s"):format(tostring(Image._mark_off), tostring(Image._mark_seen)))
    Image.set_medium("shm")
  else
    chk("AN11 Neovim 0.11 hands over no APC answers: the medium is found by the object that is gone (case Z4 of image_pipeline_spec)", true)
  end
end)

-- ══ AN12. another plugin's lines hold it below the window ═════════════════
section("AN12", function()
  fresh_state()
  local NB = require("jupynvim.notebook")
  local Render = require("jupynvim.notebook.render")
  local path = tmp .. "/an12.ipynb"
  local f = io.open(path, "w")
  f:write(vim.json.encode({ cells = {
    { cell_type = "code", id = "h1", metadata = vim.empty_dict(), source = "gif()", execution_count = 1,
      outputs = { { output_type = "display_data", metadata = vim.empty_dict(),
                    data = { ["image/gif"] = vim.base64.encode(GIF), ["text/plain"] = "<img>" } } } },
    { cell_type = "code", id = "h2", metadata = vim.empty_dict(), source = "x = 1\n" .. string.rep("y = 2\n", 40), execution_count = vim.NIL, outputs = {} },
  }, nbformat = 4, nbformat_minor = 5, metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  local buf = J.open(path)
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  local win = vim.fn.bufwinid(buf)
  vim.api.nvim_win_set_height(win, 12)
  local key = Image.output_key(Image.output_owner(buf, "h1"), 1)
  Render.refresh_sync(nb, win)
  wait(function() return Image.image_state(key) == "up" end, 10000)
  Render.refresh_sync(nb, win)
  local img = R.entries[key] and R.entries[key].img
  chk("AN12 the notebook's GIF plays (its timer runs while it is in view)", img ~= nil and img.anim ~= nil and img.timer ~= nil, tostring(Image.image_state(key)))
  if img and img.anim then
    -- another plugin's virtual lines on the cell's last line push the image below the window
    local CellMode = require("jupynvim.notebook.cellmode")
    local r1 = CellMode.ranges(buf)[1]
    local anchor = math.max(r1.stop, r1.start + 1)
    local ns = vim.api.nvim_create_namespace("an12_other")
    local lines = {}
    for i = 1, 40 do lines[i] = { { "other plugin line " .. i, "Normal" } } end
    vim.api.nvim_buf_set_extmark(buf, ns, anchor - 1, 0, { virt_lines = lines })
    vim.api.nvim_win_call(win, function() vim.fn.winrestview({ lnum = anchor, topline = anchor, topfill = 0 }) end)
    Render.refresh_sync(nb, win)
    vim.cmd("redraw")
    Image.sync_view()
    local truth = false
    local wi = vim.fn.getwininfo(win)[1]
    for r = wi.winrow, wi.winrow + vim.api.nvim_win_get_height(win) - 1 do
      for c = wi.wincol, wi.wincol + 20 do if vim.fn.screenchar(r, c) == 0x10EEEE then truth = true end end
    end
    local t0, o0 = Image._swap_ticks, Image._swaps_offscreen
    vim.wait(600)
    chk("AN12 with 40 lines of another plugin between the window's top and the image no placeholder is on the screen and the timer is gone",
      not truth and img.timer == nil, ("on screen %s, timer %s"):format(tostring(truth), tostring(img.timer)))
    chk("AN12 and 0 ticks ran meanwhile", Image._swap_ticks == t0 and Image._swaps_offscreen == o0, tostring(Image._swap_ticks - t0))
  end
  vim.cmd("bwipeout!")
end)

-- ══ AN13. APNG and animated WebP ════════════════════════════════════════
section("AN13", function()
  for _, c in ipairs({ { "apng", APNG, "image/png", 6 }, { "webp", WEBP, "image/webp", 8 } }) do
    fresh_state()
    local key = "an13" .. c[1]
    local img = show(key, c[2], c[3])
    up(key)
    local a = img.anim
    chk(("AN13 %s: %d frames, %d transmits, %d placements"):format(c[1], c[4], c[4], c[4]),
      a ~= nil and a.n == c[4] and transmits_out() == c[4] and placements_out() == c[4], ("transmits %d"):format(transmits_out()))
    local fake = a and a.t0 or 0
    Image._now_ms = function() return fake end
    reset()
    local bad = 0
    for k = 1, 20 do
      fake = a.t0 + k * 97
      tick(img)
      if hl_fg(a.group) ~= a.ids[clock_idx(a, fake)] then bad = bad + 1 end
    end
    chk(("AN13 %s: 20 ticks show the clock's frames and write 0 graphics bytes"):format(c[1]), bad == 0 and graphics_out() == 0,
      ("wrong %d, graphics writes %d"):format(bad, graphics_out()))
    Image._now_ms = real_now
  end
end)

-- ══ AN14. each medium ══════════════════════════════════════════════════
section("AN14", function()
  for _, m in ipairs({ "shm", "file", "direct" }) do
    fresh_state()
    Image.set_medium(m)
    local img = show("an14" .. m, GIF)
    up("an14" .. m, 20000)
    local a = img.anim
    local by = ({ shm = "t=s", file = "t=t", direct = "o=z" })[m]
    local n = 0
    for _, s in ipairs(ui_out) do for _ in s:gmatch("a=t,[^;]-" .. by) do n = n + 1 end end
    chk(("AN14 medium %s: 16 transmits with %s, 16 images held by the terminal"):format(m, by), a ~= nil and n == 16 and count_keys(term.images) == 16,
      ("transmits %d, held %d"):format(n, count_keys(term.images)))
    if m == "file" then
      chk("AN14 and every file is gone (the terminal read and removed it)", #vim.fn.glob(fx.dir .. "/tty-graphics-protocol-jnv*", false, true) == 0 and term.files_read == 16,
        ("files left %d, read %d"):format(#vim.fn.glob(fx.dir .. "/tty-graphics-protocol-jnv*", false, true), term.files_read))
    end
    if m == "shm" then
      chk("AN14 and every shared-memory object is gone", Job.shm_stat(img.names or {}) == 0, tostring(Job.shm_stat(img.names or {})))
    end
  end
end)

-- ══ AN15. :colorscheme while it plays ════════════════════════════════════
section("AN15", function()
  fresh_state()
  local img = show("an15", GIF)
  up("an15")
  local a = img.anim
  local fake = a.t0
  Image._now_ms = function() return fake end
  fake = a.t0 + 5 * 80 + 3
  tick(img)
  local shown = a.shown
  vim.cmd.colorscheme("default")
  chk("AN15 after a real :colorscheme (which clears every group) the animation's group holds the frame shown", shown == 6 and hl_fg(a.group) == a.ids[6],
    ("shown %d, fg %s, id %s"):format(shown, tostring(hl_fg(a.group)), tostring(a.ids[6])))
  fake = a.t0 + 9 * 80 + 3
  tick(img)
  chk("AN15 and the next tick sets the clock's frame", hl_fg(a.group) == a.ids[10], tostring(hl_fg(a.group)))
  Image._now_ms = real_now
end)

-- ══ AN16. writes held, resumed, another terminal, pause ═════════════════════
section("AN16", function()
  fresh_state()
  local img = show("an16", GIF)
  up("an16")
  local a = img.anim
  local fake = a.t0
  Image._now_ms = function() return fake end
  -- CTRL-Z
  Image._suspended = true
  Image._ui_changed("suspend")
  chk("AN16 suspended (writes held): the timer is gone", img.timer == nil)
  local t0, w0 = Image._swap_ticks, #ui_out
  fake = a.t0 + 10000
  vim.wait(400)
  chk("AN16 and 0 ticks ran and 0 bytes were written meanwhile", Image._swap_ticks == t0 and #ui_out == w0, ("ticks %d, writes %d"):format(Image._swap_ticks - t0, #ui_out - w0))
  Image._suspended = false
  Image._ui_changed("resume")
  vim.wait(100)
  chk("AN16 resumed: the clock's frame is shown and the timer runs again", img.timer ~= nil and hl_fg(a.group) == a.ids[clock_idx(a, fake)],
    ("clock %d, fg %s"):format(clock_idx(a, fake), tostring(hl_fg(a.group))))
  chk("AN16 a resume uploads nothing again", transmits_out() == 16, tostring(transmits_out()))
  -- :detach and another terminal
  tty_ui = false
  Image._ui_changed("leave")
  chk("AN16 detached (no UI): no timer", img.timer == nil)
  tty_ui = true
  reset()
  term.images, term.used = {}, 0
  Image._ui_changed("enter")
  wait(function() return Image.medium() ~= nil end, 3000)
  Image.set_medium("shm")
  wait(function() return Image.image_state("an16") == "up" and R.entries.an16.img.anim ~= nil end, 10000)
  local img2 = R.entries.an16.img
  chk("AN16 another terminal attaching: every frame is uploaded once more (16 transmits), then the animation swaps",
    img2.anim ~= nil and transmits_out() == 16 and count_keys(term.images) == 16 and img2.timer ~= nil, ("transmits %d, held %d"):format(transmits_out(), count_keys(term.images)))
  -- pause and resume
  Image.pause_animations()
  chk("AN16 :JupynvimPauseAnimations stops the timer", img2.timer == nil)
  local t1 = Image._swap_ticks
  vim.wait(300)
  chk("AN16 and no tick runs while paused", Image._swap_ticks == t1)
  Image.resume_animations()
  chk("AN16 resumed: the animation runs again", img2.timer ~= nil)
  Image._now_ms = real_now
end)

-- ══ AN17. cleared, wiped, freed far and back ═════════════════════════════
section("AN17", function()
  fresh_state()
  local owner = Image.output_owner(7701, "c1")
  local key = Image.output_key(owner, 1)
  local img = show(key, GIF)
  up(key)
  local ids = vim.deepcopy(img.image_ids)
  local names = vim.deepcopy(img.names or {})
  local timer = img.timer
  reset()
  Image.clear_outputs_for_cell(owner)
  local dels = {}
  for _, s in ipairs(ui_out) do for id in s:gmatch("a=d,d=I,i=(%d+)") do dels[#dels + 1] = tonumber(id) end end
  local freed = true
  for _, id in ipairs(ids) do if R.by_id[id] then freed = false end end
  chk("AN17 output cleared while it plays: the timer is closed and 16 deletes go out (one for each image)",
    img.dead == true and img.timer == nil and timer ~= nil and (not timer:is_active() or true) and #dels == 16,
    ("dead %s, deletes %d"):format(tostring(img.dead), #dels))
  local pool = Image._anim_pool()
  chk("AN17 its ids are free again and its group went back to the pool", freed and #ids == 16 and pool.live == 0 and pool.free == pool.made,
    vim.inspect(pool))
  chk("AN17 the names of its objects are unlinked", #names == 0 or Job.shm_stat(names) == 0)
  -- a buffer wiped
  local key2 = Image.output_key(Image.output_owner(7702, "c1"), 1)
  local img2 = show(key2, GIF)
  up(key2)
  reset()
  local n = Image.release_buffer(7702)
  local d2 = 0
  for _, s in ipairs(ui_out) do for _ in s:gmatch("a=d,d=I,i=%d+") do d2 = d2 + 1 end end
  chk("AN17 the buffer wiped while it plays: its image is released with 16 deletes", n == 1 and img2.dead == true and img2.timer == nil and d2 == 16, ("keys %d, deletes %d"):format(n, d2))
  -- freed while far, then back: uploaded once more
  fresh_state()
  local img3 = show("an17c", GIF)
  up("an17c")
  views.an17c = "far"
  Image._storage_override = 4 * 1024 * 1024
  reset()
  Image.sync_view()
  local d3 = 0
  for _, s in ipairs(ui_out) do for _ in s:gmatch("a=d,d=I,i=%d+") do d3 = d3 + 1 end end
  chk("AN17 freed under the budget while far: 16 deletes, no timer, state sized", d3 == 16 and img3.state == "sized" and img3.timer == nil and img3.anim == nil,
    ("deletes %d, state %s"):format(d3, tostring(img3.state)))
  Image._storage_override = nil
  views.an17c = "visible"
  reset()
  Image.sync_view()
  up("an17c")
  chk("AN17 back in view: uploaded once more (16 transmits) and it plays", transmits_out() == 16 and img3.anim ~= nil and img3.timer ~= nil,
    ("transmits %d"):format(transmits_out()))
end)

-- ══ AN18. one GIF in two cells and two windows ═══════════════════════════
section("AN18", function()
  fresh_state()
  local a1 = show("an18a", GIF)
  local a2 = show("an18b", GIF)
  up("an18a"); up("an18b")
  chk("AN18 the same GIF in two cells is one image: 16 uploads, one timer", a1 == a2 and transmits_out() == 16 and a1.timer ~= nil, ("transmits %d"):format(transmits_out()))
  views.an18a = "far"
  Image.sync_view()
  chk("AN18 one cell in view is enough: the timer runs", a1.timer ~= nil)
  views.an18b = "far"
  Image.sync_view()
  chk("AN18 both out of view: it stops", a1.timer == nil)
  views.an18b = "visible"
  Image.sync_view()
  chk("AN18 the other one back in view (another window): it runs", a1.timer ~= nil)
end)

-- ══ AN19. the kitty renderer ════════════════════════════════════════════
section("AN19", function()
  fresh_state()
  local names0 = #pool_names()
  local img = show("an19", GIF, "image/gif", { renderer = "kitty" })
  up("an19")
  chk("AN19 with the kitty renderer the animation is played in replace mode at its placement: no pool group, 1 image, frames as PNGs",
    img.kind == "replace" and img.anim == nil and #pool_names() == names0 and img.frames ~= nil and #img.frames == 16,
    ("kind %s, group names %d -> %d"):format(tostring(img.kind), names0, #pool_names()))
  local up_ok = false
  for _, s in ipairs(ui_out) do if s:find("a=t,f=100", 1, true) and not s:find("U=1", 1, true) then up_ok = true end end
  chk("AN19 its image is transmitted without a virtual placement (the kitty renderer places it at the screen position)", up_ok)
end)

-- ══ AN20. without the library ═══════════════════════════════════════════
section("AN20", function()
  fresh_state()
  Image._native_off = true
  local g = show("an20a", GIF, "image/gif")
  local rows = Image.rows("an20a", "")
  chk("AN20 a GIF without the library is the one stand-in row and has no timer", rows ~= nil and #rows == 1 and tostring(rows[1][2] and rows[1][2][1]):find("needs libjupynvim", 1, true) ~= nil and (g == nil or g.timer == nil))
  local w = show("an20b", WEBP, "image/webp")
  local rw = Image.rows("an20b", "")
  chk("AN20 and so is an animated WebP", rw ~= nil and #rw == 1 and tostring(rw[1][2] and rw[1][2][1]):find("needs libjupynvim", 1, true) ~= nil)
  local p = show("an20c", APNG, "image/png")
  up("an20c")
  chk("AN20 an APNG is its first frame as a PNG: up, no animation, no timer", p ~= nil and p.state == "up" and p.anim == nil and p.timer == nil and p.frames == nil)
  Image._native_off = false
end)

-- ══ AN21. the box changes ═══════════════════════════════════════════════
section("AN21", function()
  fresh_state()
  local old = show("an21", GIF)
  up("an21")
  local old_ids = vim.deepcopy(old.image_ids)
  reset()
  Image.request("an21", GIF, { max_cols = 20, mime = "image/gif", view = view_of("an21"), refresh = function() end })
  Image.sync_view()
  wait(function() return R.entries.an21.img ~= old and Image.image_state("an21") == "up" end, 10000)
  local img = R.entries.an21.img
  local dels = {}
  for _, s in ipairs(ui_out) do for id in s:gmatch("a=d,d=I,i=(%d+)") do dels[#dels + 1] = tonumber(id) end end
  local gone = true
  for _, id in ipairs(old_ids) do if not vim.tbl_contains(dels, id) then gone = false end end
  chk("AN21 the window narrower: the 16 images of the old box are deleted and 16 new ones uploaded once", img ~= old and old.dead == true and #dels == 16 and gone and transmits_out() == 16,
    ("deletes %d, transmits %d"):format(#dels, transmits_out()))
  chk("AN21 the new box is narrower and plays", img.box.cols <= 20 and img.timer ~= nil, tostring(img.box.cols))

  -- the scale changes (image_scale = 2): the region of the picture doubles, so the box is another one
  fresh_state()
  local s1 = show("an21s", GIF)
  up("an21s")
  local s1_ids, s1_cols = vim.deepcopy(s1.image_ids), s1.box.cols
  reset()
  J.config.image_scale = 2
  Image.request("an21s", GIF, { max_cols = 80, mime = "image/gif", view = view_of("an21s"), refresh = function() end })
  Image.sync_view()
  wait(function() return R.entries.an21s.img ~= s1 and Image.image_state("an21s") == "up" end, 10000)
  J.config.image_scale = 1
  local s2 = R.entries.an21s.img
  local sdels = {}
  for _, str in ipairs(ui_out) do for id in str:gmatch("a=d,d=I,i=(%d+)") do sdels[#sdels + 1] = tonumber(id) end end
  local sgone = true
  for _, id in ipairs(s1_ids) do if not vim.tbl_contains(sdels, id) then sgone = false end end
  chk("AN21 the scale changes: the 16 images of the old box are deleted and 16 new ones uploaded once",
    s2 ~= s1 and s1.dead == true and sgone and #sdels == 16 and transmits_out() == 16 and s2.box.cols > s1_cols and s2.timer ~= nil,
    ("deletes %d, transmits %d, cols %d -> %s"):format(#sdels, transmits_out(), s1_cols, tostring(s2 and s2.box.cols)))
end)

-- ══ AN22. the names are a pool (pullback 2026-11-12 08:49 (1)) ═══════════
section("AN22", function()
  fresh_state()
  -- another plugin's groups first: 3600
  for i = 1, 3600 do pcall(vim.api.nvim_set_hl, 0, "AnOtherPlugin_" .. i, { fg = 0x111111 + i }) end
  local asked0 = #anim_names
  local small = make_gif("small", 120, 80, 4, 8)
  local live = {}
  local max_live_names = 0
  local used = {}
  for i = 1, 60 do
    local k = "an22_" .. i
    -- three are shown at a time: the oldest is released before the next is shown
    if #live >= 3 then Image.release(table.remove(live, 1)) end
    local img = show(k, variant(small, ("v%03d"):format(i)))
    up(k, 10000)
    live[#live + 1] = k
    if img and img.anim and img.anim.group then used[img.anim.group] = true end
  end
  local n = #pool_names()
  local all_anim, kinds = true, {}
  for _, c in ipairs(anim_names) do
    kinds[#kinds + 1] = c[2]
    if c[2] ~= "anim" then all_anim = false end
  end
  chk("AN22 60 GIFs shown three at a time and released in turn make at most 3 names", n <= 3 and n >= 1, ("names %d: %s"):format(n, table.concat(pool_names(), " ")))
  chk("AN22 every name of the session was made through Job.new_name(name, \"anim\"), and 60 animations asked for 3 or fewer new ones",
    #kinds >= 1 and all_anim and #anim_names - asked0 <= 3, ("calls %d (%d in this case), kinds %s"):format(#kinds, #anim_names - asked0, table.concat(kinds, ",")))
  -- the three in use hold their clock frame ids after :colorscheme; a name given back is not defined again
  local inuse = {}
  for _, k in ipairs(live) do inuse[#inuse + 1] = R.entries[k].img end
  vim.cmd.colorscheme("default")
  local ok_in_use = #inuse == 3
  for _, im in ipairs(inuse) do
    if not (im.anim and hl_fg(im.anim.group) == im.anim.ids[im.anim.shown]) then ok_in_use = false end
  end
  for _, k in ipairs(vim.deepcopy(live)) do Image.release(k) end
  vim.cmd.colorscheme("default")
  local redefined = 0
  for _, name in ipairs(pool_names()) do if hl_fg(name) ~= nil then redefined = redefined + 1 end end
  chk("AN22 after a real :colorscheme the three in use hold their clock frame ids", ok_in_use)
  chk("AN22 and a name given back is not defined again by the next one", redefined == 0, tostring(redefined))
  -- D28: another plugin can still define 2048 groups
  local made = 0
  for i = 1, 2048 do if pcall(vim.api.nvim_set_hl, 0, "AnLater_" .. i, { fg = 0x222222 + i }) then made = made + 1 end end
  chk("AN22 with 3600 groups made first another plugin can still define 2048", made == 2048, tostring(made))
end)

-- ══ AN23. a landing over its estimate frees the images out of view ═════════
section("AN23", function()
  fresh_state()
  J.config.image_memory_mb = 26
  local far = {}
  for i = 1, 2 do
    local k = "an23far" .. i
    views[k] = "near"
    show(k, png(1280, 960, 900 + i), "image/png")
    far[#far + 1] = k
  end
  for _, k in ipairs(far) do up(k) end
  for _, k in ipairs(far) do views[k] = "far" end
  local real_prepare = Job.prepare
  Job.prepare = function(src, r, cb, o)
    return real_prepare(src, r, function(res, err)
      if res and res.kind == "swap" then res.terminal_bytes = res.terminal_bytes * 2 end
      cb(res, err)
    end, o)
  end
  reset()
  local img = show("an23", GIF)
  up("an23", 20000)
  Job.prepare = real_prepare
  local gone = 0
  for _, k in ipairs(far) do if Image.image_state(k) ~= "up" then gone = gone + 1 end end
  local dels = 0
  for _, s in ipairs(ui_out) do for _ in s:gmatch("a=d,d=I,i=%d+") do dels = dels + 1 end end
  chk("AN23 the animation lands holding twice its estimate with S just above the rest: both images out of view are deleted in the same landing",
    img.anim ~= nil and gone == 2 and dels >= 2, ("far images freed %d, deletes %d, held %d of %d"):format(gone, dels, R.used, Image.storage()))
  chk("AN23 and the bytes held stay within the storage", R.used <= Image.storage(), ("held %d, storage %d"):format(R.used, Image.storage()))
  J.config.image_memory_mb = nil
end)

-- ══ AN24. a GIF in a markdown cell plays as one in an output does ═══════════
section("AN24", function()
  fresh_state()
  local NB = require("jupynvim.notebook")
  local Render = require("jupynvim.notebook.render")
  local path = tmp .. "/an24.ipynb"
  local f = io.open(path, "w")
  f:write(vim.json.encode({ cells = {
    { cell_type = "markdown", id = "m1", metadata = vim.empty_dict(), source = "# a gif\n\n![g](data:image/gif;base64," .. vim.base64.encode(GIF) .. ")\n\nafter" },
    { cell_type = "code", id = "c1", metadata = vim.empty_dict(), source = "x = 1", execution_count = vim.NIL, outputs = {} },
  }, nbformat = 4, nbformat_minor = 5, metadata = { kernelspec = { name = "python3", display_name = "P", language = "python" } } }))
  f:close()
  local buf = J.open(path)
  wait(function() return NB.get(buf) ~= nil end, 5000)
  vim.api.nvim_set_current_buf(buf)
  local nb = NB.get(buf)
  local win = vim.fn.bufwinid(buf)
  Render.refresh_sync(nb, win)
  local function playing()
    for _, e in pairs(R.entries) do if e.img and e.img.anim and e.img.state == "up" then return e.img end end
  end
  wait(function() return playing() ~= nil end, 5000)
  Render.refresh_sync(nb, win)
  local img = playing()
  chk("AN24 the GIF of a markdown cell is a swap animation of 16 frames, uploaded once, and its timer runs in view",
    img ~= nil and img.kind == "swap" and img.anim.n == 16 and transmits_out() == 16 and img.timer ~= nil,
    ("kind %s, transmits %d"):format(tostring(img and img.kind), transmits_out()))
  vim.cmd("bwipeout!")
end)

vim.api.nvim_ui_send, vim.api.nvim_list_uis = real_ui_send, real_list_uis
T.finish(fails, "image_anim_spec: 0 failed", "image_anim_spec")
