#!/usr/bin/env bash
# A remote open shows what it is opening at once, and the cells follow.
#
# A real nvim under tmux opens a notebook of a remote by its jupynvim:// URI,
# the way the explorer and the pickers do. The remote is a second
# jupynvim-core behind tests/lib/remote/delay_relay.py, which holds the
# answer to `open` back 400 ms, as a link with a round trip does. Before
# there was no placeholder: the editor waited in vim.wait, and the screen
# showed nothing of the open until the answer came.
#
# What is read is the screen, polled every few milliseconds:
#   - the placeholder line ("Opening stub:<path> ...") is on screen within
#     200 ms of :e, before the cells, which come once the held answer does
#   - the editor takes keys while it waits (a command typed in the wait runs
#     before the cells are there)
#   - <C-c> in the placeholder stops the open: the line goes, the stop is
#     said, and the cells never come, though the held answer still arrives
#   - the window keeps its alternate file through the swaps an open makes:
#     <C-^> from a notebook opened by ~/ while the home was not known yet
#     goes back to the file before it, and <C-^> after a stopped open goes
#     where it went before the open
#
# The five timed opens have to be mostly clean: a machine so busy that the
# editor itself is late (a pause of the editor's own timer well over its
# period, read inside nvim) makes a try UNDECIDED, and the median of what
# was decided is judged; JNV_FASTOPEN_DECIDE=1 turns too few decided tries
# into a failure.
#
#   bash tests/screen/remote/remote_async_open_screen.sh
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"

HOLD_MS=400
BUDGET_MS=200
TRIES=5
TRIGGER="$WORK/hold"
RELAY="$ROOT/tests/lib/remote/delay_relay.py"
mkdir -p "$WORK/rhome"
# the kernel the open starts finds its ipykernel under a remote HOME of the run's own
UB="$(python3 -c 'import site; print(site.getuserbase())')"
printf 'print("the file before")\n' > "$WORK/before.py"
printf 'print("the other file")\n' > "$WORK/other.py"

cat > "$WORK/init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false,
  remote = { stub = { host = "stub.invalid",
    transport_cmd = { "python3", "-I", "$RELAY", "$TRIGGER", "env", "JNV_SIDE=remote", "$BIN" } },
    -- a remote whose home is \$WORK/rhome, not known to the editor until asked
    home = { host = "home.invalid",
      transport_cmd = { "env", "JNV_SIDE=remote", "HOME=$WORK/rhome", "PYTHONUSERBASE=$UB", "$BIN" } } } })
function _G.__rec(s)
  local f = io.open("$WORK/rec", "a"); f:write(tostring(s) .. "\n"); f:close()
end
function _G.__sync(n) local f = io.open("$WORK/sync.tmp", "w"); f:write(tostring(n)); f:close(); os.rename("$WORK/sync.tmp", "$WORK/sync") end
-- how late the editor's own timer ran, for each of its 20 ms ticks (the
-- worst since the last reset), so a try on a busy machine is known
local worst, last = 0, vim.uv.hrtime()
local t = vim.uv.new_timer()
t:start(20, 20, function()
  local now = vim.uv.hrtime()
  local lag = (now - last) / 1e6 - 20
  if lag > worst then worst = lag end
  last = now
end)
function _G.__lag() local w = worst; worst = 0; return string.format("%.0f", w) end
LUA

python3 - "$WORK" "$TRIES" <<'PY'
import json, sys
work, tries = sys.argv[1], int(sys.argv[2])
def nb(marker):
    cell = {"cell_type": "code", "id": "c1", "metadata": {}, "execution_count": None, "outputs": [],
            "source": "# " + marker + "\nx = 1"}
    return {"cells": [cell], "nbformat": 4, "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": "python3", "display_name": "P", "language": "python"}}}
for i in range(tries + 4):
    json.dump(nb("cells of notebook %d" % i), open("%s/rhome/N%d.ipynb" % (work, i), "w"))
PY

ms() { perl -MTime::HiRes=time -e 'printf "%.0f\n", time * 1000'; }
on_screen() { screen | grep -qF -- "$1"; }
# hold the answer to the next request for $1 ms
hold() { printf '%s' "$1" > "$TRIGGER.new"; mv "$TRIGGER.new" "$TRIGGER"; }
rec() { rm -f "$WORK/rec"; tmux send-keys -t "$S" ":lua __rec($1)" Enter; nv_sync; cat "$WORK/rec" 2>/dev/null; }

stop_session
tmux new-session -d -s "$S" -x 200 -y 50
tmux set-option -t "$S" status off
tmux send-keys -t "$S" "cd $WORK && XDG_STATE_HOME=$WORK/state nvim -u $WORK/init.lua" Enter
jnv_wait_nvim_up 20 || fail_later "nvim did not start"
nv_sync
# the remote's backend is up before any open: what is timed is an open on a
# live link
tmux send-keys -t "$S" ':lua require("jupynvim").client_for("stub"):call_sync("fs_stat", { path = "/" }, 20000)' Enter
nv_sync

# ── timed opens ─────────────────────────────────────────────────────────
# poll the screen for $1 until it shows it, 5 ms apart (the capture is the
# cost); prints the ms the poll ended at, or nothing at the limit
poll_for() {
  local needle="$1" limit="$2" end now
  end=$(( $(ms) + limit ))
  while :; do
    if on_screen "$needle"; then ms; return 0; fi
    now=$(ms); [ "$now" -ge "$end" ] && return 1
    sleep 0.005
  done
}

declare -a PLACEHOLDER_MS CELLS_MS
early_ok=0 responsive_ok=0 decided=0
for i in $(seq 1 "$TRIES"); do
  rec "__lag()" > /dev/null
  rm -f "$WORK/rec"
  hold "$HOLD_MS"
  t0=$(ms)
  tmux send-keys -t "$S" ":e jupynvim://stub$WORK/rhome/N$i.ipynb" Enter
  t1=$(poll_for "Opening stub:" 3000) || t1=""
  if [ -z "$t1" ]; then
    fail_later "try $i: the placeholder never came on screen"
    PLACEHOLDER_MS+=(99999); CELLS_MS+=(99999)
    sleep 1
    continue
  fi
  # the cells are not there yet: the answer is held
  if ! on_screen "cells of notebook $i"; then early_ok=$((early_ok + 1)); fi
  # the editor takes a command while it waits
  tmux send-keys -t "$S" ":lua __rec('typed in the wait ' .. tostring(require('jupynvim.notebook').get(vim.api.nvim_get_current_buf()) == nil))" Enter
  t2=$(poll_for "cells of notebook $i" 20000) || t2=""
  if [ -z "$t2" ]; then fail_later "try $i: the cells never came"; t2=99999; fi
  if grep -qF "typed in the wait true" "$WORK/rec" 2>/dev/null; then responsive_ok=$((responsive_ok + 1)); fi
  lag=$(rec "__lag()")
  PLACEHOLDER_MS+=($((t1 - t0))); CELLS_MS+=($((t2 - t0)))
  if [ "${lag:-9999}" -le 60 ]; then decided=$((decided + 1)); else echo "  try $i: the editor itself was late by $lag ms (a busy machine), not counted"; PLACEHOLDER_MS[$((i - 1))]=-1; fi
  echo "  try $i: placeholder at $((t1 - t0)) ms, cells at $((t2 - t0)) ms (hold $HOLD_MS ms, editor lag $lag ms)"
  # let the kernel the open started settle before the next open replaces it
  sleep 1
done

holds "the placeholder was on screen before the cells in every try" '[ "$early_ok" -eq "$TRIES" ]'
holds "the editor took a command while the open waited, in every try" '[ "$responsive_ok" -eq "$TRIES" ]'
holds "the cells came after the held answer" '[ "${CELLS_MS[0]}" -ge $((HOLD_MS - 50)) ]'
median_of_decided() {
  printf '%s\n' ${PLACEHOLDER_MS[@]+"${PLACEHOLDER_MS[@]}"} | grep -v '^-1$' | sort -n | awk '{a[NR]=$1} END {if (NR) print a[int((NR + 1) / 2)]}'
}
med="$(median_of_decided)"
if [ "$decided" -ge 3 ]; then
  holds "the placeholder was on screen within ${BUDGET_MS} ms of :e (median of $decided clean tries: ${med} ms)" \
    '[ "$med" -le "$BUDGET_MS" ]'
elif [ "${JNV_FASTOPEN_DECIDE:-}" = 1 ]; then
  fail_later "only $decided of $TRIES tries were clean enough to decide the ${BUDGET_MS} ms budget"
else
  echo "UNDECIDED the ${BUDGET_MS} ms budget: only $decided of $TRIES tries were clean (JNV_FASTOPEN_DECIDE=1 makes this a failure)"
fi

# ── <C-c> in the placeholder ────────────────────────────────────────────
hold 2500
tmux send-keys -t "$S" ":e jupynvim://stub$WORK/rhome/N0.ipynb" Enter
holds "the placeholder of the open to stop is on screen" 'poll_for "Opening stub:" 3000 >/dev/null'
tmux send-keys -t "$S" C-c
sleep 0.3
holds "<C-c> takes the placeholder off the screen" '! on_screen "Opening stub:"'
holds "and says the open was stopped" \
  'on_screen "stopped opening stub:" || rec "vim.fn.execute(\"messages\")" | grep -qF "stopped opening stub:"'
sleep 3
holds "the answer that was held does not bring the notebook" '! on_screen "cells of notebook 0"'
holds "no buffer of the stopped open is left" \
  '[ "$(rec "vim.fn.bufexists(\"$WORK/rhome/N0.ipynb\")")" = "0" ]'

# ── the alternate file ──────────────────────────────────────────────────
# other.py, then before.py: <C-^> from before.py goes to other.py
two_files() {
  tmux send-keys -t "$S" ":e $WORK/other.py" Enter; nv_sync
  tmux send-keys -t "$S" ":e $WORK/before.py" Enter; nv_sync
}
two_files
N=$((TRIES + 1))
tmux send-keys -t "$S" ":JupynvimOpenRemote home:~/N$N.ipynb" Enter
holds "a notebook by ~/, the home not known yet, comes" 'poll_for "cells of notebook $N" 20000 >/dev/null'
sleep 0.5
tmux send-keys -t "$S" C-^
holds "<C-^> from it goes back to the file before it" 'poll_for "the file before" 3000 >/dev/null'
holds "and says no E23" '! on_screen "E23"'
two_files
N=$((TRIES + 2))
hold 2500
tmux send-keys -t "$S" ":JupynvimOpenRemote stub:$WORK/rhome/N$N.ipynb" Enter
holds "the placeholder of an open to stop is on screen" 'poll_for "Opening stub:" 3000 >/dev/null'
tmux send-keys -t "$S" C-c
holds "<C-c> puts the file back in the window" 'poll_for "the file before" 3000 >/dev/null'
tmux send-keys -t "$S" C-^
holds "<C-^> then goes to the file it went to before the open" 'poll_for "the other file" 3000 >/dev/null'
holds "and says no E23" '! on_screen "E23"'
sleep 3

tmux send-keys -t "$S" ":qa!" Enter
jnv_wait_nvim_exit 15 || fail_later "nvim did not quit within 15s of :qa!"
finish "remote async open screen"
