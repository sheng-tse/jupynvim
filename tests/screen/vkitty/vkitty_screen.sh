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

run_cases "$@"
[ "$VK_RAN" -gt 0 ] || [ -n "${JNV_SHARD:-}" ] || fail_later "no case selected"
finish "vkitty screen"
