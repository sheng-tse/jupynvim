#!/usr/bin/env bash
# The local and the tmux half of the remote matrix, on a real screen (showcase rows RM-01, RM-04, RM-07 and RM-12 of
# the w2-remote plan): a real nvim with the real library and backend runs under the relay of tests/lib/vkitty (160 x 50
# cells, a cell 13 x 33 pixels, image_scale = 1, answering as Ghostty would, recording what the editor writes) or, for
# tmux, in a pane of the run's private tmux server whose clients are such relays (vk_client); checks.py remote reads
# the recordings. One notebook for every case, six cells and four pictures of tests/fixtures/images: a markdown title,
# plot.png (640 x 480), wide.png (1200 x 300), a cell that prints, anim_frame1.png (480 x 320), alpha.png (200 x 120).
# Each picture cell holds the code that shows its own picture again, so a run on the kernel makes the output it had.
#
# Cases are named by number as screen_lib.sh's run_cases selects them, or by name:
#   1  local             RM-01: no hop (the editor is not in tmux): the three questions s, t, d in one write, the
#                        medium shared memory, the placeholders resolve, every picture is uploaded once and no
#                        picture twice, the ids are the pictures the editor holds
#   2  scroll_fold_split RM-07: once the pictures are up, each of these sends 0 image bytes and the placeholders
#                        resolve after it: ten <C-e> (the screen moves, a picture goes out of view and another comes
#                        in), a native fold over the cell of a picture (zf, zc, zo; the fold line shows), :split and
#                        :only, :vsplit and :only, the hidden output of a cell (<leader>nO; its picture leaves the
#                        terminal's screen), the same output shown again (the picture stayed in the terminal: its
#                        placeholders draw it), a cell run again with the picture it had. Negative control:
#                        --image-bytes-max 0 fails on the window of the open
#   3  changed_block     RM-07: a cell edited to show another picture and run on the kernel: exactly that picture's
#                        id is uploaded, once, and the placeholders resolve; the other three are not sent again
#   4  tmux              RM-04: the editor in a pane (the pane's stream recorded), the terminal a tmux client that is a
#                        relay: the pane stream begins with the questions s, t, d each wrapped in a DCS tmux, the medium
#                        is shared memory, one upload per id; after tmux split-window -h and tmux refresh-client the
#                        placeholders are in capture-pane and resolve on the terminal; after the pane beside goes away,
#                        the client detaches and another attaches, the pictures on the screen are uploaded to it and
#                        resolve; every graphics command of the whole pane stream is wrapped
#   5  rows              RM-12: capture-pane holds placeholder cells in exactly the rows the lines of the cells give
#                        each picture (the editor's extmarks and the window's own text heights, a picture whose line is
#                        scrolled above the window included), at the open, after ten <C-e> and with another window
#                        beside the notebook's, locally and in tmux (and with a tmux pane beside the editor's)
#   6  tmux_lag          RM-04 with a terminal that reads tmux's output with a delay (the tmux client behind
#                        tests/lib/stream/tty_relay.py, 1 KB a read, 0.2 ms apart): tmux can drop the medium question
#                        on its way; the editor draws pixels and the placeholders resolve, at the open and after
#                        another terminal attaches behind the same link
#   7  tmux_slow         RM-04 with a terminal that reads tmux's output slowly (the tmux client behind tty_relay.py,
#                        2 KB a read, 10 ms apart: 200 KB/s, a terminal starved for CPU): tmux redraws its clients
#                        after the editor sets its hooks and drops the pane's passthrough while such a redraw waits
#                        for the terminal; all four pictures reach the terminal at the open and resolve, and the
#                        editor let the first picture go once its fence came through
#
# JNV_RM_KEEP=DIR keeps the recordings of the cases and, for case 5, the captures and the rows the editor gave. Every
# case needs tmux and a python with numpy and Pillow for the harness (tests/lib/vkitty/requirements.txt) and, for cases
# 2 and 3, the kernel's python (JNV_KERNEL_PYTHON).
#
#   bash tests/screen/remote/remote_matrix_screen.sh [case numbers or names...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
source "$ROOT/tests/lib/screen/vk_screen.sh"
IMG="$ROOT/tests/fixtures/images"
# the pictures of the notebook, in order, and the one a changed block shows instead
RM_PICS="plot.png wide.png anim_frame1.png alpha.png"
RM_OTHER="ref_plot_320x240.png"
RM_N=4
# no tmux between the editor and the terminal: the editor is not in tmux, the terminal is the model with no hop
RM_NO_TMUX="-u TMUX -u TMUX_PANE"
RM_STEPS=()

# ---------------------------------------------------------------- helpers ---

# the checks and the numbers the cases read from a recording and from the editor (a script of its own: the harness
# python)
cat > "$WORK/rm_check.py" <<'PY'
import json
import sys

sys.path.insert(0, sys.argv[1] + "/tests/lib")
from vkitty import checks
from vkitty.recording import Recording

PH = "\U0010eeee"


def load(path):
    rec = Recording.load(path)
    raw = rec._data.get("tui", b"")
    spans = [(ev["off"], ev["off"] + ev["n"], ev["t"]) for ev in rec.events
             if ev.get("e") == "data" and ev.get("ch") == "tui"]
    return rec, raw, spans


def offset_of(rec, spans, name):
    if name == "start":
        return 0
    if name not in rec.marks:
        sys.exit("no mark %s in the recording" % name)
    t = rec.events[rec.marks[name]]["t"]
    for lo, hi, ts in spans:
        if ts >= t:
            return lo
    return spans[-1][1] if spans else 0


cmd = sys.argv[2]
if cmd == "visible":
    # the image ids of the placeholders on the terminal's screen at a mark, top down (one id once)
    rec, raw, spans = load(sys.argv[3])
    snap = rec.snapshot(at=sys.argv[4])
    seen = []
    for v in sorted(snap.virtual, key=lambda v: (v["y"], v["x"])):
        if v["image_id"] not in seen:
            seen.append(v["image_id"])
    print(",".join(str(i) for i in seen))
elif cmd == "txids":
    # the ids transmitted after a mark (or from the start; a second mark ends the window), each once, in the order
    # of their first transmission, and the number of transmissions
    rec, raw, spans = load(sys.argv[3])
    since = offset_of(rec, spans, sys.argv[4]) if len(sys.argv) > 4 else 0
    until = offset_of(rec, spans, sys.argv[5]) if len(sys.argv) > 5 else len(raw)
    ids, n = [], 0
    for i in checks._scan(raw):
        if i.kind == "gfx" and since <= i.start < until and i.role == "tx" and i.action in ("t", "T") \
                and i.image is not None:
            n += 1
            if i.image not in ids:
                ids.append(i.image)
    print(",".join(str(i) for i in ids), n)
elif cmd == "queries":
    # the first graphics commands of a raw stream (after the deletes the editor starts with) are the questions of the
    # list (media in order); the stream is the pane's, where each is wrapped in a DCS tmux, and what tmux does with
    # them on the way to the terminal (it writes its own redraw between them) is not the editor's
    with open(sys.argv[3], "rb") as fh:
        gfx = [i for i in checks._scan(fh.read()) if i.kind == "gfx"]
    want = sys.argv[4].split(",")
    first = checks._after_deletes(gfx)[:len(want)]
    got = [(i.role, i.medium) for i in first]
    if got != [("query", m) for m in want] or not all(i.via_tmux for i in first):
        sys.exit("queries: the first graphics commands of the pane stream are %s (wrapped: %s), the questions %s "
                 "expected, each in a DCS tmux" % (got, [i.via_tmux for i in first], want))
    print("queries: t=%s in order, each in a DCS tmux" % ",".join(want))
elif cmd == "bytes":
    # the terminal bytes written between two marks (the redraw that a refresh-client makes reaches the terminal)
    rec, raw, spans = load(sys.argv[3])
    print(offset_of(rec, spans, sys.argv[5]) - offset_of(rec, spans, sys.argv[4]))
elif cmd == "rows":
    # the rows of capture-pane (a file, one line a row) that hold placeholder cells against the rows the editor's lines
    # give (a json file from __rows, clipped to the notebook's window): the same rows
    cap = open(sys.argv[3], encoding="utf-8").read().split("\n")
    d = json.load(open(sys.argv[4]))
    have = {n + 1 for n, line in enumerate(cap) if PH in line}
    top, bottom = d["win_row"], d["win_row"] + d["win_height"] - 1
    want, above, below = set(), 0, 0
    for b in d["blocks"]:
        if b["rows"]:
            want |= {r for r in b["rows"] if top <= r <= bottom}
        elif b["above"]:
            above += 1
        else:
            below += 1
    print("rows: the window is rows %d to %d; %d block%s, %d above it, %d below it; the lines give %d placeholder rows "
          "and capture-pane has %d"
          % (top, bottom, len(d["blocks"]), "" if len(d["blocks"]) == 1 else "s", above, below, len(want), len(have)))
    if want != have:
        sys.exit("rows: the lines give the rows %s and capture-pane has %s: missing %s, extra %s"
                 % (sorted(want), sorted(have), sorted(want - have), sorted(have - want)))
    if not want:
        sys.exit("rows: no placeholder row at all (a window that shows no picture proves nothing)")
    print("ok rows")
else:
    sys.exit("usage")
PY
rm_py() { "$VKPY" -I -B "$WORK/rm_check.py" "$ROOT" "$@"; }

# rm_remote NAME ARGS...: checks.py remote on the recording of NAME (a FAIL line when it does not hold)
rm_remote() {
  local name="$1"
  shift
  "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_$name" "$@" > "$WORK/remote_$name.out" 2>&1 \
    || { cat "$WORK/remote_$name.out" >&2; return 1; }
  return 0
}

# rm_nb: the notebook of every case, $WORK/nb_matrix.ipynb, and the folder img/ of the pictures its cells read (a link
# to the fixtures: the kernel runs in the notebook's folder)
rm_nb() {
  rm -f "$WORK/img"
  ln -s "$IMG" "$WORK/img" || { fail_later "matrix: cannot link the pictures"; return 1; }
  "$VKPY" -I -B - "$WORK/nb_matrix.ipynb" "$IMG" $RM_PICS <<'PYNB' || { fail_later "matrix: cannot write the notebook"; return 1; }
import base64
import json
import sys

path, img, pics = sys.argv[1], sys.argv[2], sys.argv[3:]


def code(i, src, outputs, count):
    return {"cell_type": "code", "id": "c%d" % i, "metadata": {}, "source": src, "execution_count": count,
            "outputs": outputs}


def show(name):
    with open("%s/%s" % (img, name), "rb") as fh:
        b64 = base64.b64encode(fh.read()).decode("ascii")
    return [{"output_type": "display_data", "metadata": {},
             "data": {"image/png": b64, "text/plain": "<IPython.core.display.Image object>"}}]


def source(name):
    return 'from IPython.display import Image, display; display(Image(filename="img/%s"))' % name


cells = [{"cell_type": "markdown", "id": "m0", "metadata": {}, "source": "# remote matrix"},
         code(1, source(pics[0]), show(pics[0]), 11),
         code(2, source(pics[1]), show(pics[1]), 12),
         code(3, 'print("between")', [{"output_type": "stream", "name": "stdout", "text": "between\n"}], 13),
         code(4, source(pics[2]), show(pics[2]), 14),
         code(5, source(pics[3]), show(pics[3]), 15)]
nb = {"cells": cells, "nbformat": 4, "nbformat_minor": 5,
      "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
with open(path, "w", encoding="ascii") as fh:
    json.dump(nb, fh)
PYNB
}

# rm_init: the editor's init: screen_lib's, then the pid file and the editor's account of the rows its lines give the
# pictures (__rows) and of its decision (__state)
rm_init() {
  jnv_machine_factor
  RM_MF="$(awk -v f="${JNV_MACHINE_FACTOR:-1}" 'BEGIN { if (f + 0 < 1) f = 1; printf "%.2f", f }')"
  cat > "$WORK/rm_init.lua" <<LUA
dofile("$WORK/init.lua")
do local f = io.open("$WORK/nvim_pid", "w"); f:write(tostring(vim.fn.getpid())); f:close() end
-- How long the editor waits for the fence of tmux's redraw after it sets its hooks (image.lua, M._tmux_fence) before
-- the first picture goes without it: limits for a terminal that reads slowly, set on the Mac every limit of the suite
-- was set on, held at the run's machine factor ($RM_MF) as those are. A runner 4 times slower reads tmux's output that
-- much slower: there case 7's terminal answered the fence at 8.5 s, past the 8 s limit as written.
do
  local I = require("jupynvim.notebook.image")
  I._tfence_ms, I._tfence_quiet_ms, I._tfence_cap_ms = I._tfence_ms * $RM_MF, I._tfence_quiet_ms * $RM_MF, I._tfence_cap_ms * $RM_MF
end
-- the rows of the screen that the lines of the notebook give its pictures, in the window that shows the notebook: for
-- each extmark under a line whose virtual lines hold placeholder cells, the screen row of that line and so the row of
-- each of those lines. A line above the window (scrolled off with the rows under it still showing, as Neovim scrolls
-- over virtual lines) has its row from the layout: the row of the window's first line less the rows between
-- (nvim_win_text_height counts the virtual lines of a range). A block whose line is below the window has "rows" empty.
function _G.__rows(name)
  local win, buf
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.api.nvim_buf_get_name(b):match("%.ipynb$") then win, buf = w, b; break end
  end
  local wi = vim.fn.getwininfo(win)[1]
  local top = wi.topline
  local top_row = vim.fn.screenpos(win, top, 1).row
  local function height(a, b)
    if b < a then return { all = 0, fill = 0 } end
    return vim.api.nvim_win_text_height(win, { start_row = a, end_row = b })
  end
  local marks = vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })
  -- the screen row of the last row of the text of line lnum (1-based), or nil below the window (a line that wraps in
  -- a narrow window has the virtual lines under its last row)
  local function row_of(lnum)
    local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
    if lnum >= top then
      local sp = vim.fn.screenpos(win, lnum, math.max(1, #line))
      return sp.row > 0 and sp.row or nil
    end
    local first = top_row - height(top - 1, top - 1).fill - height(lnum - 1, top - 2).all + height(lnum - 1, lnum - 1).fill
    local text_rows = 1
    if vim.wo[win].wrap then
      text_rows = math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / (wi.width - wi.textoff)))
    end
    return first + text_rows - 1
  end
  local blocks, used = {}, {}
  for _, m in ipairs(marks) do
    local d = m[4]
    -- (the marks above a line, its header, hold no row below it; the marks under it come in the order they are drawn)
    if d.virt_lines and not d.virt_lines_above then
      local idx = {}
      for j, vl in ipairs(d.virt_lines) do
        for _, chunk in ipairs(vl) do
          if chunk[1]:find("\u{10EEEE}", 1, true) then idx[#idx + 1] = j; break end
        end
      end
      local before = used[m[2]] or 0
      used[m[2]] = before + #d.virt_lines
      if #idx > 0 then
        local r = row_of(m[2] + 1)
        local rows = {}
        if r then
          for _, j in ipairs(idx) do rows[#rows + 1] = r + before + j end
        end
        blocks[#blocks + 1] = { line = m[2] + 1, n = #idx, rows = rows, above = m[2] + 1 < top }
      end
    end
  end
  local out = { win_row = wi.winrow, win_height = wi.height, win_col = wi.wincol, win_width = wi.width,
                topline = top, blocks = blocks }
  local f = io.open("$WORK/rows_" .. name .. ".tmp", "w")
  f:write(vim.json.encode(out))
  f:close()
  os.rename("$WORK/rows_" .. name .. ".tmp", "$WORK/rows_" .. name .. ".json")
end
-- the cursor on the first line that holds TEXT (plain text)
function _G.__goto(text)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if l:find(text, 1, true) then vim.api.nvim_win_set_cursor(0, { i, 0 }); return end
  end
  error("no line holds " .. text)
end
function _G.__state(name)
  local I = require("jupynvim.notebook.image")
  local function try(f, ...) local ok, v = pcall(f, ...); if ok then return v end end
  local ids = {}
  for _, img in pairs(I._registry.imgs) do
    if img.state == "up" and img.image_id then ids[#ids + 1] = img.image_id end
  end
  table.sort(ids)
  local st = try(I.stats) or {}
  local out = { graphics = try(I.graphics), medium = try(I.medium), why = try(I.why), modified = vim.bo.modified,
                version = tostring(vim.version()), ids = ids, tmux = st.tmux, tmux_fence = st.tmux_fence,
                tmux_fence_resent = st.tmux_fence_resent, fence_ms = I._tfence_ms, probe_asks = I._probe_asks or 0,
                provisional = I._registry.provisional == true, ask_owed = I._registry.ask_owed == true }
  if out.graphics == nil then out.graphics = vim.NIL end
  local f = io.open("$WORK/state_" .. name .. ".tmp", "w")
  f:write(vim.json.encode(out))
  f:close()
  os.rename("$WORK/state_" .. name .. ".tmp", "$WORK/state_" .. name .. ".json")
end
LUA
  VK_INIT="$WORK/rm_init.lua"
}

# rm_state NAME / rm_get NAME EXPR: the editor's decision (python over d)
rm_state() {
  rm -f "$WORK/state_$1.json"
  tmux send-keys -t "$S" ":lua __state('$1')" Enter
  _jnv_poll "$SCREEN_WAIT" test -s "$WORK/state_$1.json" || { fail_later "matrix $1: the state of the editor was not written"; return 1; }
}
rm_get() {
  "$VKPY" -I -B -c 'import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$WORK/state_$1.json" "$2" 2>/dev/null
}

# rm_ids NAME: the ids of the pictures the editor holds up, a comma list in order, from its state file
rm_ids() { rm_get "$1" '",".join(str(i) for i in d["ids"])'; }
# rm_sorted LIST: a comma list of ids in numeric order
rm_sorted() { printf '%s' "$1" | tr ',' '\n' | sort -n | paste -sd, -; }
# rm_new_ids BEFORE AFTER: the ids of AFTER that BEFORE does not have (comma lists)
rm_new_ids() {
  "$VKPY" -I -B -c 'import sys
a = {x for x in sys.argv[1].split(",") if x}
print(",".join(x for x in sys.argv[2].split(",") if x and x not in a))' "$1" "$2"
}

# rm_why NAME: when no picture is placed, what the editor decided and why (one line on stderr)
rm_why() {
  rm_state "$1_why" > /dev/null 2>&1 \
    && echo "editor: graphics $(rm_get "$1_why" 'd.get("graphics")'), medium $(rm_get "$1_why" 'd.get("medium")'), why: $(rm_get "$1_why" 'd.get("why")'), questions asked $(rm_get "$1_why" 'd.get("probe_asks")'), provisional $(rm_get "$1_why" 'd.get("provisional")'), tmux $(rm_get "$1_why" 'd.get("tmux")')" >&2
}

# rm_uploaded NAME N: the recording of NAME holds N transmissions (the wait for the pictures to be up)
_rm_uploaded() {
  local got
  got="$(rm_py txids "$WORK/rec_$1" 2>/dev/null)" || return 1
  [ "${got##* }" -ge "$2" ] 2>/dev/null
}
rm_wait_uploaded() { _jnv_poll "$3" _rm_uploaded "$1" "$2"; }

# rm_keep NAME: JNV_RM_KEEP=DIR keeps the recording of NAME
rm_keep() { [ -z "${JNV_RM_KEEP:-}" ] || cp -R "$WORK/rec_$1" "$JNV_RM_KEEP/" 2>/dev/null; }

# rm_launch NAME: the notebook shown under the relay (hop none: the editor is not in tmux), the four pictures
# placed, and all four up on the terminal. VK_RELAY_ARGS, VK_ENV_OPTS are the case's.
rm_launch() {
  local name="$1"
  rm_nb || return 1
  rm_init
  rm -rf "$WORK/state"
  vk_launch "$name" "$WORK/nb_matrix.ipynb" 0
  vk_wait_text "remote matrix" "$SCREEN_WAIT" || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "matrix $name: the notebook did not show within ${SCREEN_WAIT} s"
    return 1
  }
  vk_wait_placeholders "$SCREEN_WAIT" || {
    tmux capture-pane -t "=$S:" -p >&2
    rm_why "$name"
    fail_later "matrix $name: no placeholder appeared within ${SCREEN_WAIT} s"
    return 1
  }
  nv_sync || return 1
  rm_wait_uploaded "$name" "$RM_N" "$SCREEN_WAIT" || {
    fail_later "matrix $name: fewer than $RM_N pictures were uploaded within ${SCREEN_WAIT} s ($(rm_py txids "$WORK/rec_$name" 2>&1 | tail -n 1))"
    return 1
  }
}

# rm_goto TEXT: the cursor on the first line that holds TEXT, in normal mode
rm_goto() {
  k Escape
  tmux send-keys -t "$S" ":lua __goto('$1')" Enter
  nv_sync
}

# rm_ph_rows NAME MARK: the rows of the settled screen at that mark (the capture vk_snap kept) that hold a placeholder
rm_ph_rows() {
  "$VKPY" -I -B -c 'import sys
print(sum(1 for line in open(sys.argv[1], encoding="utf-8", errors="replace") if "\U0010eeee" in line))' "$WORK/cap_$1_$2.ansi"
}

# rm_rows_change NAME FROM TO less|same WHAT: the step did what it is for, so that its 0 bytes mean something: the
# screen at TO holds at least 5 placeholder rows fewer than at FROM (a picture is out of sight), or as many (it is back)
rm_rows_change() {
  local name="$1" from="$2" to="$3" want="$4" what="$5" a b
  a="$(rm_ph_rows "$name" "$from")"
  b="$(rm_ph_rows "$name" "$to")"
  if { [ "$want" = less ] && [ "$b" -le $((a - 5)) ]; } || { [ "$want" = same ] && [ "$b" = "$a" ]; }; then
    echo "ok sfs: $what ($a placeholder rows at $from, $b at $to)"
  else
    fail_later "matrix sfs: $what: $a placeholder rows at $from and $b at $to ($want expected)"
  fi
}

# rm_fold_shown NAME MARK yes|no WHAT: the settled screen at that mark shows a closed fold's line (Neovim's own fold text
# starts with +--) or does not
rm_fold_shown() {
  local name="$1" mark="$2" want="$3" what="$4" got=no
  grep -qF -- '+--' "$WORK/cap_${name}_$mark.ansi" && got=yes
  if [ "$got" = "$want" ]; then echo "ok sfs: $what"
  else fail_later "matrix sfs: $what: the screen at $mark shows a fold line: $got ($want expected)"; fi
}

# rm_step NAME FROM TO WHAT: after the steps between the marks FROM and TO (TO is taken here, on the settled screen):
# no image byte was written between them, and the screen's placeholders resolve at TO
rm_step() {
  local name="$1" from="$2" to="$3" what="$4"
  nv_sync || return 1
  vk_snap "$name" "$to" > /dev/null || return 1
  RM_STEPS+=("$from|$to|$what")
}

# rm_check_steps NAME: the recording is done; every step is checked: 0 image bytes between its marks, the
# placeholders resolve at its end
rm_check_steps() {
  local name="$1" step from to what
  for step in ${RM_STEPS[@]+"${RM_STEPS[@]}"}; do
    from="${step%%|*}"; step="${step#*|}"; to="${step%%|*}"; what="${step#*|}"
    if rm_remote "$name" --since "$from" --until "$to" --image-bytes-max 0 --resolve "$to"; then
      echo "ok $name: $what sent no image byte ($(grep -m1 '^remote: image bytes' "$WORK/remote_$name.out")) and the placeholders resolve"
    else
      fail_later "matrix $name: $what: image bytes were sent, or the placeholders do not resolve (checks.py remote --since $from --until $to --image-bytes-max 0 --resolve $to)"
    fi
  done
  RM_STEPS=()
}

# ---------------------------------------------------------------- 1 local ---

case_1() {
  VK_RAN=$((VK_RAN + 1))
  VK_ENV_OPTS="$RM_NO_TMUX"
  VK_RELAY_ARGS="--hop none"
  rm_launch local || return 0
  vk_snap local open || return 0
  rm_state local || return 0
  if [ "$(rm_get local 'd["graphics"]')" = "True" ]; then echo "ok local: the editor decided graphics (medium $(rm_get local 'd["medium"]'))"
  else fail_later "matrix local: the editor did not decide graphics: $(rm_get local 'd["why"]')"; fi
  vk_quit local
  VK_ENV_OPTS=""; VK_RELAY_ARGS=""
  local got ids n
  got="$(rm_py txids "$WORK/rec_local")"
  ids="${got% *}"; n="${got##* }"
  if [ "$n" = "$RM_N" ] && [ "$(rm_sorted "$ids")" = "$(rm_ids local)" ]; then
    echo "ok local: $RM_N pictures, $n transmissions, ids $ids, the ids the editor holds"
  else
    fail_later "matrix local: $n transmissions of ids '$ids'; the editor holds '$(rm_ids local)' ($RM_N pictures, once each, expected)"
  fi
  rm_remote local --queries s,t,d --medium s --resolve open --uploaded-ids "$ids" --no-gfx-between-chunks \
    && echo "ok local: the three questions, shared memory, one upload per id, the placeholders resolve ($(grep -m1 '^remote: resolve' "$WORK/remote_local.out"))" \
    || fail_later "matrix local: the questions, the medium, the uploads or the placeholders are not as expected (checks.py remote --queries s,t,d --medium s --resolve open --uploaded-ids $ids)"
  # a control: the checker tells shared memory from direct transmission
  rm_remote local --medium d > /dev/null 2>&1 \
    && fail_later "matrix local: --medium d passed a run whose uploads are shared memory (the check cannot tell)" \
    || echo "ok negative control local: --medium d fails on the shared memory uploads"
  rm_keep local
}

# ------------------------------------------------------ 2 scroll_fold_split ---

case_2() {
  VK_RAN=$((VK_RAN + 1))
  VK_ENV_OPTS="$RM_NO_TMUX"
  VK_RELAY_ARGS="--hop none"
  RM_STEPS=()
  rm_launch sfs || return 0
  vk_snap sfs s0 || return 0
  cp "$WORK/cap_sfs_s0.ansi" "$WORK/sfs_cap_s0.ansi"
  local i
  # ten <C-e>: the screen moves, a picture goes out of view and the one below it comes in
  for i in 1 2 3 4 5 6 7 8 9 10; do k C-e; done
  rm_step sfs s0 s1 "ten C-e" || return 0
  cmp -s "$WORK/sfs_cap_s0.ansi" "$WORK/cap_sfs_s1.ansi" \
    && fail_later "matrix sfs: the screen is the same after ten C-e (nothing scrolled)"
  # a native fold over the cell that holds a picture: its lines go, and come back
  rm_goto "img/wide.png" || return 0
  vk_snap sfs f0 || return 0
  k ":.,+1fold" Enter
  k zc
  rm_step sfs f0 f1 "a closed fold over the cell of wide.png" || return 0
  rm_fold_shown sfs f0 no "no fold line on the screen before the fold"
  rm_fold_shown sfs f1 yes "the closed fold is on the screen (its lines are folded)"
  k zo
  rm_step sfs f1 f2 "the fold opened again" || return 0
  rm_fold_shown sfs f2 no "the fold line is gone once the fold is open"
  # a window above the first, then the first alone again; a window beside it, then the first alone again
  k ":split" Enter
  rm_step sfs f2 w1 ":split" || return 0
  k ":only" Enter
  rm_step sfs w1 w2 ":only after :split" || return 0
  k ":vsplit" Enter
  rm_step sfs w2 w3 ":vsplit" || return 0
  k ":only" Enter
  rm_step sfs w3 w4 ":only after :vsplit" || return 0
  # the output of a cell hidden (its picture goes behind a line saying what it holds), and shown again
  rm_goto "img/plot.png" || return 0
  vk_snap sfs h0 || return 0
  type_text '\nO'
  rm_step sfs h0 h1 "the output of plot.png hidden" || return 0
  rm_rows_change sfs h0 h1 less "the hidden output takes the picture of plot.png off the screen"
  type_text '\nO'
  # (the picture stayed in the terminal while its output was hidden: shown again, its placeholders draw it, nothing sent)
  rm_step sfs h1 h2 "the output of plot.png shown again" || return 0
  rm_rows_change sfs h0 h2 same "the shown output puts the picture back"
  # a cell run again with the picture it had
  rm_goto "img/anim_frame1.png" || return 0
  k zt
  wait_kernel "$SCREEN_WAIT" || return 0
  vk_snap sfs r0 || return 0
  k ":JupynvimRunCell" Enter
  vk_wait_text "[1] " "$SCREEN_WAIT" || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "matrix sfs: the cell did not run again within ${SCREEN_WAIT} s"
    return 0
  }
  rm_step sfs r0 r1 "a cell run again with the picture it had" || return 0
  vk_quit sfs
  VK_ENV_OPTS=""; VK_RELAY_ARGS=""
  rm_check_steps sfs
  # the picture of the hidden output is the one that left the screen
  local v0 v1 first
  v0="$(rm_py visible "$WORK/rec_sfs" h0)"
  v1="$(rm_py visible "$WORK/rec_sfs" h1)"
  first="${v0%%,*}"
  case ",$v1," in
    *",$first,"*) fail_later "matrix sfs: the picture of plot.png (image $first) is still on the terminal's screen with its output hidden (h1 shows $v1)" ;;
    *) echo "ok sfs: with the output of plot.png hidden its picture (image $first) is not on the terminal's screen (h0 shows $v0, h1 shows $v1)" ;;
  esac
  # the checks see an upload: the first window holds four
  rm_remote sfs --until s0 --image-bytes-max 0 > /dev/null 2>&1 \
    && fail_later "matrix sfs: --image-bytes-max 0 passed the window of the open, which uploads the four pictures" \
    || echo "ok negative control sfs: --image-bytes-max 0 fails on the window that uploaded the pictures"
  rm_keep sfs
}

# ---------------------------------------------------------- 3 changed_block ---

case_3() {
  VK_RAN=$((VK_RAN + 1))
  VK_ENV_OPTS="$RM_NO_TMUX"
  VK_RELAY_ARGS="--hop none"
  rm_launch chg || return 0
  wait_kernel "$SCREEN_WAIT" || return 0
  rm_state chg_before || return 0
  # the cell of wide.png is made to show another picture: its source names the other file, and the kernel runs it
  rm_goto "img/wide.png" || return 0
  # (the notebook is edited inside the cell: i dives into the selected cell, where the buffer is modifiable and vim's
  # own commands work; Escape goes back to the cells)
  k i
  k ":s#wide.png#$RM_OTHER#" Enter
  k Escape
  nv_sync || return 0
  if tmux capture-pane -t "=$S:" -p | grep -qF "img/$RM_OTHER"; then echo "ok changed_block: the cell of wide.png names $RM_OTHER now"
  else
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "matrix chg: the source of the cell was not changed to $RM_OTHER"
    return 0
  fi
  vk_snap chg c0 || return 0
  k ":JupynvimRunCell" Enter
  vk_wait_text "[1] " "$SCREEN_WAIT" || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "matrix chg: the cell did not run within ${SCREEN_WAIT} s"
    return 0
  }
  rm_wait_uploaded chg $((RM_N + 1)) "$SCREEN_WAIT" || {
    fail_later "matrix chg: the new picture was not uploaded within ${SCREEN_WAIT} s ($(rm_py txids "$WORK/rec_chg" 2>&1 | tail -n 1))"
    return 0
  }
  vk_snap chg c1 || return 0
  rm_state chg_after || return 0
  vk_quit chg
  VK_ENV_OPTS=""; VK_RELAY_ARGS=""
  local before after new
  before="$(rm_ids chg_before)"
  after="$(rm_ids chg_after)"
  new="$(rm_new_ids "$before" "$after")"
  # the editor holds the same number of pictures, and exactly one of them is not one it held before
  if [ -n "$new" ] && [ "$(printf '%s' "$new" | tr ',' '\n' | grep -c .)" = 1 ] \
      && [ "$(printf '%s' "$after" | tr ',' '\n' | grep -c .)" = "$RM_N" ]; then
    echo "ok changed_block: the editor holds $RM_N pictures, one of them new (id $new; before $before)"
  else
    fail_later "matrix chg: the pictures the editor holds went from '$before' to '$after': exactly one new id of $RM_N expected"
    return 0
  fi
  rm_remote chg --since c0 --until c1 --uploaded-ids "$new" --resolve c1 --no-gfx-between-chunks \
    && echo "ok changed_block: the changed block uploaded itself alone and once (--uploaded-ids $new: $(grep -m1 '^remote: uploaded' "$WORK/remote_chg.out")) and the placeholders resolve" \
    || fail_later "matrix chg: after the cell ran, the ids transmitted are not exactly $new, or the placeholders do not resolve (checks.py remote --since c0 --until c1 --uploaded-ids $new --resolve c1)"
  # a control: the checker tells the ids sent from the ones that are not
  rm_remote chg --since c0 --until c1 --uploaded-ids "$before" > /dev/null 2>&1 \
    && fail_later "matrix chg: --uploaded-ids passed the four old ids, which were not sent after the cell ran (the check cannot tell)" \
    || echo "ok negative control changed_block: --uploaded-ids with the four old ids fails"
  # the three others were not sent again: the whole recording holds the four pictures and the new one, nothing else
  local all
  all="$(rm_py txids "$WORK/rec_chg")"
  if [ "${all##* }" = "$((RM_N + 1))" ]; then
    echo "ok changed_block: $((RM_N + 1)) transmissions in the whole run, the four pictures and the new one"
  else
    fail_later "matrix chg: ${all##* } transmissions in the whole run (ids ${all% *}), $((RM_N + 1)) expected"
  fi
  rm_keep chg
}

# --------------------------------------------------------------- 4 tmux ---

# rm_tmux_open NAME: the notebook in the editor in a pane of the run's tmux server (no relay in the pane), the first
# tmux client of the session a terminal named NAME (vk_client), the pane's stream in $WORK/pane_ed.log; all four
# pictures up on the terminal and its placeholders resolving; RM_ED is the editor's pane
rm_tmux_open() {
  local name="$1"
  rm_nb || return 1
  rm_init
  stop_session
  _vk_term_stop || fail_later "matrix: the terminals of the case before did not stop cleanly"
  rm -rf "$WORK/rec_$name" "$WORK/ctl_$name" "$WORK/ctl_$name.ack" "$WORK/state"
  tmux new-session -d -s "$S" -x 160 -y 50
  vk_pane_log ed || return 1
  vk_client "$name" || return 1
  RM_ED="$(tmux list-panes -t "=$S:0" -F '#{pane_id}' | head -n 1)"
  tmux send-keys -t "$S" "cd $WORK && XDG_STATE_HOME=$WORK/state nvim -u $WORK/rm_init.lua $WORK/nb_matrix.ipynb" Enter
  vk_wait_text "remote matrix" "$SCREEN_WAIT" || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "matrix $name: the notebook did not show within ${SCREEN_WAIT} s"
    return 1
  }
  vk_wait_placeholders "$SCREEN_WAIT" || {
    tmux capture-pane -t "=$S:" -p >&2
    rm_why "$name"
    fail_later "matrix $name: no placeholder appeared within ${SCREEN_WAIT} s"
    return 1
  }
  nv_sync || return 1
  rm_wait_uploaded "$name" "$RM_N" "$SCREEN_WAIT" || {
    fail_later "matrix $name: fewer than $RM_N pictures reached the terminal within ${SCREEN_WAIT} s ($(rm_py txids "$WORK/rec_$name" 2>&1 | tail -n 1))"
    return 1
  }
}

# rm_resolves NAME PREFIX SECS: until the placeholders on the terminal NAME's screen all resolve (a snapshot and the
# check, repeated for SECS seconds); the mark that passed is in RM_MARK
rm_resolves() {
  local name="$1" prefix="$2" secs="$3" i=0 end=$((SECONDS + $3))
  RM_MARK=""
  while :; do
    i=$((i + 1))
    RM_MARK="$prefix$i"
    vk_snap "$name" "$RM_MARK" > /dev/null || return 1
    if "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_$name" --resolve "$RM_MARK" > "$WORK/resolve_$name.out" 2>&1; then
      echo "ok $name resolves at $RM_MARK: $(grep '^remote: resolve ' "$WORK/resolve_$name.out" | head -n 1)"
      return 0
    fi
    [ "$SECONDS" -ge "$end" ] && break
    sleep 0.3
  done
  cat "$WORK/resolve_$name.out" >&2
  return 1
}

# rm_client_name NAME: tmux's name for the terminal NAME's client
rm_client_name() {
  local pid
  pid="$(cat "$WORK/clientpid_$1" 2>/dev/null)"
  tmux list-clients -F '#{client_pid} #{client_name}' 2>/dev/null | awk -v p="$pid" '$1 == p { print $2; exit }'
}

# rm_pane_has_placeholders PANE: the capture of that pane holds a placeholder cell
rm_pane_has_placeholders() {
  tmux capture-pane -t "$1" -p | "$VKPY" -I -B -c 'import sys
sys.exit(0 if "\U0010eeee" in sys.stdin.read() else 1)'
}
_rm_pane_placeholders() { rm_pane_has_placeholders "$RM_ED"; }

case_4() {
  VK_RAN=$((VK_RAN + 1))
  RM_STEPS=()
  rm_tmux_open tm || return 0
  rm_resolves tm open "$SCREEN_WAIT" || { fail_later "matrix tm: the placeholders on the terminal do not resolve at the open"; return 0; }
  rm_state tm_open || return 0
  local ids tx
  ids="$(rm_ids tm_open)"
  tx="$(rm_py txids "$WORK/rec_tm")"
  # the terminal (the tmux client's) is not the editor's: tmux unwraps what the pane wrote; the editor named the
  # three media in the order it asks them and chose shared memory, as it does with no tmux between
  if [ "$(rm_get tm_open 'd["graphics"]')" = "True" ]; then echo "ok tmux: the editor decided graphics (medium $(rm_get tm_open 'd["medium"]'))"
  else fail_later "matrix tm: the editor did not decide graphics: $(rm_get tm_open 'd["why"]')"; fi
  if [ "$(rm_sorted "${tx% *}")" = "$ids" ] && [ "${tx##* }" = "$RM_N" ]; then
    echo "ok tmux: the terminal got $RM_N transmissions, one for each picture the editor holds (ids $ids)"
  else
    fail_later "matrix tm: the terminal got ${tx##* } transmissions of ids '${tx% *}'; the editor holds '$ids' ($RM_N pictures, once each, expected)"
  fi
  rm_py queries "$WORK/pane_ed.log" s,t,d > "$WORK/queries_tm.out" 2>&1 \
    && echo "ok tmux: $(cat "$WORK/queries_tm.out") (the pane stream)" \
    || { cat "$WORK/queries_tm.out" >&2; fail_later "matrix tm: the pane stream does not begin with the three questions s, t, d each wrapped in a DCS tmux"; }
  rm_remote tm --medium s --resolve "$RM_MARK" --uploaded-ids "$ids" --wrapped all --stream "$WORK/pane_ed.log" \
    && echo "ok tmux: shared memory at the terminal, one upload per id, every APC of the pane stream wrapped in a DCS tmux ($(grep -m1 '^remote: wrapped' "$WORK/remote_tm.out"))" \
    || fail_later "matrix tm: the medium, the uploads, the wrapping or the placeholders are not as expected (checks.py remote --medium s --resolve $RM_MARK --uploaded-ids $ids --wrapped all --stream pane_ed.log)"
  # a control: the checker tells a wrapped stream from a raw one
  rm_remote tm --wrapped none --stream "$WORK/pane_ed.log" > /dev/null 2>&1 \
    && fail_later "matrix tm: --wrapped none passed the pane stream, which is wrapped (the check cannot tell)" \
    || echo "ok negative control tmux: --wrapped none fails on the pane stream"
  rm_keep tm
  # a pane beside the editor's: the editor's pane is half as wide, the pictures are laid again, and the placeholders
  # stay in the pane (capture-pane) and resolve on the terminal
  local sib width_before width_after
  width_before="$(tmux display-message -p -t "$RM_ED" '#{pane_width}')"
  sib="$(tmux split-window -h -P -F '#{pane_id}' -t "$RM_ED")"
  tmux select-pane -t "$RM_ED"
  width_after="$(tmux display-message -p -t "$RM_ED" '#{pane_width}')"
  if [ "$width_after" -lt "$width_before" ] 2>/dev/null; then echo "ok tmux: split-window -h made the editor's pane $width_after columns wide (was $width_before)"
  else fail_later "matrix tm: the editor's pane is $width_after columns after split-window -h (was $width_before)"; fi
  nv_sync || return 0
  vk_wait_placeholders "$SCREEN_WAIT" || { fail_later "matrix tm: no placeholder in the editor's pane within ${SCREEN_WAIT} s of split-window -h"; return 0; }
  rm_resolves tm split "$SCREEN_WAIT" || { fail_later "matrix tm: after split-window -h the placeholders on the terminal do not resolve"; return 0; }
  echo "ok tmux: after split-window -h the editor's pane holds placeholders and they resolve on the terminal"
  # tmux redraws the terminal: more bytes reach it, the placeholders are still in the pane and still resolve
  local split_mark="$RM_MARK" bytes
  tmux refresh-client -t "$(rm_client_name tm)"
  rm_resolves tm refresh "$SCREEN_WAIT" || { fail_later "matrix tm: after refresh-client the placeholders on the terminal do not resolve"; return 0; }
  vk_wait_placeholders "$SCREEN_WAIT" || { fail_later "matrix tm: no placeholder in the editor's pane after refresh-client"; return 0; }
  bytes="$(rm_py bytes "$WORK/rec_tm" "$split_mark" "$RM_MARK")"
  if [ "${bytes:-0}" -gt 0 ] 2>/dev/null; then echo "ok tmux: refresh-client redrew the terminal ($bytes bytes between the marks), the placeholders are in the pane and resolve"
  else fail_later "matrix tm: refresh-client wrote nothing to the terminal ($bytes bytes between $split_mark and $RM_MARK)"; fi
  # the pane beside goes away: the editor's pane is whole again; what the terminal shows then is what a terminal that
  # attaches must be given
  tmux kill-pane -t "$sib"
  nv_sync || return 0
  rm_resolves tm whole "$SCREEN_WAIT" || { fail_later "matrix tm: after the pane beside went away the placeholders do not resolve"; return 0; }
  local vis
  vis="$(rm_py visible "$WORK/rec_tm" "$RM_MARK")"
  [ -n "$vis" ] || { fail_later "matrix tm: the terminal shows no picture before it detaches"; return 0; }
  # detach, and another terminal attaches: it is given the pictures on the screen, and they resolve
  vk_client_quit tm
  rm_keep tm
  sleep 1
  vk_client tm2 || return 0
  rm_resolves tm2 again "$SCREEN_WAIT" || {
    rm_why tm2
    fail_later "matrix tm2: after the attach the placeholders on the new terminal do not resolve"
    return 0
  }
  local tx2 vis2
  tx2="$(rm_py txids "$WORK/rec_tm2")"
  vis2="$(rm_py visible "$WORK/rec_tm2" "$RM_MARK")"
  "$VKPY" -I -B - "$vis" "${tx2% *}" "$vis2" <<'PY' \
    && echo "ok tmux: after the detach the new terminal was given the pictures on its screen (screen $vis2, uploaded ${tx2% *}, ${tx2##* } transmissions) and they resolve" \
    || fail_later "matrix tm2: the pictures on the screen ($vis) were not all uploaded to the terminal that attached (uploaded ${tx2% *})"
import sys
vis = {int(x) for x in sys.argv[1].split(",") if x}
got = {int(x) for x in sys.argv[2].split(",") if x}
shown = {int(x) for x in sys.argv[3].split(",") if x}
sys.exit(0 if vis <= got and shown <= got and shown else "missing: %s" % sorted((vis | shown) - got))
PY
  # all the pane stream, from the open to the end: every graphics command wrapped
  rm_remote tm2 --wrapped all --stream "$WORK/pane_ed.log" \
    && echo "ok tmux: every APC the editor wrote in the pane, through the split, the redraw and the attach, is wrapped ($(grep -m1 '^remote: wrapped' "$WORK/remote_tm2.out"))" \
    || fail_later "matrix tm2: a graphics command in the pane stream is not wrapped in a DCS tmux"
  rm_keep tm2
  rm_quit
}

# the editor ends: :qa! and the pane's program exits
rm_quit() {
  k Escape
  tmux send-keys -t "$S" ":qa!" Enter
  jnv_wait_nvim_exit 30 || fail_later "matrix: nvim did not exit within 30 s of :qa!"
}

# --------------------------------------------------------------- 5 rows ---

# rm_rows_check NAME LABEL TARGET: the notebook's window in the editor, as the editor's lines give the rows of its
# pictures, against capture-pane of TARGET (the pane the editor is in): the same rows hold placeholder cells
rm_rows_check() {
  local name="$1" label="$2" target="$3"
  rm -f "$WORK/rows_$name.json"
  tmux send-keys -t "$S" ":lua __rows('$name')" Enter
  _jnv_poll "$SCREEN_WAIT" test -s "$WORK/rows_$name.json" || { fail_later "matrix rows $name: the editor did not write its rows"; return 1; }
  tmux capture-pane -t "$target" -p > "$WORK/rows_cap_$name.txt"
  [ -z "${JNV_RM_KEEP:-}" ] || cp "$WORK/rows_cap_$name.txt" "$WORK/rows_$name.json" "$JNV_RM_KEEP/" 2>/dev/null
  if rm_py rows "$WORK/rows_cap_$name.txt" "$WORK/rows_$name.json" > "$WORK/rows_$name.out" 2>&1; then
    echo "ok rows $label: $(head -n 1 "$WORK/rows_$name.out")"
    # a control, once a run: the rows the lines give, one row lower, are not the rows of the screen
    if [ ! -e "$WORK/rows_control_done" ]; then
      : > "$WORK/rows_control_done"
      "$VKPY" -I -B -c 'import json, sys
d = json.load(open(sys.argv[1]))
for b in d["blocks"]:
    b["rows"] = [r + 1 for r in b["rows"]]
json.dump(d, open(sys.argv[2], "w"))' "$WORK/rows_$name.json" "$WORK/rows_shifted.json"
      rm_py rows "$WORK/rows_cap_$name.txt" "$WORK/rows_shifted.json" > /dev/null 2>&1 \
        && fail_later "matrix rows $label: rows one lower than the lines give passed (the check cannot tell)" \
        || echo "ok negative control rows: the rows of the lines one row lower fail against the screen"
    fi
  else
    cat "$WORK/rows_$name.out" >&2
    tmux capture-pane -t "$target" -p >&2
    fail_later "matrix rows $label: the placeholder rows on the screen are not the rows the lines of the cells give"
  fi
}

# rm_rows_steps NAME TARGET SNAPNAME: the rows at the open, after ten C-e and with a window beside
rm_rows_steps() {
  local name="$1" target="$2" snap="$3" i
  vk_snap "$snap" "${name}_a" > /dev/null || return 1
  rm_rows_check "${name}_a" "$name at the open" "$target"
  for i in 1 2 3 4 5 6 7 8 9 10; do k C-e; done
  nv_sync || return 1
  vk_snap "$snap" "${name}_b" > /dev/null || return 1
  rm_rows_check "${name}_b" "$name after ten C-e" "$target"
  k ":vnew" Enter
  nv_sync || return 1
  vk_snap "$snap" "${name}_c" > /dev/null || return 1
  rm_rows_check "${name}_c" "$name with another window beside the notebook's" "$target"
  # (the new window holds an empty buffer and has the focus: closing it leaves the notebook's window)
  k ":q" Enter
  nv_sync
}

case_5() {
  VK_RAN=$((VK_RAN + 1))
  # locally: the editor is not in tmux
  VK_ENV_OPTS="$RM_NO_TMUX"
  VK_RELAY_ARGS="--hop none"
  rm_launch rowsl || return 0
  rm_rows_steps local "=$S:" rowsl
  vk_quit rowsl
  VK_ENV_OPTS=""; VK_RELAY_ARGS=""
  # in tmux: the editor's pane, the placeholders passed through tmux as text
  rm_tmux_open rowst || return 0
  rm_resolves rowst open "$SCREEN_WAIT" || { fail_later "matrix rowst: the placeholders on the terminal do not resolve"; return 0; }
  rm_rows_steps intmux "$RM_ED" rowst
  local sib
  sib="$(tmux split-window -h -P -F '#{pane_id}' -t "$RM_ED")"
  tmux select-pane -t "$RM_ED"
  nv_sync || return 0
  vk_wait_placeholders "$SCREEN_WAIT" || { fail_later "matrix rowst: no placeholder in the editor's pane within ${SCREEN_WAIT} s of split-window -h"; return 0; }
  vk_snap rowst intmux_d > /dev/null || return 0
  rm_rows_check intmux_d "tmux with a pane beside the editor's" "$RM_ED"
  tmux kill-pane -t "$sib"
  rm_quit
}

# ------------------------------------------------------------- 6 tmux_lag ---

# RM-04 with a terminal that reads what tmux sends it with a delay (a busy terminal, a loaded machine): the tmux client
# runs behind tests/lib/stream/tty_relay.py, which reads its output 1 KB at a time, 0.2 ms apart. tmux drops what the
# pane wrote for a client that falls behind and redraws that client from the screen, which holds no question, so the
# medium question can be lost on its way. tmux names the client Ghostty and shows the editor's pane answering: the
# editor takes the silence for a lost question, not for a terminal without graphics, and the pictures show, at the open
# and after another terminal attaches behind the same link.
RM_LAG_LINK="$VKPY -I -B $ROOT/tests/lib/stream/tty_relay.py --read 1024 --delay-ms 0.2 --"
rm_lag_graphics() {
  local name="$1" what="$2"
  rm_state "$name" || return 1
  if [ "$(rm_get "$name" 'd["graphics"]')" = "True" ]; then
    echo "ok lag: $what: the editor draws pixels (medium $(rm_get "$name" 'd["medium"]'), $(rm_get "$name" 'd["why"]'))"
  else
    fail_later "matrix lag: $what: the editor did not decide graphics: $(rm_get "$name" 'd["why"]')"
  fi
}
case_6() {
  VK_RAN=$((VK_RAN + 1))
  RM_STEPS=()
  VK_CLIENT_LINK="$RM_LAG_LINK"
  if rm_tmux_open lag; then
    if rm_resolves lag open "$SCREEN_WAIT"; then
      rm_lag_graphics lag_open "at the open"
      vk_client_quit lag
      rm_keep lag
      sleep 1
      if vk_client lag2; then
        if rm_resolves lag2 again "$SCREEN_WAIT"; then
          echo "ok lag: after another terminal attached behind the same link its placeholders resolve"
          rm_lag_graphics lag_attach "after the attach"
        else
          rm_why lag2
          fail_later "matrix lag2: after the attach the placeholders on the new terminal do not resolve"
        fi
        rm_keep lag2
      fi
    else
      rm_why lag
      fail_later "matrix lag: the placeholders on the terminal do not resolve at the open"
    fi
    rm_quit
  fi
  VK_CLIENT_LINK=""
}

# ------------------------------------------------------------ 7 tmux_slow ---
JNV_RM_SLOW_READ="${JNV_RM_SLOW_READ:-2048 10}"

# RM-04 with a terminal that reads what tmux sends it slowly: the tmux client behind tests/lib/stream/tty_relay.py, which
# reads its output 2 KB at a time, 10 ms apart (200 KB/s: a terminal starved for CPU on a loaded machine). After every
# set-hook tmux redraws its clients, and while a client's redraw waits for the terminal to read what tmux already holds
# for it, tmux drops the pane's passthrough to that client (allow-passthrough on): pictures written then never arrive
# and nothing sends them again. The editor sets its hooks before it writes anything for the terminal and lets the first
# picture go once a fence it writes after them has come through (image.lua, "tmux's redraw after the editor sets a
# hook"): all four pictures reach the terminal at the open (rm_tmux_open waits for the four transmissions in the
# terminal's recording) and resolve. Before that the two larger pictures were lost at this link in every run. How long
# the editor waits for the fence is held at the run's machine factor (rm_init).
# (JNV_RM_SLOW_READ="BYTES MS" reads otherwise, for a probe)
RM_SLOW_LINK="$VKPY -I -B $ROOT/tests/lib/stream/tty_relay.py --read ${JNV_RM_SLOW_READ% *} --delay-ms ${JNV_RM_SLOW_READ#* } --"
case_7() {
  VK_RAN=$((VK_RAN + 1))
  RM_STEPS=()
  VK_CLIENT_LINK="$RM_SLOW_LINK"
  if rm_tmux_open slow; then
    echo "ok slow: all $RM_N pictures reached the terminal at the open ($(rm_py txids "$WORK/rec_slow" | tail -n 1))"
    if rm_resolves slow open "$SCREEN_WAIT"; then
      echo "ok slow: the placeholders resolve on the terminal at the open"
    else
      rm_why slow
      fail_later "matrix slow: the placeholders on the terminal do not resolve at the open"
    fi
    if rm_state slow_open; then
      # the first picture went once the fence was seen at the terminal, not at the fence's limit (held at the machine
      # factor, rm_init), and nothing was sent again for a fence seen late
      local limit
      limit="$(rm_get slow_open 'd.get("fence_ms")')"
      if [ "$(rm_get slow_open 'd["graphics"]')" = "True" ] \
          && [ "$(rm_get slow_open '(d.get("tmux_fence") or {}).get("late") is None and (d.get("tmux_fence") or {}).get("kind") in ("answered", "quiet")')" = "True" ] \
          && [ "$(rm_get slow_open 'd.get("tmux_fence_resent") is None')" = "True" ]; then
        echo "ok slow: the editor drew pixels (medium $(rm_get slow_open 'd["medium"]')) and let the first picture go once its fence came through (limit $limit ms$(jnv_mf_note)): $(rm_get slow_open 'd["tmux_fence"]')"
      else
        fail_later "matrix slow: the fence of the hooks' redraw was not seen before the first picture (limit $limit ms$(jnv_mf_note); graphics $(rm_get slow_open 'd["graphics"]'), fence $(rm_get slow_open 'd.get("tmux_fence")'), resent $(rm_get slow_open 'd.get("tmux_fence_resent")'), tmux $(rm_get slow_open 'd.get("tmux")'))"
      fi
    fi
    rm_keep slow
    rm_quit
  fi
  VK_CLIENT_LINK=""
}

# rm_case_numbers NAME...: the cases named on the command line, by number
rm_case_numbers() {
  local a
  RM_ARGS=()
  for a in "$@"; do
    case "$a" in
      local) a=1 ;; scroll_fold_split) a=2 ;; changed_block) a=3 ;; tmux) a=4 ;; rows) a=5 ;; tmux_lag) a=6 ;;
      tmux_slow) a=7 ;;
    esac
    RM_ARGS+=("$a")
  done
}

# (run_cases at the start of a line: tests/spec/suite/sections_spec.sh checks that every screen test split into blocks
# calls it there)
rm_case_numbers "$@"
run_cases ${RM_ARGS[@]+"${RM_ARGS[@]}"}
[ "$VK_RAN" -gt 0 ] || [ -n "${JNV_SHARD:-}" ] || fail_later "no case selected"
finish "remote matrix screen"
