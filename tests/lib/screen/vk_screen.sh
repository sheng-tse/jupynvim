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
# --respond, --hop, --no-shm, --no-file, --leftover, --xtversion), VK_ENV_OPTS (options of env
# before the variables, such as -u TMUX), VK_ENV (more variables for nvim), VK_COLS and VK_ROWS (the
# pane, 160 x 50 by default), VK_INIT (the init file, $WORK/init.lua by default), VK_OUTER (a command
# that wraps the relay in the pane; nothing by default) and VK_LINK (a command placed between the
# relay and nvim, `relay -- $VK_LINK env ... nvim`: the relay, which is the terminal, sits beyond
# it, as over a slow ssh link; such as `$VKPY -I -B tests/lib/stream/tty_relay.py --out-rate 512
# --answer-delay-ms 10 --`; nothing by default).
# (both scripts that source this file have sourced screen_lib.sh already: its WORK is set)
#
# The editor in a pane of the run's tmux server with no relay in that pane, and the terminals of its
# tmux clients (the cases that look at what tmux sends a terminal, and at what it sends one that
# attaches later):
#   vk_pane_log NAME     tmux pipe-pane -O of the pane of session $S into $WORK/pane_NAME.log: the raw
#                        stream the program in the pane wrote (checks.py remote --wrapped all|none
#                        --stream reads it). Start it before the program draws: its first bytes are
#                        not in the file otherwise.
#   vk_client NAME       a tmux client of session $S whose terminal is a relay. The relay runs in a
#                        pane of a second private tmux server (the run's, with -term added to its
#                        name; recorded in the run's tmux-sockets and stopped with the run), with
#                        hop none, --respond ghostty, --no-forward (the pane's own tmux would
#                        answer the client's queries too) and TMUX unset, and its child is
#                        `tmux -T RGB -L <the run's server> attach -t =$S` (a truecolor terminal:
#                        a placeholder names its image by a 24-bit colour). It records
#                        $WORK/rec_NAME (what the client wrote to its terminal: tmux unwraps the
#                        passthrough) and listens on $WORK/ctl_NAME, so vk_mark, vk_snap and the
#                        checks take NAME as they do for vk_launch. VK_CLIENT_ARGS is added to its
#                        relay arguments (--profile kitty, --leftover, --xtversion, --no-shm),
#                        VK_CLIENT_LINK is a command placed between the relay and the tmux client
#                        (a link, as VK_LINK is for nvim), VK_COLS and VK_ROWS give the terminal's
#                        size, VK_CLIENT_CAP the seconds after which its relay is stopped (900 by
#                        default). The client is attached when vk_client returns, or the case
#                        fails, and tmux has had the terminal's XTVERSION answer by then
#                        (`#{client_termtype}`; for 10 s at most).
#   vk_client_quit NAME  detach-client for that client; its relay ends with its child and finishes
#                        the recording of NAME (done); its pane and the terminal's session are gone.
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
# VK_RELAY_ARGS, when set, is added to the relay's arguments (--profile, --no-shm, --no-file), and
# VK_LINK is the command between the relay and nvim.
vk_launch() {
  local name="$1" nb="$2" gfx="${3:-0}" gfxarg="" gfxenv="" script="$WORK/launch_$1.sh"
  if [ "$gfx" = 1 ]; then
    gfxarg="--gfx-fifo $WORK/gfx_$name"
    gfxenv="JUPYNVIM_TTY=$WORK/gfx_$name"
  fi
  # The command goes into a script: a long line typed into the pane's shell was echoed, but never ran.
  printf '%s\n' "cd $WORK && ${VK_OUTER:-} $VKPY -I $VK/relay.py --rec $WORK/rec_$name --ctl $WORK/ctl_$name --respond ghostty $gfxarg ${VK_RELAY_ARGS:-} -- ${VK_LINK:-} env ${VK_ENV_OPTS:-} $gfxenv ${VK_ENV:-} XDG_STATE_HOME=$WORK/state nvim -u ${VK_INIT:-$WORK/init.lua} $nb" > "$script"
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

# ---------------------------------------------------------- tmux clients ---
# The second private tmux server that holds the relays of the clients. Its socket is the run's
# server's with -term added (so it carries the prefix jnv-<run id>- that the suite's process finder
# looks for), and it is recorded in the run's tmux-sockets, so a run that dies leaves nothing that
# the next run's setup does not clean. It exits with its last session (exit-empty), and a session
# ends with its relay, which has a time cap, so nothing outlives VK_CLIENT_CAP seconds.
_vk_term_tmux() { jnv_tmux_aux term -f "$WORK/term_tmux.conf" "$@"; }

# _vk_term_up: the second server runs
_vk_term_up() { [ -n "$(_vk_term_tmux display-message -p '#{pid}' 2>/dev/null)" ]; }

# _vk_term_record: the second server's pid and socket go into the run's tmux-sockets (once per
# server: the server exits with its last session, and a later client starts another one)
_vk_term_record() {
  local out pid path
  out="$(_vk_term_tmux display-message -p '#{pid} #{socket_path}' 2>&1)" || return 0
  pid="${out%% *}"
  path="${out#* }"
  [ -n "$pid" ] && [ -z "${pid//[0-9]/}" ] \
    || { fail_later "vkitty: the second tmux server did not report its pid: $out"; return 1; }
  [ "$(cat "$WORK/term_pid" 2>/dev/null)" != "$pid" ] || return 0
  printf '%s\n' "$pid" > "$WORK/term_pid"
  printf '%s\t%s\t%s\n' "$path" "$pid" "$(jnv_proc_ident "$pid")" >> "$JNV_RUN_ROOT/tmux-sockets"
}

# _vk_term_stop [SESSION]: the processes of the session's panes (of every pane and the server
# without one) are recorded as tests/lib/screen/tmux.sh records them, the session (or the server)
# is killed, and the call returns once every recorded process has ended (1 when one had to be
# stopped). Nothing to do when the server is not up.
_vk_term_stop() {
  local session="${1:-}" panes words snap
  _vk_term_up || return 0
  if [ -n "$session" ]; then
    panes="$(_vk_term_tmux list-panes -s -t "=$session:" -F '#{pane_pid} #{pane_tty}' 2>/dev/null)"
  else
    panes="$(_vk_term_tmux list-panes -a -F '#{pane_pid} #{pane_tty}' 2>/dev/null)
$(_vk_term_tmux display-message -p '#{pid}' 2>/dev/null)"
  fi
  words="$(_jnv_snap_words "$panes")"
  # shellcheck disable=SC2086
  snap="$(_jnv_procs snapshot $words)"
  if [ -n "$session" ]; then
    _vk_term_tmux kill-session -t "=$session" 2>/dev/null
  else
    _vk_term_tmux kill-server 2>/dev/null
  fi
  printf '%s\n' "$snap" | _jnv_procs reap --timeout 10 \
    --label "$(basename "$0") second tmux server ${session:-server}"
}

# the server goes with the run, before the case's work dir is removed (hooks run last added first)
_vk_term_stop_all() {
  _vk_term_stop || echo "FAIL vkitty: the second tmux server did not stop cleanly (LEAK above)" >&2
}
jnv_on_exit _vk_term_stop_all

_vk_client_attached() {
  local pid
  pid="$(cat "$WORK/clientpid_$1" 2>/dev/null)"
  [ -n "$pid" ] || return 1
  tmux list-clients -F '#{client_pid}' 2>/dev/null | grep -qx "$pid"
}

_vk_client_named() {
  local pid
  pid="$(cat "$WORK/clientpid_$1" 2>/dev/null)"
  [ -n "$pid" ] || return 1
  tmux list-clients -F '#{client_pid} #{client_termtype}' 2>/dev/null \
    | awk -v p="$pid" '$1 == p && NF > 1 { found = 1 } END { exit !found }'
}

# vk_client NAME: a relay as a terminal, attached to session $S (see the top of this file)
vk_client() {
  local name="$1" script="$WORK/client_$1.sh" attach="$WORK/client_attach_$1.sh"
  rm -f "$WORK/clientpid_$name" "$WORK/ctl_$name.ack"
  [ -f "$WORK/term_tmux.conf" ] \
    || printf '%s\n' 'set -g status off' 'set -g default-terminal xterm-256color' \
      'set -g remain-on-exit off' 'set -g history-limit 2000' > "$WORK/term_tmux.conf"
  # the child of the relay: a shell that writes the pid tmux will have (exec keeps it), so that
  # vk_client_quit finds this client among the server's
  cat > "$attach" <<EOF_ATTACH
echo \$\$ > $WORK/clientpid_$name
exec env -u TMUX -u TMUX_PANE TMUX_TMPDIR='${JNV_TMUX_TMPDIR:-}' tmux -u -T RGB -L $JNV_TMUX_SOCKET attach-session -t '=$S'
EOF_ATTACH
  printf '%s\n' "cd $WORK && exec perl -e 'alarm ${VK_CLIENT_CAP:-900}; exec @ARGV' $VKPY -I $VK/relay.py --rec $WORK/rec_$name --ctl $WORK/ctl_$name --respond ghostty --hop none --no-forward ${VK_CLIENT_ARGS:-} -- ${VK_CLIENT_LINK:-} sh $attach" > "$script"
  _vk_term_tmux new-session -d -s "$name" -x "${VK_COLS:-160}" -y "${VK_ROWS:-50}" "sh $script" \
    || { fail_later "vkitty $name: the client's terminal did not start"; return 1; }
  _vk_term_record || return 1
  _jnv_poll 30 _vk_client_attached "$name" \
    || { fail_later "vkitty $name: no tmux client attached to $S within 30 s"; return 1; }
  # tmux learns the terminal's name from its XTVERSION answer, which the relay gives a moment later
  # (best effort: a relay that answers none, --respond none in VK_CLIENT_ARGS, leaves it empty)
  _jnv_poll 10 _vk_client_named "$name" || true
}

# vk_client_quit NAME: detach that client; its relay ends with its child and finishes the recording
vk_client_quit() {
  local name="$1" pid client
  pid="$(cat "$WORK/clientpid_$name" 2>/dev/null)"
  client="$(tmux list-clients -F '#{client_pid} #{client_name}' 2>/dev/null \
    | awk -v p="$pid" '$1 == p { print $2; exit }')"
  [ -z "$client" ] || tmux detach-client -t "$client"
  jnv_wait_file_eq "$WORK/rec_$name/done" done 30 || {
    # the detach did not end it: the relay stops its child (SIGTERM) on the control FIFO's quit
    perl -e 'alarm 10; open(my $f, ">", $ARGV[0]) or exit 1; print $f "quit\n"; close $f' \
      "$WORK/ctl_$name"
    jnv_wait_file_eq "$WORK/rec_$name/done" done 30 \
      || fail_later "vkitty $name: the recording did not finish within 30 s of the detach"
  }
  _vk_term_stop "$name" \
    || fail_later "vkitty $name: the client's terminal did not stop cleanly (LEAK above)"
}

# vk_pane_log NAME [TARGET]: the raw stream of the pane (what its program writes from now on) piped
# into $WORK/pane_NAME.log; TARGET is the pane (the pane of session $S by default)
vk_pane_log() {
  local name="$1" target="${2:-=$S:}"
  : > "$WORK/pane_$name.log"
  tmux pipe-pane -O -t "$target" \
    "exec perl -e 'alarm 900; exec @ARGV' cat >> '$WORK/pane_$name.log'" \
    || { fail_later "vkitty $name: pipe-pane of $target failed"; return 1; }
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

# vk_nvim_0115_dir: the folder of a Neovim 0.11.5 (JNV_NVIM_0115 names it; else the isolated copy of a folder env/ that
# a parent of the tree holds), or nothing. A case that runs on 0.11.5 puts it first on the PATH of its pane, and prints
# one SKIP line when this prints nothing.
vk_nvim_0115_dir() {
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
