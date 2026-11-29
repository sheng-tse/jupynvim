#!/usr/bin/env bash
# The terminal's identity and the medium question on a real screen (families.md F2 of the w2-remote plan): a real
# nvim with the real library and backend in a pane of a private tmux server (160 x 50), under the relay of
# tests/lib/vkitty that records what the editor writes and answers as Ghostty would (or as another terminal, or
# not at all), and checks.py remote on the recording. One stored plot, cell 13 x 33 pixels, image_scale = 1.
# Pictures are drawn only for a terminal that names itself Ghostty or kitty and confirms a medium; the question is
# three a=q in one write (shared memory, a file, direct); no answer within 1500 ms, three refusals, or another
# terminal's name mean text mode (half blocks), and an answer after the limit still counts.
#
# Cases are named by number as screen_lib.sh's run_cases selects them, or by name:
#   1  order        M1: the Ghostty model (relay default, no tmux): --queries s,t,d, one write, the plot by
#                   shared memory (t=s), its placeholders resolve; the same behind tmux (hop tmux, the question
#                   wrapped); M2: the same on the kitty profile
#   2  file         M3: a terminal that reads files, not shared memory (--no-shm): the plot goes by t=t
#   3  direct       M4: over ssh (--no-shm --no-file): the direct question's OK makes the medium direct, o=z
#   4  silence      M5: no answer to anything and nothing read (--respond none --no-shm --no-file): the question,
#                   then nothing; text at 1500 ms (+- 150 ms) with the environment saying kitty, with it saying
#                   nothing and behind tmux; half blocks on the screen, no placeholder; :qa within 500 ms. And a
#                   terminal that reads the object, answers nothing and names nothing: text at 1500 ms too
#   5  xterm        M6: a plain terminal that names itself (--respond plain --xtversion 'XTerm(390)'): text at its
#                   XTVERSION answer, long before 1500 ms, whatever the environment says
#   6  named        M7: TERM_PROGRAM=iTerm.app and the other names the environment gives, no tmux: nothing at all is
#                   written (no APC, no XTVERSION request), half blocks; and GNU screen (STY): the same
#   7  wezterm      M8: WezTerm by its XTVERSION answer with every a=q answered OK: the question is asked, then
#                   text mode, no graphics after it
#   8  late         M14: over ssh with the terminal's answers 2500 ms late (tty_relay --answer-delay-ms 2500): text
#                   at 1500 ms, then pictures (direct) when the answers come; the picture is placed and resolves
#   9  ssh011       M12: Neovim 0.11.5 over ssh (--no-shm --no-file, the model answers XTVERSION as Ghostty): the
#                   direct step at 1500 ms by the terminal's name, the plot goes by o=z, nothing typed into the
#                   notebook; M13: silence on 0.11.5 is text mode, and with the environment saying kitty the direct
#                   step is taken at the limit (Neovim 0.11 is handed no answer to the question)
#
# The cases that run on Neovim 0.11.5 (9) put it first on PATH themselves: JNV_NVIM_0115 names its folder, else an
# env/nvim-0.11.5/nvim-macos-arm64/bin that a parent of the tree holds; with neither the case prints one SKIP line.
# Every case needs tmux and a python with numpy and Pillow for the harness (tests/lib/vkitty/requirements.txt) and
# the kernel's python with matplotlib for the plot. MS_KEEP=DIR keeps the recordings in DIR for a look afterwards.
#
#   bash tests/screen/remote/medium_screen.sh [case numbers or names...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
source "$ROOT/tests/lib/screen/vk_screen.sh"
IMG="$ROOT/tests/fixtures/images"

# ms_init NAME: the editor's init: the plugin, the sync, the state dump and a log of what the decision did:
# "question T" when the editor first asked (the poll sees it within 10 ms), "graphics BOOL MEDIUM T" at each
# User JupynvimGraphics, "text_rows T" and "picture_rows T" when the first half block / the first placeholder is in
# the buffer's virtual lines (T in ms of the editor's own clock)
ms_init() {
  local name="$1"
  cat > "$WORK/ms_init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false, image_scale = 1 })
function _G.__sync(n) local f = io.open("$WORK/sync.tmp", "w"); f:write(tostring(n)); f:close(); os.rename("$WORK/sync.tmp", "$WORK/sync") end
local function ms() return math.floor(vim.uv.hrtime() / 1e6) end
local function put(s) local f = io.open("$WORK/events_$name.log", "a"); if f then f:write(s .. "\n"); f:close() end end
vim.api.nvim_create_autocmd("User", { pattern = "JupynvimGraphics", callback = function(ev)
  put(("graphics %s %s %d"):format(tostring(ev.data.graphics), tostring(ev.data.medium), ms()))
end })
do
  local asked, text, pic
  local t = vim.uv.new_timer()
  t:start(10, 10, vim.schedule_wrap(function()
    local I = package.loaded["jupynvim.notebook.image"]
    if I and not asked and (I._probe_asks or 0) > 0 then asked = true; put("question " .. ms()) end
    if not (text and pic) then
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(b) then
          for _, m in ipairs(vim.api.nvim_buf_get_extmarks(b, -1, 0, -1, { details = true })) do
            for _, vl in ipairs(m[4].virt_lines or {}) do
              for _, chunk in ipairs(vl) do
                if not text and chunk[1]:find("\u{2580}", 1, true) then text = true; put("text_rows " .. ms()) end
                if not pic and chunk[1]:find("\u{10EEEE}", 1, true) then pic = true; put("picture_rows " .. ms()) end
              end
            end
          end
        end
      end
    end
  end))
end
-- the decision as the editor holds it, for a case to read back
function _G.__state(name)
  local I = require("jupynvim.notebook.image")
  local function try(f, ...) local ok, v = pcall(f, ...); if ok then return v end end
  local id, why = I.identity()
  local out = { graphics = I.graphics(), medium = try(I.medium), identity = id, identity_why = why, why = I.why(),
                renderer = try(I.renderer), modified = vim.bo.modified, lines = vim.api.nvim_buf_line_count(0),
                images = (try(I.stats) or {}).images, xtversion = I._xtversion, probe_asks = I._probe_asks or 0 }
  if out.graphics == nil then out.graphics = vim.NIL end
  local f = io.open("$WORK/state_" .. name .. ".tmp", "w")
  f:write(vim.json.encode(out))
  f:close()
  os.rename("$WORK/state_" .. name .. ".tmp", "$WORK/state_" .. name .. ".json")
end
LUA
  VK_INIT="$WORK/ms_init.lua"
}

# ms_state NAME: the editor's decision, written to $WORK/state_NAME.json
ms_state() {
  rm -f "$WORK/state_$1.json"
  tmux send-keys -t "$S" ":lua __state('$1')" Enter
  _jnv_poll 20 test -s "$WORK/state_$1.json" || { fail_later "medium $1: the state of the editor was not written"; return 1; }
}
# ms_get NAME 'EXPR': a value of the state (python; d is the state)
ms_get() {
  "$VKPY" -I -B -c 'import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$WORK/state_$1.json" "$2" 2>/dev/null
}

# ms_nb: the notebook of every case, one stored plot
ms_nb() {
  vk_plot_png "$WORK/plot.png" 640 480 || return 1
  vk_nb "$WORK/nb.ipynb" stored "$WORK/plot.png" || return 1
}

ms_has_half_block() { tmux capture-pane -t "=$S:" -p | grep -q "$(printf '\xe2\x96\x80')"; }
ms_has_placeholder() { tmux capture-pane -t "=$S:" -p | grep -q "$(printf '\xf4\x8e\xbb\xae')"; }

# a check whose verdict is a duration (the decision at 1500 ms, within 150 ms) can fail on noise that is not the
# code's when other sections run at once: deferred there, judged alone (the protocol of image_screen.sh)
MS_OVER=0
ms_timed() {
  local name="$1" what="$2" rc
  shift 2
  "$@"; rc=$?
  [ "$MS_OVER" = 1 ] && rc=1
  [ "$rc" = 0 ] && return 0
  if [ -n "${JNV_SECTION_QUIET:-}" ]; then
    echo "  deferred $name  -- $what"
    printf '%s\n' "$name" >> "$WORK/deferred"
  else
    fail_later "$what"
  fi
  return 0
}
ms_finish() {
  local out rc n
  if [ -z "${JNV_SECTION_QUIET:-}" ] || [ ! -s "$WORK/deferred" ]; then finish "$1"; fi
  out="$(finish "$1")"; rc=$?
  printf '%s\n' "$out"
  if [ "$rc" = 0 ]; then
    n="$(grep -c '' "$WORK/deferred")"
    printf '%d timing check(s) over their limit beside other sections: %s\n' "$n" "$(paste -sd';' "$WORK/deferred" | sed 's/;/; /g')" > "$JNV_SECTION_QUIET"
    printf '\n%d TIMING CHECK(S) DEFERRED: the suite runs this again alone\n' "$n"
  fi
  exit "$rc"
}

# ms_events NAME WANT LO HI [LATE_LO LATE_HI]: from the log of the editor's own clock: the decided value changes
# are WANT (a list: "false", or "false true"), the first one comes LO to HI ms after the question, and, when WANT
# has two, the second one LATE_LO to LATE_HI ms after it. The deadlines are a duration: ms_timed
ms_events() {
  local name="$1"
  shift
  ms_timed "$name: the decision comes when it should (events)" "medium $name: the decision did not come when it should (the log above)" \
    "$VKPY" -I -B - "$WORK/events_$name.log" "$@" <<'PY'
import sys

path, want = sys.argv[1], sys.argv[2].split()
lo, hi = float(sys.argv[3]), float(sys.argv[4])
late = (float(sys.argv[5]), float(sys.argv[6])) if len(sys.argv) > 6 else None
asked = None
graphics = []
for line in open(path):
    p = line.split()
    if p[0] == "question" and asked is None:
        asked = int(p[1])
    elif p[0] == "graphics":
        graphics.append((p[1], p[2], int(p[3])))
print("events: question at %s, decisions %s" % (asked, graphics))
if asked is None:
    sys.exit("no question was written")
got = [g[0] for g in graphics]
if got != want:
    sys.exit("the decided values were %r, %r expected" % (got, want))
ok = True
d0 = graphics[0][2] - asked
print("events: the first decision %d ms after the question (%d to %d ms expected)" % (d0, lo, hi))
ok = ok and lo <= d0 <= hi
if late:
    d1 = graphics[1][2] - asked
    print("events: the second decision %d ms after the question (%d to %d ms expected)" % (d1, late[0], late[1]))
    ok = ok and late[0] <= d1 <= late[1]
sys.exit(0 if ok else 1)
PY
}

# ms_quit_within NAME MS: :qa! and nvim gone within MS ms of it (a duration: ms_timed)
ms_quit_within() {
  local name="$1" ms="$2"
  vk_mark "$name" quit0 || return 1
  tmux send-keys -t "$S" ":qa!" Enter
  jnv_wait_file_eq "$WORK/rec_$name/done" done 30 || fail_later "medium $name: the recording did not finish within 30 s of :qa!"
  stop_session
  ms_timed "$name: nvim quits within $ms ms of :qa!" "medium $name: nvim did not quit within $ms ms of :qa!" \
    "$VKPY" -I -B - "$WORK/rec_$name" "$ms" "$ROOT/tests/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[3])
from vkitty.recording import Recording
rec = Recording.load(sys.argv[1])
t_mark = rec.events[rec.marks["quit0"]]["t"]
t_last = max(ev["t"] for ev in rec.events if ev.get("e") == "data" and ev.get("ch") == "tui")
gap = (t_last - t_mark) * 1000.0
print("quit: the last byte of nvim came %.0f ms after :qa! (within %s ms expected)" % (gap, sys.argv[2]))
sys.exit(0 if gap <= float(sys.argv[2]) else 1)
PY
}

# ms_keep NAME: MS_KEEP=DIR keeps the recording of NAME in DIR
ms_keep() { [ -z "${MS_KEEP:-}" ] || cp -R "$WORK/rec_$1" "$MS_KEEP/" 2>/dev/null; }

# ms_remote NAME ARGS...: checks.py remote on the recording (a FAIL line when it does not hold)
ms_remote() {
  local name="$1"
  shift
  "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_$name" "$@" \
    || fail_later "medium $name: what the editor wrote is not what the case expects (checks.py remote $*)"
}

# ms_clean NAME: nothing was typed into the notebook since it was opened (an answer the editor cannot take,
# Neovim 0.11, is typed as keys)
ms_clean() {
  local m
  m="$(ms_get "$1" 'd.get("modified", "none")')"
  if [ "$m" = "False" ]; then echo "ok $1: the notebook is as it was opened, nothing was typed into it"
  else fail_later "medium $1: the notebook buffer is modified after the open ($m: the terminal's answers were typed into it?)"; fi
}

# ms_launch NAME: the notebook shown in a new pane. VK_RELAY_ARGS, VK_ENV, VK_ENV_OPTS and VK_LINK are the case's.
ms_launch() {
  local name="$1"
  ms_nb || return 1
  ms_init "$name"
  vk_launch "$name" "$WORK/nb.ipynb" 0
  vk_wait_text "plot()" 25 || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "medium $name: the notebook did not show within 25 s"
    return 1
  }
}

# ms_clear_env: back to the default environment of the cases
ms_clear_env() { VK_RELAY_ARGS=""; VK_ENV=""; VK_ENV_OPTS=""; VK_LINK=""; VK_OUTER=""; }
# no tmux between the editor and the terminal: the editor is not in tmux, the terminal is the model with no hop
MS_NO_TMUX="-u TMUX -u TMUX_PANE"

# ms_graphics NAME MEDIUMWORD EXTRA...: a case where the pictures are drawn: the placeholders show, the snapshot is
# taken, the editor is asked what it decided, and the recording says the questions, the medium and that every
# placeholder resolves
ms_graphics() {
  local name="$1" medium="$2"
  shift 2
  vk_wait_placeholders 40 || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "medium $name: no placeholder appeared within 40 s"
    return 1
  }
  nv_sync || return 1
  vk_snap "$name" open || return 1
  ms_state "$name" || return 1
  ms_clean "$name"
  if [ "$(ms_get "$name" 'd["graphics"]')" = "True" ]; then echo "ok $name: the editor decided graphics (medium $(ms_get "$name" 'd["medium"]'))"
  else fail_later "medium $name: the editor did not decide graphics: $(ms_get "$name" 'd["why"]')"; fi
  vk_quit "$name"
  ms_remote "$name" --queries s,t,d --medium "$medium" --resolve open "$@"
  ms_keep "$name"
}

# ms_text NAME EXTRA...: a case where text mode is chosen: half blocks on the screen, no placeholder, no medium, and
# nothing after the questions
ms_text() {
  local name="$1"
  shift
  _jnv_poll 30 ms_has_half_block || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "medium $name: no half block on the screen within 30 s"
    return 1
  }
  sleep 1
  nv_sync || return 1
  vk_snap "$name" open || return 1
  ms_state "$name" || return 1
  ms_clean "$name"
  if [ "$(ms_get "$name" 'd["graphics"]')" = "False" ]; then echo "ok $name: the editor decided text mode ($(ms_get "$name" 'd["why"]'))"
  else fail_later "medium $name: the editor did not decide text mode: graphics $(ms_get "$name" 'd["graphics"]'), $(ms_get "$name" 'd["why"]')"; fi
  if ms_has_placeholder; then fail_later "medium $name: a placeholder cell on the screen in text mode"; fi
  ms_quit_within "$name" 500
  ms_keep "$name"
}

# ---------------------------------------------------------------- 1 order ---

case_1() {
  VK_RAN=$((VK_RAN + 1))
  # M1: the Ghostty model, no tmux in between
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX"
  VK_RELAY_ARGS="--hop none"
  ms_launch order || return 0
  ms_graphics order s
  # the same behind tmux: the questions go out wrapped, and the editor's name for the terminal is the environment's
  ms_clear_env
  ms_launch order_tmux || return 0
  ms_graphics order_tmux s --wrapped all
  # M2: the kitty profile
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX"
  VK_RELAY_ARGS="--hop none --profile kitty"
  ms_launch order_kitty || return 0
  ms_graphics order_kitty s
  ms_clear_env
}

# ----------------------------------------------------------------- 2 file ---

case_2() {
  VK_RAN=$((VK_RAN + 1))
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX"
  VK_RELAY_ARGS="--hop none --no-shm"
  ms_launch file || return 0
  ms_graphics file t
  ms_clear_env
}

# --------------------------------------------------------------- 3 direct ---

case_3() {
  VK_RAN=$((VK_RAN + 1))
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX"
  VK_RELAY_ARGS="--hop none --no-shm --no-file"
  ms_launch direct || return 0
  ms_graphics direct d
  # the transmission is zlib in chunks (o=z) and the direct question was answered OK, the other two refused
  "$VKPY" -I -B "$VK/checks.py" uploads "$WORK/rec_direct" --medium d --once --count 1 --key-present o \
    || fail_later "medium direct: the plot did not go direct with o=z (checks.py uploads)"
  ms_clear_env
}

# ------------------------------------------------------------- 4 silence ---

# one silence run: ENVOPTS for env, and the log of the decision: text at 1500 ms
ms_silence() {
  local name="$1"
  ms_launch "$name" || return 0
  ms_text "$name"
  ms_events "$name" "false" 1350 1650
  ms_remote "$name" --queries s,t,d --medium none --no-graphics-after-queries
}

case_4() {
  VK_RAN=$((VK_RAN + 1))
  # nothing reads and nothing answers (--respond none gives no answers, --no-shm --no-file leave every object where
  # it is: the tap would unlink what the terminal reads, and an unlink is a confirmation too). The environment says
  # kitty (the suite's own KITTY_WINDOW_ID=1)
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX"
  VK_RELAY_ARGS="--hop none --respond none --no-shm --no-file"
  ms_silence silence_kitty
  # the environment says nothing
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR"
  VK_RELAY_ARGS="--hop none --respond none --no-shm --no-file"
  ms_silence silence_none
  # behind tmux (the editor is in the pane, tmux names no terminal): the environment says nothing
  ms_clear_env
  VK_ENV_OPTS="-u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR"
  VK_RELAY_ARGS="--respond none --no-shm --no-file"
  ms_silence silence_tmux
  # a step confirmed (the terminal reads the object and answers nothing) by a terminal that names nothing: text mode
  # at the limit
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR"
  VK_RELAY_ARGS="--hop none --respond none"
  ms_silence unnamed
  ms_clear_env
}

# --------------------------------------------------------------- 5 xterm ---

case_5() {
  VK_RAN=$((VK_RAN + 1))
  local name=xterm
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX"
  VK_RELAY_ARGS="--hop none --respond plain --xtversion 'XTerm(390)'"
  ms_launch $name || return 0
  ms_text $name
  # decided at the XTVERSION answer, long before the limit (the poll that sees the question is 10 ms apart: the answer may be seen first)
  ms_events $name "false" -100 1000
  ms_remote $name --queries s,t,d --medium none --no-graphics-after-queries
  ms_clear_env
}

# --------------------------------------------------------------- 6 named ---

# ms_named NAME: nothing of the protocol is written at all: no graphics command and no XTVERSION request, half
# blocks, :qa within 500 ms (the editor never asked the terminal anything about pictures)
ms_named() {
  local name="$1"
  ms_launch "$name" || return 0
  _jnv_poll 30 ms_has_half_block || { tmux capture-pane -t "=$S:" -p >&2; fail_later "medium $name: no half block within 30 s"; return 0; }
  sleep 2
  nv_sync || return 0
  vk_snap "$name" open || return 0
  ms_state "$name" || return 0
  ms_clean "$name"
  if [ "$(ms_get "$name" 'd["graphics"]')" = "False" ] && [ "$(ms_get "$name" 'd["probe_asks"]')" = "0" ]; then
    echo "ok $name: text mode at once, no question asked ($(ms_get "$name" 'd["why"]'))"
  else
    fail_later "medium $name: graphics $(ms_get "$name" 'd["graphics"]'), $(ms_get "$name" 'd["probe_asks"]') questions: $(ms_get "$name" 'd["why"]')"
  fi
  if ms_has_placeholder; then fail_later "medium $name: a placeholder cell in text mode"; fi
  ms_quit_within "$name" 500
  "$VKPY" -I -B - "$WORK/rec_$name" "$ROOT/tests/lib" <<'PY' || fail_later "medium $name: the editor wrote graphics or asked XTVERSION for a terminal the environment names"
import re
import sys
sys.path.insert(0, sys.argv[2])
from vkitty.recording import Recording
rec = Recording.load(sys.argv[1])
raw = rec._data["tui"]
snap = rec.snapshot()
xt = len(re.findall(rb"\x1b\[>0?q", raw))
gfx = raw.count(b"\x1b_G")
print("named terminal: %d APC, %d graphics commands, %d XTVERSION requests in %d bytes" % (snap.stats["apc"], gfx, xt, len(raw)))
sys.exit(0 if snap.stats["apc"] == 0 and gfx == 0 and xt == 0 else 1)
PY
  ms_remote "$name" --queries none
}

case_6() {
  VK_RAN=$((VK_RAN + 1))
  # (the kitty variable of the suite's environment is taken away: the name the environment gives is the other terminal's)
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR"
  VK_ENV="TERM_PROGRAM=iTerm.app"
  VK_RELAY_ARGS="--hop none"
  ms_named named_iterm
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR"
  VK_ENV="WEZTERM_PANE=3"
  VK_RELAY_ARGS="--hop none"
  ms_named named_wezterm
  # GNU screen: its own variable, with the Ghostty variable a window started in Ghostty keeps (screen wins)
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX"
  VK_ENV="STY=1234.pts-0.host"
  VK_RELAY_ARGS="--hop none"
  ms_named named_screen
  ms_clear_env
}

# ------------------------------------------------------------- 7 wezterm ---

case_7() {
  VK_RAN=$((VK_RAN + 1))
  local name=wezterm
  ms_clear_env
  VK_ENV_OPTS="$MS_NO_TMUX"
  VK_RELAY_ARGS="--hop none --xtversion 'WezTerm 20240203-110809-5046fc22'"
  ms_launch $name || return 0
  ms_text $name
  # the questions were asked and answered OK, the name decided: text, as soon as the name came
  ms_events $name "false" -100 1000
  ms_remote $name --queries s,t,d --medium none --no-graphics-after-queries
  ms_clear_env
}

# ----------------------------------------------------------------- 8 late ---

case_8() {
  VK_RAN=$((VK_RAN + 1))
  local name=late
  ms_clear_env
  # ssh over a slow link: the terminal reads neither shared memory nor files (an unlink would confirm a step at
  # once, whatever the link), and its answers, the refusals and the direct question's OK, come 2500 ms late
  VK_ENV_OPTS="$MS_NO_TMUX"
  VK_RELAY_ARGS="--hop none --no-shm --no-file"
  VK_LINK="$VKPY -I -B $ROOT/tests/lib/stream/tty_relay.py --answer-delay-ms 2500 --"
  ms_launch $name || return 0
  # half blocks first (1500 ms), the pictures when the answers come: the editor's own log says when each was in the
  # buffer (the window between is a second, shorter than a screen poll can promise to land in)
  vk_wait_placeholders 40 || { tmux capture-pane -t "=$S:" -p >&2; fail_later "medium $name: no placeholder within 40 s of the late answers"; return 0; }
  nv_sync || return 0
  vk_snap $name open || return 0
  ms_state $name || return 0
  ms_clean $name
  if [ "$(ms_get $name 'd["graphics"]')" = "True" ]; then echo "ok $name: graphics decided after the late answers (medium $(ms_get $name 'd["medium"]'))"
  else fail_later "medium $name: the editor did not take the late answers: $(ms_get $name 'd["why"]')"; fi
  vk_quit $name
  ms_events $name "false true" 1350 1650 2300 4500
  "$VKPY" -I -B - "$WORK/events_$name.log" <<'PY' || fail_later "medium $name: the half blocks were not in the buffer before the placeholders"
import sys
t = {}
for line in open(sys.argv[1]):
    p = line.split()
    if p[0] in ("text_rows", "picture_rows") and p[0] not in t:
        t[p[0]] = int(p[1])
print("rows:", t)
sys.exit(0 if "text_rows" in t and "picture_rows" in t and t["text_rows"] < t["picture_rows"] else 1)
PY
  ms_remote $name --queries s,t,d --medium d --resolve open
  ms_keep $name
  ms_clear_env
}

# ---------------------------------------------------------------- 9 ssh011 ---

ms_011() {
  local d old="$PATH"
  d="$(vk_nvim_0115_dir)"
  if [ -z "$d" ]; then
    echo "SKIP medium screen $1: no Neovim 0.11.5 (JNV_NVIM_0115 names its folder)"
    return 0
  fi
  PATH="$d:$PATH"
  echo "note $1: $(nvim --version | head -1)"
  "$@"
  PATH="$old"
}

ms_ssh011() {
  local name=ssh011
  ms_clear_env
  # the terminal's name is what decides on 0.11, where no answer is handed over: the environment says nothing here
  VK_ENV_OPTS="$MS_NO_TMUX -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR"
  VK_RELAY_ARGS="--hop none --no-shm --no-file"
  ms_launch $name || return 0
  vk_wait_placeholders 40 || { tmux capture-pane -t "=$S:" -p >&2; fail_later "medium $name: no placeholder within 40 s"; return 0; }
  nv_sync || return 0
  vk_snap $name open || return 0
  ms_state $name || return 0
  ms_clean $name
  if [ "$(ms_get $name 'd["graphics"]')" = "True" ] && [ "$(ms_get $name 'd["medium"]')" = "direct" ]; then
    echo "ok $name: graphics, direct, by the terminal's name ($(ms_get $name 'd["identity_why"]'))"
  else
    fail_later "medium $name: graphics $(ms_get $name 'd["graphics"]'), medium $(ms_get $name 'd["medium"]'): $(ms_get $name 'd["why"]')"
  fi
  vk_quit $name
  ms_events $name "true" 1350 1650
  ms_remote $name --queries s,t,d --medium d --resolve open
  ms_keep $name
  ms_clear_env
  # M13: silence on 0.11.5 (nothing reads, nothing answers, the environment says nothing) is text mode
  VK_ENV_OPTS="$MS_NO_TMUX -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR"
  VK_RELAY_ARGS="--hop none --respond none --no-shm --no-file"
  ms_launch silence011 || return 0
  ms_text silence011
  ms_events silence011 "false" 1350 1650
  ms_remote silence011 --queries s,t,d --medium none --no-graphics-after-queries
  ms_clear_env
  # the same silence from a terminal the environment names kitty (the suite's own KITTY_WINDOW_ID=1): Neovim 0.11 is
  # handed no answer, so the direct step is taken at the limit by the name the environment gives (the rule of P4)
  VK_ENV_OPTS="$MS_NO_TMUX"
  VK_RELAY_ARGS="--hop none --respond none --no-shm --no-file"
  ms_launch silence011_kitty || return 0
  vk_wait_placeholders 40 || { tmux capture-pane -t "=$S:" -p >&2; fail_later "medium silence011_kitty: no placeholder within 40 s"; return 0; }
  nv_sync || return 0
  vk_snap silence011_kitty open || return 0
  ms_state silence011_kitty || return 0
  ms_clean silence011_kitty
  vk_quit silence011_kitty
  ms_events silence011_kitty "true" 1350 1650
  ms_remote silence011_kitty --queries s,t,d --medium d --resolve open
  ms_clear_env
}

case_9() {
  VK_RAN=$((VK_RAN + 1))
  ms_011 ms_ssh011
}

# ms_case_numbers NAME...: the cases named on the command line, by number, in MS_ARGS (run_cases takes numbers)
ms_case_numbers() {
  local a
  MS_ARGS=()
  for a in "$@"; do
    case "$a" in
      order) a=1 ;; file) a=2 ;; direct) a=3 ;; silence) a=4 ;; xterm) a=5 ;; named) a=6 ;; wezterm) a=7 ;;
      late) a=8 ;; ssh011) a=9 ;;
    esac
    MS_ARGS+=("$a")
  done
}

[ "${JNV_IMAGE_FORCE_OVER:-}" != 1 ] || MS_OVER=1
# (run_cases at the start of a line: tests/spec/suite/sections_spec.sh checks that every screen test split into blocks
# calls it there)
ms_case_numbers "$@"
run_cases ${MS_ARGS[@]+"${MS_ARGS[@]}"}
[ "$VK_RAN" -gt 0 ] || [ -n "${JNV_SHARD:-}" ] || fail_later "no case selected"
ms_finish "medium screen"
