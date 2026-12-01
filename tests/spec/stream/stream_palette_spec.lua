-- The palette's question for the terminal's background (lua/jupynvim/palette.lua)
-- asked while a gif frame is on its way to the terminal.
--
--   nvim --headless -u NONE -c "luafile tests/spec/stream/stream_palette_spec.lua" -c "cquit 3"
--
-- notebook/image.lua follows every gif frame with a status request (DSR), and
-- the terminal answers in order, so the answer of every frame still in flight
-- when the palette writes its question (OSC 11, then a DSR) comes before the
-- question's own answers. The palette's window, in which Neovim's own handler
-- for the background is away, must not take such an answer for the end of its
-- question: it would end the window, and the answer to the question, which
-- then reaches Neovim's handler, would set 'background' from the terminal's
-- colour (the user's :set background=light in a dark terminal undone). The
-- palette asks image.lua for a fence (status_fence) right before it writes.
--
-- The terminal is the stand-in of tests/spec/stream/stream_writer_spec.lua: nvim_list_uis
-- and nvim_ui_send are recorders, and the answers are TermResponse events fired
-- in the order a terminal gives them.
--
-- A  no gif: the question answered late is the palette's alone (control)
-- B  a frame in flight: its answer comes first, then the marker's, then the
--    question's own, 150 ms later and 20 ms later
-- C  the terminal needs longer than the question's limit to read the frames
-- D  markers off (a terminal that answers no XTVERSION): the status answers
--    owed are skipped
-- E  a reset of the books while the question waits ends the fence
-- F  asked with `always` (the palette's way): a marker is written with nothing in flight, the question's limit counts
--    from its answer however long the terminal needs for what came before, a marker not proved answered is not waited
--    for, markers off write none, and the status answers owed to an upload's segments are counted like the frames'
-- G  Neovim 0.11 (no nvim_ui_send): the marker goes through the editor's stderr (tty_write), also past an upload that is
--    open, and the palette's limit counts from its DCS answer; the question written to a real terminal whose queue is
--    full (EAGAIN, a short write) is not counted as written and arrives whole once the terminal reads, without the
--    editor waiting for it; on macOS (where the queue can be read) a question asked once Neovim has started while the
--    queue holds bytes, and its marker, wait until the terminal has read its queue and the screen is quiet (the UI
--    process writes a redraw in pieces, and anything written meanwhile lands inside one); one asked with the queue
--    empty, or as Neovim starts, goes at once
-- H  an upload in segments (Neovim 0.12) is in flight when the palette asks: its segments' status answers come before
--    the marker's, and the question's limit counts from the marker's

package.path = "./lua/?.lua;./lua/?/init.lua;./tests/lib/outputs/?.lua;" .. package.path

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.env.TERM = "xterm-kitty"
-- not inside tmux, whatever shell runs the spec (F sets it on purpose)
vim.env.TMUX, vim.env.JUPYNVIM_DISABLE_TMUX_PASSTHROUGH = nil, nil
vim.env.JUPYNVIM_TTY = tmp .. "/tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()

-- ── the simulated UI ────────────────────────────────────────────────────
local real_chan_send = vim.api.nvim_chan_send
local ui_out, chan_out = {}, {}
-- tty_ui: true, a terminal UI; "two", two terminal UIs; "gui", a UI
-- without a terminal; "tui", a terminal attached with nvim --remote-ui as
-- Neovim 0.11 lists it (its term_name, no stdout_tty) on channel tui_chan;
-- false, none
local tty_ui, ui_send_api, ui_send_throws = false, true, false
-- the stand-in terminal answers the marker (XTVERSION) at once, once per
-- terminal UI; checks of the marker itself turn this off
local auto_mark = true
local MARK, MARK_ANSWER = "\27[>q", "\27P>|spec"
local tui_chan = 10
local list_uis_n = 0
-- like the real calls, the recorders refuse to run in a fast event
local function no_fast(name)
  if vim.in_fast_event() then error("E5560: " .. name .. " must not be called in a fast event context") end
end
local function install()
  vim.api.nvim_ui_send = ui_send_api and function(s)
    no_fast("nvim_ui_send")
    if ui_send_throws then error("ui_send failed") end
    ui_out[#ui_out + 1] = s
    if s == MARK and auto_mark then
      for _ = 1, (tty_ui == "two" and 2 or 1) do
        vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = MARK_ANSWER } })
      end
    end
  end or nil
  vim.api.nvim_list_uis = function()
    no_fast("nvim_list_uis")
    list_uis_n = list_uis_n + 1
    if not tty_ui then return {} end
    if tty_ui == "tui" then
      return { { chan = tui_chan, stdout_tty = false, stdin_tty = false, term_name = "xterm-256color",
                 width = 80, height = 24 } }
    end
    if tty_ui == "two" then
      return { { chan = 1, stdout_tty = true, width = 80, height = 24 },
               { chan = 2, stdout_tty = true, width = 80, height = 24 } }
    end
    return { { chan = 1, stdout_tty = tty_ui == true, width = 80, height = 24 } }
  end
end
vim.api.nvim_chan_send = function(ch, s)
  no_fast("nvim_chan_send")
  if ch == vim.v.stderr then chan_out[#chan_out + 1] = s; return end
  return real_chan_send(ch, s)
end
-- what the module sees its stderr as: a terminal, as for every TUI editor,
-- whatever the spec's own stderr is (a pipe in tests/run_all.sh); "file"
-- for nvim --headless started with stderr on a file
local real_guess_handle = vim.uv.guess_handle
local stderr_kind = "tty"
vim.uv.guess_handle = function(fd)
  if fd == 2 then return stderr_kind end
  return real_guess_handle(fd)
end
install()
local function reset() ui_out, chan_out = {}, {} end

local png = require("png_fixture")
local PNG = vim.base64.encode(png(40, 30, 1))
local FA, FB = vim.base64.encode(png(40, 30, 2)), vim.base64.encode(png(40, 30, 3))
local GIF1 = "R0lGODlhAQABAIAAAP///wAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw=="

local Image = require("jupynvim.notebook.image")
-- This spec is about the palette's question beside the frames in flight: the
-- images take the path of a machine without the library (the PNG itself as f=100
-- base64), one image per key; the library path has image_pipeline_spec.
Image._native_off, Image._no_share = true, true
local function ui_changed() if Image._ui_changed then Image._ui_changed() end end
-- the image module's own autocmds and hooks: absent on a tree without them,
-- where the checks that need them must fail one by one, not stop the spec
local function fire(ev) pcall(vim.api.nvim_exec_autocmds, ev, { group = "jupynvim_image_ui" }) end
local function catch_up() if Image._catch_up then pcall(Image._catch_up) end end

-- a backend stand-in: records calls; the tty probe of a local attach fails
-- unless `local_ok`
local function fake_client(local_ok)
  local c = { job = 1, sync = {}, async = {} }
  function c:call_sync(m, p)
    self.sync[#self.sync + 1] = { m, p }
    if p and p.tty and not local_ok then return "no tty here" end
    return nil, {}
  end
  function c:call(m, p, cb)
    self.async[#self.async + 1] = { m, p }
    if cb then cb(nil, {}) end
  end
  return c
end
local function asked(list, method, field)
  for _, x in ipairs(list) do
    if x[1] == method and x[2] and x[2][field] then return true end
  end
  return false
end
-- the base64 payload of a kitty transmit (its chunks joined)
local function payload(s)
  local t = {}
  for body in (s or ""):gmatch("\27_G[^;\27]*;([^\27]*)\27\\") do t[#t + 1] = body end
  return table.concat(t)
end
-- what went out with nvim_ui_send: gif frames and transmits (a=t), and the
-- status requests (DSR) that follow a frame
local REQ = "\27[5n"
local function count(list, pred)
  local n = 0
  for _, s in ipairs(list) do if pred(s) then n = n + 1 end end
  return n
end
local function is_tx(s) return s:find("\27_Ga=t,", 1, true) == 1 end
local function is_req(s) return s == REQ end
local function frames_out() return count(ui_out, is_tx) end
local function first_tx() for _, s in ipairs(ui_out) do if is_tx(s) then return s end end end
-- the terminal answering one status request
local function answer() vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = "\27[0n" } }) end
-- the marker (XTVERSION, "\27[>q"): what went out of it, what went out
-- besides it, and the terminal answering it once
local function is_mark(s) return s == MARK end
local function marks_out() return count(ui_out, is_mark) end
local function nomark()
  local t = {}
  for _, s in ipairs(ui_out) do if s ~= MARK then t[#t + 1] = s end end
  return t
end
local function answer_mark()
  vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = MARK_ANSWER } })
end

-- The rest of I drives a gif by hand: its clock ticks once a minute, and
-- push(p, i) sends frame i now the way a scroll back into view does
-- (Image._catch_up), true when it went out.
local hand_n = 0
local function hand_gif(key, frames)
  -- the first frame is a real PNG (its box is read from the header); the
  -- frames the clock sends are the ones given
  hand_n = hand_n + 1
  Image.ensure_transmitted(key, vim.base64.encode(require("png_fixture")(40, 30, 600 + hand_n)), function() end, { renderer = "placeholder" })
  local p = Image._placements[key]
  pcall(Image.set_visible_probe, key, function() return true end)
  if p then
    p.frames, p.delays = frames, {}
    for i = 1, #frames do p.delays[i] = 60000 end
  end
  Image.resume_animations()
  return p
end
local function push(p, idx)
  if not p then return false end
  local n0 = Image._frames_sent or 0
  p.frame_idx, p.stale = idx, true
  catch_up()
  return (Image._frames_sent or 0) > n0
end
local function acks_n() return Image._acks_info and Image._acks_info().n or -1 end

-- ── the palette, with Neovim's own handler for the background standing by ──
local OSC11 = "\27]11;rgb:ffff/ffff/ffff"
local DSR_ANSWER = "\27[0n"
local nv_calls = {}
local function nvim_tty_handler()
  local g = vim.api.nvim_create_augroup("nvim.tty", { clear = true })
  vim.api.nvim_create_autocmd("TermResponse", { group = g,
    desc = "Update the value of 'background' automatically based on the terminal emulator's background color",
    callback = function(ev)
      local s = type(ev.data) == "table" and ev.data.sequence or ev.data
      if type(s) == "string" and s:find("^\27%]11;") then nv_calls[#nv_calls + 1] = s end
    end })
end
local function tr(s) vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = s } }) end

tty_ui = true; install(); ui_changed()
Image.attach(fake_client(false), vim.env.JUPYNVIM_TTY)
Image._remote_mode = true
Image._mark_seen = true
auto_mark = false

-- run(opts): the palette asks (Normal has no background, the terminal's is not known yet) with one gif
-- frame in flight; the terminal's answers come in the order it gives them. Returns what happened.
local function run(o)
  nv_calls = {}
  nvim_tty_handler()
  package.loaded["jupynvim.palette"] = nil
  local P = require("jupynvim.palette")
  P._started = function() return true end
  P._msgs_waiting = function() return false end
  P._osc_timeout_ms = o.timeout or 1000
  P._grace_ms = 100
  local sent_q = {}
  if o.v011 then
    -- Neovim 0.11 writes the question to its own stdout, which is not this spec's to write to: a recorder that also says
    -- how much the editor's stderr had been given when the question went (the marker is in front of it or not)
    P._has_tty_ui = function() return true end
    P._send = function(s) sent_q[#sent_q + 1] = { s, #chan_out }; return 1 end
  end
  vim.api.nvim_set_hl(0, "Normal", {})
  ui_changed(); reset()
  Image._mark_off = o.mark_off or false
  local p
  if o.frames then
    local F = {}
    for i = 1, 3 do F[i] = vim.base64.encode(png(40, 30, 700 + i)) end
    p = hand_gif("pal_gif", F)
    if not o.mark_off then
      push(p, 1); answer_mark()                -- the marker is answered, frame 1 and its DSR are out
    else
      push(p, 1)
    end
    if o.two_frames then push(p, 2) end
  end
  local inflight = acks_n()
  local f0 = P._stats.fallbacks
  local m0 = marks_out() + count(chan_out, is_mark)
  local n0 = #ui_out
  if o.unproven then Image._mark_seen = false end
  P.setup({})                                  -- asks OSC 11 and DSR
  Image._mark_seen = true
  local asked = P._stats.queries
  local fence_marker = marks_out() + count(chan_out, is_mark) - m0
  -- the order the writes went out in: the marker is before the question
  local pos_mark, pos_q
  for i = n0 + 1, #ui_out do
    local x = ui_out[i]
    if x == MARK then pos_mark = pos_mark or i end
    if x:find("\27]11;?", 1, true) then pos_q = pos_q or i end
  end
  for _, step in ipairs(o.steps) do
    if type(step) == "number" then vim.wait(step) else tr(step) end
  end
  vim.wait(o.settle or 250)
  local info = P.info and P.info() or {}
  local r = { inflight = inflight, queries = asked, fallbacks = P._stats.fallbacks - f0, nv = #nv_calls,
              fence_marker = fence_marker, marker_first = pos_mark and pos_q and pos_mark < pos_q,
              answers = P._stats.answers, reason = info.reason,
              -- (0.11) the marker was in the editor's stderr when the question was written
              marker_first_tty = sent_q[1] ~= nil and sent_q[1][2] >= 1 and chan_out[1] == MARK }
  if p then Image.clear_for_cell("pal_gif") end
  pcall(vim.api.nvim_del_augroup_by_name, "jupynvim_palette")
  return r
end

-- A: no gif in flight, the terminal not (yet) seen to answer XTVERSION: the marker is written for the next question and
-- not waited for, so the question answered late is the palette's alone, as before `always` (control)
do
  local r = run({ unproven = true, steps = { 150, OSC11, DSR_ANSWER } })
  chk("A with no gif frame in flight and no XTVERSION answer seen yet the question answered 150 ms late is the palette's alone: Neovim's handler gets nothing, no fallback, and the marker (written for the next question) is not waited for",
    r.queries == 1 and r.nv == 0 and r.fallbacks == 0 and r.fence_marker == 1,
    vim.inspect(r))
end
-- B: a frame in flight, the order of a terminal: the frame's status answer, the marker's answer, then the question's
do
  local r = run({ frames = true, steps = { DSR_ANSWER, 150, MARK_ANSWER, 5, OSC11, DSR_ANSWER } })
  chk("B a gif frame in flight: its status answer comes before the question's, the question's own OSC 11 answer 150 ms behind it does not reach Neovim's handler, and no fallback",
    r.inflight == 1 and r.queries == 1 and r.nv == 0 and r.fallbacks == 0 and r.fence_marker == 1 and r.marker_first,
    vim.inspect(r))
  local r2 = run({ frames = true, steps = { DSR_ANSWER, 20, MARK_ANSWER, 5, OSC11, DSR_ANSWER } })
  chk("B ...with the question's answer 20 ms behind it: the same", r2.nv == 0 and r2.fallbacks == 0 and r2.fence_marker == 1,
    vim.inspect(r2))
  local r3 = run({ frames = true, two_frames = true, steps = { DSR_ANSWER, DSR_ANSWER, 150, MARK_ANSWER, 5, OSC11, DSR_ANSWER } })
  chk("B ...two frames in flight: the same", r3.inflight == 2 and r3.nv == 0 and r3.fallbacks == 0 and r3.fence_marker == 1,
    vim.inspect(r3))
end
-- B4: ...and with no XTVERSION answer seen yet (the first gif of a session): requests in flight still fence the question
do
  local r = run({ frames = true, unproven = true, steps = { DSR_ANSWER, 150, MARK_ANSWER, 5, OSC11, DSR_ANSWER } })
  chk("B4 a gif frame in flight and no XTVERSION answer seen yet: the question is still fenced by a marker (the frame's answer is not taken for the question's), as without `always`",
    r.inflight == 1 and r.fence_marker == 1 and r.marker_first and r.nv == 0 and r.fallbacks == 0, vim.inspect(r))
end
-- C: the terminal reads the frames longer than the question's limit
do
  local r = run({ frames = true, timeout = 150, steps = { 400, DSR_ANSWER, MARK_ANSWER, 5, OSC11, DSR_ANSWER } })
  chk("C the terminal needs longer than the question's limit to read the frames in flight: the question is still the palette's when its answers come",
    r.nv == 0 and r.fallbacks == 0 and r.answers == 1, vim.inspect(r))
end
-- D: markers off
do
  local r = run({ frames = true, mark_off = true, two_frames = true, steps = { DSR_ANSWER, DSR_ANSWER, 150, OSC11, DSR_ANSWER } })
  chk("D markers off: the status answers owed to the frames are skipped, the next ones are the palette's",
    r.inflight == 2 and r.fence_marker == 0 and r.nv == 0 and r.fallbacks == 0, vim.inspect(r))
  Image._mark_off = false
end
-- E: a reset of the books (a UI attached) while the question waits ends the fence: the question is not held back for good
do
  nv_calls = {}
  nvim_tty_handler()
  package.loaded["jupynvim.palette"] = nil
  local P = require("jupynvim.palette")
  P._started = function() return true end
  P._msgs_waiting = function() return false end
  P._osc_timeout_ms = 1000
  vim.api.nvim_set_hl(0, "Normal", {})
  ui_changed(); reset()
  local F = {}
  for i = 1, 3 do F[i] = vim.base64.encode(png(40, 30, 720 + i)) end
  local p = hand_gif("pal_gif_e", F)
  push(p, 1); answer_mark()
  P.setup({})
  ui_changed()                                 -- the books are reset: the marker is forgotten
  tr(DSR_ANSWER)                               -- (the forgotten frame's answer, taken as the question's: the old behavior)
  tr(OSC11); tr(DSR_ANSWER)
  vim.wait(250)
  chk("E a reset of the books while the question waits passes the fence: the question's own answers still end it",
    #vim.api.nvim_get_autocmds({ group = "nvim.tty", event = "TermResponse" }) == 1 and P._stats.answers == 1 and #nv_calls == 0,
    tostring(#vim.api.nvim_get_autocmds({ group = "nvim.tty", event = "TermResponse" })) .. " " .. tostring(P._stats.answers) .. " " .. #nv_calls)
  Image.clear_for_cell("pal_gif_e")
  pcall(vim.api.nvim_del_augroup_by_name, "jupynvim_palette")
end

-- F: asked with `always` (what the palette does), nothing in flight
local R = Image._registry
-- the escapes of an upload of `n` chunks of 4096 bytes (about 4 KB each) of image `id`, as the library makes them
local function chunk_stream(id, n)
  local parts = {}
  for i = 1, n do
    local head = i == 1 and ("a=t,f=100,i=%d,q=2,m=%d"):format(id, n > 1 and 1 or 0) or (i == n and "m=0" or "m=1")
    parts[#parts + 1] = "\27_G" .. head .. ";" .. string.rep("A", 4096) .. "\27\\"
  end
  return table.concat(parts)
end
local function marker_count() return marks_out() + count(chan_out, is_mark) end
-- clean books: a marker in flight when they were reset leaves a note (flight_note) until a marker is answered
local function settle_books()
  Image._mark_off = false; Image._mark_seen = true
  ui_changed()
  local _ = Image.status_fence({ always = true })
  answer_mark()
  ui_changed(); reset()
end
do
  settle_books()
  local p0, o0 = Image.status_fence()
  chk("F1 without opts, with nothing in flight, the fence is passed at once and nothing is written",
    p0() and o0 == 0 and marker_count() == 0, vim.inspect({ passed = p0(), owed = o0, ui = ui_out }))
  local passed, owed = Image.status_fence({ always = true })
  chk("F2 always, nothing in flight, the terminal known to answer XTVERSION: a marker is written, and `passed` holds until its answer",
    marker_count() == 1 and not passed() and owed == 0, vim.inspect({ n = marker_count(), passed = passed(), owed = owed }))
  local again = Image.status_fence({ always = true })
  chk("F3 a second call while the marker is on its way uses it and writes no other", marker_count() == 1 and not again(), tostring(marker_count()))
  answer_mark()
  chk("F4 the marker's answer passes the fence, and the next call writes another marker",
    passed() and again() and select(1, Image.status_fence({ always = true })) ~= nil and marker_count() == 2, tostring(marker_count()))
  answer_mark()
  -- the terminal not seen to answer XTVERSION: the question is asked as before, and the request for the terminal's name
  -- goes in front of it once, outside the books (nothing waits for it, not even the editor at quit)
  settle_books(); reset(); Image._mark_seen = false
  local pu = Image.status_fence({ always = true })
  local pu2 = Image.status_fence({ always = true })
  chk("F5 no XTVERSION answer seen yet: the request for the terminal's name is written once, the fence is passed at once, and the books hold nothing for it (a terminal that never answers it holds neither the question nor the quit)",
    marker_count() == 1 and pu() and pu2() and Image._acks_info().mark == 0 and Image._acks_info().n == 0,
    vim.inspect({ n = marker_count(), a = pu(), b = pu2(), info = Image._acks_info() }))
  answer_mark()
  chk("F6 once an answer was seen, the next question is fenced by its own marker",
    Image._mark_seen == true and (function() local pf = Image.status_fence({ always = true }); return marker_count() == 2 and not pf() and Image._acks_info().mark == 1 end)(),
    tostring(marker_count()))
  answer_mark()
  -- a new terminal (a UI change) asks again
  ui_changed(); reset(); Image._mark_seen = false
  local _ = Image.status_fence({ always = true })
  chk("F6b a UI change starts over: the request for the terminal's name is written again", marker_count() == 1, tostring(marker_count()))
  answer_mark()
  -- markers off (given up with none ever answered): nothing is written
  ui_changed(); reset(); Image._mark_off = true; Image._mark_seen = false
  local po, oo = Image.status_fence({ always = true })
  chk("F7 markers off: always writes nothing and the fence is passed at once", marker_count() == 0 and po() and oo == 0, tostring(marker_count()))
  Image._mark_off = false; Image._mark_seen = true
  -- no terminal UI (headless): nothing is written
  tty_ui = false; ui_changed(); reset()
  local pn = Image.status_fence({ always = true })
  chk("F8 with no terminal UI nothing is written and the fence is passed", marker_count() == 0 and pn(), tostring(marker_count()))
  tty_ui = true; ui_changed(); reset()
  -- the backend writes the escapes itself (local mode, a headless editor with a tty): nothing is written from here
  Image._remote_mode = false
  local pb = Image.status_fence({ always = true })
  chk("F8b with the backend writing the escapes itself (local mode) nothing is written from the editor and the fence is passed",
    marker_count() == 0 and pb(), tostring(marker_count()))
  Image._remote_mode = true
  -- the limit counts from the marker's answer: a terminal that needs 400 ms (the limit is 150) to read what came before
  local r = run({ timeout = 150, steps = { 400, MARK_ANSWER, 5, OSC11, DSR_ANSWER } })
  chk("F9 nothing in flight: the terminal reads what was written before the question for longer than its limit, and the question's answers after the marker's are still the palette's (no fallback, Neovim's handler gets nothing)",
    r.queries == 1 and r.fence_marker == 1 and r.marker_first and r.nv == 0 and r.fallbacks == 0 and r.answers == 1, vim.inspect(r))
  local r2 = run({ timeout = 150, steps = { 400, MARK_ANSWER, 5, OSC11, DSR_ANSWER }, unproven = true })
  chk("F10 ...but with no XTVERSION answer seen the limit counts from the write (the status quo): the question is given up at its limit",
    r2.fallbacks == 1 or r2.nv == 1, vim.inspect(r2))
  -- the DSR answers owed to an upload's segments: counted like the frames'
  ui_changed(); reset(); Image._mark_off = true
  R.up.note_sent(60000); R.up.note_sent(60000)
  local pm, om = Image.status_fence({ always = true })
  chk("F11 markers off: the status answers owed to the segments of an upload in flight are counted as owed, like the frames'",
    pm() and om == 2 and marker_count() == 0, vim.inspect({ owed = om, n = marker_count() }))
  Image._mark_off = false
  ui_changed(); reset()
  R.up.note_sent(60000); R.up.note_sent(60000)
  local pk, ok2 = Image.status_fence({ always = true })
  tr(DSR_ANSWER); tr(DSR_ANSWER)
  local before = pk()
  answer_mark()
  chk("F12 markers on: with an upload's requests in flight a marker is written, the segments' status answers before it do not pass the fence, and its answer does (and settles the upload's book)",
    marker_count() == 1 and ok2 == 0 and not before and pk() and Image._acks_info().up.n == 0,
    vim.inspect({ n = marker_count(), before = before, after = pk(), up = Image._acks_info().up }))
  ui_changed(); reset()
end

-- G: Neovim 0.11 has no nvim_ui_send: nothing is paced, so no marker is written for the frames; the fence's marker goes
-- through the editor's stderr (tty_write), raw, and its answer is a DCS that TermResponse is handed
do
  ui_send_api = false; install(); ui_changed(); reset()
  Image._mark_off = false; Image._mark_seen = true
  local p0, o0 = Image.status_fence()
  chk("G1 Neovim 0.11, no opts: nothing is written and the fence is passed (nothing is paced)",
    p0() and o0 == 0 and #chan_out == 0 and #ui_out == 0, vim.inspect({ chan = chan_out, ui = ui_out }))
  local passed = Image.status_fence({ always = true })
  chk("G2 always: the marker goes through the editor's stderr, raw (an XTVERSION request) and once, and `passed` holds until its answer",
    count(chan_out, is_mark) == 1 and #chan_out == 1 and #ui_out == 0 and not passed(), vim.inspect({ chan = chan_out, ui = ui_out }))
  answer_mark()
  chk("G3 the DCS answer passes the fence", passed())
  settle_books(); reset(); Image._mark_seen = false
  local pu = Image.status_fence({ always = true })
  chk("G4 no XTVERSION answer seen: the request for the terminal's name is written (through stderr), not waited for, and not in the books",
    count(chan_out, is_mark) == 1 and pu() and Image._acks_info().mark == 0, vim.inspect({ chan = chan_out, info = Image._acks_info() }))
  answer_mark()
  Image._mark_seen = true
  -- tmux: the marker is raw (tmux answers it)
  -- the palette: the marker is in the editor's stderr before the question, the limit counts from its answer
  local r = run({ v011 = true, timeout = 150, steps = { 400, MARK_ANSWER, 5, OSC11 } })
  chk("G5 the palette asks on Neovim 0.11: the marker is written first, the terminal needs 400 ms (the limit is 150) to read what was written before, and the question is still answered in its limit (no fallback, Neovim's handler gets nothing)",
    r.queries == 1 and r.fence_marker == 1 and r.marker_first_tty and r.nv == 0 and r.fallbacks == 0 and r.answers == 1, vim.inspect(r))
  -- an upload that is open (16 KB pieces, one a turn of the main loop): the marker goes at once, not after its last piece
  ui_changed(); reset()
  local U = R.up
  local bytes, job = chunk_stream(901, 40), {}
  local function drive()
    for _ = 1, 400 do
      local r = U.send_slow({}, bytes, job)
      if r ~= nil then return r end
      vim.wait(5)
    end
  end
  local r0 = U.send_slow({}, bytes, job)
  local pieces0 = #chan_out
  local open = Image._acks_info().up.open
  local pk = Image.status_fence({ always = true })
  chk("G6 an upload that is open (16 KB pieces, one a turn of the main loop): the marker is written at once, between its pieces, and not after the last one",
    r0 == nil and open and count(chan_out, is_mark) == 1 and chan_out[pieces0 + 1] == MARK and not pk() and #U.after == 0,
    vim.inspect({ r0 = r0, open = open, pieces = pieces0, marks = count(chan_out, is_mark), waiting = #U.after }))
  answer_mark()
  local done = drive()
  local sent = {}
  for _, x in ipairs(chan_out) do if x:find("\27_G", 1, true) == 1 then sent[#sent + 1] = x end end
  chk("G7 the upload that was open goes on after the marker and ends whole (nothing was cut or closed)",
    done == true and not Image._acks_info().up.open and table.concat(sent) == bytes, vim.inspect({ done = done, pieces = #sent }))
  ui_changed(); reset()

  -- G8 to G10: the question written to a real terminal whose output queue is full. Under a terminal UI the editor's
  -- stdout and stderr are the terminal, one open file the UI process made non-blocking, and its queue is small (1 KB on
  -- macOS, about 20 KB on Linux); a write while the terminal has not read it takes part of the question or none of it.
  -- Here the editor's fd 1 and fd 2 are a pty for the moment (its slave, non-blocking), the spec reads its master as
  -- the terminal does, and the real writer (M._send) writes to it. Nothing is printed while the pty is in place.
  local QUERY = "\27]11;?\7\27[5n"
  local ffi = require("ffi")
  pcall(ffi.cdef, [[
    int openpty(int *amaster, int *aslave, char *name, void *termp, void *winp);
    int dup(int fd);
    int dup2(int fd, int fd2);
    int close(int fd);
    int fcntl(int fd, int cmd, ...);
    long read(int fd, void *buf, unsigned long n);
  ]])
  local O_NONBLOCK = jit.os == "OSX" and 0x0004 or 0x0800
  local MAC = jit.os == "OSX"
  -- the pty: t.fill() writes until its queue is full (the bytes written), t.read(max) reads what the terminal has
  -- (all of it, or at most max bytes) and returns everything read so far, t.close() puts fd 1 and fd 2 back
  local function pty_open()
    local m, s = ffi.new("int[1]"), ffi.new("int[1]")
    if ffi.C.openpty(m, s, nil, nil, nil) ~= 0 then return nil end
    local t = { m = m[0], s = s[0], got = {} }
    for _, fd in ipairs({ t.m, t.s }) do
      ffi.C.fcntl(fd, 4, ffi.cast("int", bit.bor(ffi.C.fcntl(fd, 3), O_NONBLOCK)))
    end
    t.nonblock = bit.band(ffi.C.fcntl(t.s, 3), O_NONBLOCK) ~= 0
    t.saved1, t.saved2 = ffi.C.dup(1), ffi.C.dup(2)
    ffi.C.dup2(t.s, 1)
    ffi.C.dup2(t.s, 2)
    local buf = ffi.new("char[4096]")
    function t.read(max)
      while true do
        local n = tonumber(ffi.C.read(t.m, buf, max or 4096))
        if n <= 0 then break end
        t.got[#t.got + 1] = ffi.string(buf, n)
        if max then break end
      end
      return table.concat(t.got)
    end
    function t.fill()
      local n, chunk = 0, ("."):rep(64)
      while true do
        local k = vim.uv.fs_write(1, chunk)
        if type(k) ~= "number" then break end
        n = n + k
        if k < #chunk then break end
      end
      return n
    end
    function t.close()
      ffi.C.dup2(t.saved1, 1)
      ffi.C.dup2(t.saved2, 2)
      for _, fd in ipairs({ t.saved1, t.saved2, t.s, t.m }) do ffi.C.close(fd) end
    end
    return t
  end
  -- run fn(t) with the pty in place; what it returns, or the error it raised (the pty is always put back)
  local function with_pty(fn)
    local t = pty_open()
    if not t then return { err = "openpty failed" } end
    local ok, r = pcall(fn, t)
    t.close()
    if not ok then return { err = tostring(r) } end
    return r
  end
  -- a palette of its own on Neovim 0.11 (the writer is the editor's stdout), whose view of the terminal's queue is
  -- `outq` (nil: a system that cannot read it, as Linux, so nothing waits for room); REAL_OUTQ: the module's own
  -- (real_outq: what it reads, nil on a tree that has none)
  local REAL_OUTQ
  local function real_outq() return REAL_OUTQ and REAL_OUTQ() end
  local function fresh011(outq)
    ui_changed(); reset()
    nv_calls = {}
    nvim_tty_handler()
    package.loaded["jupynvim.palette"] = nil
    local P = require("jupynvim.palette")
    REAL_OUTQ = REAL_OUTQ or P._outq
    P._started = function() return true end
    P._msgs_waiting = function() return false end
    P._osc_timeout_ms, P._grace_ms = 1000, 100
    P._outq = outq
    vim.api.nvim_set_hl(0, "Normal", {})
    Image._mark_off, Image._mark_seen = false, true
    return P
  end
  local function done011(P)
    P._set_terminal_bg("#222436")
    vim.wait(50)
    pcall(vim.api.nvim_del_augroup_by_name, "jupynvim_palette")
    settle_books(); ui_changed(); reset()
  end

  -- G8: the queue full (EAGAIN): nothing of the question goes, and it is kept
  local P = fresh011(function() return nil end)
  local r = with_pty(function(t)
    local n = t.fill()
    -- (the queue as the product reads it: the real TIOCOUTQ on macOS, nil elsewhere)
    local q_full = real_outq()
    local t0 = vim.uv.hrtime()
    local w, held = P._send(QUERY)
    local took = (vim.uv.hrtime() - t0) / 1e6
    local before = t.read()
    vim.wait(2000, function() return t.read():find(QUERY, 1, true) ~= nil end, 10)
    vim.wait(100)
    return { nonblock = t.nonblock, n = n, q_full = q_full, q_empty = real_outq(), w = w, held = held, took = took,
             early = #before - n, got = t.read() }
  end)
  local want = r.n and (("."):rep(r.n) .. QUERY)
  chk("G8 Neovim 0.11, the terminal's queue full (a write takes nothing, EAGAIN): the question is not counted as written (held), nothing of it is lost and the editor does not wait; once the terminal reads, it arrives whole and once, after what was written before it",
    r.nonblock and r.n and r.n > 0 and r.w == 1 and r.held == true and r.took < 50 and r.early == 0 and r.got == want,
    vim.inspect({ err = r.err, nonblock = r.nonblock, filled = r.n, w = r.w, held = r.held, took = r.took, early = r.early,
                  tail = r.got and r.got:sub(-24), want_len = want and #want, got_len = r.got and #r.got }))
  chk("G8b the queue is read where the system can tell (macOS: TIOCOUTQ, the bytes the terminal has not read; Linux: none, a pty answers 0, so no question waits there)",
    (MAC and r.q_full == r.n and r.q_empty == 0) or (not MAC and r.q_full == nil and r.q_empty == nil),
    vim.inspect({ os = jit.os, filled = r.n, full = r.q_full, empty = r.q_empty }))

  -- G9: a short write (macOS: room for 5 bytes of the question's 14), and a second question while its rest waits
  r = with_pty(function(t)
    local n = t.fill()
    local room = t.read(5)
    local w, held = P._send(QUERY)
    local q_after = real_outq()
    local w2, held2 = P._send(QUERY)
    vim.wait(2000, function() local g = t.read(); return g:sub(-#QUERY * 2) == QUERY .. QUERY end, 10)
    vim.wait(100)
    return { n = n, room = #room, w = w, held = held, w2 = w2, held2 = held2, q_after = q_after, got = t.read() }
  end)
  want = r.n and (("."):rep(r.n) .. QUERY .. QUERY)
  -- (Linux frees a pty's room in chunks, so there the first write may take all, part or none of the question)
  chk("G9 a short write (the terminal had room for part of the question; on macOS exactly 5 of its 14 bytes, the queue full again after it): the rest is kept and written once the terminal reads, and a question written meanwhile goes behind it; each arrives whole and once",
    r.n and r.w == 1 and r.w2 == 1 and r.got == want and (r.held ~= true or r.held2 == true)
      and (not MAC or (r.room == 5 and r.q_after == r.n and r.held == true)),
    vim.inspect({ err = r.err, filled = r.n, room = r.room, w = r.w, held = r.held, w2 = r.w2, held2 = r.held2,
                  tail = r.got and r.got:sub(-32), got_len = r.got and #r.got, want_len = want and #want }))
  done011(P)

  -- G10: through the palette, on a system that cannot read the queue (nothing waits for room): asked while the
  -- terminal is busy (the queue full), and the terminal reads 400 ms later (the limit is 300): the marker (on the
  -- editor's stderr, recorded) is answered, the question reaches the terminal and its answer is the palette's
  local function busy_terminal(mark_off)
    P = fresh011(function() return nil end)
    P._osc_timeout_ms = 300
    Image._mark_off = mark_off
    local out = with_pty(function(t)
      t.fill()
      P.setup({})
      local asked, held = P._stats.queries, P._stats.held
      vim.wait(mark_off and 600 or 400)
      t.read()
      if not mark_off then answer_mark() end
      local seen = vim.wait(1000, function() return t.read():find(QUERY, 1, true) ~= nil end, 10)
      if seen then tr(OSC11); tr(DSR_ANSWER) end
      vim.wait(250)
      local tk
      vim.wait(3000, function() tk = P.get(); return tk ~= nil end, 10)
      return { asked = asked, held = held, seen = seen, fallbacks = P._stats.fallbacks, answers = P._stats.answers,
               nv = #nv_calls, canvas = tk and tk.canvas, reason = P.info().reason }
    end)
    Image._mark_off = false
    done011(P)
    return out
  end
  r = busy_terminal(false)
  chk("G10 the palette asks while the terminal is busy (its queue full): the question is held, not lost; the terminal reads 400 ms later (the limit is 300), the marker is answered, the question reaches it, and its answer is the palette's (no fallback, Neovim's handler gets nothing, the canvas is the terminal's)",
    r.asked == 1 and r.held == 1 and r.seen and r.fallbacks == 0 and r.answers == 1 and r.nv == 0 and r.canvas == "#ffffff",
    vim.inspect(r))
  r = busy_terminal(true)
  chk("G10b ...with no marker (a terminal that answers no XTVERSION) and the terminal reading 600 ms later: the question's limit counts again from when its rest was written, so its answer is still the palette's",
    r.asked == 1 and r.held == 1 and r.seen and r.fallbacks == 0 and r.answers == 1 and r.nv == 0 and r.canvas == "#ffffff",
    vim.inspect(r))

  -- G11 to G18 (macOS): the question beside the UI process. The UI process writes a redraw in pieces as the terminal
  -- reads it, each piece stopped wherever the queue was full; what the editor writes meanwhile lands inside the
  -- redraw. Where the queue can be read a question asked once Neovim has started (here the user's change of
  -- 'background', which asks again: the terminal's colour is known) while the queue holds bytes the terminal has not
  -- read, and the fence's marker before it, wait until it was empty at every look for M._drain_ms and no redraw started
  -- for M._quiet_ms. The palette's view of the queue is `q`, and the writer records (the real one writes to the
  -- editor's stdout).
  local q, sent = 1024, {}
  local function questions() return #sent end
  local function fresh_room()
    P = fresh011(function() return q end)
    sent = {}
    P._drain_ms, P._drain_poll_ms, P._quiet_ms = 60, 10, 150
    P._send = function(s) sent[#sent + 1] = { s, #chan_out }; return 1 end
    return P
  end
  local function handlers() return #vim.api.nvim_get_autocmds({ group = "nvim.tty", event = "TermResponse" }) end
  -- (a tree before the wait has no such seam: its checks fail one by one)
  local function asking(p) return p._asking ~= nil and p._asking() end
  -- the user's :set background=light after start-up, the terminal's colour known from an earlier answer
  local function ask_change()
    P._set_terminal_bg("#101010")
    P.setup({})
    P._on_option_background("dark", "light")
  end

  q = 1024
  fresh_room()
  ask_change()                                 -- asks: 1 KB the UI process wrote is not read yet
  vim.wait(300)
  P.get()                                      -- a consumer asks meanwhile
  vim.wait(50)
  chk("G11 the terminal's queue not empty (1 KB the UI process wrote, not read yet): neither the marker nor the question is written, the question is in flight for everyone who asks (P.get() asks no second one) and Neovim's handler stays",
    #chan_out == 0 and questions() == 0 and asking(P) and P._stats.queries == 0 and (P._stats.rooms or 0) == 1 and handlers() == 1,
    vim.inspect({ chan = chan_out, sent = sent, rooms = P._stats.rooms, queries = P._stats.queries }))
  -- the queue empties and fills by turns, as while the UI process goes on writing the redraw
  local turn = 0
  P._outq = function() turn = turn + 1; return turn % 3 == 0 and 1024 or 0 end
  vim.wait(300)
  chk("G12 the queue empty at some looks and full at others (the UI process still writing): not written", #chan_out == 0 and questions() == 0,
    vim.inspect({ chan = chan_out, sent = sent }))
  P._outq = function() return 0 end
  for _ = 1, 20 do if P._note_redraw then P._note_redraw() end; vim.wait(10) end
  chk("G13 the queue empty but the screen redrawing all the while: not written", #chan_out == 0 and questions() == 0,
    vim.inspect({ chan = chan_out, sent = sent }))
  vim.wait(1000, function() return questions() > 0 end, 5)
  chk("G14 the terminal has read everything (its queue empty at every look for M._drain_ms) and the screen is quiet: the marker, then the question, each written once",
    #chan_out == 1 and chan_out[1] == MARK and questions() == 1 and sent[1][1] == QUERY and sent[1][2] == 1 and P._stats.queries == 1,
    vim.inspect({ chan = chan_out, sent = sent }))
  answer_mark(); tr(OSC11)
  vim.wait(250)
  chk("G14b its answers are the palette's: Neovim's handler gets none and is back after the window",
    #nv_calls == 0 and P._stats.answers == 1 and not asking(P) and handlers() == 1, vim.inspect(nv_calls))
  done011(P)

  -- an OSC 11 answer while the question waits (Neovim's own start-up question's): another's, and the question still
  -- goes (the first carries the request for the terminal's name, which the later fences rest on)
  q = 1024
  fresh_room()
  ask_change()
  vim.wait(100)
  tr(OSC11)
  local nv_then, chan_then, asking_then = #nv_calls, #chan_out, asking(P)
  q = 0
  vim.wait(1000, function() return questions() > 0 end, 5)
  answer_mark(); tr("\27]11;rgb:2222/2424/3636")
  local tok
  vim.wait(3000, function() tok = P.get(); return tok ~= nil and not asking(P) end, 10)
  chk("G15 an OSC 11 answer while the question waits is another's (Neovim's own question's): Neovim's handler gets it and the question still waits; written once there is room, its own answer is the palette's and the canvas",
    nv_then == 1 and chan_then == 0 and asking_then and questions() == 1 and #nv_calls == 1 and P._stats.queries == 1
      and tok and tok.canvas == "#222436",
    vim.inspect({ nv_then = nv_then, chan_then = chan_then, asking_then = asking_then, sent = sent, nv = nv_calls,
                  canvas = tok and tok.canvas }))
  done011(P)

  -- suspended (the shell has the terminal; notebook/image.lua's books say so): waits, also with an empty queue
  q = 1024
  fresh_room()
  ask_change()
  vim.wait(50)
  Image._suspended = true
  q = 0
  vim.wait(400)
  local while_suspended = questions() + #chan_out
  Image._suspended = false
  vim.wait(1000, function() return questions() > 0 end, 5)
  chk("G16 suspended (the shell has the terminal) the question waits, also with an empty queue; resumed, it is written",
    while_suspended == 0 and questions() == 1, vim.inspect({ suspended = while_suspended, sent = sent }))
  done011(P)

  -- the editor quits while the question waits: never written (its answer would go to the shell)
  q = 1024
  fresh_room()
  ask_change()
  vim.wait(50)
  Image._leaving = true
  q = 0
  vim.wait(400)
  local quit_written, quit_asking = questions() + #chan_out, asking(P)
  Image._leaving = false
  chk("G17 the editor quits while the question waits: it is never written", quit_written == 0 and not quit_asking,
    vim.inspect({ written = quit_written, asking = quit_asking }))
  done011(P)

  -- a terminal that never reads everything: the question goes after M._fence_limit_ms
  q = 1024
  fresh_room()
  P._fence_limit_ms = 250
  ask_change()
  vim.wait(150)
  local early = questions()
  vim.wait(1500, function() return questions() > 0 end, 5)
  chk("G18 a terminal whose queue never empties gets the question after M._fence_limit_ms, not before",
    early == 0 and questions() == 1, vim.inspect({ early = early, sent = sent }))
  done011(P)

  -- the question asked while Neovim starts (setup() at VimEnter): written at once, as before, whatever the queue holds.
  -- Held, it went behind the whole first screen, and on a slow link its answer came after its limit (which counts from
  -- the write until a terminal has answered XTVERSION) and reached Neovim's handler, undoing a 'background' set then
  q = 1024
  fresh_room()
  P.setup({})
  local at_once, at_once_chan = questions(), #chan_out
  chk("G19 the question asked while Neovim starts is written at once, also with the queue not empty (nothing waits for room then)",
    at_once == 1 and at_once_chan == 1 and (P._stats.rooms or 0) == 0, vim.inspect({ sent = sent, chan = chan_out }))
  done011(P)

  -- the queue empty when the question is asked (the terminal has read everything): nothing is being written that the
  -- question could land in, and its few bytes go in whole, so it is written at once, as before
  q = 0
  fresh_room()
  ask_change()
  vim.wait(100)
  chk("G20 the terminal's queue empty when the question is asked: the marker and the question are written at once, as before (nothing waits)",
    questions() == 1 and #chan_out == 1 and chan_out[1] == MARK and (P._stats.rooms or 0) == 0,
    vim.inspect({ sent = sent, chan = chan_out, rooms = P._stats.rooms }))
  done011(P)

  -- a screen that keeps redrawing (a clock in the statusline): once the terminal has read its queue the question goes
  -- M._quiet_max_ms after the queue was read empty, not at M._fence_limit_ms
  q = 1024
  fresh_room()
  P._quiet_max_ms = 300
  ask_change()
  vim.wait(100)
  local early21 = questions()
  q = 0
  local t_empty, t_written = vim.uv.hrtime(), nil
  for _ = 1, 100 do
    if P._note_redraw then P._note_redraw() end
    vim.wait(10)
    if questions() > 0 then t_written = vim.uv.hrtime(); break end
  end
  local after21 = t_written and (t_written - t_empty) / 1e6
  chk("G21 a screen that redraws all the while: once the terminal has read its queue, the question goes M._quiet_max_ms (300) after the queue was read empty, not before and not at M._fence_limit_ms",
    early21 == 0 and after21 ~= nil and after21 >= 290 and after21 < 800,
    vim.inspect({ early = early21, after_ms = after21, sent = sent }))
  done011(P)
  ui_send_api = true; install(); ui_changed(); reset()
end

-- H: an upload in segments (Neovim 0.12) is in flight when the palette asks
do
  tty_ui = true; ui_send_api = true; install(); ui_changed(); reset()
  settle_books()
  R.up.win = 64 * 1024
  local U = R.up
  local bytes, job = chunk_stream(902, 40), {}
  -- the books are settled with a marker first, and the segments wait for its answer
  local r0 = U.send({}, bytes, job)
  answer_mark()
  local r1 = U.send({}, bytes, job)
  local info = Image._acks_info().up
  chk("H1 the upload goes in paced segments: the first (at most 64 KB) is written and followed by its status request, and the window is full",
    r0 == nil and r1 == nil and info.open and info.n == 1 and #ui_out >= 2 and ui_out[#ui_out] == REQ, vim.inspect({ r0 = r0, r1 = r1, up = info }))
  local m0 = marks_out()
  local passed, owed = Image.status_fence({ always = true })
  chk("H2 the palette's fence with the upload open: a marker is written between the segments and not queued behind them, and `passed` holds",
    marks_out() == m0 + 1 and not passed() and owed == 0 and #U.after == 0, vim.inspect({ marks = marks_out() - m0, owed = owed, waiting = #U.after }))
  tr(DSR_ANSWER)
  chk("H3 the status answer to the segment is not the marker's answer: the fence is still held", not passed())
  answer_mark()
  chk("H4 the marker's answer passes the fence (and settles the segment's request)", passed() and Image._acks_info().up.n == 0)
  local done
  for _ = 1, 40 do
    done = U.send({}, bytes, job)
    if done ~= nil then break end
    tr(DSR_ANSWER)
  end
  chk("H5 the upload goes on after the marker and ends once the terminal answers", done == true and not Image._acks_info().up.open, tostring(done))
  ui_changed(); reset()
end

vim.fn.delete(tmp, "rf")
if fails == 0 then
  io.write("\nALL STREAM-PALETTE CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nSTREAM-PALETTE: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
