#!/usr/bin/env bash
# The first frame of an open is the framed notebook, on a real terminal: Neovim
# runs in a pane of the private tmux server behind the recording relay of the
# Kitty harness (tests/lib/vkitty/relay.py, which answers as Ghostty does, so
# Neovim draws in synchronized updates). The bytes Neovim wrote are replayed
# into the harness's terminal and every frame, the screen at the end of each
# synchronized update, is judged by tests/lib/open/first_frame.py check: a frame
# that shows the first code cell's text must have the top border of its box on
# the nearest row above, and no row may show the first markdown cell as typed.
# The read's stand-in is judged too: what Neovim paints after the read of the
# notebook and before the open has filled the buffer (its blank rows). No case may
# show it (--no-stand-in), and a notebook read again goes from its old frame straight
# to its new one (S4, --all-framed: every frame from the mark to the last notebook
# frame is a framed notebook frame). The rules run first on made-up frames
# (first_frame.py selftest), so a rule that stopped biting is seen without a recording.
#
#   S1  :e of the notebook from a plain Neovim (the minimal config of
#       tests/lib/screen/screen_lib.sh), the mark taken just before the keys
#   S2  nvim with the notebook as its argument (launch)
#   S3  :e with the pinned LazyVim fixture (tests/lib/open/lazyvim.sh), its
#       FileType handlers and runtime files in the open
#   S4  :e! of the notebook S1 opened, once it had settled: the old framed notebook,
#       then the new one, no frame between them
#   JNV_FIRSTFRAME_EXTRA=1 adds one-off members:
#   X1  nvim -S of a session that :mksession made with the notebook in it, and the :e after it
#   X2  :sp of the notebook from an empty window
#   X3  LazyVim launch: nvim with the notebook as its argument
#
# Neovim draws in synchronized updates only when the terminal says it supports them (a reply to its
# DECRQM query of mode 2026, which Ghostty gives and neither tmux nor the harness's terminal model
# does), so a case tells it so itself: the reply a Ghostty gives is typed into the pane, and a
# launch holds Neovim's startup (--cmd) until the reply has gone in, so the first frame of the
# open is drawn the way a Ghostty user's is. Without the reply a recording holds no update, and
# the check says so.
#
# Each case waits for the framed screen and 1.5 s more (the kernel's start, the
# repaints of the first second), quits, and runs the check on its recording. It
# prints each frame with its time after the mark, and the time of the first
# framed frame.
#
#   bash tests/screen/open/first_frame_screen.sh [case numbers...]
#   (cases: 1 = S1 and S4, 2 = S2, 3 = S3, 4 = X1, 5 = X2, 6 = X3)
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
source "$ROOT/tests/lib/vkitty/python.sh"
VKPY="$(jnv_vkitty_python)" || { echo "FAIL first-frame screen: no python for the harness"; exit 1; }
VK="$ROOT/tests/lib/vkitty"
FF="$ROOT/tests/lib/open/first_frame.py"
FIXTURE="$ROOT/tests/fixtures/fast_open/first_frame.ipynb"
CODE='import math'
RAW='# first paint'
SETTLE=1.5

# the rules of the check, on made-up frames, before any recording
"$VKPY" -I "$FF" selftest || fail_later "first frame: the rules of the check failed on made-up frames (above)"

# ff_nb NAME: a fresh copy of the fixture, named by the case, printed
ff_nb() {
  mkdir -p "$WORK/nb_$1"
  cp "$FIXTURE" "$WORK/nb_$1/first_frame.ipynb"
  printf '%s\n' "$WORK/nb_$1/first_frame.ipynb"
}

# ff_launch NAME CONFIG [ARGS]: nvim under the relay in a new pane, told that the terminal does
# synchronized updates (ff_sync_on). CONFIG min is the minimal init, lv the LazyVim fixture's home.
# The state dir is the case's own (its undo files and cursor store), so a case never reads another's.
ff_launch() {
  local name="$1" cfg="$2" script="$WORK/launch_$1.sh" envs init=""
  shift 2
  mkdir -p "$WORK/state_$name" "$WORK/cache_$name"
  case "$cfg" in
    min)
      envs="XDG_STATE_HOME=$WORK/state_$name"
      init="-u $WORK/init.lua"
      ;;
    lv)
      envs="XDG_CONFIG_HOME=$LV_HOME/config XDG_DATA_HOME=$LV_HOME/data XDG_STATE_HOME=$WORK/state_$name"
      envs="$envs XDG_CACHE_HOME=$WORK/cache_$name JNV_TS_SITE_DIR=$LV_SITE JNV_REPO=$ROOT"
      ;;
  esac
  # Neovim's startup waits for the gate file, which ff_sync_on makes once the reply has gone in
  cat > "$WORK/gate_$name.lua" <<LUA
vim.wait(30000, function() return vim.uv.fs_stat("$WORK/gate_$name") ~= nil end, 5)
LUA
  # a script: a long line typed into the pane's shell is not reliably run
  cat > "$script" <<SH
cd $WORK && $VKPY -I $VK/relay.py --rec $WORK/rec_$name --ctl $WORK/ctl_$name --respond ghostty -- env $envs nvim --cmd 'luafile $WORK/gate_$name.lua' $init $*
SH
  stop_session
  tmux new-session -d -s "$S" -x 160 -y 50
  tmux send-keys -t "$S" "sh $script" Enter
  ff_sync_on "$name"
}

# ff_sync_on NAME: Neovim has asked its questions (its first output is in the recording): the
# answer of a terminal that does synchronized updates is typed into the pane, then the startup
# is let go, after the mark "go"
ff_sync_on() {
  local name="$1"
  _jnv_poll 20 test -s "$WORK/rec_$name/tui.bin" \
    || { fail_later "first frame $name: nvim wrote nothing within 20 s"; return 1; }
  tmux send-keys -t "$S" -l $'\x1b[?2026;2$y'
  sleep 0.3
  # the mark "go" is the moment the startup is let go: a launch's times are after it
  ff_mark "$name" go || return 1
  : > "$WORK/gate_$name"
}

_ff_has() { tmux capture-pane -t "=$S:" -p | grep -qE -- "$1"; }
# ff_wait_text REGEX SECS: the pane shows a row that matches
ff_wait_text() { _jnv_poll "$2" _ff_has "$1"; }
_ff_framed() {
  tmux capture-pane -t "=$S:" -p | "$VKPY" -I -B "$FF" screen --code "$CODE" --raw "$RAW"
}
# ff_wait_framed SECS: the pane shows the framed notebook
ff_wait_framed() { _jnv_poll "$1" _ff_framed; }

# ff_mark NAME MARK: a mark of the recording, acknowledged by the relay
ff_mark() {
  local name="$1" mark="$2"
  rm -f "$WORK/ctl_$name.ack"
  perl -e 'alarm 10; open(my $f, ">", $ARGV[0]) or exit 1; print $f "mark $ARGV[1]\n"; close $f' \
    "$WORK/ctl_$name" "$mark" \
    || { fail_later "first frame $name: could not send mark $mark to the relay"; return 1; }
  jnv_wait_file_eq "$WORK/ctl_$name.ack" "$mark" 40 \
    || { fail_later "first frame $name: the relay did not acknowledge mark $mark within 40 s"; return 1; }
}

# ff_quit NAME: quit nvim; the relay then writes the end and the done file
ff_quit() {
  local name="$1"
  k Escape
  k ":qa!" Enter
  jnv_wait_file_eq "$WORK/rec_$name/done" done 30 \
    || fail_later "first frame $name: the recording did not finish within 30 s of :qa!"
  stop_session
}

# ff_check NAME LABEL [ARGS]: the frames of the recording of NAME
ff_check() {
  local name="$1" label="$2" rc
  shift 2
  # a place to keep the recordings (a run that is looked at afterwards)
  if [ -n "${JNV_FIRSTFRAME_KEEP:-}" ]; then
    mkdir -p "$JNV_FIRSTFRAME_KEEP" && cp -R "$WORK/rec_$name" "$JNV_FIRSTFRAME_KEEP/rec_$name"
  fi
  "$VKPY" -I "$FF" check "$WORK/rec_$name" --code "$CODE" --raw "$RAW" --dump "$@" > "$WORK/check_${name}_${label}.txt" 2>&1
  rc=$?
  sed "s/^/  $label /" "$WORK/check_${name}_${label}.txt"
  if [ "$rc" -eq 0 ]; then
    echo "ok $label every frame of the open is framed and none is the read's stand-in"
  else
    fail_later "$label: a frame of the open is not the framed notebook, or is the read's stand-in (the frames above)"
  fi
}

# ff_empty NAME CONFIG: nvim with no file, up and idle
ff_empty() {
  ff_launch "$1" "$2"
  if [ "$2" = lv ]; then
    # the LazyVim dashboard, and the plugins that load after it
    ff_wait_text 'LazyVim|Find File|New File' 40 || { fail_later "$1: the LazyVim dashboard did not show within 40 s"; return 1; }
    sleep 3
  else
    ff_wait_text '^~' 20 || { fail_later "$1: nvim did not start within 20 s"; return 1; }
    sleep 1
  fi
}

# ff_open_by_keys NAME NB KEYS: the mark, then the keys of the open, then the framed screen
ff_open_by_keys() {
  local name="$1" nb="$2" keys="$3"
  ff_mark "$name" open || return 1
  tmux send-keys -t "$S" "$keys" Enter
  if ! ff_wait_framed 30; then
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "$name: the framed notebook did not show within 30 s of $keys"
    return 1
  fi
  sleep "$SETTLE"
}

case_1() {
  local nb
  nb="$(ff_nb s1)"
  ff_empty s1 min || return
  ff_open_by_keys s1 "$nb" ":e $nb" || { ff_quit s1; return; }
  # S4: the notebook read again once it has settled
  ff_mark s1 reload || { ff_quit s1; return; }
  tmux send-keys -t "$S" ":e!" Enter
  sleep 3
  ff_quit s1
  ff_check s1 S1 --mark open --until reload --no-stand-in first_frame.ipynb
  ff_check s1 S4 --mark reload --all-framed
}

case_2() {
  local nb
  nb="$(ff_nb s2)"
  ff_launch s2 min "$nb"
  if ! ff_wait_framed 30; then
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "S2: the framed notebook did not show within 30 s of the launch"
    ff_quit s2
    return
  fi
  sleep "$SETTLE"
  ff_quit s2
  ff_check s2 S2 --mark go --no-stand-in first_frame.ipynb
}

# the LazyVim fixture: its home, and the run's own parsers
lv_setup() {
  [ -n "${LV_HOME:-}" ] && return 0
  LV_SITE="${XDG_DATA_HOME:-}/nvim/site"
  source "$ROOT/tests/lib/open/lazyvim.sh" || return 1
  jnv_lazyvim_home || { fail_later "first frame: the LazyVim fixture could not be set up"; return 1; }
  LV_HOME="$JNV_LAZYVIM_HOME"
}

case_3() {
  local nb
  lv_setup || return
  nb="$(ff_nb s3)"
  ff_empty s3 lv || return
  ff_open_by_keys s3 "$nb" ":e $nb" || { ff_quit s3; return; }
  ff_quit s3
  ff_check s3 S3 --mark open --no-stand-in first_frame.ipynb
}

# the one-off members

# ff_make_session NAME: nvim shows the notebook, :mksession writes a session of it to
# $WORK/NAME.vim, nvim quits; the session's path is in SESS
ff_make_session() {
  local name="$1" nb
  nb="$(ff_nb "$name")"
  ff_launch "${name}a" min "$nb"
  ff_wait_framed 30 || { fail_later "$name: the notebook did not show for the session's first run"; ff_quit "${name}a"; return 1; }
  sleep "$SETTLE"
  k ":mksession! $WORK/$name.vim" Enter
  nv_sync
  ff_quit "${name}a"
  [ -s "$WORK/$name.vim" ] || { fail_later "$name: :mksession wrote no session"; return 1; }
  [ -n "${JNV_FIRSTFRAME_KEEP:-}" ] && mkdir -p "$JNV_FIRSTFRAME_KEEP" && cp "$WORK/$name.vim" "$JNV_FIRSTFRAME_KEEP/$name.vim"
  SESS="$WORK/$name.vim"
}

# X1: a session load, then the open it leads to. A session holds a notebook buffer (its buftype
# is acwrite) as `enew` plus `file <path>`, so no read runs and nvim -S shows the name with no
# cells; the user's next step is :e, which is the open judged (frames from the mark "open").
# When the session load opens the notebook itself (the row handed to r-sweep) the frames of
# that open are judged from the launch instead.
case_4() {
  [ "${JNV_FIRSTFRAME_EXTRA:-0}" = 1 ] || return 0
  local nb
  ff_make_session x1 || return
  nb="$WORK/nb_x1/first_frame.ipynb"
  ff_launch x1 min -S "$SESS"
  ff_wait_text 'first_frame\.ipynb' 30 || { fail_later "X1: the session did not show the notebook's buffer within 30 s"; ff_quit x1; return; }
  sleep 1
  if _ff_framed; then
    echo "  X1 the session load opened the notebook itself: its frames are judged from the launch"
    ff_quit x1
    ff_check x1 X1 --mark go --no-stand-in first_frame.ipynb
    return
  fi
  echo "  X1 the session load opened no notebook (the restored buffer has no cells): the :e that follows is judged"
  ff_open_by_keys x1 "$nb" ":e" || { ff_quit x1; return; }
  ff_quit x1
  ff_check x1 X1 --mark open --no-stand-in first_frame.ipynb
}

case_5() {
  [ "${JNV_FIRSTFRAME_EXTRA:-0}" = 1 ] || return 0
  local nb
  nb="$(ff_nb x2)"
  ff_empty x2 min || return
  ff_open_by_keys x2 "$nb" ":sp $nb" || { ff_quit x2; return; }
  ff_quit x2
  ff_check x2 X2 --mark open --no-stand-in first_frame.ipynb
}

case_6() {
  [ "${JNV_FIRSTFRAME_EXTRA:-0}" = 1 ] || return 0
  local nb
  lv_setup || return
  nb="$(ff_nb x3)"
  ff_launch x3 lv "$nb"
  if ! ff_wait_framed 60; then
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "X3: the framed notebook did not show within 60 s of the LazyVim launch"
    ff_quit x3
    return
  fi
  sleep "$SETTLE"
  ff_quit x3
  ff_check x3 X3 --mark go --no-stand-in first_frame.ipynb
}

run_cases "$@"
finish "first-frame screen"
