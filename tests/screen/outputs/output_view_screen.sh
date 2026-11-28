#!/usr/bin/env bash
# <leader>no, <leader>nO and <leader>nl with real keys in a real nvim under
# tmux, #37.
# What each says where it has nothing to do, the line a hidden output leaves,
# :q after either, and u after a restart when the save had an output
# expanded or hidden.
#
# Two of these need the real main loop. TextChanged compares the buffer with
# the file, and used to mark a notebook modified when only its view changed.
# After a restart, vim reads the undo file back only onto the text it was
# written from.
#
# And a wait that runs out says whether the terminal lost what nvim drew
# (screen_evidence in screen_lib.sh): case 5 changes the terminal's copy of the
# screen behind nvim's back and reads the verdicts, the order verdicts of a
# cell move too (a frame of the move that the terminal lost), and the evidence
# each of the four waits prints, and what a timeout of nv_sync prints. Case 6
# stops an init file before the plugin is set up and reads the screen of that
# nvim all the same, and what a timeout prints once that nvim has gone. It also
# ends and stops the nvim of a pane (one on a light init, no plugin) in the ways
# that matter (KILL, TERM, :cq, STOP) and reads what a timeout then says about
# it: how the pane's shell saw nvim end or stop, the deadly-signal row of the
# pane's text, the stopped state with each process's group, and nvim's log.
# Every nvim a pane runs starts through nvim_in_pane (screen_lib.sh), which is
# where that record is written.
#
#   bash tests/screen/outputs/output_view_screen.sh [case numbers...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"

# screen_lib.sh's init.lua, kept for case 6 (this file writes its own below)
cp "$WORK/init.lua" "$WORK/init_lib.lua"
cat > "$WORK/init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
-- where this nvim listens: screen_evidence reads nvim's own screen there. It
-- is written before the plugin is set up, so an init that stops there still
-- leaves it (case 6)
do local f = io.open("$WORK/addr.tmp", "w"); f:write(vim.v.servername); f:close(); os.rename("$WORK/addr.tmp", "$WORK/addr") end
vim.g.mapleader = " "
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false, image_scale = 1 })
function _G.__rec(s)
  local f = io.open("$WORK/rec", "a"); f:write(tostring(s) .. "\n"); f:close()
end
function _G.__sync(n) local f = io.open("$WORK/sync.tmp", "w"); f:write(tostring(n)); f:close(); os.rename("$WORK/sync.tmp", "$WORK/sync") end
LUA

# The report's plot, a 1000-line print, and a cell to edit.
make_views() {
  python3 - "$WORK/nb.ipynb" <<'PY'
import json, sys, base64, struct, zlib
def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 4, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(b"".join(b"\x00" + b"\xff\x00\x00" * 4 for _ in range(4))))
       + chunk(b"IEND", b""))
def code(i, src, outputs=()):
    return {"cell_type": "code", "id": i, "metadata": {}, "source": src,
            "execution_count": 1 if outputs else None, "outputs": list(outputs)}
cells = [code("plot", "plot_it()", [{"output_type": "display_data", "metadata": {},
             "data": {"image/png": base64.b64encode(png).decode(),
                      "text/plain": "<Figure size 640x480 with 1 Axes>"}}]),
         code("long", "print_long()", [{"output_type": "stream", "name": "stdout",
             "text": "".join(f"long line {i}\n" for i in range(1, 1001))}]),
         code("edit", "a3 = 3")]
json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "python3", "display_name": "P", "language": "python"}}},
          open(sys.argv[1], "w"))
PY
}

launch_views() {
  rm -f "$WORK/rec"
  stop_session
  # after the old nvim is gone, so it cannot write its address again
  rm -f "$WORK/addr"
  tmux new-session -d -s "$S" -x 200 -y 50
  tmux set-option -t "$S" status off
  nvim_in_pane "$WORK/init.lua"
  wait_screen "plot_it()" "$SCREEN_WAIT" "nvim on the views notebook"
  sleep 0.5
}
start_views() { stop_session; make_views; rm -rf "$WORK/state"; launch_views; }

rec() { rm -f "$WORK/rec"; k ":lua __rec($1)" Enter; nv_sync; cat "$WORK/rec" 2>/dev/null; }
modified() { rec "vim.bo.modified"; }
# Press keys with the message history cleared first, then ask whether they
# said a line. The kernel starts on open and its message can come after.
press() { k ":messages clear" Enter; k "$@"; }
said() { rec "vim.fn.execute('messages')" | grep -qxF "$1"; }
# the source of a cell as :w wrote it
saved_src() {
  python3 - "$WORK/nb.ipynb" "$1" <<'PY'
import json, sys
nb = json.load(open(sys.argv[1]))
print("".join(next(c["source"] for c in nb["cells"] if c["id"] == sys.argv[2])))
PY
}

# sync_times_out [SECS]: all that a timeout of nv_sync prints, read the way a run
# reads it: nv_sync runs inside rec, whose stdout is the answer and goes nowhere
# here, so only what reaches stderr is in this output. The wait is replaced, so
# it runs out at once, or, given SECS, as soon as nvim took the command (at most
# SECS), so nvim is idle when the evidence reads it. fail_later is replaced too,
# so the probe stays out of the count of the case, and so is k, for its pause.
# The keys still go to the pane.
sync_times_out() {
  local settle="${1:-0}"
  ( fail_later() { echo "FAIL $1" >&2; }
    jnv_wait_file_eq() { [ "$settle" = 0 ] || _jnv_poll "$settle" _jnv_file_is "$1" "$2"; return 1; }
    k() { tmux send-keys -t "$S" "$@"; }
    rec 1 > /dev/null ) 2>&1
}
# comma_locale: a locale in which this machine's ps prints a decimal comma, or
# nothing where it has none (procps prints a point in every locale)
comma_locale() {
  local l
  for l in $(locale -a 2>/dev/null | grep -E '^(de_DE|fr_FR)\.(UTF-8|utf8)$'); do
    case "$(LC_ALL="$l" ps -o pcpu= -p "$$")" in
      *,*) echo "$l"; return 0 ;;
    esac
  done
  return 0
}

# Where nothing is cut or there is no output, each key says so and leaves
# the notebook as it was. Hiding leaves one line with the key to show it.
case_1() {
  local up=no
  start_views
  press Space n o
  holds "<leader>no on a plot says there is nothing to expand" 'said "jupynvim: nothing to expand"'
  press Space n O
  holds "<leader>nO hides the plot" 'said "jupynvim: output hidden"'
  holds "one line says what is hidden, with the key to show it" \
    'screen | grep -q "⋯ output hidden (1 image)  <leader>nO to show"'
  holds "hiding leaves the notebook unmodified" '[ "$(modified)" = "false" ]'
  press Space n o
  holds "<leader>no on a hidden output points at <leader>nO" \
    'said "jupynvim: output is hidden, <leader>nO shows it"'
  press Space n O
  holds "<leader>nO shows it again" 'said "jupynvim: output shown" && ! screen | grep -q "output hidden"'
  k j
  press Space n o
  holds "<leader>no expands the long print" 'said "jupynvim: output expanded"'
  holds "all of it is in the buffer" '[ "$(rec "vim.api.nvim_buf_line_count(0)")" -ge 1000 ]'
  holds "expanding leaves the notebook unmodified" '[ "$(modified)" = "false" ]'
  press Space n o
  holds "<leader>no cuts it again" 'said "jupynvim: output collapsed"'
  k j
  press Space n O
  holds "<leader>nO with no output says there is nothing to hide" 'said "jupynvim: nothing to hide"'
  # the :q has to reach a running nvim: with nvim gone the pane's shell takes the
  # keys and the pane no longer runs nvim, so all that follows would pass
  _jnv_nvim_runs && nv_sync && up=yes
  k ":q" Enter
  jnv_wait_nvim_exit 15 || { echo "FAIL nvim did not quit within 15s of :q"; FAILS=$((FAILS + 1)); }
  holds ":q after all of it quits, with nothing to save" '[ "$up" = yes ] && ! screen | grep -q "E37" && ! tmux capture-pane -t "$S" -p | grep -q "plot_it()"'
}

# Saved with the long print expanded, a restart and u still take back the
# edit made before the save. Opened cut, the buffer no longer matched the
# undo file and vim dropped the history.
case_2() {
  start_views
  k G; k Enter; k A; type_text "  # edited"; k Escape; k Escape
  k k
  press Space n o
  save
  k ":qa!" Enter
  jnv_wait_nvim_exit 15 || { echo "FAIL nvim did not quit within 15s of :qa!"; FAILS=$((FAILS + 1)); }
  launch_views
  holds "reopened, the long print is still expanded" '[ "$(rec "vim.api.nvim_buf_line_count(0)")" -ge 1000 ]'
  k G; k Enter; k u; k Escape; k Escape
  save
  holds "u after a restart takes back the edit saved with an output expanded" '[ "$(saved_src edit)" = "a3 = 3" ]'
}

# The same with the plot hidden, which also comes back hidden.
case_3() {
  start_views
  k G; k Enter; k A; type_text "  # edited"; k Escape; k Escape
  k g g
  press Space n O
  save
  k ":qa!" Enter
  jnv_wait_nvim_exit 15 || { echo "FAIL nvim did not quit within 15s of :qa!"; FAILS=$((FAILS + 1)); }
  launch_views
  holds "reopened, the plot is still hidden" 'screen | grep -q "⋯ output hidden (1 image)"'
  k G; k Enter; k u; k Escape; k Escape
  save
  holds "u after a restart takes back the edit saved with an output hidden" '[ "$(saved_src edit)" = "a3 = 3" ]'
}

# <leader>nl asks how many lines, and the answer typed at the prompt cuts the
# output to its first lines and its last 5.
case_4() {
  start_views
  k j
  press Space n l
  holds "<leader>nl asks how many lines" 'screen | grep -q "Show how many lines (now 500)?"'
  type_text "100"; k Enter
  holds "the answer cuts the output to its first 100 lines" 'said "jupynvim: output cut to its first 100 lines"'
  holds "the notebook stays unmodified" '[ "$(modified)" = "false" ]'
  k "/895 lines hidden" Enter
  holds "line 100, then the marker with its key" \
    'screen | grep -A1 "long line 100$" | grep -q "⋯ 895 lines hidden (1000 total)  <leader>no to expand"'
  holds "then the last 5 lines" 'screen | grep -A1 "895 lines hidden" | grep -q "long line 996$"'
  press Space n o
  holds "<leader>no then shows every line" \
    'said "jupynvim: output expanded" && [ "$(rec "vim.api.nvim_buf_line_count(0)")" -ge 1000 ]'
  press Space n o
  holds "and cuts back to 100" \
    'said "jupynvim: output collapsed" && [ "$(rec "vim.api.nvim_buf_line_count(0)")" -lt 200 ]'
}

# A wait that runs out says whether the terminal lost what nvim drew. Here the
# terminal's copy is changed behind nvim's back: bytes that nvim did not write
# reach the pane, which clears the row of plot_it() (row 1 in a notebook with
# no cell box above its first cell, row 2 with one: the row is read from the
# screen) and puts a text nvim never drew two rows below it. nvim's own screen
# is still right, and screen_evidence has to
# say so, tell that apart from a text that is on neither screen, and name a
# text the terminal kept after nvim cleared it. The same for an order: a move
# whose frame the terminal lost leaves it with the cells in the old order while
# nvim's own screen has the new one, and that is named too.
case_5() {
  start_views
  local tty ev row miss
  # ev_has TEXT: the evidence in $ev holds a line with TEXT
  ev_has() { printf '%s\n' "$ev" | grep -qF -- "$1"; }
  # a process line of an nvim: pid, parent, group, terminal group (-1 with none), state, age, cpu
  local proc_re='^EVIDENCE process [0-9]+ [0-9]+ [0-9]+ -?[0-9]+ [A-Za-z]+[^ ]* [0-9:.-]+ [0-9.]+ (.*/)?nvim '
  # kernel_up: the plugin has started the kernel of this notebook
  kernel_up() { [ "$(rec "tostring((require('jupynvim.notebook').get(0) or {}).kernel_started)")" = true ]; }
  # ev_row_ok WHO RE: the evidence has the line "EVIDENCE row <row> WHO: " and RE
  ev_row_ok() { [ -n "$row" ] && printf '%s\n' "$ev" | grep -q "^EVIDENCE row $row $1: $2"; }
  tty="$(tmux display-message -p -t "=$S:" '#{pane_tty}')"
  # r_plot: the row of plot_it() on the screen (the terminal's copy is right here)
  local r_plot r_ghost
  r_plot="$(screen | grep -n 'plot_it()' | head -n 1 | cut -d: -f1)"
  [ -n "$r_plot" ] || fail_later "plot_it() is not on the screen the case starts from"
  : "${r_plot:=1}"
  r_ghost=$((r_plot + 2))
  printf '\033[%d;1H\033[2K\033[%d;1Hzz_ghost_zz' "$r_plot" "$r_ghost" > "$tty"
  wait_screen "zz_ghost_zz" 20 "the terminal's copy to take the change"
  holds "the terminal's copy no longer shows plot_it() and shows zz_ghost_zz" \
    '! screen | grep -q "plot_it()" && screen | grep -q "zz_ghost_zz"'

  ev="$(screen_evidence shown "plot_it()")"
  holds "a text nvim drew and the terminal lost: the terminal lost what nvim drew" \
    'ev_has "the terminal lost what nvim drew"'
  row="$(printf '%s\n' "$ev" | sed -n "s/^EVIDENCE nvim's own screen shows 'plot_it()' on row \([0-9][0-9]*\),.*/\1/p")"
  holds "the verdict names the row, and that row of nvim's screen holds plot_it()" \
    'ev_row_ok nvim ".*plot_it()"'
  holds "the same row of the terminal's copy is blank" 'ev_row_ok term " *$"'
  holds "the row with zz_ghost_zz is listed from the terminal's copy" \
    'printf "%s\n" "$ev" | grep -q "^EVIDENCE row $r_ghost term: zz_ghost_zz"'

  ev="$(screen_evidence shown "no such text 7f3a")"
  miss="does not show 'no such text 7f3a' either"
  holds "a text on neither screen: nvim does not show it either" 'ev_has "$miss"'

  ev="$(screen_evidence gone "zz_ghost_zz")"
  holds "a text only the terminal still shows: the terminal kept what nvim cleared" \
    'ev_has "the terminal kept what nvim cleared"'

  # a failed wait prints it after its FAIL line; fail_later is replaced here so
  # this probe stays out of the count of the case. A wait of 0 s still polls for
  # a second, and it is the running out that is under test here.
  ev="$( ( fail_later() { echo "FAIL $1" >&2; }; wait_screen "no such text 7f3a" 0 "the probe" ) 2>&1 )"
  holds "wait_screen prints the evidence after its FAIL line" \
    'printf "%s\n" "$ev" | awk "/^FAIL the probe never showed/ { f = 1; next }
       f && /^EVIDENCE nvim.s own screen does not show/ { ok = 1 } END { exit !ok }"'

  k C-l
  holds "after C-l the screen is repainted from nvim's own, right one" \
    'wait_screen "plot_it()" 20 "the repaint"'

  # The other waits print their evidence the same way. Each probe runs in a
  # subshell with fail_later replaced, so it stays out of the count of the
  # case; the screen is right again here, so plot_it() is shown on both.
  # ev_after FAIL EVIDENCE: a line that starts with EVIDENCE comes after a
  # line that starts with FAIL
  ev_after() {
    printf '%s\n' "$ev" | awk -v fail="$1" -v want="$2" \
      'index($0, fail) == 1 { f = 1; next } f && index($0, want) == 1 { ok = 1 } END { exit !ok }'
  }
  ev="$( ( fail_later() { echo "FAIL $1" >&2; }; wait_screen_gone "plot_it()" 0 "the probe" ) 2>&1 )"
  holds "wait_screen_gone prints the evidence after its FAIL line" \
    'ev_after "FAIL the probe still showed" "EVIDENCE nvim'"'"'s own screen still shows '"'"'plot_it()'"'"' on row"'
  ev="$( ( fail_later() { echo "FAIL $1" >&2; }; wait_ran 99 0 ) 2>&1 )"
  holds "wait_ran prints the evidence after its FAIL line" \
    'ev_after "FAIL the kernel never ran the cell" "EVIDENCE nvim'"'"'s own screen does not show '"'"'"'
  # no key is sent: k is replaced too
  ev="$( ( fail_later() { echo "FAIL $1" >&2; }; k() { :; }; SCREEN_WAIT=0
           move_wait 1 "zz_absent_top_7f3a" "plot_it()" ) 2>&1 )"
  holds "move_wait prints the evidence after its FAIL line" \
    'ev_after "FAIL the move never showed" "EVIDENCE nvim'"'"'s own screen does not show '"'"'zz_absent_top_7f3a'"'"' above '"'"'plot_it()'"'"' either"'
  # the third argument reaches grep: plot.it() as a pattern matches plot_it(),
  # as a fixed string it does not
  ev="$(screen_evidence shown "plot.it()" -F)"
  holds "screen_evidence with -F reads the pattern as a fixed string" \
    'ev_has "does not show '"'"'plot.it()'"'"' either"'
  ev="$(screen_evidence shown "plot.it()")"
  holds "screen_evidence without a flag reads it as a pattern" \
    'ev_has "and so does the terminal'"'"'s copy"'
  # -E reaches grep too: plot_i(t|x) matches plot_it() only as an extended
  # pattern
  ev="$(screen_evidence shown "plot_i(t|x)" -E)"
  holds "screen_evidence with -E reads the pattern as an extended one" \
    'ev_has "and so does the terminal'"'"'s copy"'
  ev="$(screen_evidence shown "plot_i(t|x)")"
  holds "screen_evidence without -E reads the same text as a basic pattern" \
    'ev_has "does not show '"'"'plot_i(t|x)'"'"' either"'
  # any other flag is named and nothing is read
  ev="$(screen_evidence shown "plot_it()" -x)"
  holds "screen_evidence names a flag that is not -E or -F" \
    'ev_has "EVIDENCE screen_evidence: the flag is -E or -F, not '"'"'-x'"'"'"'
  # so is any other mode
  ev="$(screen_evidence nosuch "plot_it()")"
  holds "screen_evidence names a mode that is not shown, gone or above" \
    '[ "$ev" = "EVIDENCE screen_evidence: the mode is shown, gone or above, not '"'"'nosuch'"'"'" ]'

  # An order. The screen is right here: plot_it() is above print_long() on both.
  # The wait for the reverse order runs out with no frame lost, and the
  # evidence says nvim does not show it either.
  ev="$( ( fail_later() { echo "FAIL $1" >&2; }; k() { :; }; SCREEN_WAIT=1
           move_wait 1 "print_long()" "plot_it()" ) 2>&1 )"
  holds "move_wait with no frame lost prints that nvim does not show the order either" \
    'ev_after "FAIL the move never showed" "EVIDENCE nvim'"'"'s own screen does not show '"'"'print_long()'"'"' above '"'"'plot_it()'"'"' either"'
  ev="$(screen_evidence above "plot_it()" "print_long()")"
  holds "an order both screens show: the terminal's copy shows it too" \
    'ev_has "nvim'"'"'s own screen shows '"'"'plot_it()'"'"' above '"'"'print_long()'"'"' and so does the terminal'"'"'s copy"'
  # TOP and BELOW are fixed strings, a backslash in them too: a cell's source
  # has them, print("a\nb").
  holds "an order is read with its strings as they are written, a backslash among them" \
    'printf "%s\n" "print(\"a\\nb\")" "plot_it()" | _above "a\\nb" "plot_it()"'
  # A lost move frame: the terminal's copy gets print_long() on the row of
  # plot_it() and plot_it() on row 45, the order a move makes, bytes nvim did
  # not write.
  # nvim's own screen keeps plot_it() above print_long(). (a) says the copy has
  # the new order.
  printf '\033[%d;1H\033[2Kprint_long()\033[45;1H\033[2Kplot_it()' "$r_plot" > "$tty"
  holds "the terminal's copy now shows print_long() above plot_it()" \
    '_jnv_poll 20 shows_above "print_long()" "plot_it()"'
  ev="$( ( fail_later() { echo "FAIL $1" >&2; }; k() { :; }; SCREEN_WAIT=1
           move_wait 1 "plot_it()" "print_long()" ) 2>&1 )"
  holds "move_wait with a lost move frame prints that the terminal lost what nvim drew" \
    'ev_after "FAIL the move never showed" "EVIDENCE nvim'"'"'s own screen shows '"'"'plot_it()'"'"' above '"'"'print_long()'"'"', the terminal'"'"'s copy does not: the terminal lost what nvim drew"'
  ev="$(screen_evidence above "print_long()" "plot_it()")"
  holds "an order only the terminal's copy shows: nvim's own screen does not" \
    'ev_has "the terminal'"'"'s copy shows '"'"'print_long()'"'"' above '"'"'plot_it()'"'"' now, nvim'"'"'s own screen does not"'
  k C-l
  holds "after C-l the order is nvim's again, plot_it() above print_long()" \
    '_jnv_poll 20 shows_above "plot_it()" "print_long()"'

  # wait_ran passes -E: RAN_RE has an alternation, which only an extended
  # pattern reads. The command line shows "tick 1", a line ran() counts, so the
  # evidence has to find it on the screen it reads. The kernel's start prints a
  # message that would replace the echo, so that comes first.
  _jnv_poll "$SCREEN_WAIT" kernel_up || fail_later "the kernel did not start within ${SCREEN_WAIT}s"
  k ":echo 'tick 1'" Enter
  wait_screen "tick 1" 20 "the echo"
  ev="$( ( fail_later() { echo "FAIL $1" >&2; }; wait_ran 99 1 ) 2>&1 )"
  holds "wait_ran reads RAN_RE as an extended pattern in its evidence" \
    'ev_after "FAIL the kernel never ran the cell" "EVIDENCE nvim'"'"'s own screen shows '"'"'"'

  # no address (nvim did not start, or its init.lua does not write one): the
  # words say both
  mv "$WORK/addr" "$WORK/addr.kept"
  ev="$(screen_evidence shown "plot_it()")"
  mv "$WORK/addr.kept" "$WORK/addr"
  holds "no address: the evidence says nvim did not start or its init.lua writes none" \
    'ev_has "no address: nvim did not start, or its init.lua does not write one"'

  # A timeout of nv_sync says what state nvim is in, once in a session: the
  # first one here prints all of it, nvim being up and idle. It runs in a locale
  # with a decimal comma where there is one: the suite keeps the user's UTF-8
  # locale, and the columns of the evidence do not change with it.
  ev="$(l="$(comma_locale)"; [ -z "$l" ] || export LC_ALL="$l"; sync_times_out 20)"
  holds "nv_sync's timeout prints what the pane runs after its FAIL line" \
    'ev_after "FAIL nvim did not take a command" "EVIDENCE the pane runs '"'"'nvim'"'"' in the foreground"'
  holds "and the state of the pane's processes, nvim's among them" \
    'printf "%s\n" "$ev" | grep -qE "$proc_re"'
  holds "and where each nvim of the pane is (a stack line per nvim)" \
    'printf "%s\n" "$ev" | grep -qE "^EVIDENCE stack [0-9]+ (.*/)?nvim[^:]*: ."'
  # the screen's nvim and the server it started are both nvim: as many stack
  # lines as process lines for them, and each process one stack line names has
  # its process line (the stack is of a process of the pane)
  holds "and as many stack lines of nvim as there are nvim among the processes" \
    '[ "$(printf "%s\n" "$ev" | grep -cE "^EVIDENCE stack [0-9]+ (.*/)?nvim[^:]*: .")" = 2 ] \
       && [ "$(printf "%s\n" "$ev" | grep -cE "$proc_re")" = 2 ]'
  holds "and a stack line for what the server started (the backend), and none for what that started" \
    'printf "%s\n" "$ev" | grep -qE "^EVIDENCE stack [0-9]+ (.*/)?jupynvim-core[^:]*: ." \
       && ! printf "%s\n" "$ev" | grep -q "^EVIDENCE stack .*ipykernel"'
  holds "and the verdict on what it typed, from nvim's own screen" \
    'printf "%s\n" "$ev" | grep -qE "^EVIDENCE (nvim.s own screen|the terminal.s copy) .*:lua __sync\("'
  holds "and nvim's mode, normal and not blocked" 'ev_has "EVIDENCE nvim'"'"'s mode is '"'"'n'"'"', blocking false"'
  holds "and the last rows of the terminal's copy" \
    'printf "%s\n" "$ev" | grep -q "^EVIDENCE term: .*[^ ]"'
  ev="$(sync_times_out 20)"
  holds "a second timeout in the session prints its FAIL line and no evidence" \
    'ev_has "FAIL nvim did not take a command" && ! ev_has "EVIDENCE"'
  # The pane's shell ends between the read of the pane and the listing, so ps lists
  # none of its processes: the header stays and no process line follows, not a bare
  # one. The tree is a child that has ended; the record and the pane told of are in a
  # dir of their own.
  local gone
  sh -c 'exit 0' & gone=$!
  wait "$gone"
  ev="$( ( WORK="$WORK/no_list"; mkdir -p "$WORK"; jnv_proc_tree() { echo "$gone"; }; sync_evidence 0 ) 2>&1 )"
  holds "processes that ps no longer lists: the header of the listing and no process line" \
    'ev_has "EVIDENCE the pane'"'"'s processes (pid, parent, group, terminal group, state, running for, cpu, command):" \
       && ! printf "%s\n" "$ev" | grep -q "^EVIDENCE process"'

  # A run kept for a look (JNV_KEEP_RUN=1, how the stress of case 1 catches a
  # first timeout) keeps this test's work dir too: nvim's state and logs, the
  # addresses and the two screens are what a red run is read from. Without it
  # the dir goes with the test. A child that sources the library makes a work
  # dir of its own and ends at once; it uses this run (the variables that name
  # it are inherited), so it starts and stops nothing of its own.
  kept_work() {
    ( export JNV_KEEP_RUN="$1"; [ "$1" = 1 ] || unset JNV_KEEP_RUN
      bash -c 'source "$1/tests/lib/screen/screen_lib.sh"; echo "$WORK"' _ "$ROOT" 2>/dev/null )
  }
  local kw
  kw="$(kept_work 1)"
  holds "a work dir is kept when the run is (JNV_KEEP_RUN=1), with its init file" \
    'case "$kw" in "$TMPDIR"/jupynvim_screen.*) [ -s "$kw/init.lua" ] ;; *) false ;; esac'
  case "$kw" in "$TMPDIR"/jupynvim_screen.??????) rm -rf "$kw" ;; esac
  kw="$(kept_work 0)"
  holds "and removed with the test otherwise" \
    'case "$kw" in "$TMPDIR"/jupynvim_screen.*) [ ! -e "$kw" ] ;; *) false ;; esac'

  # D32's status line for each record the pane's shell can leave (case 6 makes four
  # of them with a real nvim). No nvim here: the record is a file in a directory of
  # its own that _exit_evidence reads in place of $WORK/tui.exit.
  exit_says() {
    ( WORK="$WORK/exit_rec"; mkdir -p "$WORK"
      case "$1" in
        none) rm -f "$WORK/tui.exit" ;;
        empty) : > "$WORK/tui.exit" ;;
        *) printf '%s\n' "$1" > "$WORK/tui.exit" ;;
      esac
      _exit_evidence )
  }
  local pe="EVIDENCE the pane's shell saw nvim" pts="EVIDENCE the pane's text says: " s n long want
  local pn="EVIDENCE the pane's shell recorded no end of nvim"
  holds "a record of 0, 3 or 128 is an end with that status and no name" \
    '[ "$(exit_says 0)" = "$pe end with status 0" ] && [ "$(exit_says 3)" = "$pe end with status 3" ] \
       && [ "$(exit_says 128)" = "$pe end with status 128" ]'
  holds "a status above 128 that names no signal gets no name" \
    '[ "$(exit_says 255)" = "$pe end with status 255" ] && [ "$(exit_says 200)" = "$pe end with status 200" ]'
  holds "a signal that ends nvim is named: HUP, INT, KILL, TERM" \
    '( for s in HUP INT KILL TERM; do
         [ "$(exit_says $((128 + $(kill -l $s))))" = "$pe end with status $((128 + $(kill -l $s))) ($s)" ] || exit 1
       done )'
  holds "a stop signal is worded as a stop: STOP, TSTP, TTIN, TTOU" \
    '( for s in STOP TSTP TTIN TTOU; do
         [ "$(exit_says $((128 + $(kill -l $s))))" = "$pe stop with status $((128 + $(kill -l $s))) ($s)" ] || exit 1
       done )'
  holds "no file, an empty file, and one that holds no status record no end of nvim" \
    '( for s in none empty "" abc 12x 1000; do
         [ "$(exit_says "$s")" = "$pn" ] || exit 1
       done )'

  # the pane's text: the last 5 rows that hold the signal's words, blanks at the end
  # dropped, a long one cut to 200 (written to the terminal's copy like the ghost above,
  # on a cleared screen: nvim's own rows would stay on the right of each)
  long="Caught deadly signal $(awk 'BEGIN { while (n++ < 300) printf "x" }')"
  printf '\033[2J\033[H' > "$tty"
  for n in 1 2 3 4 5 6; do printf 'Nvim: Caught deadly signal %s\r\n' "$n" > "$tty"; done
  printf 'Nvim: Caught deadly signal 7   \r\n%s\r\n' "$long" > "$tty"
  wait_screen "Caught deadly signal 7" 20 "the rows of the signal"
  ev="$(_text_evidence)"
  want="$(printf '%s\n' "${pts}Nvim: Caught deadly signal 4" "${pts}Nvim: Caught deadly signal 5" \
    "${pts}Nvim: Caught deadly signal 6" "${pts}Nvim: Caught deadly signal 7" "${pts}${long:0:200}")"
  holds "the pane's text: the last 5 rows with the signal's words, blanks at the end dropped, a long row cut to 200" \
    '[ "$ev" = "$want" ]'
}

# An init.lua that stops before the plugin is set up still leaves its address,
# so a wait that runs out can read nvim's own screen. Both init files are
# stopped at the line that sets the plugin up: screen_lib.sh's (init_lib.lua)
# and this file's (init.lua). The address is checked, then a read of the grid.
# Then that nvim quits and the pane's shell is left: each pass is a new session,
# so a timeout there prints its evidence again, and it says nvim has gone.
case_6() {
  local f ev tty
  for f in init_lib.lua init.lua; do
    stop_session
    make_views
    # a stopped copy left by the pass before must not stand in for this one's
    rm -f "$WORK/addr" "$WORK/init_stop.lua"
    python3 -I - "$WORK/$f" "$WORK/init_stop.lua" <<'PY' || { fail_later "$f: expected one line that starts the plugin's setup"; continue; }
import sys
lines = open(sys.argv[1]).read().split("\n")
hit = [i for i, l in enumerate(lines) if l.startswith('require("jupynvim").setup(')]
assert len(hit) == 1, "expected one setup line, found %d" % len(hit)
lines[hit[0]] = "do return end"
open(sys.argv[2], "w").write("\n".join(lines))
PY
    tmux new-session -d -s "$S" -x 200 -y 50
    tmux set-option -t "$S" status off
    nvim_in_pane "$WORK/init_stop.lua"
    holds "$f stopped before setup still wrote its address" '_jnv_poll 30 test -s "$WORK/addr"'
    wait_screen "cell_type" 30 "nvim on $f stopped before setup"
    ev="$(screen_evidence shown "zz_absent_7f3a")"
    holds "$f stopped before setup: nvim's own screen was read" \
      'printf "%s\n" "$ev" | grep -qF "does not show '"'"'zz_absent_7f3a'"'"' either"'
    k ":qa!" Enter
    jnv_wait_nvim_exit 15 || fail_later "$f: nvim did not quit within 15s of :qa!"
    # a row with a character of three bytes at the shell's cursor, and text far
    # below the cursor, as an nvim that died leaves its screen there (ESC 7 and
    # ESC 8 keep the cursor where it was)
    tty="$(tmux display-message -p -t "=$S:" '#{pane_tty}')"
    printf '\r\n│row_7f3a\r\n\0337\033[48;1Hbelow_7f3a\0338' > "$tty"
    wait_screen "below_7f3a" 5 "the text below the shell's cursor"
    ev="$(sync_times_out)"
    holds "$f: the first timeout of a session says the pane's shell is left" \
      'printf "%s\n" "$ev" | grep "^EVIDENCE the pane runs " | grep -qv "runs '"'"'nvim'"'"'" && printf "%s\n" "$ev" | grep -q "^EVIDENCE process "'
    holds "$f: and that nvim's own screen and mode could not be read" \
      'printf "%s\n" "$ev" | grep -q "^EVIDENCE nvim.s own screen could not be read" && printf "%s\n" "$ev" | grep -q "^EVIDENCE nvim.s mode could not be read"'
    holds "$f: and the terminal's rows stop at the shell's cursor" \
      '! printf "%s\n" "$ev" | grep -q "below_7f3a"'
    holds "$f: and a character takes one place in them, as in the rows of the screens" \
      'printf "%s\n" "$ev" | grep -qx "EVIDENCE term: ?row_7f3a"'
    stop_session
  done

  # D32: the pane's shell records how its nvim ended or stopped ($WORK/tui.exit,
  # written by the line nvim_in_pane starts nvim with), and a timeout of nv_sync
  # says it. Each part is a session of its own, so its first timeout prints the
  # evidence. That is read once the TUI (the pane shell's child that is nvim) and
  # its server (the TUI's child that is nvim) have both ended, and the log files
  # are written after that, so nvim cannot write into them.
  # What the parts read is the pane's shell, nvim's TUI and its server, __rec and
  # __sync, and $WORK/state, so their nvim runs a light init: the address line,
  # __rec and __sync, no plugin (nb.ipynb opens as plain text, with no backend
  # or kernel to start and stop).
  local P="EVIDENCE the pane's shell" PT="EVIDENCE the pane's text" PN="EVIDENCE the pane's nvim"
  local SIGT="Nvim: Caught deadly signal 'SIGTERM'" TUI="" SRV="" pane stopn n l20
  cat > "$WORK/init_light.lua" <<LUA
vim.o.swapfile = false
do local f = io.open("$WORK/addr.tmp", "w"); f:write(vim.v.servername); f:close(); os.rename("$WORK/addr.tmp", "$WORK/addr") end
function _G.__rec(s)
  local f = io.open("$WORK/rec", "a"); f:write(tostring(s) .. "\n"); f:close()
end
function _G.__sync(n) local f = io.open("$WORK/sync.tmp", "w"); f:write(tostring(n)); f:close(); os.rename("$WORK/sync.tmp", "$WORK/sync") end
LUA
  # start_light: a new session whose nvim runs the light init, with an empty state dir
  # as start_views gives, up once its server has run the init (its address: the TUI
  # has attached; 30 s for the start, so a slow start is not taken for a sync timeout)
  # and nvim has taken a command (nv_sync)
  start_light() {
    stop_session
    rm -rf "$WORK/state"
    rm -f "$WORK/addr"
    tmux new-session -d -s "$S" -x 200 -y 50
    tmux set-option -t "$S" status off
    nvim_in_pane "$WORK/init_light.lua"
    _jnv_poll 30 test -s "$WORK/addr" || fail_later "nvim on the light init wrote no address within 30s"
    nv_sync
  }
  # kn KEYS: the keys with no pause after them, where a wait for their effect follows
  kn() { tmux send-keys -t "$S" "$@"; }
  # d32_pids: the pane's pid, the TUI (the first nvim whose parent is the pane's shell)
  # and its server (the first nvim whose parent is the TUI), from one listing
  d32_pids() {
    local ids
    pane="$(tmux display-message -p -t "=$S:" '#{pane_pid}')"
    ids="$(LC_ALL=C ps -A -o pid=,ppid=,command= | awk -v pp="${pane:-none}" '
      { c = $3; sub(/.*\//, "", c); if (c == "nvim") { par[$1] = $2; ord[++n] = $1 } }
      END {
        for (i = 1; i <= n; i++) if (t == "" && par[ord[i]] == pp) t = ord[i]
        for (i = 1; i <= n; i++) if (s == "" && t != "" && par[ord[i]] == t) s = ord[i]
        print t " " s
      }')"
    TUI="${ids%% *}"; SRV="${ids#* }"
  }
  d32_found() { [ -n "$TUI" ] && [ -n "$SRV" ]; }
  d32_gone() { ! kill -0 "$TUI" 2>/dev/null && ! kill -0 "$SRV" 2>/dev/null; }
  # the exit wait: the pane no longer runs nvim, and neither the TUI nor its server runs
  d32_end() { jnv_wait_nvim_exit 15 && _jnv_poll 5 d32_gone; }
  # the shell writes the record right after nvim; a moment to wait for, never a failure here
  d32_record() { _jnv_poll 5 test -s "$WORK/tui.exit"; return 0; }
  # d32_stopped: the TUI is stopped and the pane's shell has the terminal
  d32_stopped() {
    case "$(LC_ALL=C ps -o stat= -p "$TUI")" in
      T*) [ "$(_jnv_pane_cmd)" != nvim ] ;;
      *) return 1 ;;
    esac
  }
  # ev_n LINE: how many lines of the evidence are exactly LINE; ev_p PREFIX: how many start with
  # PREFIX; ev_logs: its log lines
  ev_n() { printf '%s\n' "$ev" | grep -cxF -- "$1"; }
  ev_p() { printf '%s\n' "$ev" | awk -v p="$1" 'index($0, p) == 1 { n++ } END { print n + 0 }'; }
  ev_logs() { printf '%s\n' "$ev" | grep -F "EVIDENCE nvim log: "; }

  # (i) KILL to the TUI: 137, the server ends with it, no deadly signal on the pane
  start_light
  d32_pids
  holds "KILL: the pane's nvim and its server were found" 'd32_found'
  kill -KILL "$TUI"
  holds "KILL to the TUI: nvim and its server end" 'd32_end'
  mkdir -p "$WORK/state/nvim"
  { for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19; do echo "logline $n"; done
    awk 'BEGIN { s = "logline 20 "; while (length(s) < 400) s = s "x"; print s }'; } > "$WORK/state/nvim/nvim.log"
  l20="$(tail -n 1 "$WORK/state/nvim/nvim.log" | cut -c1-300)"
  printf '%s\n' "otherlog 1" "otherlog 2" > "$WORK/state/nvim/log"
  d32_record
  ev="$(sync_times_out)"
  holds "KILL: the shell saw nvim end with status 137 (KILL), and said nothing else" \
    '[ "$(ev_p "$P ")" = 1 ] && [ "$(ev_n "$P saw nvim end with status 137 (KILL)")" = 1 ]'
  holds "KILL: the pane's text shows no deadly signal" \
    '[ "$(ev_n "$PT shows no deadly signal")" = 1 ] && [ "$(ev_p "$PT says: ")" = 0 ]'
  holds "KILL: the last 15 lines of nvim.log (it wins over a log file), the last one cut to 300 characters" \
    '[ "$(ev_logs | grep -c "")" = 15 ] && [ "$(ev_logs | head -n 1)" = "EVIDENCE nvim log: logline 6" ] \
       && [ "$(ev_logs | tail -n 1)" = "EVIDENCE nvim log: $l20" ] && [ "${#l20}" = 300 ]'

  # (ii) TERM to the TUI: nvim catches it and ends with 1, which gets no name; the pane's
  # text is the only record of the signal; nvim.log is empty, so the other file is read
  start_light
  d32_pids
  holds "TERM: the pane's nvim and its server were found" 'd32_found'
  kill -TERM "$TUI"
  holds "TERM to the TUI: nvim and its server end" 'd32_end'
  : > "$WORK/state/nvim/nvim.log"
  printf '%s\n' "logfile 1" "logfile 2" "logfile 3" > "$WORK/state/nvim/log"
  d32_record
  ev="$(sync_times_out)"
  holds "TERM: the shell saw nvim end with status 1 (no name), and said nothing else" \
    '[ "$(ev_p "$P ")" = 1 ] && [ "$(ev_n "$P saw nvim end with status 1")" = 1 ]'
  holds "TERM: the pane's text says Nvim: Caught deadly signal 'SIGTERM'" \
    '[ "$(ev_n "$PT says: $SIGT")" = 1 ] && [ "$(ev_n "$PT shows no deadly signal")" = 0 ]'
  holds "TERM: the three lines of the other log file, an empty nvim.log counting as none" \
    '[ "$(ev_logs | grep -c "")" = 3 ] && [ "$(ev_logs | head -n 1)" = "EVIDENCE nvim log: logfile 1" ] \
       && [ "$(ev_logs | tail -n 1)" = "EVIDENCE nvim log: logfile 3" ]'

  # (iii) :cq 3 typed: nvim's own exit status, no deadly signal, and no log at all
  start_light
  d32_pids
  holds ":cq 3: the pane's nvim and its server were found" 'd32_found'
  k Escape; kn ":cq 3" Enter
  holds ":cq 3: nvim and its server end" 'd32_end'
  rm -f "$WORK/state/nvim/nvim.log" "$WORK/state/nvim/log"
  d32_record
  ev="$(sync_times_out)"
  holds ":cq 3: the shell saw nvim end with status 3, and said nothing else" \
    '[ "$(ev_p "$P ")" = 1 ] && [ "$(ev_n "$P saw nvim end with status 3")" = 1 ]'
  holds ":cq 3: the pane's text shows no deadly signal" \
    '[ "$(ev_n "$PT shows no deadly signal")" = 1 ] && [ "$(ev_p "$PT says: ")" = 0 ]'
  holds ":cq 3: nvim wrote no log" \
    '[ "$(ev_n "EVIDENCE nvim wrote no log")" = 1 ] && [ "$(ev_logs | grep -c "")" = 0 ]'

  # (iv) STOP to the TUI: the shell takes the terminal and records a stop (128 + STOP), the TUI
  # is in a group of its own and the terminal's group is the shell's. fg puts nvim back.
  start_light
  d32_pids
  holds "STOP: the pane's nvim and its server were found" 'd32_found'
  kill -STOP "$TUI"
  holds "STOP to the TUI: it is stopped and the pane's shell has the terminal" '_jnv_poll 15 d32_stopped'
  stopn=$((128 + $(kill -l STOP)))
  d32_record
  ev="$(sync_times_out)"
  holds "STOP: the shell saw nvim stop with status $stopn (STOP), and said nothing else" \
    '[ "$(ev_p "$P ")" = 1 ] && [ "$(ev_n "$P saw nvim stop with status $stopn (STOP)")" = 1 ]'
  holds "STOP: the pane's nvim is stopped (state T), once" '[ "$(ev_n "$PN is stopped (state T)")" = 1 ]'
  holds "STOP: the TUI is in a group of its own (its pid) and the terminal's group is the shell's" \
    '[ "$(printf "%s\n" "$ev" | grep -cE "^EVIDENCE process $TUI $pane $TUI $pane T[^ ]* ")" = 1 ]'
  # C-j and not Enter: a stopped nvim leaves its raw mode on the terminal, where Enter's carriage return is no
  # newline for a shell that does not restore the terminal's modes (dash does not, bash does); C-j is one in any mode
  kn fg C-j
  holds "fg puts nvim back in the foreground" 'jnv_wait_nvim_up 15'
  kn ":qa!" Enter
  holds "and :qa! ends the TUI and its server" 'd32_end'

  # (v) a new session with nvim running: the record of the end before it is gone
  start_light
  ev="$(sync_times_out 20)"
  holds "nvim running: the shell recorded no end of nvim, and said nothing else" \
    '[ "$(ev_p "$P ")" = 1 ] && [ "$(ev_n "$P recorded no end of nvim")" = 1 ]'
  d32_pids
  kn ":qa!" Enter
  holds "and :qa! ends it" 'd32_end'
  stop_session

  # (vi) every launch of nvim in a pane goes through nvim_in_pane
  holds "screen_lib.sh has one line that starts nvim in a pane" \
    '[ "$(grep -c "send-key[s].* nvim -u " "$ROOT/tests/lib/screen/screen_lib.sh")" = 1 ]'
  holds "output_view_screen.sh has none: its launches go through nvim_in_pane" \
    '[ "$(grep -c "send-key[s].* nvim -u " "$ROOT/tests/screen/outputs/output_view_screen.sh")" = 0 ]'
  holds "nor do the other tests that source screen_lib.sh (undo, boundary, the isolation spec's barrier probe)" \
    '[ "$(cat "$ROOT/tests/screen/cells/undo_screen.sh" "$ROOT/tests/screen/cells/boundary_screen.sh" "$ROOT/tests/spec/suite/isolation_spec.sh" \
       | grep -c "send-key[s].*nvim -u")" = 0 ]'

  ev="$(sync_times_out)"
  holds "with the session gone too, a timeout says so" \
    'printf "%s\n" "$ev" | grep -q "^EVIDENCE the session has no pane"'
}

run_cases "$@"
finish "output-view screen"
