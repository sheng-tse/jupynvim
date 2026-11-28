#!/usr/bin/env bash
# A run asked for right after :e, while the kernel is still starting, on the
# real screen: in a real nvim under tmux, with the notebook's kernel started
# through a kernelspec that takes a second to boot (the sh -c form
# `sleep 1; exec python -m ipykernel_launcher`).
#
#   QS1  <C-CR> right after :e: the cell shows as queued before its output,
#        nothing is said (no "still starting" warning), the output READY 42
#        follows once the kernel is up, and the cell ends as [1] done.
#
#   bash tests/screen/open/run_while_starting_screen.sh [case numbers...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"

# <F6> is <C-CR> in normal mode: tmux cannot send <C-CR> itself, and the
# notebook's own <C-CR> map (the run key) is what the remap reaches
cat >> "$WORK/init.lua" <<'LUA'
vim.keymap.set("n", "<F6>", "<C-CR>", { remap = true })
LUA

# the delayed kernelspec, found through JUPYTER_PATH of the editor's backend
mkdir -p "$WORK/jupyter/kernels/jnv-fastopen-delayed"
python3 -I - "$WORK/jupyter/kernels/jnv-fastopen-delayed/kernel.json" "$JNV_KERNEL_PYTHON" <<'PY'
import json, sys
json.dump({"argv": ["/bin/sh", "-c", 'sleep 1; exec "$0" -m ipykernel_launcher -f "$1"', sys.argv[2],
                    "{connection_file}"],
           "display_name": "jnv-fastopen-delayed", "language": "python"}, open(sys.argv[1], "w"))
PY

make_nb() {
  python3 -I - "$WORK/nb.ipynb" <<'PY'
import json, sys
cells = [{"cell_type": "code", "id": "c1", "metadata": {}, "source": 'print("READY", 6 * 7)',
          "execution_count": None, "outputs": []}]
json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "jnv-fastopen-delayed", "display_name": "jnv-fastopen-delayed",
                                       "language": "python"}}},
          open(sys.argv[1], "w"))
PY
}

pane_has() {
  screen | python3 -I -c 'import re,sys; sys.exit(0 if re.search(sys.argv[1], sys.stdin.buffer.read().decode("utf-8"), re.M) else 1)' "$1"
}
wait_pane() {
  local i
  for i in $(seq 1 $(( $2 * 5 ))); do
    pane_has "$1" && return 0
    sleep 0.2
  done
  return 1
}

# nvim with no file, in the work dir, the delayed kernelspec on JUPYTER_PATH
launch_empty() {
  rm -f "$WORK/rec"
  stop_session
  tmux new-session -d -s "$S" -x 120 -y 30
  tmux set-option -t "$S" status off
  tmux send-keys -t "$S" "cd $WORK && JUPYTER_PATH=$WORK/jupyter:\${JUPYTER_PATH:-} XDG_STATE_HOME=$WORK/state nvim -u $WORK/init.lua" Enter
  jnv_wait_nvim_up 20 || { fail_later "nvim did not start"; return 1; }
  sleep 0.5
}

case_1() {
  make_nb; rm -rf "$WORK/state"
  launch_empty || return
  tmux send-keys -t "$S" ":e nb.ipynb" Enter
  # the notebook is on screen: the kernel is still booting (it sleeps 1 s first)
  wait_pane 'print\("READY", 6 \* 7\)' 20 || { fail_later "QS1: the notebook did not show within 20s"; return; }
  tmux send-keys -t "$S" F6
  sleep 0.5
  tmux capture-pane -t "$S" -p > "$WORK/queued.txt"
  tmux capture-pane -t "$S" -e -p > "$WORK/queued.raw"
  if grep -q 'READY 42' "$WORK/queued.txt"; then
    fail_later "QS1: the output was already on screen, so the kernel was up before the run: the case proves nothing"
    return
  fi
  if grep -q '\[\*\] ●' "$WORK/queued.txt"; then echo "ok QS1 the queued badge is on screen before READY 42"
  else fail_later "QS1: no queued badge on screen before READY 42"; cat "$WORK/queued.txt" >&2; fi
  if grep -qi 'still starting' "$WORK/queued.txt"; then fail_later "QS1: the still-starting warning was shown"
  else echo "ok QS1 no still-starting warning"; fi
  if wait_pane 'READY 42' 25; then echo "ok QS1 READY 42 follows once the kernel is up"
  else fail_later "QS1: READY 42 never arrived"; screen >&2; return; fi
  sleep 0.8
  tmux capture-pane -t "$S" -p > "$WORK/done.txt"
  if grep -q '\[1\] ✓' "$WORK/done.txt"; then echo "ok QS1 the cell ends as [1] done"
  else fail_later "QS1: the cell did not end as [1] done"; cat "$WORK/done.txt" >&2; fi
  if grep -q '\[\*\]' "$WORK/done.txt"; then fail_later "QS1: a queued badge is left after the run"
  else echo "ok QS1 no queued badge is left"; fi
  if grep -qi 'still starting' "$WORK/done.txt"; then fail_later "QS1: the still-starting warning shows after the run"
  else echo "ok QS1 nothing was warned"; fi
}

run_cases "$@"
finish "run while starting screen"
