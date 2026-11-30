#!/usr/bin/env bash
# The headless Kitty graphics harness against real tmux (tests/lib/vkitty).
#
#   bash tests/screen/vkitty/vkitty_screen.sh [CASE ...]
#   VKITTY_ARTIFACTS=DIR bash tests/screen/vkitty/vkitty_screen.sh 2   (keeps the pictures and reports in DIR)
#
# Cases are named by number, as screen_lib.sh's run_cases selects them:
#   1  battery      every VT stream of tests/lib/vkitty/battery.py runs in a tmux
#                   pane (80x24, stdin in raw mode); the pane's capture and cursor
#                   must agree with the emulator's screen (text, width, style, cursor)
#   2  plot_fifo    a stored plot in a real notebook (nvim, the backend, tmux 160x50),
#                   recorded by the relay in the pane. The backend's graphics go to a
#                   FIFO (JUPYNVIM_TTY, the gfx channel), so one writer feeds the pane.
#                   The screen at the top and after scrolling must match tmux, the stream
#                   must show no interleaving (checks.py cuts: no cut sequence, no UTF-8
#                   splice, no dropped or foreign passthrough), and the plot's own pixels
#                   must be in its placeholder cells, over the whole 48 columns and the
#                   expected rows (checks.py tiles --expect-rows --expect-cols, fit-free)
#   3  plot_full    the same notebook with no FIFO: the graphics go through nvim's own
#                   stream (the full stream, the way a user runs it). Its grid and tiles
#                   checks run in full on a clean stream and on a stream whose only
#                   interference is UTF-8 splices (tmux keeps a split character whole, and
#                   so does the emulator). Until the in-order writer (nvim_ui_send in
#                   lua/jupynvim/notebook/image.lua) is in use, the case prints one
#                   SKIP line for the tiles when the recording shows cuts, passthrough
#                   drops, foreign tokens in a passthrough body or warnings, and one SKIP
#                   line for the grid when foreign tokens came out of a passthrough body.
#                   With the writer in use (in the tree, and nvim_ui_send in the Neovim
#                   that runs the case) nothing is skipped and every interleaving count
#                   must be 0.
#   4  kernel_plot  a notebook whose cell is run on the kernel: the matplotlib figure the
#                   kernel sends back must be shown in its natural box (the box the placeholder
#                   runs name: 50 x 15 cells for the 640 x 480 figure at 13 x 33 pixels a cell,
#                   checks.py fit), from one writer
#   5  snap_cursor the snapshot helper (vk_snap) on a program that only moves its cursor around
#                   the mark: the first attempt must be repeated (the cursor of the later capture
#                   differs from the one before the mark), and the settled snapshot's grid check,
#                   which compares the cursor with the emulator's at the mark, must pass. No nvim
#                   and no backend, so it runs in about 3 s.
#   6  writer_rule case 3 expects the in-order writer only when the tree has it and the Neovim
#                   that runs the case has nvim_ui_send (stub nvim on PATH; no tmux, no backend)
#   7  clients      the helpers of the remote matrix (vk_screen.sh): the editor runs in a pane of the
#                   run's tmux server with no relay in the pane (vk_pane_log pipes the pane's raw
#                   stream into a file), and its tmux client's terminal is a relay in a second
#                   private tmux server (vk_client). The relay's recording is what the terminal
#                   got: the plot's placeholders resolve (checks.py remote --resolve), no graphics
#                   command is wrapped any more (tmux unwrapped them) while every one in the pane
#                   stream is (--wrapped none and all), and tmux reads the terminal's XTVERSION
#                   answer as the client's termtype. What tmux hands the pane of the outer
#                   terminal's answers is read from the pane (the rule the model's hop tmux
#                   follows: a wrapped DSR is answered by the outer terminal, a raw XTVERSION is
#                   tmux's own; the outer terminal's answers to a wrapped DA1 and XTVERSION reach
#                   the pane too once tmux's start-up queries are done, which is printed, and the
#                   model leaves them unanswered). A second client with VK_CLIENT_ARGS (--profile kitty)
#                   attaches after the first one was detached (vk_client_quit), and its recording
#                   is a recording of kitty; a third runs behind a link (VK_CLIENT_LINK)
#   8  link         VK_LINK: nvim runs behind tests/lib/stream/tty_relay.py with a rate and an answer
#                   delay, between the relay (the terminal) and itself: the processes are relay,
#                   link, nvim, and the plot arrives whole through the link (the tiles check). The
#                   stream of that real run passes the remote checks that hold for a local nvim
#                   (the three questions, together: the link cuts writes where its rate falls, so
#                   not in one write; medium s, wrapped, no chunks, one upload per id, no image
#                   byte while it scrolls)
#   9  direct       a terminal that reads no shared memory and no file (--no-shm --no-file, as over
#                   ssh): the plot goes up by the direct medium, chunked, and checks.py remote reads
#                   the real stream (the questions, medium d, no graphics command between chunks,
#                   a status request after each transmission, its segments printed)
#   10 font         the relay's ctl `cell W H` on a real nvim in a pane: nvim gets the new grid (its
#                   columns and lines), the recording has the resize event with the cell, and the
#                   replay and the render measure the screen in the new cell
#
# The file medium (a terminal that reads no shared memory takes a plot by one temporary file, on each
# profile) is case_20 local_file of tests/screen/outputs/image_screen.sh, with the stored image, the
# media counts and the nothing-left checks that were case 7 here.
# Needs tmux (the private-server wrapper of tests/lib/screen/tmux.sh, tmux 3.5a is the
# version the battery was measured on), a python with numpy, Pillow built with
# raqm and fontTools for the harness (tests/lib/vkitty/requirements.txt), and the
# kernel's python with matplotlib for the plot pictures. Without the first, the
# test fails. Cases 2 to 4 start a real nvim and the backend (core/target/release).
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
# the helpers of the real-notebook cases (vk_launch, vk_snap, ...), shared with image_screen.sh
source "$ROOT/tests/lib/screen/vk_screen.sh"

# The cases of the remote matrix (7 to 10) call helpers that return 127 when they are missing, and a
# case leaves early on a failed helper: each marks the end of its body, and a case that started and
# did not get there fails at the end of the script (a case whose helper failed has said why already).
VK_STARTED=""
vk_case_start() { VK_RAN=$((VK_RAN + 1)); VK_STARTED="$VK_STARTED $1"; }
vk_case_end() { : > "$WORK/case_$1.ran"; }

# case_1 battery: every stream of the battery, one pane each, compared with the emulator
case_1() {
  VK_RAN=$((VK_RAN + 1))
  local name cur prev i names listed compared=0
  # The list is read before the loop, and its exit status and count are checked: a
  # --list that fails or names nothing must fail this case, not run zero streams and pass.
  names="$("$VKPY" -I "$VK/battery.py" --list)" \
    || { fail_later "battery: battery.py --list failed"; return 0; }
  listed="$(printf '%s\n' "$names" | grep -c .)"
  [ "$listed" -gt 0 ] || { fail_later "battery: battery.py --list named no stream"; return 0; }
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    stop_session
    "$VKPY" -I "$VK/battery.py" "$name" 80 24 "$WORK/b_$name.bin" \
      || { fail_later "battery $name: the stream could not be written"; continue; }
    tmux new-session -d -s "$S" -x 80 -y 24 \
      "stty raw -echo; cat '$WORK/b_$name.bin'; : > '$WORK/b_$name.done'; exec sleep 120"
    _jnv_poll 10 test -e "$WORK/b_$name.done" \
      || { fail_later "battery $name: the pane did not finish the stream in 10 s"; continue; }
    # cat has written the stream; wait until the pane has drawn all of it (the capture stops changing)
    prev=""
    for i in $(seq 1 60); do
      tmux capture-pane -t "=$S:" -p -e -N > "$WORK/b_$name.ansi"
      if [ "$i" -gt 1 ] && cmp -s "$WORK/b_$name.ansi" "$WORK/b_$name.prev"; then break; fi
      cp "$WORK/b_$name.ansi" "$WORK/b_$name.prev"
      sleep 0.1
    done
    cur="$(tmux display-message -p -t "=$S:" '#{cursor_x},#{cursor_y}')"
    stop_session
    compared=$((compared + 1))
    if "$VKPY" -I "$VK/grid_tmux.py" compare --stream "$WORK/b_$name.bin" --size 80x24 \
        --capture "$WORK/b_$name.ansi" --cursor "$cur" > "$WORK/b_$name.out" 2>&1; then
      echo "ok battery $name"
    else
      cat "$WORK/b_$name.out" >&2
      fail_later "battery $name: emulator and tmux differ"
    fi
  done <<< "$names"
  [ "$compared" -eq "$listed" ] || fail_later "battery: compared $compared of $listed streams"
}


# case_2 plot_fifo: the backend's graphics on the gfx FIFO (variant B)
case_2() {
  VK_RAN=$((VK_RAN + 1))
  local png="$WORK/plot_624.png" top
  vk_plot_png "$png" 624 528 || return 0
  vk_plot_flow plotb 1 "$png" || return 0
  top="$(cat "$WORK/top_plotb")"
  vk_grid plotb open
  vk_grid plotb scrolled
  vk_quit plotb
  vk_one_writer plotb
  vk_tiles plotb open "$png" --expect-rows 0:15 --expect-cols 0:47
  vk_tiles plotb scrolled "$png" --expect-rows "$top:15" --expect-cols 0:47
  vk_negative_controls plotb "$png"
  vk_stats plotb
  vk_artifact plotb open
  vk_artifact plotb scrolled
}


# case_3 plot_full: the full stream, no FIFO (variant A). The graphics go through nvim's stream.
# Without the FIFO and without JUPYNVIM_TTY the backend cannot attach to a terminal, so the
# editor's own writes carry the graphics, and the backend's second writer may land inside nvim's
# output. What that leaves in the recording decides what can still be checked (checks.py cuts).
case_3() {
  VK_RAN=$((VK_RAN + 1))
  local png="$WORK/plot_624.png" top writer
  vk_plot_png "$png" 624 528 || return 0
  vk_plot_flow plotf 0 "$png" || return 0
  top="$(cat "$WORK/top_plotf")"
  vk_quit plotf
  vk_interleave plotf || return 0
  echo "note plot_full: $VK_LINE"
  # The in-order writer is in use only when the tree has it and the Neovim this case runs has the
  # call it needs: on 0.11 image.lua falls back to the editor's stderr, which keeps the reduced
  # race, so the skip rule stays there and its reason is printed.
  writer="$(vk_writer_in_use)"
  if [ "$writer" = no-nvim ]; then
    echo "note plot_full: the tree has the in-order writer but this Neovim has no nvim_ui_send; the skip rule applies"
    writer=no
  fi
  # what the case fails and skips follows from the writer and the counts (checks.py case3)
  local rule f_fail f_grid f_tiles
  rule="$("$VKPY" -I -B "$VK/checks.py" case3 --writer "$writer" "$VK_CUTS" "$VK_SPLICES" "$VK_DROPS" "$VK_BODY" "$VK_WARNS")" \
    || { fail_later "vkitty plotf: checks.py case3 failed"; return 0; }
  read -r f_fail f_grid f_tiles <<EOF_RULE
$rule
EOF_RULE
  if [ "$f_fail" = "fail=yes" ]; then
    # one in-order writer: nothing may be interleaved, and every check runs
    fail_later "vkitty plotf: $VK_LINE with the in-order writer in the tree (nvim_ui_send); every count but warnings must be 0"
  fi
  if [ "$writer" = no ] && [ "$f_grid" = "grid=skip" ]; then
    # The second writer's bytes decide what the recording can prove. Foreign tokens that came out of
    # a passthrough body were drawn by the outer terminal outside tmux's grid, so the screen cannot
    # be compared. Cuts, splices, drops and warnings leave the emulator and tmux in agreement.
    echo "SKIP plot_full grid: $VK_BODY tokens other than APC came out of passthrough bodies, drawn by the outer terminal outside tmux's grid (the backend's second writer; the in-order writer is not in use)"
  fi
  if [ "$f_grid" = "grid=run" ]; then
    vk_grid plotf open
    vk_grid plotf scrolled
  fi
  if [ "$f_tiles" = "tiles=skip" ]; then
    # Splices alone never skip anything: under tmux they are harmless, and a run with only
    # splices has its grid and tiles checked in full.
    echo "SKIP plot_full tiles: the backend's second writer interleaved with nvim's output (cuts=$VK_CUTS tmux_drops=$VK_DROPS body_other=$VK_BODY warnings=$VK_WARNS; the in-order writer is not in use)"
    vk_stats plotf
    vk_artifact plotf open
    vk_artifact plotf scrolled
    return 0
  fi
  vk_tiles plotf open "$png" --expect-rows 0:15 --expect-cols 0:47
  vk_tiles plotf scrolled "$png" --expect-rows "$top:15" --expect-cols 0:47
  vk_negative_controls plotf "$png"
  vk_stats plotf
  vk_artifact plotf open
  vk_artifact plotf scrolled
}

# case_4 kernel_plot: a cell run on the kernel; the figure the kernel sends back is fitted in its box
case_4() {
  VK_RAN=$((VK_RAN + 1))
  vk_nb "$WORK/nb_kern.ipynb" kernel "$WORK/kern_ref.png" || return 0
  vk_launch kern "$WORK/nb_kern.ipynb" 1
  vk_wait_text "vkitty kernel" 20 \
    || { fail_later "vkitty kern: the notebook did not show its cell within 20 s"; return 0; }
  nv_sync || return 0
  # the kernel's start is announced in the message line, which may be redrawn before it is seen
  vk_wait_text "kernel 'python3' started" 30 || true
  k ":JupynvimRunCell" Enter
  if ! vk_wait_placeholders 60; then
    k ":JupynvimRunCell" Enter
    vk_wait_placeholders 60 \
      || { fail_later "vkitty kern: the kernel's figure never appeared (120 s, two runs)"; return 0; }
  fi
  nv_sync || return 0
  vk_snap kern ran || return 0
  vk_quit kern
  vk_grid kern ran
  vk_one_writer kern
  "$VKPY" -I "$VK/checks.py" fit "$WORK/rec_kern" ran || fail_later "vkitty kern ran: the figure is not fitted in its box"
  # the figure is 640 x 480 pixels: its natural box is 50 x 15 cells of 13 x 33 pixels, the picture drawn
  # 1:1 at the top left of the canvas (checks.py place; 150 is the room the 160-column pane gives it)
  "$VKPY" -I "$VK/checks.py" place "$WORK/rec_kern" ran --source "$WORK/kern_ref.png" --max-cols 150 \
    || fail_later "vkitty kern ran: the figure is not shown at its natural size and box"
  vk_artifact kern ran
}

# case_6 writer_rule: case 3 expects the in-order writer only when the tree has it and the Neovim
# that runs the case has nvim_ui_send. A stub nvim on PATH answers yes, no or nothing.
case_6() {
  VK_RAN=$((VK_RAN + 1))
  local bin="$WORK/stubbin" with="$WORK/image_with.lua" without="$WORK/image_without.lua"
  mkdir -p "$bin"
  printf '%s\n' 'if vim.api.nvim_ui_send then end' > "$with"
  printf '%s\n' 'local x = 1' > "$without"
  printf '%s\n' '#!/bin/sh' 'printf "%s" "$STUB_NVIM_OUT"' > "$bin/nvim"
  chmod +x "$bin/nvim"
  vk_writer_check yes "$with" yes
  vk_writer_check no "$with" no-nvim
  vk_writer_check "" "$with" no-nvim
  vk_writer_check "$(printf 'a warning\nyes')" "$with" yes
  vk_writer_check yes "$without" no
  vk_writer_check no "$without" no
}

# vk_writer_check NVIM_SAYS IMAGE EXPECTED: vk_writer_in_use with a stub nvim that prints NVIM_SAYS
vk_writer_check() {
  local says="$1" image="$2" want="$3" got
  got="$(PATH="$WORK/stubbin:$PATH" STUB_NVIM_OUT="$says" vk_writer_in_use "$image")"
  if [ "$got" = "$want" ]; then
    echo "ok writer rule: nvim says '$says', $(basename "$image") -> $got"
  else
    fail_later "vkitty writer rule: nvim says '$says' with $(basename "$image"): got '$got', expected '$want'"
  fi
}

# case_5 snap_cursor: a program that moves only its cursor, right after the relay acknowledges
# the first mark. The text never changes, so a snapshot helper that settles on the text alone
# accepts the first attempt, and the grid check then compares the later cursor (20,7) with the
# emulator's cursor at the mark (5,3). vk_snap also settles on the cursor, so it repeats the
# attempt and the second mark (cursor 20,7 on both sides) passes.
case_5() {
  VK_RAN=$((VK_RAN + 1))
  local out script="$WORK/launch_cur.sh" mover="$WORK/cursor_mover.py"
  cat > "$mover" <<'PY'
import os
import sys
import time

work = sys.argv[1]
os.write(1, b"\x1b[2J\x1b[Hcursor settle test\x1b[3;1Hrow three\x1b[4;6H")
deadline = time.monotonic() + 120
while time.monotonic() < deadline and not os.path.exists(work + "/ctl_cur.ack"):
    time.sleep(0.02)
time.sleep(0.05)
os.write(1, b"\x1b[8;21H")
open(work + "/cur_moved", "w").close()
while time.monotonic() < deadline and not os.path.exists(work + "/cur_quit"):
    time.sleep(0.05)
PY
  printf '%s\n' "cd $WORK && $VKPY -I $VK/relay.py --rec $WORK/rec_cur --ctl $WORK/ctl_cur --respond none -- $VKPY -I -B $mover $WORK" > "$script"
  stop_session
  tmux new-session -d -s "$S" -x 80 -y 24
  tmux send-keys -t "$S" "sh $script" Enter
  vk_wait_text "cursor settle test" 20 \
    || { tmux capture-pane -t "=$S:" -p >&2; fail_later "vkitty cur: the program did not show its text within 20 s"; return 0; }
  out="$(vk_snap cur settle)" || { echo "$out"; return 0; }
  echo "$out"
  case "$out" in
    *"(attempt 2)"*) ;;
    *) fail_later "vkitty cur: the cursor moved around the mark but the snapshot was not repeated ($out)" ;;
  esac
  _jnv_poll 10 test -e "$WORK/cur_moved" || fail_later "vkitty cur: the program never saw the first mark's acknowledgement"
  : > "$WORK/cur_quit"
  jnv_wait_file_eq "$WORK/rec_cur/done" done 30 \
    || fail_later "vkitty cur: the recording did not finish within 30 s of the program's end"
  stop_session
  vk_grid cur settle
}

# case_7 clients: see the header
case_7() {
  vk_case_start 7
  local png="$WORK/plot_624.png" nb="$WORK/nb_cli.ipynb" termtype
  vk_plot_png "$png" 624 528 || return 0
  vk_nb "$nb" stored "$png" || return 0
  stop_session
  tmux new-session -d -s "$S" -x 160 -y 50
  vk_pane_log ed || return 0
  vk_client c1 || return 0
  termtype="$(tmux list-clients -F '#{client_termtype}' | head -n 1)"
  case "$termtype" in
    ghostty*) echo "ok client c1: tmux names its terminal '$termtype'" ;;
    *) fail_later "vkitty c1: tmux names the client's terminal '$termtype', ghostty... expected (the relay's XTVERSION answer)" ;;
  esac
  # what tmux hands a program in its pane of the outer terminal's answers: a probe in the pane
  # writes each query wrapped in a DCS tmux; (and one raw) and saves what it reads back
  cat > "$WORK/dsr_probe.py" <<'PY'
import os
import select
import sys
import termios
import time
import tty


def wrap(q):
    return b"\x1bPtmux;" + q.replace(b"\x1b", b"\x1b\x1b") + b"\x1b\\"


def ask(q, wait):
    os.write(1, q)
    got = b""
    end = time.time() + wait
    while time.time() < end:
        if select.select([0], [], [], 0.1)[0]:
            got += os.read(0, 4096)
            end = min(end, time.time() + 0.3)
    return got


saved = termios.tcgetattr(0)
tty.setraw(0)
try:
    out = {"wrapped_dsr": ask(wrap(b"\x1b[5n"), 4), "wrapped_da1": ask(wrap(b"\x1b[c"), 1.5),
           "wrapped_xtv": ask(wrap(b"\x1b[>q"), 1.5), "raw_xtv": ask(b"\x1b[>q", 4)}
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, saved)
open(sys.argv[1] + ".tmp", "w").write(repr(out))
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
PY
  tmux send-keys -t "$S" "python3 -I -B $WORK/dsr_probe.py $WORK/dsr_probe.out" Enter
  _jnv_poll 30 test -s "$WORK/dsr_probe.out" || fail_later "vkitty c1: the probe in the pane did not finish within 30 s"
  "$VKPY" -I -B - "$WORK/dsr_probe.out" <<'PY' || fail_later "vkitty c1: the pane does not get the answers the model's hop tmux gives"
import ast
import sys
got = ast.literal_eval(open(sys.argv[1]).read())
assert got["wrapped_dsr"] == b"\x1b[0n", got
assert got["raw_xtv"].startswith(b"\x1bP>|") and b"ghostty" not in got["raw_xtv"], got
print("ok the pane gets the outer terminal's DSR answer out of a passthrough body, and a raw "
      "XTVERSION is answered by the multiplexer itself, not by the outer terminal")
print("note: the outer terminal's answers to a wrapped DA1 and XTVERSION reached the pane: %r %r"
      % (got["wrapped_da1"], got["wrapped_xtv"]))
PY
  tmux send-keys -t "$S" "clear; cd $WORK && env XDG_STATE_HOME=$WORK/state nvim -u $WORK/init.lua $nb" Enter
  vk_wait_text "vkitty plot" 30 || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "vkitty c1: the notebook did not show its heading within 30 s"
    return 0
  }
  vk_wait_placeholders 30 \
    || { fail_later "vkitty c1: no plot placeholder appeared within 30 s"; return 0; }
  nv_sync || return 0
  vk_snap c1 open || return 0
  vk_grid c1 open
  # the terminal's recording: the placeholders resolve to images it holds, one writer, nothing wrapped
  "$VKPY" -I "$VK/checks.py" remote "$WORK/rec_c1" --resolve open --no-gfx-between-chunks \
    --wrapped none || fail_later "vkitty c1: the client's terminal did not get the plot unwrapped"
  # the pane's stream: every graphics command wrapped (and none raw)
  "$VKPY" -I "$VK/checks.py" remote "$WORK/rec_c1" --wrapped all --stream "$WORK/pane_ed.log" \
    || fail_later "vkitty c1: the pane's stream holds a command that is not in a DCS tmux"
  # the two checks fail on the other stream (exit status 1, not a usage error)
  "$VKPY" -I "$VK/checks.py" remote "$WORK/rec_c1" --wrapped none --stream "$WORK/pane_ed.log" \
    > "$WORK/neg_wrapped.out" 2>&1
  [ "$?" -eq 1 ] || { cat "$WORK/neg_wrapped.out" >&2; fail_later "vkitty c1: --wrapped none passed the pane's wrapped stream"; }
  "$VKPY" -I "$VK/checks.py" remote "$WORK/rec_c1" --wrapped all > "$WORK/neg_wrapped2.out" 2>&1
  [ "$?" -eq 1 ] || { cat "$WORK/neg_wrapped2.out" >&2; fail_later "vkitty c1: --wrapped all passed the terminal's unwrapped stream"; }
  echo "ok negative control c1: --wrapped fails on the other stream"
  vk_client_quit c1
  jnv_wait_file_eq "$WORK/rec_c1/done" done 5 || fail_later "vkitty c1: the recording is not done after vk_client_quit"
  # a second client, another kind of terminal: kitty
  VK_CLIENT_ARGS="--profile kitty" vk_client c2 || return 0
  termtype="$(tmux list-clients -F '#{client_termtype}' | head -n 1)"
  case "$termtype" in
    kitty*) echo "ok client c2: tmux names its terminal '$termtype'" ;;
    *) fail_later "vkitty c2: tmux names the client's terminal '$termtype', kitty... expected (--profile kitty)" ;;
  esac
  grep -q '"profile":"kitty"' "$WORK/rec_c2/events.jsonl" \
    || fail_later "vkitty c2: the recording of VK_CLIENT_ARGS='--profile kitty' is not a kitty recording"
  vk_client_quit c2
  # a third client behind a link (VK_CLIENT_LINK): relay -> tty_relay -> tmux, and tmux still has
  # the terminal's name, so the link carried the answer back
  VK_CLIENT_LINK="$VKPY -I -B $ROOT/tests/lib/stream/tty_relay.py --out-rate 1024 --" vk_client c3 || return 0
  local cpid ppid
  cpid="$(cat "$WORK/clientpid_c3" 2>/dev/null)"
  ppid="$(ps -o ppid= -p "$cpid" 2>/dev/null | tr -d ' ')"
  case "$(ps -o command= -p "${ppid:-0}" 2>/dev/null)" in
    *tty_relay.py*) echo "ok client c3: the tmux client runs under the link (tty_relay.py, pid $ppid)" ;;
    *) fail_later "vkitty c3: the tmux client ($cpid) does not run under tty_relay.py (its parent $ppid)" ;;
  esac
  termtype="$(tmux list-clients -F '#{client_termtype}' | head -n 1)"
  case "$termtype" in
    ghostty*) echo "ok client c3: tmux names its terminal '$termtype' through the link" ;;
    *) fail_later "vkitty c3: tmux names the client's terminal '$termtype' through the link, ghostty... expected" ;;
  esac
  vk_client_quit c3
  k Escape
  k ":qa!" Enter
  jnv_wait_nvim_exit 30 || fail_later "vkitty c1: nvim did not exit within 30 s of :qa!"
  stop_session
  vk_case_end 7
}

# vk_chain PID: the command line of PID, then of each descendant, depth first (a lookup by parent
# pid only)
vk_chain() {
  local child
  ps -o command= -p "$1" 2>/dev/null
  for child in $(pgrep -P "$1" 2>/dev/null); do
    vk_chain "$child"
  done
}

# case_8 link: see the header
case_8() {
  vk_case_start 8
  local png="$WORK/plot_624.png" top chain
  vk_plot_png "$png" 624 528 || return 0
  VK_LINK="$VKPY -I -B $ROOT/tests/lib/stream/tty_relay.py --out-rate 512 --answer-delay-ms 20 --"
  vk_plot_flow linkc 0 "$png" || { VK_LINK=""; return 0; }
  VK_LINK=""
  top="$(cat "$WORK/top_linkc")"
  # the processes under the pane, by parent: the relay, the link under it, nvim under the link
  chain="$(vk_chain "$(tmux display-message -p -t "=$S:" '#{pane_pid}')")"
  if printf '%s\n' "$chain" | awk '
      /relay\.py --rec/ && !sr { r = NR; sr = 1 }
      /tty_relay\.py/ && !/relay\.py --rec/ && !sl { l = NR; sl = 1 }
      $1 ~ /nvim$/ && !sn { n = NR; sn = 1 }
      END { exit !(r && l && n && r < l && l < n) }'; then
    echo "ok link: the pane runs the relay, the link under it and nvim under the link"
  else
    printf '%s\n' "$chain" >&2
    fail_later "vkitty linkc: no relay -> tty_relay -> nvim chain under the pane (above)"
  fi
  vk_grid linkc open
  vk_grid linkc scrolled
  vk_quit linkc
  # the real stream (relay in a pane: hop tmux, so the editor's stream is wrapped): the three
  # questions together (--link: the link passes the editor's one write on in pieces of its own, so
  # the recording's writes are the link's; the one write is checked where nothing cuts the stream,
  # the dirc case below), shared memory, one upload per id, nothing in the middle of a chunk, and
  # no image byte while it scrolled
  local ids
  ids="$("$VKPY" -I -B "$VK/checks.py" stats "$WORK/rec_linkc" | sed -n 's/^image \([0-9][0-9]*\):.*/\1/p' | paste -sd, -)"
  [ -n "$ids" ] || fail_later "vkitty linkc: checks.py stats names no image"
  "$VKPY" -I "$VK/checks.py" remote "$WORK/rec_linkc" --queries s,t,d --link --medium s --wrapped all \
    --no-gfx-between-chunks --uploaded-ids "$ids" --order-first "$ids" --resolve scrolled \
    || fail_later "vkitty linkc: the remote checks fail on the real stream through the link"
  "$VKPY" -I "$VK/checks.py" remote "$WORK/rec_linkc" --since open --until scrolled --image-bytes-max 0 \
    || fail_later "vkitty linkc: image bytes were sent while the notebook scrolled"
  vk_tiles linkc open "$png" --expect-rows 0:15 --expect-cols 0:47
  vk_tiles linkc scrolled "$png" --expect-rows "$top:15" --expect-cols 0:47
  vk_case_end 8
}

# case_9 direct: see the header
case_9() {
  vk_case_start 9
  local png="$WORK/plot_624.png" ids out
  vk_plot_png "$png" 624 528 || return 0
  VK_RELAY_ARGS="--no-shm --no-file"
  vk_plot_flow dirc 0 "$png" || { VK_RELAY_ARGS=""; return 0; }
  VK_RELAY_ARGS=""
  vk_quit dirc
  ids="$("$VKPY" -I -B "$VK/checks.py" stats "$WORK/rec_dirc" | sed -n 's/^image \([0-9][0-9]*\):.*/\1/p' | paste -sd, -)"
  [ -n "$ids" ] || fail_later "vkitty dirc: checks.py stats names no image"
  out="$WORK/direct_remote.out"
  "$VKPY" -I "$VK/checks.py" remote "$WORK/rec_dirc" --queries s,t,d --medium d --wrapped all \
    --no-gfx-between-chunks --pace-after-each --uploaded-ids "$ids" --resolve scrolled > "$out" 2>&1 \
    || { cat "$out" >&2; fail_later "vkitty dirc: the remote checks fail on the real direct stream"; return 0; }
  cat "$out"
  grep -q '^remote: pace: image [0-9]*: [0-9]* segment' "$out" \
    || fail_later "vkitty dirc: --pace-after-each printed no segments"
  "$VKPY" -I "$VK/checks.py" remote "$WORK/rec_dirc" --since open --until scrolled --image-bytes-max 0 \
    || fail_later "vkitty dirc: image bytes were sent while the notebook scrolled"
  # the negative control: the same stream is not a shared memory one
  "$VKPY" -I "$VK/checks.py" remote "$WORK/rec_dirc" --medium s > "$WORK/neg_medium.out" 2>&1
  [ "$?" -eq 1 ] || { cat "$WORK/neg_medium.out" >&2; fail_later "vkitty dirc: --medium s passed a direct stream"; }
  echo "ok negative control dirc: --medium s fails on the direct stream"
  vk_case_end 9
}

# case_10 font: see the header
case_10() {
  vk_case_start 10
  local png="$WORK/plot_624.png" got i
  vk_plot_png "$png" 624 528 || return 0
  vk_nb "$WORK/nb_font.ipynb" stored "$png" || return 0
  vk_launch font "$WORK/nb_font.ipynb" 0
  vk_wait_text "vkitty plot" 20 || { fail_later "vkitty font: the notebook did not show its heading within 20 s"; return 0; }
  vk_wait_placeholders 20 || { fail_later "vkitty font: no plot placeholder appeared within 20 s"; return 0; }
  nv_sync || return 0
  vk_mark font before || return 0
  # the window is 160 x 50 cells of 13 x 33 px and 8 px more on each axis: 2088 x 1658 px. At
  # 16 x 40 px a cell it is (2088 - 8) / 16 = 130 columns and (1658 - 8) / 40 = 41 lines
  rm -f "$WORK/ctl_font.ack"
  perl -e 'alarm 10; open(my $f, ">", $ARGV[0]) or exit 1; print $f "cell 16 40\nmark after\n"; close $f' "$WORK/ctl_font" \
    || { fail_later "vkitty font: could not write to the relay"; return 0; }
  jnv_wait_file_eq "$WORK/ctl_font.ack" after 30 || { fail_later "vkitty font: the relay did not acknowledge the cell change"; return 0; }
  got=""
  for i in 1 2 3 4 5 6 7 8 9 10; do
    : > "$WORK/rec"
    tmux send-keys -t "$S" ":lua __rec(vim.o.columns .. 'x' .. vim.o.lines)" Enter
    nv_sync || return 0
    got="$(tail -n 1 "$WORK/rec" 2>/dev/null)"
    [ "$got" = 130x41 ] && break
    sleep 0.5
  done
  if [ "$got" = 130x41 ]; then
    echo "ok font: nvim has the new grid (130x41)"
  else
    fail_later "vkitty font: nvim reports '$got' after the cell change, 130x41 expected"
  fi
  vk_quit font
  "$VKPY" -I -B - "$VK" "$WORK/rec_font" <<'PY' || fail_later "vkitty font: the recording does not carry the font size change"
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1] + "/..")
from vkitty.recording import Recording
rec = Recording.load(sys.argv[2])
events = [e for e in rec.events if e.get("e") == "resize" and e.get("cell")]
assert [(e["cols"], e["rows"], e["cell"]) for e in events] == [(130, 41, [16, 40])], events
before, after = rec.snapshot(at="before"), rec.snapshot(at="after")
assert (before.cell_w, before.cell_h) == (13, 33), (before.cell_w, before.cell_h)
assert (after.cell_w, after.cell_h, after.cols, after.rows) == (16, 40, 130, 41), \
    (after.cell_w, after.cell_h, after.cols, after.rows)
from vkitty import render
pixels = render.render(after)
assert tuple(pixels.shape) == (2 * 4 + 41 * 40, 2 * 4 + 130 * 16, 3), pixels.shape
print("ok font: the recording carries the resize (130x41, cell 16x40) and the render is %dx%d px"
      % (pixels.shape[1], pixels.shape[0]))
PY
  vk_case_end 10
}

run_cases "$@"
[ "$VK_RAN" -gt 0 ] || [ -n "${JNV_SHARD:-}" ] || fail_later "no case selected"
# a case of the remote matrix that started and did not get to its end fails here
for c in $VK_STARTED; do
  [ -f "$WORK/case_$c.ran" ] || fail_later "vkitty case $c did not get to the end of its body"
done
# the clients' terminals (a second tmux server): stopped here, so that a process left over fails the test
_vk_term_stop || fail_later "the second tmux server did not stop cleanly (see above)"
finish "vkitty screen"
