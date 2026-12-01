#!/usr/bin/env bash
# The palette's question for the terminal's background must not be undone by a
# gif: on a real screen, behind a terminal that reads slowly.
#
# With a transparent colorscheme the palette asks the terminal for its
# background (OSC 11, then a DSR) when 'background' changes, with Neovim's own
# handler for the answer (it would set 'background' from the terminal's
# colour) taken away until every answer is in. A gif playing in view has
# frames, each followed by a DSR of its own, in flight on the way to the
# terminal: their status answers come before the question's. Taken for the
# question's, the first of them ended the window, and the question's own OSC 11
# answer, which then came after it, reached Neovim's handler: the user's
# :set background=light in a dark terminal was undone. The palette now asks
# notebook/image.lua for a fence (status_fence) right before it writes, and
# the status answers read before the fence's marker is answered are not
# its own. And a terminal that needs longer than the question's limit to read
# the frames in flight has not had the chance to answer yet, so the limit
# counts from when the fence is passed.
#
# Neovim runs behind tests/lib/stream/tty_relay.py, which passes the output on at
# about 25 KB/s (several frames take seconds), in a private tmux pane whose window-style is dark (tmux
# answers an OSC 11 query from it). The notebook holds one animated gif in
# view. The test types :set background=light once the gif plays and watches
# until the palette's question is answered and the gif has gone on after it
# (at most 120 s each; the link is slower on a busy host than its rate says):
# 'background' must stay light, Neovim's handler must have
# been given none of the palette's answers (the options log shows the one
# change), the palette must have asked and been answered, some frame's status
# answer must have come before the question's own answer (the precondition),
# and nothing may be cut (tests/lib/stream/escape_scan.py).
#
# The cases after the gif: a question that waits behind other output for longer than its limit of 1 s, which happens
# without any gif. The colorscheme is transparent, the terminal is the private tmux pane behind
# tests/lib/stream/tty_relay.py (a link with a rate), dark, and the test types :set background=light once the link is
# busy, so that the palette asks the terminal again: its question is written behind whatever the editor wrote before it,
# and the terminal reaches it only when it has read that. The limit of 1 s must count from when the terminal reached
# the question (status_fence with always, notebook/image.lua), not from the write: else it ends the window with the
# question unanswered, the answer then comes to Neovim's handler and undoes the user's light. Checked: 'background'
# stays light and nothing sets it after the user's change (the options log), Neovim's handler is given none of the
# palette's answers, the palette gave up on no question, its canvas is the terminal's own colour (palette.info(), the
# token), the terminal reached the question later than its limit (the case's own precondition) and nothing is cut.
# Each case types the change once the start-up is over (every OSC 11 answer to come has been read, the palette asks
# nothing and Neovim's handler is back), and waits for the change's own question, not for whichever answer comes next:
# on a GitHub runner the start-up question was still in flight when the change was typed, its answer was taken for the
# change's, and the state was read while the change's question was still in its window (Neovim's handler away).
#   slow_static     a 2 MB static plot (random pixels, uploaded direct) over 256 KB/s. Neovim 0.12 writes the upload in
#                   paced segments, so the question waits for less than the limit there and the case is the guard; on
#                   0.11 (slow_static011) the pieces go at once and the question waits behind all of them
#   slow_redraw     no image: the screen's own output, the full redraw that :set background=light makes and the first
#                   draw, over 24 KB/s (16 KB/s on 0.11: slow_redraw011), which nothing paces. And the terminal is
#                   busy when the change is typed, as a GitHub runner's starved one was: the relay reads none of the
#                   editor's output for 1.5 s (times the machine factor) after the Enter, so the tty's output queue (1 KB
#                   on macOS) is full while the UI process writes the redraw, and the palette reacts to the change once
#                   the UI process has begun to write it (JNV_STPAL_LATE, what the runner's scheduling did), not before.
#                   On 0.11 the question is written beside the UI process (no nvim_ui_send): written then, the marker
#                   landed inside the redraw (a border character cut) and the question was lost on the full queue (never
#                   answered). It must now wait until the terminal has read the redraw. Checked too: the UI process was
#                   writing the redraw when the palette asked (the case's own precondition; macOS, where the queue can be
#                   read)
#   noxtv           a terminal that answers OSC 11 and status requests but never XTVERSION (tmux before 3.2, Apple
#                   Terminal, mosh; the relay drops the answers) on a fast link: the palette is asked as before and the
#                   editor quits at once (a marker that is waited for there would hold the quit for seconds)
# The 011 cases run on Neovim 0.11.5 (no nvim_ui_send: the fence's marker goes through the editor's stderr, the upload in
# 16 KB pieces) when JNV_NVIM_0115 names its folder or an env/nvim-0.11.5 is found above the tree, else they print a SKIP.
#
# Cases (all by default): bash tests/screen/stream/stream_palette_screen.sh [view] [slow_static] [slow_static011]
# [slow_redraw] [slow_redraw011] [noxtv] [noxtv011] (or JNV_STPAL_CASES="slow_static011" in the environment)
#
# Needs Neovim 0.12+ (nvim_ui_send), tmux and a python3 with Pillow (make_gif.py makes the gif and
# tests/lib/remote/upload_pace.py the plot). Waits for events are held at the machine factor
# (tests/lib/suite/machine_factor.sh, JNV_MACHINE_FACTOR).
# JNV_STREAM_NVIM=/path/to/nvim runs another Neovim; JNV_STPAL_KEEP=DIR keeps
# the logs there.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
BIN="$ROOT/core/target/release/jupynvim-core"
[ -x "$BIN" ] || { echo "SKIP stream_palette: build core first ($BIN)"; exit 0; }
source "$(dirname "$0")/../../lib/screen/tmux.sh"
source "$(dirname "$0")/../../lib/vkitty/python.sh"
source "$(dirname "$0")/../../lib/suite/machine_factor.sh"
GIFPY="$(jnv_vkitty_python)" || { echo "FAIL stream_palette: no python3 with Pillow to make the gifs (tests/lib/vkitty/requirements.txt)"; exit 1; }
NVIM_BIN="${JNV_STREAM_NVIM:-nvim}"
"$NVIM_BIN" --headless -u NONE -c 'lua io.stdout:write(vim.api.nvim_ui_send and "y" or "n")' -c 'qa!' 2>/dev/null \
  | grep -q y || { echo "SKIP stream_palette: $NVIM_BIN has no nvim_ui_send (Neovim 0.12+)"; exit 0; }
WORK="$(mktemp -d "$TMPDIR/jupynvim_stpal.XXXXXX")"
cleanup() { [ -n "${JNV_STPAL_KEEP:-}" ] && cp -R "$WORK" "$JNV_STPAL_KEEP" 2>/dev/null; jnv_tmux_stop; rm -rf "$WORK"; }
jnv_on_exit cleanup

# the cases to run (all by default)
CASES="${*:-${JNV_STPAL_CASES:-view slow_static slow_static011 slow_redraw slow_redraw011 noxtv noxtv011}}"
want() { case " $CASES " in *" $1 "*) return 0 ;; esac; return 1; }

# 12 frames at 40 ms of noise PNG cannot squeeze, small: about 14 KB of
# escape a frame, so several frames (and their status requests) are on their
# way at once, which is what puts the answers of frames in front of the
# palette's
"$GIFPY" -I -B "$ROOT/tests/lib/outputs/make_gif.py" "$WORK/heavy.gif" 60 60 12 4 --noise \
  || { echo "FAIL stream_palette: make_gif.py could not make the gif"; exit 1; }

python3 - "$WORK" <<'PY'
import base64, json, os, sys
w = sys.argv[1]
gif = base64.b64encode(open(os.path.join(w, "heavy.gif"), "rb").read()).decode()
long_src = "\n".join("v%02d = [i * %d for i in range(%d)]  # row %d" % (i, i, i + 3, i) for i in range(60))
def code(i, src, outs=()):
    return {"cell_type": "code", "id": "c%d" % i, "metadata": {}, "execution_count": i,
            "outputs": list(outs), "source": src}
gifcell = code(1, "show_gif()", [{"output_type": "display_data", "metadata": {},
                                  "data": {"image/gif": gif, "text/plain": "<img>"}}])
json.dump({"cells": [gifcell, code(2, long_src), code(3, "x = 1")], "metadata": {"language_info": {"name": "python"}},
           "nbformat": 4, "nbformat_minor": 5}, open(os.path.join(w, "nb_view.ipynb"), "w"))
PY
mkdir -p "$WORK/colors"
# a transparent colorscheme: Normal has no background of its own
cat > "$WORK/colors/transp.lua" <<'LUA'
vim.cmd("hi clear")
vim.g.colors_name = "transp"
vim.api.nvim_set_hl(0, "Normal", { fg = "#c0caf5" })
LUA

cat > "$WORK/init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.opt.runtimepath:prepend("$WORK")
vim.o.swapfile = false
vim.o.termguicolors = true
vim.opt.shortmess:append("I")
local D = os.getenv("JNV_DIR")
local function put(name, s) local f = io.open(D .. "/" .. name, "a"); f:write(s); f:close() end
local t0 = vim.uv.hrtime()
local function ms() return math.floor((vim.uv.hrtime() - t0) / 1e6) end
-- every change of 'background', and every OSC 11 answer Neovim's own handler is given
vim.api.nvim_create_autocmd("OptionSet", { pattern = "background", callback = function()
  put("bg_log", ms() .. " " .. vim.o.background .. "\n")
end })
vim.cmd.colorscheme("transp")
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false, image_scale = 1 })
-- the screens prove the stream window, which carries the frames of replace mode: a swap animation sends none
require("jupynvim.notebook.image")._anim_mode = "replace"
local I = require("jupynvim.notebook.image")
local P = require("jupynvim.palette")
-- what Neovim's handler saw: the OSC 11 answers (the handler is in augroup nvim.tty)
vim.api.nvim_create_autocmd("TermResponse", { callback = function(ev)
  local d = ev.data
  local s = type(d) == "table" and d.sequence or d
  if type(s) == "string" then
    local kind = s:find("\27]11;", 1, true) and "osc" or s == "\27[0n" and "dsr" or s:find("^\27P>|") and "mark" or "other"
    put("termresp", ms() .. " " .. kind .. "\n")
  end
end })
function _G.__ready()
  for _, p in pairs(I._placements) do
    if p.timer then
      local f = io.open(D .. "/ready", "w"); f:write("1"); f:close()
      return
    end
  end
end
local before_answers, at_answer
function _G.__state(tag)
  local info = P.info()
  if tag == "before" then before_answers = P._stats.answers end
  put("snap", string.format("%s background=%s handler=%d queries=%d answers=%d forwarded=%d fallbacks=%d frames=%d marks=%d\n",
    tag, vim.o.background, #vim.api.nvim_get_autocmds({ group = "nvim.tty", event = "TermResponse" }),
    P._stats.queries, P._stats.answers, P._stats.forwarded, P._stats.fallbacks, I._frames_sent or 0, I._marks_got or 0))
end
local timer = vim.uv.new_timer()
timer:start(100, 100, vim.schedule_wrap(function() pcall(_G.__ready) end))
-- what the case waits for after the user's change, read from the editor and not from the clock: the palette's answer
-- to the question the change asked (answered), then the gif going on after it (played: a frame sent since, and more
-- than 5 in all). How long they take is the link's
local function mark(name) local f = io.open(D .. "/" .. name, "w"); f:write("1"); f:close() end
local watch = vim.uv.new_timer()
watch:start(50, 50, vim.schedule_wrap(function()
  if not before_answers then return end
  if not at_answer and P._stats.answers > before_answers then
    at_answer = I._frames_sent or 0
    mark("answered")
  end
  if at_answer and (I._frames_sent or 0) > math.max(5, at_answer) then
    mark("played")
    watch:stop()
  end
end))
local f = io.open(D .. "/pid", "w"); f:write(tostring(vim.fn.getpid())); f:close()
LUA

# ------------------------------------------------------------------ slow_static ---
# the plot: 780 x 580 random pixels, so that the canvas does not compress: about 2 MB of direct upload on the wire
if want slow_static || want slow_static011; then
  "$GIFPY" -I -B "$ROOT/tests/lib/remote/upload_pace.py" nb "$WORK/nb_static.ipynb" "$WORK/static.png" 780 580 7 >/dev/null \
    || { echo "FAIL stream_palette: upload_pace.py could not make the plot"; exit 1; }
fi
# slow_redraw: no image at all, the screen's own output is what the question waits behind
python3 - "$WORK" <<'PYNB'
import json, os, sys
def code(i, src):
    return {"cell_type": "code", "id": "t%d" % i, "metadata": {}, "execution_count": None, "outputs": [], "source": src}
cells = [code(i, "\n".join("w%02d_%02d = [n * %d for n in range(%d)]  # redraw row %d" % (i, j, j, j + 3, j) for j in range(14))) for i in range(3)]
cells.insert(0, code(9, "zz_end = 1"))
json.dump({"cells": cells, "metadata": {"language_info": {"name": "python"}}, "nbformat": 4, "nbformat_minor": 5},
          open(os.path.join(sys.argv[1], "nb_text.ipynb"), "w"))
PYNB

# the editor of slow_static: a transparent colorscheme, no 'background' set by the init (Neovim's own handler for the
# terminal's colour stays), and what the checks read: every change of 'background' with the kind of the last answer the
# terminal gave before it, every answer Neovim's TermResponse autocmds saw, the palette's state when the case asks, a
# file when the upload is on its way (150 KB written) and when the image is up
cat > "$WORK/slow_init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.opt.runtimepath:prepend("$WORK")
vim.o.swapfile = false
vim.o.termguicolors = true
vim.opt.shortmess:append("I")
local D = os.getenv("JNV_DIR")
local function put(name, s) local f = io.open(D .. "/" .. name, "a"); f:write(s); f:close() end
local t0 = vim.uv.hrtime()
local function ms() return math.floor((vim.uv.hrtime() - t0) / 1e6) end
local last = "none"
vim.api.nvim_create_autocmd("TermResponse", { callback = function(ev)
  local d = ev.data
  local s = type(d) == "table" and d.sequence or d
  if type(s) == "string" then
    last = s:find("\27]11;", 1, true) and "osc" or s == "\27[0n" and "dsr" or s:find("^\27P>|") and "mark" or "other"
    put("termresp", ms() .. " " .. last .. "\n")
  end
end })
vim.api.nvim_create_autocmd("OptionSet", { pattern = "background", callback = function()
  put("bg_log", ms() .. " " .. vim.o.background .. " " .. last .. "\n")
end })
vim.cmd.colorscheme("transp")
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false, image_scale = 1 })
local I = require("jupynvim.notebook.image")
local P = require("jupynvim.palette")
-- when the palette writes a question (the last one is the user's change)
local real_send = P._send
P._send = function(s, noflush) put("events", ms() .. " qwrite\n"); return real_send(s, noflush) end
local function handler_n() return #vim.api.nvim_get_autocmds({ group = "nvim.tty", event = "TermResponse" }) end
-- a question in flight, waiting for room or for VimEnter (a tree without the seam says none)
local function asking() return P._asking ~= nil and P._asking() end
-- JNV_STPAL_LATE=1: the palette reacts to the user's change once the UI process has begun to write the redraw the change
-- makes, as on a GitHub runner, where the editor's turn came after the UI process had written the first 1 KB of it:
-- the tty's output queue (TIOCOUTQ on the editor's stderr, the terminal) holds bytes the terminal has not read. At most
-- JNV_STPAL_LATE_MS; events: uiwriting, uinotwriting (the cap) or uiunknown (a system that cannot tell)
if os.getenv("JNV_STPAL_LATE") == "1" then
  local ffi = require("ffi")
  pcall(ffi.cdef, "int ioctl(int fd, unsigned long request, ...);")
  local qbuf = ffi.new("int[1]")
  local function outq()
    if jit.os ~= "OSX" or ffi.C.ioctl(2, 0x40047473, qbuf) ~= 0 then return nil end
    return tonumber(qbuf[0])
  end
  local cap = tonumber(os.getenv("JNV_STPAL_LATE_MS")) or 3000
  local real_on_bg = P._on_option_background
  P._on_option_background = function(old, new)
    if old == new then return real_on_bg(old, new) end
    local t0, poll = vim.uv.hrtime(), vim.uv.new_timer()
    poll:start(1, 1, vim.schedule_wrap(function()
      if poll:is_closing() then return end
      local q = outq()
      local late = (vim.uv.hrtime() - t0) / 1e6 > cap
      if q == nil or q > 0 or late then
        poll:stop(); poll:close()
        put("events", ms() .. (q == nil and " uiunknown" or q > 0 and " uiwriting" or " uinotwriting") .. "\n")
        real_on_bg(old, new)
      end
    end))
  end
end
local before_answers, before_queries = nil, nil
function _G.__state(tag)
  local info = P.info()
  local tokens = P.get()
  if tag == "before" then before_answers, before_queries = P._stats.answers, P._stats.queries end
  put("snap", string.format("%s background=%s handler=%d queries=%d answers=%d forwarded=%d fallbacks=%d limits=%d rooms=%d canvas_source=%s canvas=%s reason=%s tty_bytes=%d ms=%d\n",
    tag, vim.o.background, handler_n(),
    P._stats.queries, P._stats.answers, P._stats.forwarded, P._stats.fallbacks, P._stats.limits, P._stats.rooms or 0,
    tostring(info.canvas_source), tostring(tokens and tokens.canvas), (tostring(info.reason or "none"):gsub("%s", "_")), I._tty_bytes or 0, ms()))
end
local function mark(name) local f = io.open(D .. "/" .. name, "w"); f:write("1"); f:close() end
-- (Neovim 0.11 reads the answer to its own start-up question only after VimEnter, and the palette reads every OSC 11
-- answer: one more to come there. 0.12 reads its own before the init's autocmds exist.)
local own = vim.api.nvim_ui_send and 0 or 1
local started, uploaded, settled, answered, closed = false, false, false, false, false
local timer = vim.uv.new_timer()
timer:start(50, 50, vim.schedule_wrap(function()
  if not started and (I._tty_bytes or 0) >= 150000 then started = true; put("events", ms() .. " started\n"); mark("started") end
  if started and not uploaded then
    for _, img in pairs(I._registry.imgs) do
      if img.state == "up" then uploaded = true; put("events", ms() .. " uploaded\n"); mark("uploaded"); break end
    end
  end
  -- the start-up is over: every OSC 11 answer to come has been read (one to each of the palette's questions, and to
  -- Neovim's own on 0.11), the palette asks nothing, Neovim's handler is back and the canvas is the terminal's
  if not settled and vim.v.vim_did_enter == 1 and not asking() and handler_n() >= 1
      and P.info().canvas_source == "terminal" and P._stats.answers >= P._stats.queries + own then
    settled = true; put("events", ms() .. " settled\n"); mark("settled")
  end
  -- the palette's answer to the question the user's change asked: asked after the state was read, not in flight any
  -- more, and an answer read since
  if before_answers and not answered and P._stats.queries > before_queries and not asking()
      and P._stats.answers > before_answers then
    answered = true; put("events", ms() .. " answered\n"); mark("answered")
  end
  -- and its window over: Neovim's handler back
  if answered and not closed and handler_n() >= 1 then closed = true; put("events", ms() .. " closed\n"); mark("closed") end
  if uploaded and closed then timer:stop() end
end))
local f = io.open(D .. "/pid", "w"); f:write(tostring(vim.fn.getpid())); f:close()
LUA

# the folder of a Neovim 0.11.5: JNV_NVIM_0115 names it, else the isolated copy a folder env/ above the tree holds
stpal_nvim_0115_dir() {
  local p d
  if [ -n "${JNV_NVIM_0115:-}" ]; then
    [ -x "$JNV_NVIM_0115/nvim" ] && printf '%s' "$JNV_NVIM_0115"
    return 0
  fi
  p="$ROOT"
  while [ "$p" != "/" ] && [ -n "$p" ]; do
    d="$p/env/nvim-0.11.5/nvim-macos-arm64/bin"
    if [ -x "$d/nvim" ]; then printf '%s' "$d"; return 0; fi
    p="$(dirname "$p")"
  done
  return 0
}

q() { printf %q "$1"; }
# run NAME NOTEBOOK: nvim behind the relay (25 KB/s) in a dark pane; the gif plays; :set background=light,
# then the watching: until the palette's question is answered and the gif has gone on after it. The relay's rate is
# the most it passes: on a busy host it passes less (a GitHub runner's 3 CPUs brought the question's answer 13 s
# after the change, the same on 4 efficiency cores of this machine kept busy), so a fixed time of watching ended
# before the answer came. Each wait is at most 120 s, the hang guard of the slow cases
run() {
  local name="$1" nb="$2" P="$WORK/$1" S="jupy_stpal_$1_$$"
  mkdir -p "$P"
  cat > "$P/run.sh" <<SH
while [ ! -e "$P/go" ]; do sleep 0.02; done
exec python3 -I "$ROOT/tests/lib/stream/tty_relay.py" --confirm-direct --read 1024 --delay-ms 40 -- env -u TMUX -u TMUX_PANE JNV_DIR=$P \
  TERM=xterm-256color XDG_STATE_HOME="$P/state" "$NVIM_BIN" -i NONE -u "$WORK/init.lua" "$WORK/$nb"
SH
  mkdir -p "$P/state"
  tmux new-session -d -s "$S" -x 160 -y 50 "sh $(q "$P/run.sh")"
  tmux set-option -t "=$S:" status off
  # tmux answers OSC 11 from the pane's window-style: a dark terminal
  tmux set-option -w -t "=$S:" window-style "bg=#222436"
  tmux pipe-pane -t "=$S:" -O "cat > $(q "$P/raw.bin")"
  touch "$P/go"
  jnv_wait_file_eq "$P/ready" 1 120 || { echo "never" > "$P/never"; echo "FAIL $name: the gif never animated"; }
  sleep 3
  tmux send-keys -t "=$S:" ":lua __state('before')" Enter
  sleep 2
  tmux send-keys -t "=$S:" ":set background=light" Enter
  jnv_wait_file_eq "$P/answered" 1 120 || echo "  $name: the palette's question was not answered within 120 s"
  jnv_wait_file_eq "$P/played" 1 120 || { echo "never" >> "$P/never"; echo "  $name: the gif did not go on within 120 s of the answer"; }
  tmux send-keys -t "=$S:" ":lua __state('after')" Enter
  sleep 3
  tmux send-keys -t "=$S:" Escape ":qa!" Enter
  for _ in $(seq 1 300); do tmux has-session -t "=$S" 2>/dev/null || break; sleep 0.1; done
  local last=-1 sz
  for _ in $(seq 1 50); do
    sz="$(wc -c < "$P/raw.bin" 2>/dev/null || echo 0)"
    [ "$sz" = "$last" ] && break
    last="$sz"; sleep 0.2
  done
  jnv_stop_session "$S" || echo "LEAK" >> "$P/leak"
}

# run_slow NAME NVIM NOTEBOOK RATE READY [RELAY ARGS [LATE]]: nvim on NOTEBOOK behind the link (RATE KB/s) in a dark pane, the colorscheme
# transparent. The link keeps its rate on a busy host (--steady-rate): the relay's own bursts of 20 ms passed a 2 MB
# upload in 35 s instead of 8 s on a starved host (factor 4), past the palette's 30 s bound for what is written before
# its question (M._fence_limit_ms, a known limit), and the case would have measured the relay, not the editor. READY says when the question is asked: upload, once 150 KB of the plot's upload are written (it takes about
# 8 s to leave), or screen, once the pane shows the notebook's first cell; either way only once the start-up is over
# (settled, see slow_init.lua). The case snapshots the palette and types :set background=light, which has the palette
# ask the terminal again; it then waits (for the image to be up, with upload) until the palette's question for the
# change is answered and its window is over, and snapshots again. LATE=1: the palette reacts to the change once the
# UI process has begun to write its redraw (JNV_STPAL_LATE, see slow_init.lua).
STPAL_S=""
_stpal_screen_has() { tmux capture-pane -t "=$STPAL_S:" -p | grep -qF -- "$1"; }
_stpal_snap_has() { grep -q "^$2 " "$1/snap" 2>/dev/null; }
run_slow() {
  local name="$1" nvimbin="$2" nb="$3" rate="$4" ready="$5" relay_extra="${6:-}" late="${7:-0}" P="$WORK/$1" S="jupy_stpal_$1_$$"
  STPAL_S="$S"
  mkdir -p "$P/state"
  cat > "$P/run.sh" <<SH
while [ ! -e "$P/go" ]; do sleep 0.02; done
exec python3 -I "$ROOT/tests/lib/stream/tty_relay.py" --confirm-direct --out-rate $rate --steady-rate $relay_extra -- env -u TMUX -u TMUX_PANE JNV_DIR=$P \
  JNV_STPAL_LATE=$late JNV_STPAL_LATE_MS=$(jnv_mf_scale 3000) \
  TERM=xterm-256color XDG_STATE_HOME="$P/state" "$nvimbin" -i NONE -u "$WORK/slow_init.lua" "$WORK/$nb"
SH
  tmux new-session -d -s "$S" -x 160 -y 50 "sh $(q "$P/run.sh")"
  tmux set-option -t "=$S:" status off
  tmux set-option -w -t "=$S:" window-style "bg=#222436"
  tmux pipe-pane -t "=$S:" -O "cat > $(q "$P/raw.bin")"
  touch "$P/go"
  if [ "$ready" = upload ]; then
    jnv_wait_file_eq "$P/started" 1 90 || { echo "never" > "$P/never"; echo "FAIL $name: the upload never started"; }
  else
    _jnv_poll 120 _stpal_screen_has "zz_end" || { echo "never" > "$P/never"; echo "FAIL $name: the notebook never showed"; }
  fi
  # (the start-up questions answered, Neovim 0.11's own among them, which it reads only once it has started)
  jnv_wait_file_eq "$P/settled" 1 "$(jnv_mf_scale 60)" \
    || { echo "never" >> "$P/never"; echo "FAIL $name: the start-up questions were never all answered"; }
  tmux send-keys -t "=$S:" ":lua __state('before')" Enter
  _jnv_poll "$(jnv_mf_scale 20)" _stpal_snap_has "$P" before || echo "  $name: the state before was not read"
  tmux send-keys -t "=$S:" ":set background=light" Enter
  if [ "$ready" = upload ]; then
    jnv_wait_file_eq "$P/uploaded" 1 120 || { echo "never" >> "$P/never"; echo "FAIL $name: the image never came up"; }
  fi
  # (the question is answered when the terminal has read what was written before it, seconds after the image is up)
  jnv_wait_file_eq "$P/answered" 1 120 || { echo "never" >> "$P/never"; echo "FAIL $name: the palette's question was never answered"; }
  jnv_wait_file_eq "$P/closed" 1 "$(jnv_mf_scale 20)" || echo "  $name: the question's window did not end"
  tmux send-keys -t "=$S:" ":lua __state('after')" Enter
  _jnv_poll "$(jnv_mf_scale 20)" _stpal_snap_has "$P" after || echo "  $name: the state after was not read"
  local q0 q1
  q0="$(perl -MTime::HiRes=time -e 'printf "%d", time() * 1000')"
  tmux send-keys -t "=$S:" Escape ":qa!" Enter
  for _ in $(seq 1 300); do tmux has-session -t "=$S" 2>/dev/null || break; sleep 0.1; done
  q1="$(perl -MTime::HiRes=time -e 'printf "%d", time() * 1000')"
  echo $((q1 - q0)) > "$P/quit_ms"
  local last=-1 sz
  for _ in $(seq 1 50); do
    sz="$(wc -c < "$P/raw.bin" 2>/dev/null || echo 0)"
    [ "$sz" = "$last" ] && break
    last="$sz"; sleep 0.2
  done
  jnv_stop_session "$S" || echo "LEAK" >> "$P/leak"
}

PHASES=""
d011=""
if want slow_static011 || want slow_redraw011 || want noxtv011; then
  d011="$(stpal_nvim_0115_dir)"
  [ -n "$d011" ] || echo "SKIP stream_palette slow_*011: no Neovim 0.11.5 (JNV_NVIM_0115 names its folder)"
fi
if want view; then run view nb_view.ipynb; PHASES="$PHASES view"; fi
if want slow_static; then run_slow slow_static "$NVIM_BIN" nb_static.ipynb 256 upload; PHASES="$PHASES slow_static"; fi
# (slow_redraw: the terminal busy for a moment after the change, and the palette's turn after the UI process began to
# write the redraw; see the top of this file)
STALL="--stall-after-input background=light:$(jnv_mf_scale 1500)"
if want slow_redraw; then run_slow slow_redraw "$NVIM_BIN" nb_text.ipynb "${STPAL_REDRAW_RATE:-24}" screen "$STALL" 1; PHASES="$PHASES slow_redraw"; fi
# noxtv: a terminal that answers OSC 11 and status requests but never XTVERSION (tmux before 3.2, Apple Terminal, mosh), on
# a fast link: the palette is asked as before (nothing waits for a marker that never comes) and the editor quits at once
if want noxtv; then run_slow noxtv "$NVIM_BIN" nb_text.ipynb 10240 screen --drop-xtversion; PHASES="$PHASES noxtv"; fi
if [ -n "$d011" ]; then
  echo "note slow_*011: $("$d011/nvim" --version | head -1)"
  if want noxtv011; then run_slow noxtv011 "$d011/nvim" nb_text.ipynb 10240 screen --drop-xtversion; PHASES="$PHASES noxtv011"; fi
  if want slow_static011; then run_slow slow_static011 "$d011/nvim" nb_static.ipynb 256 upload; PHASES="$PHASES slow_static011"; fi
  if want slow_redraw011; then run_slow slow_redraw011 "$d011/nvim" nb_text.ipynb "${STPAL_REDRAW_RATE011:-16}" screen "$STALL" 1; PHASES="$PHASES slow_redraw011"; fi
fi
leak=0
for ph in $PHASES; do [ -e "$WORK/$ph/leak" ] && leak=1; done
jnv_tmux_stop || leak=1

WORK="$WORK" LEAK="$leak" PHASES="$PHASES" LIB="$ROOT/tests/lib/stream" python3 -I - <<'PY'
import os, re, sys
sys.dont_write_bytecode = True
sys.path.insert(0, os.environ["LIB"])
from escape_scan import scan, summary
W = os.environ["WORK"]
fails = []
def chk(name, ok, detail=""):
    print(("  ok " if ok else "FAIL ") + name + ("" if ok else "  -- " + detail))
    if not ok: fails.append(name)
def read(ph, name):
    p = os.path.join(W, ph, name)
    return [l for l in open(p).read().split("\n") if l.strip()] if os.path.exists(p) else []
def state(ph):
    out = {}
    for l in read(ph, "snap"):
        tag, *kv = l.split()
        out[tag] = {k: v for k, v in (x.split("=", 1) for x in kv)}
    return out
for ph in os.environ["PHASES"].split():
    data = open(os.path.join(W, ph, "raw.bin"), "rb").read() if os.path.exists(os.path.join(W, ph, "raw.bin")) else b""
    cuts, kitty = scan(data)
    st = state(ph)
    bg_log = [l.split()[1] for l in read(ph, "bg_log")]
    tr = [l.split()[1] for l in read(ph, "termresp")]
    tr_ms = [int(l.split()[0]) for l in read(ph, "termresp")]
    bg_ms = [int(l.split()[0]) for l in read(ph, "bg_log")]
    print("%s: %s" % (ph, summary(data, cuts, kitty)))
    print("  state %s" % st)
    print("  options log %s, the terminal's answers in order %s" % (bg_log, " ".join(tr[:40])))
    if ph == "view":
        # the precondition: after the user's change, status answers (the frames') came before the last
        # OSC 11 answer (the question's own)
        t_set = max([t for t, v in zip(bg_ms, bg_log) if v == "light"] or [0])
        last_osc = max([i for i, k in enumerate(tr) if k == "osc"] or [-1])
        before_q = [i for i, (k, t) in enumerate(zip(tr, tr_ms)) if k == "dsr" and t >= t_set and i < last_osc]
        chk("view: frames' status answers came before the question's own answer (the case this test is for)",
            len(before_q) >= 1, "answers in order: %s" % " ".join(tr))
        chk("view: the gif played", not os.path.exists(os.path.join(W, ph, "never")) and int((st.get("after") or {}).get("frames", 0)) > 5, str(st))
        chk("view: frames waited behind a marker (the editor's markers were answered)", int((st.get("after") or {}).get("marks", 0)) >= 1, str(st))
    if ph.startswith("noxtv"):
        q = int(open(os.path.join(W, ph, "quit_ms")).read().strip() or -1) if os.path.exists(os.path.join(W, ph, "quit_ms")) else -1
        print("  :qa! to the end of the session: %d ms" % q)
        chk(ph + ": the editor quits at once on a terminal that never answers XTVERSION (the books hold no marker for it)", 0 <= q < 2500, "%d ms" % q)
    if ph.startswith("slow_") or ph.startswith("noxtv"):
        ev = {l.split()[1]: int(l.split()[0]) for l in read(ph, "events")}
        need = ("started", "uploaded", "answered") if ph.startswith("slow_static") else ("answered",)
        chk(ph + ": " + ("the upload started, the image came up and the palette's question was answered" if ph.startswith("slow_static") else "the palette's question was answered"),
            all(k in ev for k in need) and not os.path.exists(os.path.join(W, ph, "never")), str(ev))
        # (the last question the palette wrote is the one the user's change asked)
        t_set = ev.get("qwrite", max([t for t, v in zip(bg_ms, bg_log) if v == "light"] or [0]))
        osc_after = [t for k, t in zip(tr, tr_ms) if k == "osc" and t >= t_set]
        wait = (osc_after[0] - t_set) if osc_after else -1
        print("  the question written at %d ms was answered at %s ms (waited %d ms; the limit is 1000)" % (t_set, osc_after[:1], wait))
        if ph.startswith("slow_redraw"):
            # the precondition of the busy terminal: the palette's turn came while the UI process was writing the
            # change's redraw into the full queue (a system that cannot read the queue says so instead)
            if "uiunknown" in ev:
                print("  note %s: this system cannot read the tty's output queue: the palette's turn was not held" % ph)
            else:
                chk(ph + ": the UI process was writing the change's redraw when the palette's turn came (the case this test is for)",
                    "uiwriting" in ev, str(ev))
        if ph in ("slow_static011", "slow_redraw", "slow_redraw011"):
            # the precondition of the case: the terminal reaches the question later than its limit, whatever is
            # done about it. (Neovim 0.12 writes the plot's upload in paced segments, so there the question waits for
            # less than the limit and slow_static is the guard; the screen's own output is not paced.)
            chk(ph + ": the terminal reached the question later than its limit (the case this test is for)", wait > 1000, "waited %d ms" % wait)
    a, b = st.get("before"), st.get("after")
    chk(ph + ": the state was read before and after :set background=light", a is not None and b is not None, str(st))
    if a and b:
        chk(ph + ": 'background' is still light after the question and its answers", b["background"] == "light", b["background"])
        chk(ph + ": 'background' was set to light by the user and never back to dark (Neovim's handler never set it from the terminal)",
            "light" in bg_log and "dark" not in bg_log[bg_log.index("light"):], str(bg_log))
        chk(ph + ": the palette asked again for the change and its question was answered", int(b["queries"]) > int(a["queries"])
            and int(b["answers"]) > int(a["answers"]), "queries %s -> %s, answers %s -> %s" % (a["queries"], b["queries"], a["answers"], b["answers"]))
        chk(ph + ": none of the palette's answers was given to Neovim's handler", b["forwarded"] == a["forwarded"], "forwarded %s -> %s" % (a["forwarded"], b["forwarded"]))
        chk(ph + ": Neovim's handler is back after the window", int(b["handler"]) >= 1, b["handler"])
        if ph.startswith("slow_") or ph.startswith("noxtv"):
            chk(ph + ": the palette gave up on no question (its limit counts from when the terminal reached it)",
                b["fallbacks"] == a["fallbacks"] == "0", "fallbacks %s -> %s, %s" % (a["fallbacks"], b["fallbacks"], b["reason"]))
            chk(ph + ": the canvas is the terminal's own colour (OSC 11 answer, the pane's #222436)",
                b["canvas_source"] == "terminal" and b["canvas"] == "#222436", "%s %s" % (b["canvas_source"], b["canvas"]))
            chk(ph + ": Neovim's handler set 'background' at no time after the user's change (nothing in the options log after it)",
                "light" in bg_log and all(v == "light" for v in bg_log[bg_log.index("light"):]), "options log %s" % bg_log)
    chk(ph + ": no escape sequence was cut", not cuts, "%d cut" % len(cuts))
chk("no process or session was left", os.environ.get("LEAK") == "0", "leak")
if fails:
    print("STREAM-PALETTE-SCREEN: %d FAILED" % len(fails))
    sys.exit(1)
print("STREAM-PALETTE-SCREEN: ALL PASSED")
PY
