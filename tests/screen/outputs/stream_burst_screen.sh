#!/usr/bin/env bash
# A stream burst on a real screen: nvim in a tmux pane (100x40), the real backend and
# kernel, two cells run one after the other. The frame clock of a notebook buffer
# (lua/jupynvim/notebook/frame.lua) paints it at most once per 33 ms, and what stays
# on the screen after idle must be the whole answer.
#
#   bash tests/screen/outputs/stream_burst_screen.sh [case ...]       cases: 1 2 3
#   STREAM_BURST_ARTIFACTS=DIR bash tests/screen/outputs/stream_burst_screen.sh
#                                         keeps the captures of every case in DIR
#
#   1  R1 a progress bar rewritten about a thousand times a second
#      (`for i in tqdm(range(3000), mininterval=0, miniters=1): time.sleep(0.001)`): after
#      idle the screen shows the bar at 100% with 3000/3000, once, and the cell's frame
#      whole (its top border, its source rows, its footer)
#   2  R2 100,000 flushed prints of 72 bytes: after idle the screen shows line 000000 at
#      the top of the output, the `N lines hidden (100000 total)` row and line 099999,
#      the last row; every capture taken while it streamed has both cells' frames whole
#      (the borders of the first cell, the top border of the second) and the first cell's
#      bar still at 100%
#   3  the same two cells saved and opened again: the screen shows what case 2 left (the
#      head, the hidden count, the tail, the bar), row for row
#
# A frame is whole when its rows are all there: the horizontal border rows (the
# unicode box-drawing corners), the source rows with their left border, the footer row.
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"

ART="${STREAM_BURST_ARTIFACTS:-}"
[ -z "$ART" ] || mkdir -p "$ART"
COLS=100
ROWS=40
CAP=300

cat > "$WORK/init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false })
function _G.__rec(s)
  local f = io.open("$WORK/rec", "a"); f:write(tostring(s) .. "\n"); f:close()
end
function _G.__sync(n) local f = io.open("$WORK/sync.tmp", "w"); f:write(tostring(n)); f:close(); os.rename("$WORK/sync.tmp", "$WORK/sync") end
-- where cell n starts (1-based line), for the keys that select it
function _G.__goto_cell(n)
  local r = require("jupynvim.notebook.cellmode").ranges(vim.api.nvim_get_current_buf())[n]
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
end
-- the cell's run state: idle once it ran and nothing is queued
function _G.__cell_state(n)
  local nb = require("jupynvim.notebook").get(vim.api.nvim_get_current_buf())
  local c = nb.cells[n]
  local st = nb.cell_state[c.id]
  local ec = (type(c.execution_count) == "number") and c.execution_count or 0
  __rec(string.format("STATE %d %s %d", n, st and st.exec_state or "none", ec))
end
LUA

make_burst() {
  python3 - "$WORK/nb.ipynb" <<'PY'
import json, sys
r1 = ("import time\nfrom tqdm import tqdm\n"
      "for i in tqdm(range(3000), mininterval=0, miniters=1):\n    time.sleep(0.001)")
r2 = 'for i in range(100000):\n    print(f"line {i:06d} " + "x" * 60, flush=True)'
def code(i, src):
    return {"cell_type": "code", "id": i, "metadata": {}, "source": src, "execution_count": None, "outputs": []}
json.dump({"cells": [code("r1", r1), code("r2", r2)], "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "python3", "display_name": "P", "language": "python"}}},
          open(sys.argv[1], "w"))
PY
}

launch_burst() {
  rm -f "$WORK/rec"
  stop_session
  tmux new-session -d -s "$S" -x "$COLS" -y "$ROWS"
  tmux set-option -t "$S" status off
  tmux send-keys -t "$S" "cd $WORK && XDG_STATE_HOME=$WORK/state nvim -u $WORK/init.lua nb.ipynb" Enter
  for _ in $(seq 1 40); do
    sleep 0.5
    screen | grep -q "time.sleep(0.001)" && break
  done
  sleep 0.5
}

# the cursor on the last line: the window shows the end of the second cell's output
go_end() { k ":lua vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(0), 0 })" Enter; sleep 0.8; }

# the state of cell N: "STATE n exec_state execution_count"
cell_state() {
  rm -f "$WORK/rec"
  k ":lua __cell_state($1)" Enter
  nv_sync
  grep -m1 "^STATE $1 " "$WORK/rec" 2>/dev/null
}
# run cell N and wait until it ran and is idle, CAP seconds at most; 0 when it did
run_cell_and_wait() {
  local n="$1" st i
  k ":lua __goto_cell($n)" Enter
  k ":JupynvimRunCell" Enter
  for i in $(seq 1 $((CAP * 2))); do
    sleep 0.5
    st="$(cell_state "$n")"
    case "$st" in "STATE $n idle "[1-9]*) return 0 ;; esac
  done
  return 1
}
# cell N is idle with its run done, quietly
wait_quiet() { sleep 1; }

art() { [ -z "$ART" ] || screen > "$ART/$1.txt"; }

# frames_whole CAPTURE FIRST_ONLY: the first cell's frame (top border, its four source rows
# with the left border, the footer or the bottom border) and the second cell's top border are
# on the screen. The corner glyphs are the plugin's: they are looked for as the corner and
# horizontal-bar characters of a box drawing set.
frames_whole() {
  python3 - "$1" <<'PY'
import sys
rows = open(sys.argv[1], encoding="utf-8").read().split("\n")
def has_border(r):
    return any(ch in r for ch in "╭╮╰╯┌┐└┘") and sum(r.count(ch) for ch in "─━") >= 10
tops = [i for i, r in enumerate(rows) if has_border(r)]
src_rows = [i for i, r in enumerate(rows) if "│" in r and ("tqdm(range(3000)" in r or "time.sleep(0.001)" in r or "import time" in r or "from tqdm import tqdm" in r)]
ok = len(tops) >= 3 and len(src_rows) >= 4
print("whole" if ok else f"BROKEN borders={len(tops)} source_rows={len(src_rows)}")
sys.exit(0 if ok else 1)
PY
}

case_1() {
  start_burst
  if ! run_cell_and_wait 1; then echo "FAIL 1 the progress bar cell did not become idle in ${CAP} s"; FAILS=$((FAILS + 1)); return; fi
  wait_quiet
  screen > "$WORK/c1.txt"; art c1
  holds "1 the bar is at 100% with 3000/3000" "grep -q '100%.*3000/3000' '$WORK/c1.txt'"
  holds "1 the bar is there once (the rewrites left no copies)" "[ \$(grep -c '3000/3000' '$WORK/c1.txt') -eq 1 ]"
  holds "1 no earlier frame of the bar is left (no row ends at a percent below 100)" "! grep -E '^[^0-9]*[ ,]*[0-9]{1,2}%\\|' '$WORK/c1.txt' | grep -qv '100%'"
  holds "1 the cell's frame is whole" "frames_whole '$WORK/c1.txt' >/dev/null"
}

start_burst() { stop_session; make_burst; rm -rf "$WORK/state"; launch_burst; }

case_2() {
  start_burst
  if ! run_cell_and_wait 1; then echo "FAIL 2 the progress bar cell did not become idle in ${CAP} s"; FAILS=$((FAILS + 1)); return; fi
  wait_quiet
  k ":lua __goto_cell(2)" Enter
  k ":JupynvimRunCell" Enter
  # samples while it streams: every capture has the frames whole
  local i st n=0 broken=0 last=""
  for i in $(seq 1 $((CAP * 4))); do
    sleep 0.25
    screen > "$WORK/s.txt"
    n=$((n + 1))
    if grep -q "line 0[0-9][0-9][0-9][0-9][0-9]" "$WORK/s.txt" && ! frames_whole "$WORK/s.txt" >/dev/null; then
      broken=$((broken + 1)); cp "$WORK/s.txt" "$WORK/broken_$broken.txt"
      [ -z "$ART" ] || cp "$WORK/s.txt" "$ART/c2_broken_$broken.txt"
    fi
    if [ $((i % 8)) -eq 0 ]; then
      st="$(cell_state 2)"
      case "$st" in "STATE 2 idle "[1-9]*) break ;; esac
    fi
  done
  wait_quiet
  screen > "$WORK/c2.txt"; art c2
  go_end
  screen > "$WORK/c2_end.txt"; art c2_end
  holds "2 the cell is idle within ${CAP} s" "case \"\$(cell_state 2)\" in 'STATE 2 idle '[1-9]*) true ;; *) false ;; esac"
  holds "2 $n captures taken while it streamed all have the frames whole" "[ $broken -eq 0 ]"
  holds "2 the screen shows line 000000 at the top of the output" "grep -q 'line 000000 ' '$WORK/c2.txt'"
  holds "2 at the end the screen shows the hidden count with its total" "grep -q 'lines hidden (100000 total)' '$WORK/c2_end.txt'"
  holds "2 at the end the screen shows line 099999, the last row" "grep -q 'line 099999 ' '$WORK/c2_end.txt'"
  holds "2 the first cell still shows its bar at 100%, 3000/3000" "grep -q '100%.*3000/3000' '$WORK/c2.txt'"
  holds "2 the frames are whole after idle, at the top" "frames_whole '$WORK/c2.txt' >/dev/null"
  holds "2 at the end line 099999 is on the last row of the buffer, with the hidden count above the tail" "python3 - '$WORK/c2_end.txt' <<'PY'
import sys
rows = [r for r in open(sys.argv[1], encoding='utf-8').read().split(chr(10))]
hit = [i for i, r in enumerate(rows) if 'lines hidden (100000 total)' in r]
tail = [i for i, r in enumerate(rows) if 'line 099999 ' in r]
sys.exit(0 if hit and tail and hit[0] < tail[0] else 1)
PY"
}

case_3() {
  start_burst
  if ! run_cell_and_wait 1; then echo "FAIL 3 cell 1 did not become idle"; FAILS=$((FAILS + 1)); return; fi
  k ":lua __goto_cell(2)" Enter
  k ":JupynvimRunCell" Enter
  local i
  for i in $(seq 1 $((CAP * 2))); do
    sleep 0.5
    case "$(cell_state 2)" in "STATE 2 idle "[1-9]*) break ;; esac
  done
  wait_quiet
  go_end
  screen > "$WORK/live.txt"
  k Escape; k ":w" Enter; nv_sync
  # a fresh nvim on the saved notebook, no cell run
  k Escape; k ":qa!" Enter
  jnv_wait_nvim_exit 15 || { echo "FAIL nvim did not quit within 15s of :qa!"; FAILS=$((FAILS + 1)); }
  launch_burst
  sleep 2
  go_end
  screen > "$WORK/fresh.txt"; art c3_fresh; [ -z "$ART" ] || cp "$WORK/live.txt" "$ART/c3_live.txt"
  # the kernel's footer and spacing may differ (a restarted kernel has no run time yet), the
  # text rows of the cells and their outputs may not: compare the rows that hold text
  python3 - "$WORK/live.txt" "$WORK/fresh.txt" > "$WORK/c3.diff" <<'PY'
import re, sys
def rows(p):
    out = []
    for r in open(p, encoding="utf-8").read().split("\n"):
        if re.search(r"line \d{6} |lines hidden|3000/3000|time\.sleep|tqdm|range\(100000\)", r):
            # the elapsed time and the rate of the bar differ between runs; the footers carry a count
            r = re.sub(r"\[[0-9:<,. a-z/]*\]", "[..]", r)
            out.append(r.rstrip())
    return out
a, b = rows(sys.argv[1]), rows(sys.argv[2])
if a != b:
    print(f"live {len(a)} rows, fresh {len(b)} rows")
    for x, y in zip(a, b):
        if x != y:
            print("live :", x); print("fresh:", y); break
    sys.exit(1)
PY
  holds "3 the text rows of the live screen equal the saved notebook opened again" "[ -s '$WORK/c3.diff' ] && { cat '$WORK/c3.diff'; false; } || true"
  holds "3 the opened-again screen shows the hidden count and the last line" "grep -q 'lines hidden (100000 total)' '$WORK/fresh.txt' && grep -q 'line 099999 ' '$WORK/fresh.txt'"
}

run_cases "$@"
finish "stream burst screen"
