#!/usr/bin/env bash
# The helpers of the screen tests that run a real notebook under the headless Kitty graphics
# harness (tests/lib/vkitty): a notebook, nvim and the backend in a pane of a private tmux server
# with the relay between the pane and nvim, marks in the recording, settled snapshots, and the
# checks of tests/lib/vkitty/checks.py. Source it after tests/lib/screen/screen_lib.sh, from
# tests/screen/vkitty/vkitty_screen.sh and tests/screen/outputs/image_screen.sh.
#
# It sets VKPY (the harness python), VK (the harness folder), VK_RAN (the cases that ran) and ART
# (where pictures and reports are kept).
#
# vk_launch reads these, all optional: VK_RELAY_ARGS (added to the relay's arguments: --profile,
# --respond, --hop, --no-shm, --no-file, --leftover), VK_ENV_OPTS (options of env before the
# variables, such as -u TMUX), VK_ENV (more variables for nvim), VK_COLS and VK_ROWS (the pane,
# 160 x 50 by default), VK_INIT (the init file, $WORK/init.lua by default), VK_OUTER (a command that
# wraps the relay in the pane, such as the link of tests/lib/stream/tty_relay.py; nothing by default).
# (both scripts that source this file have sourced screen_lib.sh already: its WORK is set)
ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
[ -n "${WORK:-}" ] || source "$ROOT/tests/lib/screen/screen_lib.sh"
source "$ROOT/tests/lib/vkitty/python.sh"
VKPY="$(jnv_vkitty_python)" || { echo "FAIL vkitty screen: no python for the harness"; exit 1; }
VK="$ROOT/tests/lib/vkitty"
VK_RAN=0
# Pictures and reports of the plot cases. Outside the run dir when VKITTY_ARTIFACTS names one, so
# they survive the run's cleanup and a restart.
ART="${VKITTY_ARTIFACTS:-$JNV_RUN_ROOT/vkitty-artifacts}"
mkdir -p "$ART"

# ---------------------------------------------------------------- helpers ---
# The real-notebook cases (2 to 4). Each one runs nvim and the backend in a pane of a private
# tmux server, with the relay (tests/lib/vkitty/relay.py) between the pane and nvim. Every
# snapshot goes through vk_snap, so the mark in the recording and the tmux capture show the
# same screen.

# vk_plot_png PATH W H: a line plot of fixed data, W x H pixels, drawn by the kernel's python
# (matplotlib, Agg). The size is checked with the harness python and PIL.
vk_plot_png() {
  local path="$1" w="$2" h="$3"
  [ -n "${JNV_KERNEL_PYTHON:-}" ] || { fail_later "vkitty: no kernel python for the plot picture"; return 1; }
  "$JNV_KERNEL_PYTHON" - "$path" "$w" "$h" <<'PY' \
    || { fail_later "vkitty: matplotlib could not draw $path (the kernel needs matplotlib)"; return 1; }
import sys
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
path, w, h = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
fig = plt.figure(figsize=(w / 100, h / 100), dpi=100)
ax = fig.add_subplot(111)
ax.plot([1, 3, 2, 4, 2.5, 5], marker="o")
ax.set_title("vkitty plot")
fig.savefig(path, dpi=100)
PY
  "$VKPY" -I -B -c 'import sys
from PIL import Image
im = Image.open(sys.argv[1])
want = (int(sys.argv[2]), int(sys.argv[3]))
sys.exit(0 if im.size == want else "%s is %dx%d, %dx%d expected" % (sys.argv[1], im.size[0], im.size[1], want[0], want[1]))' \
    "$path" "$w" "$h" || { fail_later "vkitty: the plot picture $path is not ${w}x${h}"; return 1; }
}

# vk_nb PATH MODE PNG: a notebook. stored: a markdown heading, a code cell whose output is PNG
# (display_data, image/png), then a code cell. kernel: one code cell, no outputs (the cursor
# starts in it, so :JupynvimRunCell needs no navigation; the figure is 640 x 480 pixels, whatever the kernel's
# inline settings, and when a third argument names a file the kernel writes the same figure there as a PNG:
# the reference of what it sent).
vk_nb() {
  "$VKPY" -I -B - "$1" "$2" "${3:-}" <<'PY' || { fail_later "vkitty: cannot write the notebook $1"; return 1; }
import base64
import json
import sys
path, mode, png = sys.argv[1], sys.argv[2], sys.argv[3]


def code(i, src, outputs=()):
    return {"cell_type": "code", "id": "c%d" % i, "metadata": {}, "source": src,
            "execution_count": 1 if outputs else None, "outputs": list(outputs)}


if mode == "stored":
    with open(png, "rb") as fh:
        b64 = base64.b64encode(fh.read()).decode("ascii")
    out = {"output_type": "display_data", "metadata": {},
           "data": {"image/png": b64, "text/plain": "<Figure>"}}
    cells = [{"cell_type": "markdown", "id": "m1", "metadata": {}, "source": "# vkitty plot"},
             code(1, "plot()", [out]),
             code(2, "x = 1")]
elif mode == "kernel":
    ref = "\nplt.savefig(%r, dpi=100)" % png if png else ""
    cells = [code(1, "import matplotlib.pyplot as plt\n"
                     "get_ipython().run_line_magic('config', \"InlineBackend.print_figure_kwargs = "
                     "{'bbox_inches': None}\")\n"
                     "plt.figure(figsize=(6.4, 4.8), dpi=100)\nplt.plot([1, 3, 2, 4])\n"
                     "plt.title('vkitty kernel')" + ref + "\nplt.show()")]
else:
    sys.exit("vk_nb: unknown mode %r" % mode)
nb = {"cells": cells, "nbformat": 4, "nbformat_minor": 5,
      "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3",
                                  "language": "python"}}}
with open(path, "w", encoding="ascii") as fh:
    json.dump(nb, fh)
PY
}

# vk_launch NAME NB GFX: nvim on NB in a new pane of this run's tmux server, under the relay. The
# relay runs inside the pane, so its hop (auto) is tmux, the condition under which jupynvim wraps
# its escapes. GFX=1 gives the backend a FIFO for its graphics (JUPYNVIM_TTY, the gfx channel).
# VK_RELAY_ARGS, when set, is added to the relay's arguments (--profile, --no-shm, --no-file).
vk_launch() {
  local name="$1" nb="$2" gfx="${3:-0}" gfxarg="" gfxenv="" script="$WORK/launch_$1.sh"
  if [ "$gfx" = 1 ]; then
    gfxarg="--gfx-fifo $WORK/gfx_$name"
    gfxenv="JUPYNVIM_TTY=$WORK/gfx_$name"
  fi
  # The command goes into a script: a long line typed into the pane's shell was echoed, but never ran.
  printf '%s\n' "cd $WORK && ${VK_OUTER:-} $VKPY -I $VK/relay.py --rec $WORK/rec_$name --ctl $WORK/ctl_$name --respond ghostty $gfxarg ${VK_RELAY_ARGS:-} -- env ${VK_ENV_OPTS:-} $gfxenv ${VK_ENV:-} XDG_STATE_HOME=$WORK/state nvim -u ${VK_INIT:-$WORK/init.lua} $nb" > "$script"
  stop_session
  tmux new-session -d -s "$S" -x "${VK_COLS:-160}" -y "${VK_ROWS:-50}"
  tmux send-keys -t "$S" "sh $script" Enter
}

_vk_has_text() { tmux capture-pane -t "=$S:" -p | grep -qF -- "$1"; }
# vk_wait_text TEXT SECS: the pane shows TEXT
vk_wait_text() { _jnv_poll "$2" _vk_has_text "$1"; }
_vk_has_placeholders() {
  tmux capture-pane -t "=$S:" -p | "$VKPY" -I -B -c 'import sys
sys.exit(0 if "\U0010eeee" in sys.stdin.read() else 1)'
}
# vk_wait_placeholders SECS: the pane shows a Kitty placeholder (U+10EEEE)
vk_wait_placeholders() { _jnv_poll "$1" _vk_has_placeholders; }

# vk_mark NAME MARK: a mark of the recording of NAME, acknowledged by the relay. The ack of an
# earlier mark of this name is removed first: vk_snap repeats mark names, and an ack left by
# the earlier mark would look like this one, before the new mark is recorded.
vk_mark() {
  local name="$1" mark="$2"
  rm -f "$WORK/ctl_$name.ack"
  perl -e 'alarm 10; open(my $f, ">", $ARGV[0]) or exit 1; print $f "mark $ARGV[1]\n"; close $f' \
    "$WORK/ctl_$name" "$mark" \
    || { fail_later "vkitty $name: could not send mark $mark to the relay"; return 1; }
  jnv_wait_file_eq "$WORK/ctl_$name.ack" "$mark" 40 \
    || { fail_later "vkitty $name: the relay did not acknowledge mark $mark within 40 s"; return 1; }
}

# vk_snap NAME MARK: the only way a case takes a snapshot. Up to 5 attempts: capture A, wait
# 0.5 s, capture B (with the cursor, read right after it); when A and B differ the screen is
# still drawing, so the next attempt starts. When they agree, the mark is taken, 0.3 s later the
# capture C is written (with the cursor) and compared with B. Equal text and an equal cursor mean
# the mark shows the settled screen; anything else means the screen or the cursor changed around
# the mark, so the attempt repeats with the same mark name (checks use its last occurrence). The
# cursor counts because vk_grid compares the cursor of C with the emulator's at the mark: a
# program that only moves its cursor around the mark (nvim does, when a kernel start ends in the
# middle of a snapshot: it shows the message, blocks, then puts the cursor back) leaves the text
# unchanged and would fail that comparison on a correct tree.
vk_snap() {
  local name="$1" mark="$2" i cap="$WORK/cap_${1}_$2.ansi"
  for i in 1 2 3 4 5; do
    tmux capture-pane -t "=$S:" -p -e -N > "$WORK/snap_a_$name.ansi"
    sleep 0.5
    tmux capture-pane -t "=$S:" -p -e -N > "$WORK/snap_b_$name.ansi"
    tmux display-message -p -t "=$S:" '#{cursor_x},#{cursor_y}' > "$WORK/snap_b_$name.cur"
    cmp -s "$WORK/snap_a_$name.ansi" "$WORK/snap_b_$name.ansi" || continue
    vk_mark "$name" "$mark" || return 1
    sleep 0.3
    tmux capture-pane -t "=$S:" -p -e -N > "$cap"
    tmux display-message -p -t "=$S:" '#{cursor_x},#{cursor_y}' > "$cap.cur"
    if cmp -s "$cap" "$WORK/snap_b_$name.ansi" && cmp -s "$cap.cur" "$WORK/snap_b_$name.cur"; then
      echo "ok snap $name $mark (attempt $i)"
      return 0
    fi
  done
  fail_later "vkitty $name: screen never settled for $mark"
  return 1
}

# vk_quit NAME: quit nvim (the relay then writes the end and the done file)
vk_quit() {
  local name="$1"
  k Escape
  k ":qa!" Enter
  jnv_wait_file_eq "$WORK/rec_$name/done" done 30 \
    || fail_later "vkitty $name: the recording did not finish within 30 s of :qa!"
  stop_session
}

# vk_grid NAME MARK: the emulator's screen at the mark against the capture, and its cursor
vk_grid() {
  local name="$1" mark="$2" cur
  cur="$(cat "$WORK/cap_${name}_$mark.ansi.cur")"
  "$VKPY" -I "$VK/checks.py" grid "$WORK/rec_$name" "$mark" "$WORK/cap_${name}_$mark.ansi" \
    --cursor "$cur" || fail_later "vkitty $name $mark: the emulator's screen differs from tmux"
}

# vk_interleave NAME: how another writer's bytes mixed with nvim's in the recording of NAME
# (checks.py cuts). Prints the report and sets VK_LINE (its first line) and VK_CUTS, VK_SPLICES,
# VK_DROPS, VK_BODY and VK_WARNS from it. Returns 1 when the report is missing or malformed.
vk_interleave() {
  local name="$1" v
  "$VKPY" -I -B "$VK/checks.py" cuts "$WORK/rec_$name" > "$WORK/interleave_$name.txt" 2>&1 \
    || { cat "$WORK/interleave_$name.txt" >&2; fail_later "vkitty $name: checks.py cuts failed"; return 1; }
  cat "$WORK/interleave_$name.txt"
  VK_LINE="$(head -n 1 "$WORK/interleave_$name.txt")"
  # shellcheck disable=SC2086
  set -- $VK_LINE
  VK_CUTS=${1#cuts=}; VK_SPLICES=${2#splices=}; VK_DROPS=${3#tmux_drops=}
  VK_BODY=${4#body_other=}; VK_WARNS=${5#warnings=}
  for v in "$VK_CUTS" "$VK_SPLICES" "$VK_DROPS" "$VK_BODY" "$VK_WARNS"; do
    case "$v" in
      ''|*[!0-9]*) fail_later "vkitty $name: checks.py cuts printed '$VK_LINE', not the five counts"; return 1 ;;
    esac
  done
}

# vk_one_writer NAME: the recording of NAME shows one writer: no cut sequence, no UTF-8 splice,
# no passthrough that tmux drops and no foreign token in a passthrough body. Warnings are
# printed, not asserted.
vk_one_writer() {
  local name="$1"
  vk_interleave "$name" || return 0
  if [ "$VK_CUTS" -eq 0 ] && [ "$VK_SPLICES" -eq 0 ] && [ "$VK_DROPS" -eq 0 ] && [ "$VK_BODY" -eq 0 ]; then
    echo "ok one writer $name: $VK_LINE"
  else
    fail_later "vkitty $name: $VK_LINE, expected cuts=0 splices=0 tmux_drops=0 body_other=0 (another writer's bytes are interleaved with nvim's)"
  fi
}

# vk_artifact NAME MARK: the picture and the report of the recording at the mark, into ART
vk_artifact() {
  local name="$1" mark="$2"
  "$VKPY" -I "$VK/replay.py" "$WORK/rec_$name" --at "$mark" \
    --png "$ART/${name}_$mark.png" --report "$ART/${name}_$mark.json" \
    || fail_later "vkitty $name $mark: replay.py could not write the artifacts"
}

# vk_stats NAME: the graphics counts of the recording (the per-image wire bytes against the total,
# by the rule checks.py stats prints)
vk_stats() {
  local name="$1"
  "$VKPY" -I -B "$VK/checks.py" stats "$WORK/rec_$name" > "$WORK/stats_$name.txt" 2>&1 \
    || { cat "$WORK/stats_$name.txt" >&2; fail_later "vkitty $name: the graphics counts do not add up"; return 0; }
  cat "$WORK/stats_$name.txt"
}

# vk_plot_flow NAME GFX PNG: the stored plot on screen, then scrolled until its top image row is 3.
# Takes the snapshots "open" (before the scroll) and "scrolled" (its top row in toprow).
vk_plot_flow() {
  local name="$1" gfx="$2" png="$3" n top
  vk_nb "$WORK/nb_$name.ipynb" stored "$png" || return 1
  vk_launch "$name" "$WORK/nb_$name.ipynb" "$gfx"
  vk_wait_text "vkitty plot" 20 || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "vkitty $name: the notebook did not show its heading within 20 s"
    return 1
  }
  vk_wait_placeholders 20 \
    || { fail_later "vkitty $name: no plot placeholder appeared within 20 s"; return 1; }
  nv_sync || return 1
  vk_snap "$name" open || return 1
  top=-1
  for n in $(seq 1 40); do
    k C-e
    nv_sync || return 1
    tmux capture-pane -t "=$S:" -p -e -N > "$WORK/scroll_$name.ansi"
    top="$("$VKPY" -I "$VK/checks.py" toprow "$WORK/scroll_$name.ansi")"
    [ "$top" -ge 3 ] 2>/dev/null && break
  done
  [ "${top:--1}" -ge 3 ] 2>/dev/null \
    || { fail_later "vkitty $name: the plot did not scroll to its row 3 in 40 steps (toprow ${top:-none})"; return 1; }
  nv_sync || return 1
  vk_snap "$name" scrolled || return 1
  echo "$top" > "$WORK/top_$name"
}

# vk_tiles NAME MARK PNG [EXTRA...]: checks.py tiles on the recording at the mark
vk_tiles() {
  local name="$1" mark="$2" png="$3"
  shift 3
  "$VKPY" -I "$VK/checks.py" tiles "$WORK/rec_$name" "$mark" "$png" "$@" \
    || fail_later "vkitty $name $mark: the placeholder tiles differ from the picture"
}

# vk_negative_controls NAME PNG: the tile check must fail on a render without images and on a
# vertically flipped picture (exit status 1 exactly; 2 would be a usage error, not a failure)
vk_negative_controls() {
  local name="$1" png="$2" rc flipped="$WORK/flipped_$1.png"
  "$VKPY" -I -B -c 'import sys
from PIL import Image
Image.open(sys.argv[1]).transpose(Image.Transpose.FLIP_TOP_BOTTOM).save(sys.argv[2])' \
    "$png" "$flipped" || { fail_later "vkitty $name: could not flip the picture"; return 0; }
  "$VKPY" -I "$VK/checks.py" tiles "$WORK/rec_$name" open "$png" --no-images > "$WORK/neg_noimg_$name.out" 2>&1
  rc=$?
  if [ "$rc" -eq 1 ]; then
    echo "ok negative control $name: tiles with --no-images fail (exit 1)"
  else
    cat "$WORK/neg_noimg_$name.out" >&2
    fail_later "vkitty $name: tiles with --no-images exited $rc, expected 1"
  fi
  "$VKPY" -I "$VK/checks.py" tiles "$WORK/rec_$name" open "$flipped" > "$WORK/neg_flip_$name.out" 2>&1
  rc=$?
  if [ "$rc" -eq 1 ]; then
    echo "ok negative control $name: tiles against a flipped picture fail (exit 1)"
  else
    cat "$WORK/neg_flip_$name.out" >&2
    fail_later "vkitty $name: tiles against a flipped picture exited $rc, expected 1"
  fi
}

# vk_nvim_has_ui_send: the nvim that PATH gives a pane has nvim_ui_send (Neovim 0.12 and later)
vk_nvim_has_ui_send() {
  local got
  got="$(perl -e 'alarm 30; exec @ARGV' nvim --headless -u NONE -i NONE \
    -c 'lua io.stdout:write(vim.api.nvim_ui_send and "yes" or "no")' -c 'qa!' 2>/dev/null)"
  [ "${got##*$'\n'}" = yes ] || [ "$got" = yes ]
}

# vk_writer_in_use [IMAGE_LUA]: prints yes when the tree's image.lua has the in-order writer
# (nvim_ui_send) and this Neovim has the call, no when the tree lacks the writer, no-nvim when the
# tree has it and the Neovim does not.
vk_writer_in_use() {
  local image="${1:-$ROOT/lua/jupynvim/notebook/image.lua}"
  grep -q nvim_ui_send "$image" 2>/dev/null || { echo no; return 0; }
  if vk_nvim_has_ui_send; then echo yes; else echo no-nvim; fi
}
