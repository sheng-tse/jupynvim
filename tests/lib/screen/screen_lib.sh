# Shared by the tmux screen tests that edit a notebook with real keys and
# read back what :w wrote. Source it; it sets WORK, S, FAILS and the helpers.
#
# A case: start [variant]; keys with k / type_text; save; check "name" 'expr'.
# `expr` is Python over cells, which maps an id to (source, n_outputs),
# order, the ids in order, and base, the cells as make_nb wrote them.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
BIN="$ROOT/core/target/release/jupynvim-core"
[ -x "$BIN" ] || { echo "SKIP $(basename "$0"): build core first ($BIN)"; exit 0; }
source "$ROOT/tests/lib/screen/tmux.sh"
source "$ROOT/tests/lib/suite/proctree.sh"
# JNV_SHARD=S/K: block S of K of the cases (tests/lib/suite/sections.sh splits a
# long screen test over several runs this way)
source "$ROOT/tests/lib/suite/shard.sh"
# the machine factor of the timed checks (jnv_machine_factor, jnv_mf_scale): a time limit held at this machine's speed
source "$ROOT/tests/lib/suite/machine_factor.sh"

# Under the run's TMPDIR (macOS mktemp ignores TMPDIR for -t or no template)
WORK="$(mktemp -d "$TMPDIR/jupynvim_screen.XXXXXX")"
S="jupy_screen_$$"
# the server first, so no nvim is left to write into WORK as it goes. A run kept
# for a look (JNV_KEEP_RUN=1) keeps WORK with it: nvim's state and logs, the
# addresses and the two screens of a red run are in it.
cleanup() {
  jnv_tmux_stop
  if [ "${JNV_KEEP_RUN:-}" = 1 ]; then echo "work dir kept: $WORK" >&2; else rm -rf "$WORK"; fi
}
jnv_on_exit cleanup
FAILS=0
# fail_later MSG: a FAIL line on stderr, counted by finish through a file, so
# a check that runs inside $(...) or a pipeline (a subshell) still counts
fail_later() { echo "FAIL $1" >&2; printf '%s\n' "$1" >> "$WORK/fails"; }
# stop_session: jnv_stop_session for $S; a process that had to be stopped
# (a LEAK line) fails the test
stop_session() {
  jnv_stop_session "$S" || fail_later "session $S did not stop cleanly (LEAK above)"
}

cat > "$WORK/init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
-- where this nvim listens: screen_evidence reads nvim's own screen there. It
-- is written before the plugin is set up, so an init that stops there (a
-- plugin load that throws) still leaves it
do local f = io.open("$WORK/addr.tmp", "w"); f:write(vim.v.servername); f:close(); os.rename("$WORK/addr.tmp", "$WORK/addr") end
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false, image_scale = 1 })
-- tmux cannot send <C-CR>; <F5> reaches the notebook's own insert-mode map
vim.keymap.set("i", "<F5>", "<C-CR>", { remap = true })
-- LazyVim's line moves
vim.keymap.set("n", "<A-j>", "<cmd>execute 'move .+' . v:count1<cr>==")
vim.keymap.set("n", "<A-k>", "<cmd>execute 'move .-' . (v:count1 + 1)<cr>==")
function _G.__rec(s)
  local f = io.open("$WORK/rec", "a"); f:write(tostring(s) .. "\n"); f:close()
end
function _G.__sync(n) local f = io.open("$WORK/sync.tmp", "w"); f:write(tostring(n)); f:close(); os.rename("$WORK/sync.tmp", "$WORK/sync") end
-- A run sent before the kernel has started is dropped by the plugin ("kernel
-- is still starting"), however long the open took before the keys came. The
-- plugin sets kernel_started on the notebook once the backend has started the
-- kernel, whatever message that prints; this timer writes \$WORK/kernel then,
-- and the cases wait for that file (wait_kernel) before they run a cell. It
-- ticks only until then.
local kt = (vim.uv or vim.loop).new_timer()
local kdone = false
kt:start(100, 100, vim.schedule_wrap(function()
  if kdone then return end
  local ok, nb = pcall(function()
    return require("jupynvim.notebook").get(vim.api.nvim_get_current_buf())
  end)
  if ok and nb and nb.kernel_started then
    kdone = true
    kt:stop()
    kt:close()
    local f = io.open("$WORK/kernel", "w")
    if f then f:close() end
  end
end))
LUA

# What screen_evidence runs (nvim --clean -l grid.lua ADDRESS OUTFILE): reads
# nvim's own screen, the cells it last drew, over its server socket and writes
# one line per row, every cell, to OUTFILE. Exit 2, the reason on stderr, when
# it cannot. Before that it writes nvim's mode and whether nvim is blocked to
# OUTFILE.mode: nvim_get_mode answers at a prompt too, where the read waits for
# the prompt to end. It only reads: no key is sent and nothing in nvim changes.
cat > "$WORK/grid.lua" <<'LUA'
local addr, out = arg[1], arg[2]
local function die(why) io.stderr:write(why, "\n"); os.exit(2) end
if not addr or not out then die("usage: grid.lua ADDRESS OUTFILE") end
local ok, ch = pcall(vim.fn.sockconnect, "pipe", addr, { rpc = true })
if not ok or type(ch) ~= "number" or ch == 0 then
  die("cannot connect to " .. addr .. (ok and "" or (": " .. tostring(ch))))
end
local mok, mode = pcall(vim.rpcrequest, ch, "nvim_get_mode")
local mf = mok and type(mode) == "table" and io.open(out .. ".mode", "w")
if mf then
  mf:write(tostring(mode.mode), " ", tostring(mode.blocking), "\n")
  mf:close()
end
local got, res = pcall(vim.rpcrequest, ch, "nvim_exec_lua", [[
  local rows = {}
  for r = 1, vim.o.lines do
    local cells = {}
    for c = 1, vim.o.columns do cells[c] = vim.fn.screenstring(r, c) end
    rows[r] = table.concat(cells)
  end
  return table.concat(rows, "\n")
]], {})
if not got then die("nvim did not answer the read: " .. tostring(res)) end
local f = io.open(out, "w")
if not f then die("cannot write " .. out) end
f:write(res, "\n")
f:close()
os.exit(0)
LUA

# Five code cells: 1 has an output, 4 prints, 5 holds separator TEXT inside a
# line of code and of its output, which is not a boundary and must stay.
# Variants: plain has no cell 5, stream is plain with cell 4 printing for
# 4s, md is plain with cell 3 markdown, image has a markdown cell with a png.
make_nb() {
  python3 - "$WORK/nb.ipynb" "${1:-}" <<'PY'
import json, sys, base64, struct, zlib
mode = sys.argv[2]
def code(i, src, outputs=()):
    return {"cell_type": "code", "id": f"c{i}", "metadata": {}, "source": src,
            "execution_count": 1 if outputs else None, "outputs": list(outputs)}
def stream(t): return {"output_type": "stream", "name": "stdout", "text": t}
cells = [code(1, "a1 = 1\nb1 = 1", [stream("OUT1\n")]),
         code(2, "a2 = 2\nb2 = 2"),
         code(3, "a3 = 3\nb3 = 3"),
         code(4, "print('hi4')"),
         code(5, 'x = "# %%[jupynvim:cell-sep]"', [stream("# %%[jupynvim:out] printed\n")])]
if mode:
    cells = cells[:4]
if mode == "stream":
    cells[3] = code(4, "import time\nfor i in range(10):\n    print('tick', i, flush=True); time.sleep(0.4)")
if mode == "md":
    cells[2] = {"cell_type": "markdown", "id": "c3", "metadata": {}, "source": "a3 = 3\nb3 = 3"}
if mode == "image":
    def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 4, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(b"".join(b"\x00" + b"\xff\x00\x00" * 4 for _ in range(4))))
           + chunk(b"IEND", b""))
    uri = "data:image/png;base64," + base64.b64encode(png).decode()
    cells[2] = {"cell_type": "markdown", "id": "c3", "metadata": {},
                "source": "# pic\n![p](" + uri + ")\nend"}
json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "python3", "display_name": "P", "language": "python"}}},
          open(sys.argv[1], "w"))
PY
}

# nvim_in_pane INIT [FILE]: starts nvim on nb.ipynb (on FILE when one is given, on no
# file when FILE is empty) in the pane of session $S with the init file INIT, in
# $WORK. Every nvim a test that sources this file starts in a pane starts through this.
# The pane's shell writes how nvim ended to $WORK/tui.exit, right after it does:
# nvim's own status (the number :cq gives), 1 when it caught TERM or HUP, 137 for
# a KILL, and 128 plus the signal when it was stopped (the shell goes on at the
# stop, and the record stays after nvim is continued). The record of an earlier
# nvim is removed first, so an nvim that still runs has none; sync_evidence prints it.
nvim_in_pane() {
  rm -f "$WORK/tui.exit"
  tmux send-keys -t "$S" "cd $WORK && XDG_STATE_HOME=$WORK/state nvim -u $1 ${2-nb.ipynb}; echo \$? > $WORK/tui.exit" Enter
}
# nvim on nb.ipynb as it is on disk, with the undo history an earlier :w left
launch() {
  stop_session
  # after the old nvim is gone, so it cannot write the marker or its address again
  rm -f "$WORK/rec" "$WORK/kernel" "$WORK/addr"
  tmux new-session -d -s "$S" -x 200 -y 50
  tmux set-option -t "$S" status off
  nvim_in_pane "$WORK/init.lua"
  wait_screen "a1 = 1" "$SCREEN_WAIT" "nvim on nb.ipynb"
  sleep 0.5
}
# a fresh notebook with no undo history; the last case's nvim is gone
# before its state dir is removed
start() { stop_session; make_nb "${1:-}"; rm -rf "$WORK/state"; launch; }
# quit without saving and open it again, once that nvim has ended
reopen() {
  k Escape; k Escape; k ":qa!" Enter
  jnv_wait_nvim_exit 15 || { echo "FAIL nvim did not quit within 15s of :qa!"; FAILS=$((FAILS + 1)); }
  launch
}

k() { tmux send-keys -t "$S" "$@"; sleep 0.4; }
type_text() { tmux send-keys -t "$S" -l "$1"; sleep 0.4; }
save() { k Escape; k Escape; k ":w" Enter; nv_sync; }
screen() { tmux capture-pane -t "$S" -p; }

# What a test waits for, it waits for by its effect, never for a time. A fixed
# sleep or a poll with a calm-machine deadline passes on a quiet machine and
# fails on a busy one (two suites at once reach a load of 75), and a poll that
# falls through silently hides that it ran out. So a wait for kernel or
# backend work polls the screen (or the kernel marker file) for the effect,
# up to SCREEN_WAIT seconds, and fails out loud through fail_later when the
# effect never comes. A scenario's own sleep (the gap between two keys that
# is the point of a case) stays a sleep.
SCREEN_WAIT=90
#
# A wait that runs out says what it saw, so a red run explains itself. The
# screen a test reads is the terminal's copy of what nvim drew (tmux's). A
# frame that never reached that copy, or a row it kept after nvim cleared it,
# is a different failure from nvim never drawing the text. After its FAIL
# line, each of the four waits that poll the screen (wait_screen,
# wait_screen_gone, wait_ran and move_wait) prints screen_evidence: nvim's own
# screen, read over its server socket (the address init.lua writes to
# $WORK/addr, before the plugin is set up) by a separate headless nvim that is
# stopped after 10 s, against the terminal's copy. It prints a verdict line
# and up to 8 rows that differ, as printable ASCII cut to 160 characters. It
# sends no key and changes nothing in nvim or the terminal, and it runs only
# when a wait has failed.
#
# screen_evidence MODE PATTERN [FLAG]: MODE is shown (the wait was for PATTERN
# to appear), gone (to disappear) or above (see below). The pattern means what
# it means to the wait, a grep pattern matched on one row; FLAG is empty, -E or
# -F and goes to both of its greps (wait_ran passes -E, as it matches). Any
# other FLAG is named and nothing is read. Always returns 0. The verdict is one
# of
#   EVIDENCE nvim's own screen shows 'P' on row R, the terminal's copy does not: the terminal lost what nvim drew
#   EVIDENCE nvim's own screen does not show 'P' either
#   EVIDENCE nvim's own screen no longer shows 'P', the terminal's copy still does: the terminal kept what nvim cleared
#   EVIDENCE nvim's own screen still shows 'P' on row R
#   EVIDENCE nvim's own screen could not be read (WHY)
# or, when the screens changed after the wait ran out, a line that says which
# of them shows P now. Then come EVIDENCE row R nvim: TEXT and EVIDENCE row R
# term: TEXT for each row that differs.
#
# screen_evidence above TOP BELOW: the wait was for the screen to show TOP above
# BELOW (move_wait: the order a cell move makes). TOP is normally on screen
# before the move, so shown could not see a frame of it that the terminal lost;
# this judges the order itself, on nvim's own screen and on the terminal's copy,
# with the awk of shows_above (_above), so a wait and its evidence cannot
# disagree. The third argument is BELOW, there is no FLAG, both are fixed
# strings. With W for 'TOP' above 'BELOW', the verdict is one of
#   EVIDENCE nvim's own screen shows W, the terminal's copy does not: the terminal lost what nvim drew
#   EVIDENCE nvim's own screen does not show W either
#   EVIDENCE the terminal's copy shows W now, nvim's own screen does not
#   EVIDENCE nvim's own screen shows W and so does the terminal's copy now (it came after the wait ran out)
# (or the could-not-be-read line), then the differing rows as above. Any other
# mode is named and nothing is read.
#
# nv_sync, the barrier below, is a wait too, and what it waits for is not on the
# screen: when nvim does not take its command the question is whether nvim froze,
# stopped, went away, or runs and does not read the keys as a command. So its
# first timeout in a session (a new pane) prints sync_evidence after the FAIL line:
#   EVIDENCE the pane runs 'CMD' in the foreground        the shell: nvim stopped or ended
#   EVIDENCE process PID PARENT GROUP TERMGROUP STATE AGE CPU COMMAND
#                                                         each process of the pane (TERMGROUP: the
#                                                         terminal's foreground group)
#   EVIDENCE stack PID COMMAND: FRAMES                    where each nvim of the pane is (run_procs.py
#                                                         stack), and each process an nvim started that
#                                                         is not one (a command it waits for): in
#                                                         proc_wait with that command running, in its
#                                                         exit, or idle; at most 15 s, taken before
#                                                         nvim is asked anything
#   EVIDENCE the pane's shell saw nvim end with status N [(NAME)]
#                                                         how the pane's shell saw nvim end
#                                                         (nvim_in_pane's record, tui.exit): N above
#                                                         128 is a signal, NAME (kill -l) when it has
#                                                         one: 137 (KILL). TERM and HUP are caught and
#                                                         end with 1. `stop` for a stop signal, and
#                                                         `recorded no end of nvim` when nvim runs
#   EVIDENCE the pane's text says: ROW                    the rows of the pane's whole text (history
#                                                         too) that hold `Caught deadly signal`, the
#                                                         last 5: the only record of a caught TERM or
#                                                         HUP; or `shows no deadly signal`
#   EVIDENCE the pane's nvim is stopped (state T)         once for each nvim of the pane that is stopped
#   EVIDENCE nvim log: LINE                               the last 15 lines of nvim's log file, or
#                                                         `EVIDENCE nvim wrote no log`
#   screen_evidence for what nv_sync typed                frozen: no answer within 10 s
#   EVIDENCE nvim's mode is 'M', blocking B               a prompt answers this, frozen does not
#   EVIDENCE term: TEXT                                   the last rows of the terminal's copy:
#                                                         nvim's, or how the shell says it ended
# Later timeouts in that session print only their FAIL line: an nvim that does
# not answer fails every barrier of a case, and the reading can take 10 s each
# time (a failed wait's evidence stays within 12 s, once).
screen_evidence() {
  local mode="${1:-}" pat="${2:-}" below="" flag="" addr="" rc=0 why="" nrow="" tshows=0 nshows=0 w=""
  if [ "$mode" = above ]; then below="${3:-}"; else flag="${3:-}"; fi
  case "$flag" in
    ""|-E|-F) ;;
    *) echo "EVIDENCE screen_evidence: the flag is -E or -F, not '$flag'"; return 0 ;;
  esac
  case "$mode" in
    shown|gone|above) ;;
    *) echo "EVIDENCE screen_evidence: the mode is shown, gone or above, not '$mode'"; return 0 ;;
  esac
  rm -f "$WORK/grid" "$WORK/grid.err" "$WORK/grid.mode"
  screen > "$WORK/term"
  [ -s "$WORK/addr" ] && addr="$(cat "$WORK/addr")"
  if [ -z "$addr" ]; then
    echo "EVIDENCE nvim's own screen could not be read (no address: nvim did not start, or its init.lua does not write one)"
    return 0
  fi
  # (the group keeps bash's own "Alarm clock" notice for the 10 s stop off the log)
  { perl -e 'alarm 10; exec @ARGV' nvim --clean -l "$WORK/grid.lua" "$addr" "$WORK/grid" \
      </dev/null >/dev/null 2>"$WORK/grid.err" || rc=$?; } 2>/dev/null
  if [ "$rc" -ne 0 ] || [ ! -s "$WORK/grid" ]; then
    why="$(head -c 200 "$WORK/grid.err" 2>/dev/null | tr '\n' ' ')"
    [ "$rc" -eq 142 ] && why="no answer within 10 s"
    echo "EVIDENCE nvim's own screen could not be read (${why:-exit $rc})"
    return 0
  fi
  case "$mode" in
    shown|gone)
      nrow="$(grep -n ${flag:+"$flag"} -- "$pat" "$WORK/grid" | head -n 1 | cut -d: -f1)"
      grep -q ${flag:+"$flag"} -- "$pat" "$WORK/term" && tshows=1 ;;
  esac
  case "$mode" in
    shown)
      if [ -z "$nrow" ] && [ "$tshows" = 0 ]; then
        echo "EVIDENCE nvim's own screen does not show '$pat' either"
      elif [ -z "$nrow" ]; then
        echo "EVIDENCE the terminal's copy shows '$pat' now, nvim's own screen does not"
      elif [ "$tshows" = 0 ]; then
        echo "EVIDENCE nvim's own screen shows '$pat' on row $nrow, the terminal's copy does not: the terminal lost what nvim drew"
      else
        echo "EVIDENCE nvim's own screen shows '$pat' on row $nrow and so does the terminal's copy now (it came after the wait ran out)"
      fi ;;
    gone)
      if [ -n "$nrow" ]; then
        echo "EVIDENCE nvim's own screen still shows '$pat' on row $nrow"
      elif [ "$tshows" = 1 ]; then
        echo "EVIDENCE nvim's own screen no longer shows '$pat', the terminal's copy still does: the terminal kept what nvim cleared"
      else
        echo "EVIDENCE neither screen shows '$pat' now (it went after the wait ran out)"
      fi ;;
    above)
      w="'$pat' above '$below'"
      _above "$pat" "$below" "$WORK/grid" && nshows=1
      _above "$pat" "$below" "$WORK/term" && tshows=1
      if [ "$nshows" = 0 ] && [ "$tshows" = 0 ]; then
        echo "EVIDENCE nvim's own screen does not show $w either"
      elif [ "$nshows" = 0 ]; then
        echo "EVIDENCE the terminal's copy shows $w now, nvim's own screen does not"
      elif [ "$tshows" = 0 ]; then
        echo "EVIDENCE nvim's own screen shows $w, the terminal's copy does not: the terminal lost what nvim drew"
      else
        echo "EVIDENCE nvim's own screen shows $w and so does the terminal's copy now (it came after the wait ran out)"
      fi ;;
  esac
  _evidence_rows diff "$WORK/grid" "$WORK/term"
  return 0
}
# _evidence_rows diff GRID TERM: the rows of the two files that differ.
# _evidence_rows tail FILE N: the last ten of its first N rows that say anything
# (a row of only blanks or nvim's ~ does not).
# Either way a row prints as plain() makes it, one place per character, at most
# 160 of them.
_evidence_rows() {
  python3 -I - "$@" <<'PY'
import sys, unicodedata

def rows(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        r = f.read().split("\n")
    while r and r[-1] == "":
        r.pop()
    return r

def plain(text):
    # printable ASCII only: a mark that combines is dropped, any other
    # character becomes ?, and the blanks at the end go
    out = []
    for ch in text:
        if " " <= ch <= "~":
            out.append(ch)
        elif unicodedata.combining(ch) or unicodedata.category(ch) in ("Mn", "Me"):
            continue
        else:
            out.append("?")
    return "".join(out).rstrip()

if sys.argv[1] == "tail":
    said = [plain(r) for r in rows(sys.argv[2])[:int(sys.argv[3])]]
    for r in [r for r in said if r.strip(" ~")][-10:]:
        print("EVIDENCE term: %s" % r[:160])
    sys.exit(0)

nvim, term = rows(sys.argv[2]), rows(sys.argv[3])
diff = []
for i in range(max(len(nvim), len(term))):
    a = plain(nvim[i]) if i < len(nvim) else ""
    b = plain(term[i]) if i < len(term) else ""
    if a != b:
        diff.append((i + 1, a, b))
for n, a, b in diff[:8]:
    print("EVIDENCE row %d nvim: %s" % (n, a[:160]))
    print("EVIDENCE row %d term: %s" % (n, b[:160]))
if len(diff) > 8:
    print("EVIDENCE %d more rows differ" % (len(diff) - 8))
if not diff:
    print("EVIDENCE every row of the two screens is the same")
PY
}
# wait_screen PATTERN [SECS] [WHAT]: until the screen shows PATTERN
wait_screen() {
  local pat="$1" secs="${2:-$SCREEN_WAIT}" what="${3:-the screen}" end
  end=$((SECONDS + secs + 1))
  until screen | grep -q -- "$pat"; do
    if [ "$SECONDS" -ge "$end" ]; then
      fail_later "$what never showed '$pat' within ${secs}s"
      screen_evidence shown "$pat" >&2
      return 1
    fi
    sleep 0.3
  done
}
# wait_screen_gone PATTERN [SECS] [WHAT]: until the screen no longer shows it
wait_screen_gone() {
  local pat="$1" secs="${2:-$SCREEN_WAIT}" what="${3:-the screen}" end
  end=$((SECONDS + secs + 1))
  while screen | grep -q -- "$pat"; do
    if [ "$SECONDS" -ge "$end" ]; then
      fail_later "$what still showed '$pat' after ${secs}s"
      screen_evidence gone "$pat" >&2
      return 1
    fi
    sleep 0.3
  done
}
# wait_kernel [SECS]: until the kernel has started (init.lua wrote the marker).
# A run sent before that is dropped by the plugin. _jnv_poll counts whole
# seconds of the clock, so one more makes the wait at least SECS.
wait_kernel() {
  local secs="${1:-$SCREEN_WAIT}"
  _jnv_poll "$((secs + 1))" test -e "$WORK/kernel" || {
    fail_later "the kernel did not start within ${secs}s"
    return 1
  }
}

# nv_sync: a barrier. It types :lua __sync(N) and waits until nvim wrote N
# to $WORK/sync, so every key sent before it has been taken, and a command
# that finishes its work inside itself (:w, __rec) has finished it. Normal
# mode only. It proves earlier input ran, not that work nvim deferred with
# vim.schedule finished. N is new on every call, from a subshell such as
# $(rec ...) too: the last N is kept in $WORK/sync_n. A timeout goes through
# fail_later, so it counts from a subshell too, and the first one in a session
# prints sync_evidence.
_JNV_SYNC=0
# _exit_evidence: how the pane's shell saw nvim end or stop, from nvim_in_pane's
# record. A status above 128 is a signal: it gets the name kill -l gives it
# (137 is KILL), unless that names none, and a stop signal (STOP, TSTP, TTIN, TTOU)
# is worded as a stop, not an end. No file, or one that holds no status: nvim
# still runs, or the pane's shell is gone.
_exit_evidence() {
  local st="" name="" word=end
  [ -f "$WORK/tui.exit" ] && read -r st < "$WORK/tui.exit"
  case "$st" in
    ''|*[!0-9]*|????*) echo "EVIDENCE the pane's shell recorded no end of nvim"; return 0 ;;
  esac
  [ "$st" -le 128 ] || name="$(kill -l $((st - 128)) 2>/dev/null)"
  case "$name" in
    STOP|TSTP|TTIN|TTOU) word=stop ;;
  esac
  echo "EVIDENCE the pane's shell saw nvim $word with status $st${name:+ ($name)}"
}
# _text_evidence: the rows of the pane's whole text (history too) that hold
# `Caught deadly signal`, the last 5, trailing blanks dropped, each cut to 200: a
# caught TERM or HUP leaves only this row (nvim's TUI writes it to the terminal),
# which typed lines push out of the rows of the term lines
_text_evidence() {
  local rows
  rows="$(tmux capture-pane -p -J -S - -E - -t "=$S:" 2>/dev/null | grep -F 'Caught deadly signal' \
    | sed 's/[[:space:]]*$//' | tail -n 5 | cut -c1-200)"
  if [ -n "$rows" ]; then
    printf '%s\n' "$rows" | sed "s/^/EVIDENCE the pane's text says: /"
  else
    echo "EVIDENCE the pane's text shows no deadly signal"
  fi
}
# _log_evidence: the last 15 lines of the first non-empty log file nvim has (0.12
# creates nvim.log empty; older ones write log), each cut to 300
_log_evidence() {
  local f
  for f in "$WORK/state/nvim/nvim.log" "$WORK/state/nvim/log"; do
    if [ -s "$f" ]; then
      tail -n 15 "$f" | cut -c1-300 | sed 's/^/EVIDENCE nvim log: /'
      return 0
    fi
  done
  echo "EVIDENCE nvim wrote no log"
}
# sync_evidence N: what the first timeout in a session prints (see the header
# of screen_evidence), N being the number nv_sync typed. The pane's pid names
# the session, and it is kept in a file because nv_sync runs in a subshell too.
sync_evidence() {
  local pane told="" cmd pids plist spids mode="" blocked="" last=""
  pane="$(tmux display-message -p -t "=$S:" '#{pane_pid}' 2>/dev/null)"
  [ -f "$WORK/sync_told" ] && read -r told < "$WORK/sync_told"
  [ "${pane:-none}" != "$told" ] || return 0
  printf '%s\n' "${pane:-none}" > "$WORK/sync_told"
  if [ -z "$pane" ]; then
    echo "EVIDENCE the session has no pane: its shell ended too"
    return 0
  fi
  cmd="$(_jnv_pane_cmd)"
  echo "EVIDENCE the pane runs '$cmd' in the foreground"
  pids="$(jnv_proc_tree "$pane" | tr '\n' ',')"
  echo "EVIDENCE the pane's processes (pid, parent, group, terminal group, state, running for, cpu, command):"
  # in the C locale: elsewhere the cpu column can have a decimal comma
  plist="$(LC_ALL=C ps -o pid=,ppid=,pgid=,tpgid=,stat=,etime=,pcpu=,command= -p "${pids%,}" 2>/dev/null \
    | awk '{ $1 = $1; print }')"
  [ -z "$plist" ] || printf '%s\n' "$plist" | sed 's/^/EVIDENCE process /' | cut -c1-200
  # where each nvim of the pane is, and each process an nvim started that is
  # not one: a command it may be waiting for. Before nvim is asked anything, so
  # the stacks are those of the stuck state. The pane's tree comes from the
  # listing above, the stacks from the checker (it samples only the run's).
  spids="$(LC_ALL=C ps -o pid=,ppid=,command= -p "${pids%,}" 2>/dev/null | awk '
    { c = $3; sub(/.*\//, "", c); isn[$1] = (c == "nvim"); par[$1] = $2; order[++n] = $1 }
    END { for (i = 1; i <= n; i++) { p = order[i]; if (isn[p] || ((par[p] in isn) && isn[par[p]])) printf "%s ", p } }')"
  if [ -n "$spids" ]; then
    # (the group keeps bash's own "Alarm clock" notice for the stop off the log)
    { perl -e 'alarm 20; exec @ARGV' python3 -I "$ROOT/tests/lib/suite/run_procs.py" stack $spids \
        </dev/null 2>&1 || true; } 2>/dev/null | sed 's/^/EVIDENCE /' | cut -c1-300
  fi
  _exit_evidence
  _text_evidence
  printf '%s\n' "$plist" | awk -v m="EVIDENCE the pane's nvim is stopped (state T)" \
    '{ c = $8; sub(/.*\//, "", c); if (c == "nvim" && $5 ~ /^T/) print m }'
  _log_evidence
  screen_evidence shown ":lua __sync($1)" -F
  if [ -s "$WORK/grid.mode" ]; then
    read -r mode blocked < "$WORK/grid.mode"
    echo "EVIDENCE nvim's mode is '$mode', blocking $blocked"
  else
    echo "EVIDENCE nvim's mode could not be read"
  fi
  # nvim's last rows are its status and message lines; a shell that took over
  # wrote from where nvim's cursor was, over nvim's last screen, down to the
  # pane's cursor.
  [ "$cmd" = nvim ] || last="$(tmux display-message -p -t "=$S:" '#{cursor_y}' 2>/dev/null)"
  _evidence_rows tail "$WORK/term" "$((${last:-9999} + 1))"
}
nv_sync() {
  [ -f "$WORK/sync_n" ] && read -r _JNV_SYNC < "$WORK/sync_n"
  _JNV_SYNC=$((_JNV_SYNC + 1))
  printf '%s\n' "$_JNV_SYNC" > "$WORK/sync_n"
  tmux send-keys -t "$S" ":lua __sync($_JNV_SYNC)" Enter
  jnv_wait_file_eq "$WORK/sync" "$_JNV_SYNC" 20 || {
    fail_later "nvim did not take a command within 20s"
    sync_evidence "$_JNV_SYNC" >&2
    return 1
  }
}

# lines of output a run of cell 4 printed, hi4 outside quotes or a tick
RAN_RE="(^|[^'])hi4([^']|$)|tick [0-9]"
ran() { screen | grep -cE "$RAN_RE"; }
# wait_ran N [SECS]: until the screen shows N lines of the output ran counts
wait_ran() {
  local n="$1" secs="${2:-$SCREEN_WAIT}" end
  end=$((SECONDS + secs + 1))
  until [ "$(ran)" -ge "$n" ]; do
    if [ "$SECONDS" -ge "$end" ]; then
      fail_later "the kernel never ran the cell (no output within ${secs}s)"
      screen_evidence shown "$RAN_RE" -E >&2
      return 1
    fi
    sleep 0.3
  done
}
# run_wait [KEYS...]: run the cell under the cursor (by KEYS, by default the
# command), once the kernel has started, and wait for its first output. With
# no kernel the run would only be dropped, so it is not sent or waited for.
run_wait() {
  wait_kernel || return 1
  [ $# -gt 0 ] || set -- ":JupynvimRunCell" Enter
  k "$@"
  wait_ran 1 "$SCREEN_WAIT"
  sleep 0.6
}
# _above TOP BELOW [FILE]: the rows on stdin (or in FILE) have a line with TOP
# above one with BELOW: the first line that has TOP comes before the first that
# has BELOW. Both are fixed strings, which is why they come through the
# environment: awk -v reads a backslash as an escape. shows_above reads the
# screen with it and screen_evidence above reads nvim's grid and the terminal's
# copy, so the wait and its evidence cannot disagree.
_above() {
  _JNV_TOP="$1" _JNV_BELOW="$2" awk '
    BEGIN { top = ENVIRON["_JNV_TOP"]; below = ENVIRON["_JNV_BELOW"] }
    !t && index($0, top) { t = NR }
    !b && index($0, below) { b = NR }
    END { exit !(t && b && t < b) }' ${3:+"$3"}
}
# shows_above TOP BELOW: the screen has a line with TOP above one with BELOW
shows_above() { screen | _above "$1" "$2"; }
# move_wait DELTA TOP BELOW: move the selected cell by DELTA and wait until the
# screen shows TOP above BELOW, the order that move makes. A move lands when
# the backend answers, the layout and the cursor in one callback, and the keys
# after it do not wait: cell mode's <CR> takes no notice of an op in flight and
# its j moves first. Sent through :lua, as here, no keymap settles it either.
move_wait() {
  local top="$2" below="$3" end
  k ":lua require('jupynvim').move_cell(0, $1)" Enter
  end=$((SECONDS + SCREEN_WAIT + 1))
  until shows_above "$top" "$below"; do
    if [ "$SECONDS" -ge "$end" ]; then
      fail_later "the move never showed '$top' above '$below' within ${SCREEN_WAIT}s"
      screen_evidence above "$top" "$below" >&2
      return 1
    fi
    sleep 0.3
  done
}
# the undo warning, or the text given, is in :messages
warned() { warned_about "stops at the last cell change"; }
warned_about() {
  k ":lua __rec(vim.fn.execute('messages'))" Enter
  nv_sync
  grep -q "$1" "$WORK/rec" 2>/dev/null
}

# check NAME EXPR, over what :w wrote
check() {
  local name="$1" expect="$2"
  python3 - "$WORK/nb.ipynb" "$name" "$expect" <<'PY'
import json, sys
nb = json.load(open(sys.argv[1]))
cells = {c["id"]: ("".join(c["source"]), len(c.get("outputs", []))) for c in nb["cells"]}
order = [c["id"] for c in nb["cells"]]
base = {"c1": ("a1 = 1\nb1 = 1", 1), "c2": ("a2 = 2\nb2 = 2", 0), "c3": ("a3 = 3\nb3 = 3", 0),
        "c4": ("print('hi4')", 0), "c5": ('x = "# %%[jupynvim:cell-sep]"', 1)}
ok = eval(sys.argv[3], {"cells": cells, "order": order, "base": base})
print(f"{'ok' if ok else 'FAIL'} {sys.argv[2]}" + ("" if ok else f"\n     saved: {cells} order {order}"))
sys.exit(0 if ok else 1)
PY
  [ $? -eq 0 ] || FAILS=$((FAILS + 1))
}
# holds NAME COND: a shell condition that must hold
holds() {
  if eval "$2"; then echo "ok $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi
}

INTACT='order == ["c1","c2","c3","c4","c5"] and all(cells[i] == base[i] for i in ["c2","c5"])'
PLAIN="order == ['c1','c2','c3','c4'] and all(cells[i] == base[i] for i in ['c1','c2','c3','c4'])"

# run the cases named on the command line, or all of them; with JNV_SHARD
# set, only its block of those, in order
run_cases() {
  local want=("$@") c todo=() i
  for c in $(declare -F | awk '{print $3}' | grep '^case_' | sort -t_ -k2 -n); do
    if [ ${#want[@]} -eq 0 ] || [[ " ${want[*]+"${want[*]}"} " == *" ${c#case_} "* ]]; then todo+=("$c"); fi
  done
  if ! jnv_shard_range "${#todo[@]}"; then
    echo "FAIL $(basename "$0"): JNV_SHARD=${JNV_SHARD:-} is not S/K"
    FAILS=$((FAILS + 1))
    return 0
  fi
  i="$JNV_SHARD_LO"
  while [ "$i" -le "$JNV_SHARD_HI" ]; do
    "${todo[$((i - 1))]}"
    i=$((i + 1))
  done
}
# finish TITLE: the verdict. The server is stopped first, so a process that
# outlives it (a LEAK line) fails the test too; the exit hook's stop then
# finds nothing left. The failures fail_later recorded are added.
finish() {
  local late=0
  jnv_tmux_stop || fail_later "the tmux server did not stop cleanly (see above)"
  [ -s "$WORK/fails" ] && late="$(grep -c '' "$WORK/fails")"
  FAILS=$((FAILS + late))
  echo
  local title="$1"
  [ -z "${JNV_SHARD_DESC:-}" ] || title="$1 ($JNV_SHARD_DESC)"
  if [ "$FAILS" -eq 0 ]; then echo "$title: ALL OK"; else echo "$title: $FAILS FAILED"; fi
  exit $((FAILS > 0))
}
