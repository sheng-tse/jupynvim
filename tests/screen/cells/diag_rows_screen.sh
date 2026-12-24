#!/usr/bin/env bash
# Diagnostics shown as rows (vim.diagnostic.config({ virtual_lines = true })) on the real screen, in a real nvim
# under tmux: every row between a code cell's top and bottom border has the left and the right border, a message of
# the cell's last line is above the bottom border, and nothing hangs beside the cells.
#
#   1  messages under a line in the middle, under a last line, two on one line, one too long for the cell
#   2  a resize, narrower and wider, and a split and its close
#   3  typed in edit mode: a line above the message, then back to command mode
#   4  the messages turned off and on
#   5  a cell taller than the window: half page scrolls, the borders on every row of each view
#   6  nvim started with the notebook as its argument under LazyVim, which loads nvim-treesitter after the notebook
#      is open: Markdown is not painted as Python, the code cell is, and Vim's regex syntax is off
#   7  a view that starts at a message or a blank row, inside a cell: a popup that opens and closes over it
#
#   bash tests/screen/cells/diag_rows_screen.sh [case numbers...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"

# dr_nb KIND: the notebook of a case
dr_nb() {
  python3 - "$WORK/nb.ipynb" "$1" <<'PY'
import json, sys
def md(i, s): return {"cell_type": "markdown", "id": i, "metadata": {}, "source": s}
def code(i, s): return {"cell_type": "code", "id": i, "metadata": {}, "source": s, "execution_count": None, "outputs": []}
if sys.argv[2] == "tall":
    cells = [code("c1", "a1 = 1\n" + "\n".join(f"row{i} = {i}" for i in range(2, 90))), code("c2", "tail = 1")]
elif sys.argv[2] == "colors":
    cells = [md("m1", "The line's text and the import of it"), code("c1", "a1 = 1\nimport os"), md("m2", "for more text")]
else:
    cells = [code("c1", "a1 = 1\nb1 = 1\nc1 = 1"), md("m1", "between"), code("c2", "a2 = 2\nb2 = 2")]
    if sys.argv[2] == "text_last": cells.append(md("m2", "the end"))
json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "python3", "display_name": "P", "language": "python"}}}, open(sys.argv[1], "w"))
PY
}
# the messages: text of a line, a tab, the message (one server for every line that starts with "2 ")
cat > "$WORK/diags.lua" <<'LUA'
vim.diagnostic.config({ virtual_lines = true, virtual_text = false, signs = false, underline = false })
function _G.__diags(list)
  local buf = vim.api.nvim_get_current_buf()
  local lines, sets = vim.api.nvim_buf_get_lines(buf, 0, -1, false), { {}, {} }
  for _, d in ipairs(list) do
    for i, l in ipairs(lines) do
      if l == d[1] then
        table.insert(sets[d[3] or 1], { lnum = i - 1, col = 0, message = d[2], severity = vim.diagnostic.severity.WARN })
      end
    end
  end
  for i, s in ipairs(sets) do vim.diagnostic.set(vim.api.nvim_create_namespace("screen server " .. i), buf, s) end
end
LUA
dr_start() {
  stop_session
  rm -rf "$WORK/state"
  dr_nb "$1"
  launch
  k ":luafile $WORK/diags.lua" Enter
  # the last row of the screen is the command line's, and every other one is the notebook's
  k ":set laststatus=0 noruler noshowcmd noshowmode shortmess+=F | echo" Enter
}
dr_diags() { k ":lua __diags($1)" Enter; k ":echo" Enter; sleep 0.4; }

# closed NAME WANT [COUNT]: the screen, judged. Each code cell's box runs from a ╭ to the ╰ under it (or the edge of
# the screen); every row in it has the border at both corner columns, and no other row has one there. The texts of
# WANT (split at |) are each inside a box, COUNT times in all when given.
closed() {
  local height; height="$(tmux display-message -p -t "$S" '#{pane_height}')"
  screen > "$WORK/closed.txt"
  if python3 - "$WORK/closed.txt" "$2" "${3:-}" "$height" > "$WORK/closed.out" 2>&1 <<'PY'
import sys, unicodedata
def cells(line):                       # display column -> character
    out, c = {}, 0
    for ch in line:
        if unicodedata.combining(ch): continue
        out[c] = ch
        c += 2 if unicodedata.east_asian_width(ch) in "WF" else 1
    return out
lines = open(sys.argv[1], encoding="utf-8").read().split("\n")
lines = lines[:int(sys.argv[4]) - 1]    # not the last row, the command line's: a notice can come there at any time
want = [w for w in sys.argv[2].split("|") if w]
rows = [cells(l) for l in lines]
left = right = None
for r in rows:
    for c, ch in r.items():
        if ch in "╭╰": left = c
        if ch in "╮╯": right = c
if left is None:                       # a view inside one cell: no corner to go by, the border's own columns
    edges = [c for r in rows for c, ch in r.items() if ch == "│"]
    if edges: left, right = min(edges), max(edges)
bad, inside, seen = [], False, {w: 0 for w in want}
if left is None or right is None or left == right: bad.append("no cell on the screen")
else:
    first = next(r for r in rows if r.get(left) in ("╭", "╰", "│"))
    inside = first.get(left) != "╭"     # the view starts inside a cell
    for n, (r, l) in enumerate(zip(rows, lines), 1):
        a, b = r.get(left), r.get(right)
        if a == "╭": inside = True; continue
        if a == "╰":
            if not inside: bad.append(f"row {n}: a bottom border with no cell above it")
            inside = False; continue
        if inside:
            if a != "│": bad.append(f"row {n}: no left border: {l.rstrip()!r}")
            if b != "│": bad.append(f"row {n}: no right border: {l.rstrip()!r}")
            for w in want: seen[w] += w in l
        elif a == "│" or b == "│": bad.append(f"row {n}: a border outside the cells: {l.rstrip()!r}")
    for w, c in seen.items():
        if not c: bad.append(f"{w!r} is not inside a cell")
        elif sys.argv[3] and c != int(sys.argv[3]): bad.append(f"{w!r} shows {c} times")
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
  then echo "ok $1"; else echo "FAIL $1"; sed 's/^/    /' "$WORK/closed.out"; sed 's/^/  | /' "$WORK/closed.txt" | head -40; FAILS=$((FAILS + 1)); fi
}
ALL='{ {"b1 = 1", "about b1"}, {"c1 = 1", "about c1"}, {"c1 = 1", "also c1", 2}, {"b2 = 2", "about b2 " .. ("word "):rep(80)} }'

case_1() {
  dr_start three; dr_diags "$ALL"
  closed "1 every row of a cell has both borders, the messages included" "about b1|about c1|also c1|about b2" 1
  holds "1 the message too long for its cell ends in an ellipsis" 'grep -q "about b2.*… *│" "$WORK/closed.txt"'
}
case_2() {
  dr_start three; dr_diags "$ALL"
  tmux resize-window -t "$S" -x 90 -y 50; sleep 0.8
  closed "2 narrower" "about b1|about c1|also c1|about b2" 1
  tmux resize-window -t "$S" -x 170 -y 50; sleep 0.8
  closed "2 wider" "about b1|about c1|also c1|about b2" 1
  k ":botright 8new" Enter; sleep 0.8; k ":q" Enter; k ":echo" Enter; sleep 0.8
  closed "2 after a split and its close" "about b1|about c1|also c1|about b2" 1
}
case_3() {
  dr_start three; dr_diags "$ALL"
  k Enter; k O; type_text "new = 0"; k Escape; sleep 0.6
  closed "3 a line typed above, in edit mode" "new = 0|about b1|about c1|also c1" 1
  k Escape; sleep 0.6
  closed "3 back in command mode" "new = 0|about b1|about c1|also c1" 1
}
case_4() {
  dr_start three; dr_diags "$ALL"
  k ":lua vim.diagnostic.config({ virtual_lines = false })" Enter; k ":echo" Enter; sleep 0.6
  closed "4 turned off, the cells are closed" "a1 = 1|b2 = 2" 1
  holds "4 and no message is left" '! grep -qE "about|also c1" "$WORK/closed.txt"'
  k ":lua vim.diagnostic.config({ virtual_lines = true })" Enter; k ":echo" Enter; sleep 0.6
  closed "4 turned on again" "about b1|about c1|also c1|about b2" 1
}
case_5() {
  dr_start tall
  dr_diags '(function() local t = {}; for i = 2, 89 do t[#t + 1] = { ("row%d = %d"):format(i, i), "about row" .. i } end; return t end)()'
  k Enter
  local i
  for i in 1 2 3 4 5 6; do
    closed "5 view $i of a cell taller than the window" "about row"
    k C-d; sleep 0.3
  done
}
case_7() {
  # (the notebook ends in text: a row taken for one under its last line has no border)
  dr_start text_last; dr_diags "$ALL"
  tmux resize-window -t "$S" -x 120 -y 26; sleep 0.8
  # the popup comes and goes by a key: a typed ":" would make the notebook draw the whole window again
  cat > "$WORK/pop.lua" <<'LUA'
vim.keymap.set("n", "<F4>", function()
  if _G.__p then vim.api.nvim_win_close(_G.__p, true) _G.__p = nil return end
  _G.__p = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false,
    { relative = "editor", row = 15, col = 60, width = 6, height = 2, style = "minimal" })
end)
function _G.__view(line, fill)
  local r = require("jupynvim.notebook.cellmode").ranges(0)[1]
  vim.fn.winrestview({ topline = r.start + 1 + line, topfill = fill, lnum = r.start + 1 + line, col = 0 })
end
LUA
  k ":luafile $WORK/pop.lua" Enter
  # the message under b1 is the first row of the view, then the blank row under the last line is
  local v
  for v in "a message:2, 1" "a blank row:3, 3"; do
    k ":lua __view(${v#*:})" Enter; sleep 0.6
    holds "7 the view starts at ${v%%:*}, with its left border" 'screen | head -1 | grep -qE "^.{5}│"'
    k F4; sleep 0.8
    holds "7 it keeps the border when a popup opens" 'screen | head -1 | grep -qE "^.{5}│"'
    k F4; sleep 0.8
    holds "7 and when it closes" 'screen | head -1 | grep -qE "^.{5}│"'
  done
}
case_6() {
  source "$ROOT/tests/lib/open/lazyvim.sh"
  local site="${XDG_DATA_HOME:-}/nvim/site"
  [ -e "$site/parser/python.so" ] || { echo "SKIP 6: no python parser to test with"; return 0; }
  jnv_lazyvim_home || { fail_later "6: the LazyVim fixture is not there"; return 1; }
  stop_session
  dr_nb colors
  cat > "$WORK/lv.sh" <<SH
cd $WORK && exec env XDG_CONFIG_HOME=$JNV_LAZYVIM_HOME/config XDG_DATA_HOME=$JNV_LAZYVIM_HOME/data \
  XDG_STATE_HOME=$WORK/lv_state XDG_CACHE_HOME=$WORK/lv_cache JNV_TS_SITE_DIR=$site JNV_REPO=$ROOT \
  nvim --listen $WORK/lv.sock nb.ipynb
SH
  tmux new-session -d -s "$S" -x 120 -y 40 "sh $WORK/lv.sh"
  wait_screen "import os" 30 "LazyVim on nb.ipynb" || return 1
  local expr='luaeval("(vim.treesitter.highlighter.active[vim.fn.bufnr(\"nb.ipynb\")] and \"on\" or \"off\") .. \"/\" .. vim.bo[vim.fn.bufnr(\"nb.ipynb\")].syntax .. \"/\" .. tostring(vim.g.did_very_lazy)")'
  local got="" i
  for i in $(seq 40); do
    got="$(perl -e 'alarm 5; exec @ARGV' nvim --server "$WORK/lv.sock" --remote-expr "$expr" 2>/dev/null)"
    [ "$got" = "on//true" ] && break
    sleep 0.25
  done
  holds "6 treesitter's highlighting is on and the regex syntax off ($got)" '[ "$got" = "on//true" ]'
  sleep 0.5
  # the distinct colors of a row's letters
  colors() {
    tmux capture-pane -t "$S" -e -p | python3 -c '
import re, sys
for line in sys.stdin:
    if sys.argv[1] not in re.sub(r"\x1b\[[0-9;:]*m", "", line): continue
    cur, seen = "", set()
    for tok in re.findall(r"\x1b\[[0-9;:]*m|.", line):
        m = re.match(r"\x1b\[([0-9;:]*)m", tok)
        if m:
            c = re.search(r"38[;:]\S*?(?=m|$)", m.group(1))
            if c: cur = c.group(0)
            elif m.group(1) in ("", "0", "39"): cur = ""
        elif tok.isalpha(): seen.add(cur)
    print(len(seen)); break
' "$1"
  }
  holds "6 the Markdown above the code has one color ($(colors "text and the import"))" '[ "$(colors "text and the import")" = 1 ]'
  holds "6 the Markdown below it too ($(colors "for more text"))" '[ "$(colors "for more text")" = 1 ]'
  holds "6 the code has its colors ($(colors "import os"))" '[ "$(colors "import os")" -ge 2 ]'
}

run_cases "$@"
finish "diagnostic rows screen"
