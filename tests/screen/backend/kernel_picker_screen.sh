#!/usr/bin/env bash
# A kernelspec whose interpreter is gone, on a real screen: a real nvim under
# tmux with the real backend and a real kernel opens a notebook that names
# the kernelspec python3, whose interpreter does not exist (the report from
# a cluster where a conda install was removed), next to a python3-jnvok that
# works. The kernelspecs live in a JUPYTER_PATH of this test's own and the
# backend has a home of its own, so no other spec is there.
#
#   P1 open: the screen shows the started notice that names python3-jnvok
#      and the missing path, and a cell runs on the kernel it started
#   P2 :JupynvimKernel marks the python3 row [broken: <path> is missing] and
#      leaves the working row as it was
#   P3 choosing the broken row shows the one line (with the hint), nothing is
#      sent to the backend, and the kernel that runs keeps running and runs a
#      cell again
#
#   bash tests/screen/backend/kernel_picker_screen.sh
#   JNV_SCREEN_SHOW=1 bash tests/screen/backend/kernel_picker_screen.sh   also prints the screen after each step
#
# Standalone: it sources tests/lib/screen/tmux.sh (the run env and a private
# tmux server).
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
BIN="$ROOT/core/target/release/jupynvim-core"
[ -x "$BIN" ] || { echo "SKIP kernel_picker_screen: build core first ($BIN)"; exit 0; }
source "$ROOT/tests/lib/screen/tmux.sh"
[ -n "${JNV_KERNEL_PYTHON:-}" ] && [ -x "$JNV_KERNEL_PYTHON" ] \
  || { echo "FAIL kernel_picker_screen: JNV_KERNEL_PYTHON is not an interpreter"; exit 1; }

# Under the run's TMPDIR (macOS mktemp ignores TMPDIR for -t or no template)
WORK="$(mktemp -d "$TMPDIR/jupynvim_kpick.XXXXXX")"
S="jupy_kpick_$$"
cleanup() { jnv_tmux_stop; rm -rf "$WORK"; }
jnv_on_exit cleanup
FAILS=0
GONE="/nonexistent/jnv-miniconda3/bin/python"

fail() { echo "FAIL $1"; FAILS=$((FAILS + 1)); }

# The kernelspecs: python3 (its interpreter is gone) and python3-jnvok (the
# run's python; its display name sorts first).
mkdir -p "$WORK/jupyter/kernels/python3" "$WORK/jupyter/kernels/python3-jnvok" "$WORK/home"
cat > "$WORK/jupyter/kernels/python3/kernel.json" <<JSON
{"argv": ["$GONE", "-m", "ipykernel_launcher", "-f", "{connection_file}"],
 "display_name": "Python 3 (jnv broken)", "language": "python"}
JSON
cat > "$WORK/jupyter/kernels/python3-jnvok/kernel.json" <<JSON
{"argv": ["$JNV_KERNEL_PYTHON", "-m", "ipykernel_launcher", "-f", "{connection_file}"],
 "display_name": "A Python (jnvok)", "language": "python"}
JSON

# Every notice also goes to notes.log (level and text), so a case can read what
# was said when the screen has moved on.
cat > "$WORK/init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
local orig_notify = vim.notify
vim.notify = function(msg, level, o)
  local f = io.open("$WORK/notes.log", "a")
  if f then f:write(tostring(level or 2) .. " " .. tostring(msg):gsub("\n", " | ") .. "\n"); f:close() end
  return orig_notify(msg, level, o)
end
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false })
local function put(name, s)
  local f = io.open("$WORK/" .. name .. ".tmp", "w"); f:write(s); f:close()
  os.rename("$WORK/" .. name .. ".tmp", "$WORK/" .. name)
end
function _G.__sync(n) put("sync", tostring(n)) end
LUA

# One code cell that counts its runs: pick1 after the first, pick2 after the second.
cat > "$WORK/nb.ipynb" <<'JSON'
{"cells": [{"cell_type": "code", "id": "c1", "metadata": {}, "execution_count": null,
            "outputs": [], "source": "n = globals().get('n', 0) + 1\nprint('pick' + str(n))"}],
 "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}},
 "nbformat": 4, "nbformat_minor": 5}
JSON
SRC="globals().get"

poll() {
  local n=$(($1 * 10)); shift
  while :; do
    "$@" && return 0
    [ "$n" -gt 0 ] || return 1
    n=$((n - 1))
    sleep 0.1
  done
}
# show LABEL: the screen as it is, with JNV_SCREEN_SHOW=1
show() {
  [ -n "${JNV_SCREEN_SHOW:-}" ] || return 0
  echo "---- screen: $1 ----"
  tmux capture-pane -p -t "=$S:" | sed -e 's/[[:space:]]*$//' | cat -s
  echo "----"
}
on_screen() { tmux capture-pane -p -t "=$S:" 2>/dev/null | grep -qF -- "$1"; }
in_notes() { [ -f "$WORK/notes.log" ] && grep -qF -- "$1" "$WORK/notes.log"; }
cmd_of() { ps -ww -o command= -p "$1" 2>/dev/null; }
is_core() { case "$1" in *" --guard "*) return 1 ;; "$BIN"|"$BIN "*) return 0 ;; esac; return 1; }

SYNC_N=0
nv_sync() {
  SYNC_N=$((SYNC_N + 1))
  tmux send-keys -t "=$S:" ":lua __sync($SYNC_N)" Enter
  jnv_wait_file_eq "$WORK/sync" "$SYNC_N" 20
}

# the pids of the kernels under this test's backend (ipykernel_launcher children)
CORE=""
find_core() {
  local queue next p c level=0
  CORE=""
  queue="$(tmux display-message -p -t "=$S:" '#{pane_pid}' 2>/dev/null)"
  while [ -n "$queue" ] && [ "$level" -lt 6 ]; do
    next=""
    for p in $queue; do
      for c in $(pgrep -P "$p"); do
        if is_core "$(cmd_of "$c")"; then CORE="$c"; return 0; fi
        next="$next $c"
      done
    done
    queue="$next"
    level=$((level + 1))
  done
  return 1
}
kernel_pids() {
  local c out=""
  find_core || return 1
  for c in $(pgrep -P "$CORE"); do
    case "$(cmd_of "$c")" in *ipykernel_launcher*) out="$out $c" ;; esac
  done
  printf '%s\n' "${out# }"
}

jnv_stop_session "$S" >/dev/null 2>&1
tmux new-session -d -s "$S" -x 220 -y 40
tmux set-option -t "=$S:" status off
# the backend has a home of its own (so it lists no other kernelspec); the kernel's python keeps
# finding the packages of the real home's user site
USERBASE="$("$JNV_KERNEL_PYTHON" -c 'import site; print(site.USER_BASE)')"
tmux send-keys -t "=$S:" "cd $WORK && JUPYTER_PATH=$WORK/jupyter HOME=$WORK/home PYTHONUSERBASE=$USERBASE XDG_STATE_HOME=$WORK/state nvim -u $WORK/init.lua nb.ipynb" Enter

# P1: the open starts python3-jnvok in place of the broken python3, says so, and a cell runs
if poll 20 on_screen "$SRC"; then
  echo "  ok P1 the notebook is on screen"
else
  fail "P1 the notebook was not on screen within 20s"
fi
STARTED="kernel 'python3-jnvok' started (the notebook's kernel 'python3' cannot start: $GONE is missing)"
if poll 40 in_notes "$STARTED"; then
  echo "  ok P1 the started notice names python3-jnvok and the missing interpreter"
else
  fail "P1 no started notice naming the replacement within 40s; notices: $(paste -s -d ';' "$WORK/notes.log" 2>/dev/null)"
fi
if poll 5 on_screen "python3-jnvok' started"; then
  echo "  ok P1 the notice is on the screen"
else
  fail "P1 the started notice is not on the screen: $(tmux capture-pane -p -t "=$S:" | tail -n 3 | paste -s -d '|' -)"
fi
if grep -q "^[34] .*cannot start" "$WORK/notes.log" 2>/dev/null; then
  fail "P1 a warning or error about the start was shown: $(grep '^[34]' "$WORK/notes.log" | paste -s -d ';' -)"
else
  echo "  ok P1 no warning or error was shown for the start"
fi
nv_sync || fail "P1 nvim did not take a command within 20s"
show "P1 after the open"
tmux send-keys -t "=$S:" ":JupynvimRunCell" Enter
if poll 30 on_screen pick1; then
  echo "  ok P1 a cell runs on the kernel that was started (pick1)"
else
  fail "P1 the cell did not print pick1 within 30s"
fi
nv_sync || fail "P1 nvim did not take a command after the run"
KERNELS_BEFORE="$(kernel_pids)"
if [ -n "$KERNELS_BEFORE" ] && [ "$(echo "$KERNELS_BEFORE" | wc -w | tr -d ' ')" = 1 ]; then
  echo "  ok P1 one kernel runs ($KERNELS_BEFORE)"
else
  fail "P1 expected one kernel under the backend, found: ${KERNELS_BEFORE:-none}"
fi

# P2: the picker marks the broken row
tmux send-keys -t "=$S:" ":JupynvimKernel" Enter
BROKEN_ROW="Python 3 (jnv broken)  (python3)  [broken: $GONE is missing]"
if poll 15 on_screen "[broken: $GONE is missing]"; then
  echo "  ok P2 the picker shows the broken marker"
else
  fail "P2 the picker shows no broken marker within 15s: $(tmux capture-pane -p -t "=$S:" | tail -n 8 | paste -s -d '|' -)"
fi
SCREEN="$(tmux capture-pane -p -t "=$S:")"
show "P2 the picker"
if printf '%s\n' "$SCREEN" | grep -F -- "$BROKEN_ROW" | grep -q .; then
  echo "  ok P2 the python3 row reads: $BROKEN_ROW"
else
  fail "P2 no row reads '$BROKEN_ROW': $(printf '%s\n' "$SCREEN" | tail -n 8 | paste -s -d '|' -)"
fi
OKROW="$(printf '%s\n' "$SCREEN" | grep -F -- "A Python (jnvok)  (python3-jnvok)" | head -n 1)"
if [ -n "$OKROW" ] && ! printf '%s' "$OKROW" | grep -qF "[broken"; then
  echo "  ok P2 the python3-jnvok row is not marked"
else
  fail "P2 the python3-jnvok row is missing or marked: '$OKROW'"
fi

# P3: choosing the broken row. The rows are numbered in the order shown.
NUM="$(printf '%s\n' "$SCREEN" | grep -F -- "$BROKEN_ROW" | head -n 1 | sed -E 's/^[[:space:]]*([0-9]+).*/\1/')"
case "$NUM" in
  ''|*[!0-9]*) fail "P3 the number of the broken row is not on the screen ('$NUM')" ;;
  *)
    tmux send-keys -t "=$S:" "$NUM" Enter
    ONE="kernel 'python3' cannot start: $GONE is missing. Pick another kernel with :JupynvimKernel."
    if poll 15 in_notes "$ONE"; then
      echo "  ok P3 choosing the broken row says the one line"
    else
      fail "P3 the one line was not said within 15s; notices: $(paste -s -d ';' "$WORK/notes.log" 2>/dev/null)"
    fi
    if poll 5 on_screen "cannot start: $GONE is missing"; then
      echo "  ok P3 the line is on the screen"
    else
      fail "P3 the line is not on the screen: $(tmux capture-pane -p -t "=$S:" | tail -n 4 | paste -s -d '|' -)"
    fi
    if grep -q "^3 .*cannot start" "$WORK/notes.log" 2>/dev/null; then
      echo "  ok P3 it is a warning"
    else
      fail "P3 the line was not a warning (level 3): $(grep 'cannot start' "$WORK/notes.log" | paste -s -d ';' -)"
    fi
    ;;
esac
nv_sync || fail "P3 nvim did not take a command within 20s"
show "P3 after choosing the broken row"
KERNELS_AFTER="$(kernel_pids)"
if [ "$KERNELS_AFTER" = "$KERNELS_BEFORE" ]; then
  echo "  ok P3 the same kernel still runs ($KERNELS_AFTER): nothing was stopped or started"
else
  fail "P3 the kernels changed: before '$KERNELS_BEFORE', after '$KERNELS_AFTER'"
fi
sleep 0.5
tmux send-keys -t "=$S:" ":JupynvimRunCell" Enter
if poll 30 on_screen pick2; then
  echo "  ok P3 a cell still runs on the same kernel (pick2: its state is kept)"
else
  fail "P3 the cell did not print pick2 within 30s: $(tmux capture-pane -p -t "=$S:" | paste -s -d '|' - | cut -c1-400)"
fi

show "P3 after the second run"
tmux send-keys -t "=$S:" ":qa!" Enter
jnv_wait_nvim_exit 15 || fail "nvim did not exit"
jnv_stop_session "$S" || fail "the session did not stop cleanly (LEAK above)"
jnv_tmux_stop || fail "the tmux server did not stop cleanly (LEAK above)"
echo "kernel picker screen: $FAILS failure(s)"
[ "$FAILS" -eq 0 ]
