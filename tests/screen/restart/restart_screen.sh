#!/usr/bin/env bash
# The backend is killed under a real nvim in tmux, #43. What the user sees:
# the one-line notice on the first screen row, in the warning color and
# nowhere else, with the cell frames intact; no error from the dead session;
# :w through the new backend (and from the editor's copy when none runs); the
# crash-loop guard, which names :JupynvimRecover and the log file, and
# :JupynvimRecover itself, in the harness's own 200 columns, in narrower
# windows and in a window beside another one; and quitting after a recovery,
# which leaves no backend or kernel behind. Also: the file :w writes equals
# the editor's model byte for byte, a plain crash (no notebook open) names the
# signal on the message row for SIGKILL, SIGTERM and SIGHUP, 60 s of real
# editing with pauses sends the backend nothing until the one restore, and :e!
# on a blocked notebook leaves it on the screen as it was, colors included, with
# or without an image, and so does :e! on a file a bad merge left, whose
# language clients and treesitter highlighter stay. Case 14: runs made while a
# restored notebook's kernel starts keep the order they were made in. Case 15:
# a run, a kernel start and the kernel picker on a blocked notebook each show
# its line as it is, on the message row, in the warning color. Case 16: the
# same at ordinary widths, with 'showcmd' on as a user has it: 80 columns show
# the whole local line, 72 the short one, and a remote or Slurm notebook at 100
# columns the short one, for :e! and an open on the alias as well; no action
# raises a hit-enter prompt. Case 17: the notice is painted in the palette's
# warn token, so a warn color the user sets there shows on it, and with
# 'termguicolors' off in WarningMsg's cterm color, until it is on again. Case 18: a cell
# that goes on printing into a notebook closed with :bd leaves :qa nothing to
# ask about. Case 19: the lines of the editor's own that name a way back fit
# the room they are shown in. A remote notebook in a Slurm job whose backend
# cannot start again (srun's own error line) shows the form that fits on its
# winbar and on the message row, at 120 and 80 columns (part 1), a start that
# fails with no notebook open says one line (part 3), the copy line of a
# guard-blocked remote notebook (part 4), 'cmdheight' 0 (part 5), and the other
# lines a key reaches (:e! and an open on a blocked alias, a run while the
# kernel is still starting, :JupynvimUseJob; part 6); none raises a hit-enter
# prompt. Part 7: a split that narrows the window and a tab page that was not
# shown while the editor was resized fit the winbar again, on Neovim's own
# WinResized and TabEnter. Part 8: a restore that raises, at 120 and 80
# columns. Part 9: a filter around vim.notify in the config changes nothing.
# Part 10: :wa with the failing notebook before one that saves shows the copy
# line after the write, with no header and no prompt; two notebooks of one
# alias in a window wide enough for each copy's path, and notebooks on two
# aliases at 120 and 80 columns, show one line for both copies and no prompt;
# a write a failed :e! refuses and a copy show the first line and how many
# more are in the log. JNV_SCREEN_PARTS="4 7" runs only those parts.
# Case 20: a failed write stops the rest of the typed line, as a failed write of
# a plain file does (#43). A guard-tripped remote notebook with a transport
# command, at 100 columns, edited: `:w | q!` typed (part 1) and `:wq` and `:x`
# typed (part 4) leave the editor running with the notebook in its window,
# modified, the copy line on the last row in the error color, and no hit-enter
# prompt. Part 6: a write that nothing typed drives (an autosave timer, a
# nested autosave on FocusLost) interrupts nothing. Part 7: a save mapping
# pressed in Insert mode leaves the editor in Insert mode, and the copy line
# waits under Neovim's prompt, above the mode line. JNV_SCREEN_PARTS
# picks the parts of this case as it does of case 19 (1, 4, 6 and 7 when
# unset).
# Case 21: what the merged features draw and keep for a notebook stands after a
# restart as after an open (#43). On the screen after the restore (and again
# after an edit and :w, and after a run that clears the notice) the notice is
# on the winbar row, the first cell's top border is on the row under it with the
# first source line below, every row of each cell box (a wrapped line's included)
# ends in the right border in one column, and the cells of an ANSI colored
# output carry the 24-bit color they carried before the crash. Part 1: a code
# cell, a markdown cell and a code cell with a red output, an edit box, :w, a
# run. Part 2: the markdown cell first, entered after the restore. Part 3: a
# crash in a running cell (the border is an idle cell's again, a new run takes
# the running color). Part 4: colored outputs from the file, never run, kept
# and saved as they were. Part 5: a crash in Insert mode. Part 6: a window of
# 100 columns beside another. Part 7: the notebook in a tab page that is not
# shown. Part 8: a hidden buffer. Part 9: a second crash, the guard's line over
# the box, and :JupynvimRecover. Part 10: a window too short for the notebook,
# G and gg after the restore. Part 11: a notebook on a remote alias, blocked and
# restored by :JupynvimRecover. JNV_SCREEN_PARTS picks the parts of this case
# as it does of case 19 (1 to 11 when unset).
#
# Case 22: the 40 plots of image_measure.py nb-open at 120 x 40, the backend
# killed: after the restore G shows the last plot (never fetched before the
# crash) within 10 s, its placeholder cells in its image id's color, and :w
# writes every plot as the file had it.
#
# Each case starts its own session and passes alone. A SIGKILLed backend
# leaves its kernel running, so the kernels of every backend killed here are
# recorded (pid and start) and stopped by that identity when the case ends or
# the script is left, whatever happens in between.
#
#   bash tests/screen/restart/restart_screen.sh [case numbers...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
# jnv_vkitty_python: the python with Pillow that draws case 22's plots
source "$ROOT/tests/lib/vkitty/python.sh"

# screen_lib's init file defines __rec and __sync; these lines make the
# notice's color a known one. The notice's group links to the palette's warn
# token, which the palette derives from DiagnosticWarn, and to WarningMsg while
# there is no palette: both are the same color here. WarningMsg's cterm color
# (11, bright yellow) is what shows with 'termguicolors' off (case 17).
cat >> "$WORK/init.lua" <<LUA
vim.o.termguicolors = true
-- no terminal behind the pane answers the questions about pictures, and no answer within the timeout means text mode:
-- case 22 looks at the placeholder cells of a plot, so the medium is taken by hand once the terminal is attached
do local I = require("jupynvim.notebook.image"); vim.api.nvim_create_autocmd("UIEnter", { once = true, callback = function() I.set_medium("direct") end }) end
-- whether the current buffer holds a text (case 20)
_G.__has_text = function(t) return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find(t, 1, true) ~= nil end
vim.api.nvim_set_hl(0, "WarningMsg", { fg = "#e0af68", ctermfg = 11 })
vim.api.nvim_set_hl(0, "DiagnosticWarn", { fg = "#e0af68" })
-- short expressions for rec: a command typed into a 60 column window wraps
_G.__nb = function() return require("jupynvim.notebook").get(0) end
_G.__kind = function() local n = __nb().notice; return n and n.kind or "none" end
-- the log file as the guard line shows it (the home directory as ~), the
-- column where it ends on the winbar (the two blanks before the notice
-- count: this file's own copy of the rule), and the width of the guard line
-- as a message, with and without the path. Cells are counted without a window
-- (nvim_strwidth): strdisplaywidth adds the current window's showbreak.
_G.__logshown = function()
  local ok, v = pcall(function() return vim.fn.fnamemodify(require("jupynvim").client.info.log, ":~") end)
  return ok and v or ""
end
local function guard_line(where) return require("jupynvim")._notice_text.guard:format(3, 60, where) end
_G.__path_end = function()
  local s = __logshown()
  local f = guard_line("; log: " .. s)
  local at = s ~= "" and f:find(s, 1, true)
  return at and (2 + vim.api.nvim_strwidth(f:sub(1, at + #s - 1))) or 0
end
_G.__guard_len = function() return vim.api.nvim_strwidth(guard_line("; log: " .. __logshown())) end
_G.__guard_short = function() return vim.api.nvim_strwidth(guard_line("")) end
-- the file on disk is the editor's model as the writer serializes it, in the
-- file's own form (false when anything fails on the way)
_G.__file_is_model = function()
  local ok, same = pcall(function()
    local nb = __nb()
    require("jupynvim")._sync_model(nb)
    local f = assert(io.open(nb.path, "rb"))
    local s = f:read("*a")
    f:close()
    local Ipynb = require("jupynvim.notebook.ipynb")
    return Ipynb.encode(nb:to_model(), (Ipynb.read_tree(s))) == s
  end)
  return ok and same == true
end
-- the first line of a cell as the editor's model holds it
_G.__cell_first = function(i)
  require("jupynvim")._sync_model(__nb())
  return vim.split(__nb().cells[i].source or "", "\n", { plain = true })[1]
end
-- CursorHold and CursorHoldI events since __mark: the pauses a long edit has
_G.__holds = 0
vim.api.nvim_create_autocmd({ "CursorHold", "CursorHoldI" }, {
  callback = function() _G.__holds = _G.__holds + 1 end,
})
-- __mark starts a count of what the editor sends the backend: the requests
-- written (rpc.stats.out) from now on, and the CursorHold events
-- the language clients of the buffer, and what the kernel's client answers at
-- the cursor (a blocked notebook's answers nothing, a detached one no answer)
_G.__names = function()
  local t = {}
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = 0 })) do t[#t + 1] = c.name end
  table.sort(t)
  return table.concat(t, " ")
end
_G.__complete = function()
  if not vim.lsp.get_clients({ bufnr = 0, name = "jupynvim_kernel" })[1] then return "no answer" end
  local r = vim.lsp.buf_request_sync(0, "textDocument/completion", vim.lsp.util.make_position_params(0, "utf-16"), 3000)
  local n = 0
  for _, res in pairs(r or {}) do
    n = n + #(res.result and (res.result.items or res.result) or {})
  end
  return r == nil and "no answer" or (n > 0 and "items" or "nothing")
end
_G.__ts = function()
  return tostring(vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()] ~= nil)
end
-- with the file ts_on beside the notebook, a highlighter starts on FileType, as
-- in a user's config; without a python parser the bundled lua parser stands in
local ts_lang = pcall(vim.treesitter.get_string_parser, "x=1", "python") and "python" or "lua"
vim.api.nvim_create_autocmd("FileType", {
  pattern = "python",
  callback = function(a)
    if not vim.uv.fs_stat("ts_on") then return end
    if ts_lang == "lua" then vim.treesitter.language.register("lua", "python") end
    vim.treesitter.start(a.buf, ts_lang)
  end,
})
_G.__s0 = {}
_G.__mark = function()
  _G.__s0 = vim.deepcopy(require("jupynvim.rpc").stats.out)
  _G.__holds = 0
end
-- the requests written since __mark that are neither kitty_* nor lsp_*, as
-- sorted method=count words; empty when there are none
_G.__moved = function()
  local parts = {}
  for m, n in pairs(require("jupynvim.rpc").stats.out) do
    local d = n - (__s0[m] or 0)
    if d ~= 0 and not m:find("^kitty_") and not m:find("^lsp_") then parts[#parts + 1] = m .. "=" .. d end
  end
  table.sort(parts)
  return table.concat(parts, " ")
end
-- how many requests of method m were written since __mark
_G.__count = function(m) return (require("jupynvim.rpc").stats.out[m] or 0) - (__s0[m] or 0) end
-- the Lua side's log file
_G.__lualog = function() return require("jupynvim.log").path() end
LUA
# case 14: the two dependent cells of a round. "running" until cells 1 and 2
# are idle, "waiting" until both have an output, then their execution counts.
cat >> "$WORK/init.lua" <<'LUA'
_G.__x14 = function()
  local nb = __nb()
  local function state(id) return (nb.cell_state[id] or {}).exec_state end
  local c1, c2 = nb:get_cell("c1"), nb:get_cell("c2")
  if state("c1") ~= "idle" or state("c2") ~= "idle" then return "running" end
  if #(c1.outputs or {}) == 0 or #(c2.outputs or {}) == 0 then return "waiting" end
  return ("c1=%s c2=%s"):format(tostring(c1.execution_count), tostring(c2.execution_count))
end
LUA

RESTORED="jupynvim: backend restarted after a crash; kernel restarted, outputs kept"
GUARD="jupynvim: the backend keeps crashing"
# the notice on the first row starts at the third column (the reference
# render's winbar); the messages are not indented
ROW_RESTORED="  $RESTORED"
ROW_GUARD="  $GUARD"
NB_EXPR='__nb()'
# the local backend's pid; nil, not an error, while there is none
PID_EXPR='(require("jupynvim").client or {}).pid'

rec() { rm -f "$WORK/rec"; k ":lua __rec($1)" Enter; nv_sync; cat "$WORK/rec" 2>/dev/null; }
# wait_rec EXPR VALUE SECS: EXPR (Lua) prints VALUE within SECS seconds
wait_rec() {
  local end=$((SECONDS + $3)) got=""
  while :; do
    got="$(rec "$1")"
    [ "$got" = "$2" ] && return 0
    [ "$SECONDS" -ge "$end" ] && break
    sleep 0.2
  done
  fail_later "nvim never printed '$2' for $1 within $3 s (last: '$got')"
  return 1
}
row1() { screen | head -n 1; }
# the zero-based column of the first character that is not a blank on the first row
row1_indent() { row1 | awk '{ match($0, /[^ ]/); print RSTART - 1 }'; }
# wait_row1 TEXT SECS: the first screen row reads TEXT (a prefix when
# PREFIX=1); with WINW set, only its first WINW columns, trailing blanks
# trimmed (the part a window that wide at the left of the screen draws)
wait_row1() {
  local end=$((SECONDS + $2)) r=""
  while :; do
    r="$(row1)"
    if [ -n "${WINW:-}" ]; then r="${r:0:$WINW}"; r="${r%"${r##*[! ]}"}"; fi
    if [ "$r" = "$1" ] || { [ "${PREFIX:-0}" = 1 ] && [ "${r#"$1"}" != "$r" ]; }; then return 0; fi
    [ "$SECONDS" -ge "$end" ] && break
    sleep 0.3
  done
  fail_later "the first screen row never read '$1' within $2 s (last: '$r')"
  return 1
}
nb_pid() { rec "$PID_EXPR"; }
# the backend that serves the notebook, and one that is not the old one
wait_new_backend() {
  local end=$((SECONDS + $2)) p=""
  while :; do
    p="$(nb_pid)"
    case "$p" in ''|*[!0-9]*) ;; *) [ "$p" != "$1" ] && return 0 ;; esac
    [ "$SECONDS" -ge "$end" ] && break
    sleep 0.3
  done
  fail_later "no new backend served the notebook within $2 s (last: '$p')"
  return 1
}

# ---- processes a killed backend leaves ----------------------------------
# record_kernels FILE PID: "pid<TAB>start" of each ipykernel child of PID
record_kernels() {
  local p cmd
  for p in $(pgrep -P "$2" 2>/dev/null); do
    cmd="$(ps -o command= -p "$p" 2>/dev/null)"
    case "$cmd" in
      *ipykernel*) printf '%s\t%s\n' "$p" "$(jnv_proc_ident "$p")" >> "$1" ;;
    esac
  done
}
# record_proc FILE PID: PID itself, as long as it still runs
record_proc() {
  local id
  id="$(jnv_proc_ident "$2")" || return 0
  printf '%s\t%s\n' "$2" "$id" >> "$1"
}
same_proc() { [ -n "$2" ] && [ "$(jnv_proc_ident "$1" 2>/dev/null)" = "$2" ]; }
# stop_recorded FILE: stops each process of FILE that is still the same
# process (SIGTERM, up to 3 s, then SIGKILL) and removes FILE; prints how
# many were still running
stop_recorded() {
  local n=0 pid ident i
  if [ -s "$1" ]; then
    while IFS=$'\t' read -r pid ident; do
      [ -n "$pid" ] || continue
      same_proc "$pid" "$ident" || continue
      n=$((n + 1))
      kill -TERM "$pid" 2>/dev/null
      for i in $(seq 1 30); do
        same_proc "$pid" "$ident" || break
        sleep 0.1
      done
      if same_proc "$pid" "$ident"; then kill -KILL "$pid" 2>/dev/null; fi
    done < "$1"
  fi
  rm -f "$1"
  echo "$n"
}
# the old backends' kernels, for this case; information for the kernel
# cleanup of the connection files, not a check
reap_old_kernels() {
  local n
  n="$(stop_recorded "$WORK/kernels")"
  if [ "$n" -gt 0 ]; then echo "old kernel still running after the crash: yes"
  else echo "old kernel still running after the crash: no"; fi
}
# the script left in the middle of a case: nothing a case recorded stays
reap_all_recorded() { stop_recorded "$WORK/kernels" > /dev/null; stop_recorded "$WORK/last" > /dev/null; }
jnv_on_exit reap_all_recorded

# signal_backend SIG PID: kill -SIG PID, only for what is a jupynvim-core
signal_backend() {
  case "$(ps -o command= -p "$2" 2>/dev/null)" in
    *jupynvim-core*) kill -"$1" "$2" ;;
    *) fail_later "pid '$2' is not a jupynvim-core, not signalled"; return 1 ;;
  esac
}
# kill_backend PID: SIGKILL
kill_backend() { signal_backend KILL "$1"; }
# crash_backend: records the serving backend and its kernels, kills it;
# CRASHED holds its pid
crash_backend() {
  CRASHED="$(nb_pid)"
  case "$CRASHED" in ''|*[!0-9]*) fail_later "no backend pid ('$CRASHED')"; return 1 ;; esac
  record_kernels "$WORK/kernels" "$CRASHED"
  kill_backend "$CRASHED"
}

# ---- what the colored capture holds on the first row --------------------
# row1_color CAPTURE TEXT: the first row has the warning color before TEXT,
# and from there to the end of TEXT no other foreground SGR. The color is
# 224 175 104 (the harness's warn color) unless WANT_RGB, "R G B", says another,
# or WANT_SGR, the number of a 16 color foreground (93 for color 11).
row1_color() {
  python3 -I - "$1" "$2" <<'PY'
import os, re, sys
raw = open(sys.argv[1], encoding="utf-8", errors="replace").read().split("\n")[0]
text = sys.argv[2]
if os.environ.get("WANT_SGR"):
    want = ("idx", int(os.environ["WANT_SGR"]))
else:
    want = [38, 2] + [int(x) for x in os.environ.get("WANT_RGB", "224 175 104").split()]
pos, plain, spans = 0, "", []   # plain text with, per char, the SGR state in force
state, i = None, 0
sgr = re.compile(r"\x1b\[([0-9;:]*)m")
def apply(state, params):
    p = [int(x) if x else 0 for x in re.split(r"[;:]", params)] if params else [0]
    j = 0
    while j < len(p):
        c = p[j]
        if c == 0 or c == 39 or 30 <= c <= 37 or 90 <= c <= 97:
            state = None if c in (0, 39) else ("idx", c)
        elif c in (38, 48, 58):
            n = 4 if j + 1 < len(p) and p[j + 1] == 2 else 2 if j + 1 < len(p) and p[j + 1] == 5 else 0
            if c == 38:
                state = tuple(p[j:j + n + 1])
            j += n
        j += 1
    return state
while i < len(raw):
    m = sgr.match(raw, i)
    if m:
        state = apply(state, m.group(1)); i = m.end(); continue
    if raw[i] == "\x1b":          # any other escape: not part of a plain row
        print("FAIL an unexpected escape in the row: %r" % raw[i:i + 8]); sys.exit(1)
    plain += raw[i]; spans.append(state); i += 1
at = plain.find(text)
if at < 0:
    print("FAIL the text is not in the first row: %r" % plain.rstrip()[:120]); sys.exit(1)
bad = [(k, s) for k, s in enumerate(spans[at:at + len(text)]) if s != tuple(want)]
if bad:
    print("FAIL %d of %d characters of the text are not painted %s (first: char %d is %r)"
          % (len(bad), len(text), want, bad[0][0], bad[0][1])); sys.exit(1)
print("ok the text is painted %s" % ";".join(map(str, want)))
PY
}
# frames_aligned CAPTURE: every cell's top-right and bottom-right corners
# stand in the same column. The first cell's top border is a virtual line
# above the first buffer line, which a window at the top of the buffer does
# not show (with or without a notice), so a bottom corner with no top above
# it is that cell's, and counts only for its column.
frames_aligned() {
  python3 -I - "$1" <<'PY'
import sys
lines = open(sys.argv[1], encoding="utf-8").read().split("\n")
open_col, cells, headless, tops = None, 0, [], []
for n, l in enumerate(lines):
    if "╮" in l:
        if open_col is not None:
            print("FAIL row %d: a top corner inside a cell that has none at its bottom" % (n + 1)); sys.exit(1)
        open_col = l.index("╮"); tops.append(open_col)
    if "╯" in l:
        c = l.index("╯")
        if open_col is None:
            if tops:
                print("FAIL row %d: a bottom corner with no top corner" % (n + 1)); sys.exit(1)
            headless.append(c)
        elif c != open_col:
            print("FAIL row %d: bottom corner in column %d, its top corner in column %d" % (n + 1, c, open_col)); sys.exit(1)
        else:
            cells += 1
        open_col = None
if open_col is not None:
    print("FAIL a top corner (column %d) with no bottom corner" % open_col); sys.exit(1)
if cells < 3 or len(headless) > 1:
    print("FAIL %d whole cells, %d without a top" % (cells, len(headless))); sys.exit(1)
if headless and headless[0] != tops[0]:
    print("FAIL the first cell's bottom corner is in column %d, the others' in %d" % (headless[0], tops[0])); sys.exit(1)
print("ok %d cells with both corners, %d without a top, corners in column %d" % (cells, len(headless), tops[0]))
PY
}
# out1_kept FILE: cell 1 still has its OUT1 stream output in the saved file
out1_kept() {
  python3 -I - "$1" <<'PY'
import json, sys
c = next(c for c in json.load(open(sys.argv[1]))["cells"] if c["id"] == "c1")
text = "".join("".join(o.get("text", "")) for o in c["outputs"])
sys.exit(0 if text == "OUT1\n" else 1)
PY
}
# bad_words FILE WORD...: none of the words is in FILE
bad_words() {
  local f="$1" w found=""
  shift
  for w in "$@"; do
    if grep -qF -- "$w" "$f" 2>/dev/null; then found="$found '$w'"; fi
  done
  [ -z "$found" ] || { echo "found:$found"; return 1; }
}
BAD_WORDS=("no session" "replace_cells failed" "update_cell_source" "exited (code")

# set_cols N: the window is N columns wide; nvim has taken it when it says so
set_cols() {
  tmux resize-window -t "=$S:" -x "$1" -y 50
  wait_rec "vim.o.columns" "$1" 10
}
# learn_log: what the running editor says about the guard line. LOGSHOWN is
# the log file as the line shows it, PE the column where the path ends in
# the line (a window needs PE + 1 columns to show the whole path on its
# first row: a cut line ends with a > in the last column), GLEN the width of
# the whole line, GSHORT the width of the line without the path. What it
# cannot learn is empty or 0, and known then fails.
learn_log() {
  LOGSHOWN="$(rec '__logshown()')"
  PE="$(rec '__path_end()')"
  GLEN="$(rec '__guard_len()')"
  GSHORT="$(rec '__guard_short()')"
  case "$LOGSHOWN" in /*|"~"*) ;; *) fail_later "the backend named no log file ('$LOGSHOWN')"; LOGSHOWN="" ;; esac
  case "$PE" in ''|*[!0-9]*) PE=0 ;; esac
  case "$GLEN" in ''|*[!0-9]*) GLEN=0 ;; esac
  case "$GSHORT" in ''|*[!0-9]*) GSHORT=0 ;; esac
  if [ "$PE" -eq 0 ] || [ "$GLEN" -eq 0 ] || [ "$GSHORT" -eq 0 ]; then
    fail_later "no guard widths (path end '$PE', line '$GLEN', line without the path '$GSHORT')"
  fi
}
# known: learn_log learned the path and the widths. Every check that compares
# with them starts with it, so it never holds on nothing.
known() { [ -n "$LOGSHOWN" ] && [ "$PE" -gt 0 ] && [ "$GLEN" -gt 0 ] && [ "$GSHORT" -gt 0 ]; }
# cut_to TEXT COLS: what a winbar COLS columns wide shows of TEXT: all of it,
# or its start with a > in the last column
cut_to() {
  if [ "${#1}" -le "$2" ]; then printf '%s' "$1"
  else printf '%s>' "${1:0:$(($2 - 1))}"; fi
}
# begin [COLS]: a fresh notebook (the plain variant) in the harness's own
# 200 column window, or in one COLS wide
begin() {
  start plain
  [ -z "${1:-}" ] || set_cols "$1"
}
# split_nb W: an empty window opens to the right of the notebook's, and the
# notebook's (the current one again) is W columns wide
split_nb() {
  k ":rightbelow vnew" Enter
  k ":wincmd h" Enter
  k ":vertical resize $1" Enter
  wait_rec 'vim.api.nvim_win_get_width(0)' "$1" 10
  wait_rec '#vim.api.nvim_tabpage_list_wins(0) == 2 and __nb() ~= nil' true 5
}

edit_cell() {   # edit_cell IDX TEXT: append TEXT to the cell's first line
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, $1)" Enter
  k Enter; k A; type_text "$2"; k Escape; k Escape
}

# The kill, the notice, the colors, the frames, :w, and the next run.
case_1() {
  begin
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 4)" Enter
  run_wait
  edit_cell 2 "  # before crash"
  crash_backend
  wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  tmux capture-pane -t "$S" -p -e > "$WORK/after.ansi"
  screen > "$WORK/after.txt"
  holds "the first screen row reads the restored notice, two blanks before it" \
    '[ "$(head -n 1 "$WORK/after.txt")" = "$ROW_RESTORED" ]'
  holds "the notice starts in column 2 of the first row (the reference render's)" '[ "$(row1_indent)" = 2 ]'
  holds "the notice is painted in the warning color and no other" \
    'row1_color "$WORK/after.ansi" "$RESTORED"'
  holds "the cell frames are intact with the notice above them" 'frames_aligned "$WORK/after.txt"'
  rec "vim.fn.execute('messages')" > "$WORK/msgs.txt"
  holds "the screen shows none of the old errors" 'bad_words "$WORK/after.txt" ${BAD_WORDS[@]+"${BAD_WORDS[@]}"}'
  holds "messages hold none of the old errors" 'bad_words "$WORK/msgs.txt" ${BAD_WORDS[@]+"${BAD_WORDS[@]}"}'
  holds "the notice is on the screen once, on the first row only" \
    '[ "$(grep -cF "$RESTORED" "$WORK/after.txt")" -eq 1 ]'
  holds "messages do not hold the notice" '! grep -qF "$RESTORED" "$WORK/msgs.txt"'
  holds "the output of cell 4 is still on the screen" '[ "$(ran)" -ge 1 ]'
  edit_cell 3 "  # after crash"
  save
  check "the edits before and after the crash and the outputs of cells 1 and 4 are in the file" \
    "order == ['c1','c2','c3','c4'] and cells['c1'][1] == 1 and cells['c4'][1] >= 1 and '# before crash' in cells['c2'][0] and '# after crash' in cells['c3'][0]"
  holds "cell 1's OUT1 output is in the file" 'out1_kept "$WORK/nb.ipynb"'
  holds "the notice is still on the first row after :w" '[ "$(row1)" = "$ROW_RESTORED" ]'
  holds "the file on disk is the editor's model, byte for byte" '[ "$(rec "__file_is_model()")" = true ]'
  screen > "$WORK/saved.txt"
  rec "vim.fn.execute('messages')" > "$WORK/msgs.txt"
  holds "the edits and :w left none of the old errors on the screen" 'bad_words "$WORK/saved.txt" ${BAD_WORDS[@]+"${BAD_WORDS[@]}"}'
  holds "the edits and :w left none of the old errors in messages" 'bad_words "$WORK/msgs.txt" ${BAD_WORDS[@]+"${BAD_WORDS[@]}"}'
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 4)" Enter
  k ":lua require('jupynvim').clear_cell_output(0)" Enter
  holds "cell 4's output is cleared" '[ "$(ran)" -eq 0 ]'
  holds "the notice stays through clearing an output" '[ "$(row1)" = "$ROW_RESTORED" ]'
  run_wait
  holds "running cell 4 shows hi4 again, from the new kernel" '[ "$(ran)" -ge 1 ]'
  holds "running a cell clears the notice" '! row1 | grep -qF "jupynvim:"'
  reap_old_kernels
}

# crash_twice: two crashes the editor recovers from. After each, the first
# row reads the restored notice as the notebook's window (the current one, at
# the left) shows it: all of it, or its start and a > where a narrow window
# cuts it.
crash_twice() {
  local i w
  w="$(rec 'vim.api.nvim_win_get_width(0)')"
  for i in 1 2; do
    crash_backend
    wait_new_backend "$CRASHED" 20
    wait_rec "__kind()" restored 20
    WINW="$w" wait_row1 "$(cut_to "$ROW_RESTORED" "$w")" 20
  done
}
# crash_to_guard: the third crash, which the guard stops. Nothing is typed
# until the screen has been captured: a key answers a hit-enter prompt, which
# would hide whether one stood. The first row is drawn before the message,
# so the capture also waits for the message on the last row (the line
# itself, or the prompt under it): a capture between the two would hold no
# message and no prompt.
crash_to_guard() {
  local end last=""
  crash_backend
  PREFIX=1 wait_row1 "$ROW_GUARD" 20
  end=$((SECONDS + 10))
  while :; do
    last="$(screen | awk 'NF { l = $0 } END { print l }')"
    case "$last" in "$GUARD"*|*"Press ENTER"*) break ;; esac
    if [ "$SECONDS" -ge "$end" ]; then
      fail_later "the guard's message never reached the last row within 10 s (last: '$last')"
      break
    fi
    sleep 0.2
  done
  screen > "$WORK/guard.txt"
}
# guard_row WIDE: the first row of the guard (guard.txt) starts with the
# guard's own words, since a window too narrow for the line loses its end and
# not its start; WIDE=1 when the room is there for :JupynvimRecover to show
guard_row() {
  holds "the first row starts with the guard line, two blanks before it" \
    '[ "$(head -n 1 "$WORK/guard.txt" | cut -c1-${#ROW_GUARD})" = "$ROW_GUARD" ]'
  if [ "${1:-0}" = 1 ]; then
    holds "the first row names :JupynvimRecover" 'head -n 1 "$WORK/guard.txt" | grep -qF ":JupynvimRecover"'
  fi
  holds "the first row is not cut from the left" '! head -n 1 "$WORK/guard.txt" | grep -q "^<"'
}
# the whole log path, as the guard line gives it, is on the first row
log_on_row1() {
  holds "the first row holds the whole log path" 'known && head -n 1 "$WORK/guard.txt" | grep -qF -- "; log: $LOGSHOWN"'
}
# messages_of: the messages, in msgs.txt
messages_of() { rec "vim.fn.execute('messages')" > "$WORK/msgs.txt"; }

# Three crashes in a row stop the restarts, in the harness's own window. The
# whole line fits the first row and the message area, so both name the log
# file. :w still saves, and :JupynvimRecover brings the backend back.
case_2() {
  begin
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  learn_log
  holds "precondition: the whole guard line fits the message area in 200 columns" \
    'known && [ "$GLEN" -le "$(rec vim.v.echospace)" ]'
  crash_twice
  holds "two crashes were each restored" '[ "$(row1)" = "$ROW_RESTORED" ]'
  crash_to_guard
  guard_row 1
  log_on_row1
  holds "no hit-enter prompt stands on the screen" '! grep -qF "Press ENTER" "$WORK/guard.txt"'
  messages_of
  holds "messages hold the guard line once" '[ "$(grep -cF "$GUARD" "$WORK/msgs.txt")" -eq 1 ]'
  holds "messages hold the whole log path, once" 'known && [ "$(grep -cF -- "$LOGSHOWN" "$WORK/msgs.txt")" -eq 1 ]'
  holds "messages hold none of the old errors" 'bad_words "$WORK/msgs.txt" ${BAD_WORDS[@]+"${BAD_WORDS[@]}"}'
  edit_cell 2 "  # while blocked"
  save
  check ":w while blocked writes the edit and keeps cell 1's output" \
    "order == ['c1','c2','c3','c4'] and cells['c1'][1] == 1 and '# while blocked' in cells['c2'][0] and cells['c3'] == base['c3']"
  holds "cell 1's OUT1 output is in the file" 'out1_kept "$WORK/nb.ipynb"'
  holds "the first row still names the guard after :w" '[ "$(row1 | cut -c1-${#ROW_GUARD})" = "$ROW_GUARD" ]'
  k ":JupynvimRecover" Enter
  wait_row1 "$ROW_RESTORED" 20
  holds ":JupynvimRecover brings back the restored notice" '[ "$(row1)" = "$ROW_RESTORED" ]'
  holds "the edit made while blocked is still in the buffer" 'screen | grep -qF "# while blocked"'
  wait_rec "$NB_EXPR.kernel_started" true 20
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 4)" Enter
  run_wait
  holds "the recovered kernel runs cell 4" '[ "$(ran)" -ge 1 ]'
  reap_old_kernels
}

# The narrowest window that still shows the whole log path on the first row
# (PE + 1 columns): the line loses its end (the hint, which the message names)
# and not its start or its path. The message area has room for the line
# without the path and not for the whole one, and the first row shows the
# path, so the line without it is notified and no hit-enter prompt stands. The
# window then shrinks to 60 columns with the notebook still blocked, and the
# first row keeps its start there too.
case_4() {
  local r
  begin
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  learn_log
  set_cols $((PE + 1))
  holds "precondition: the guard line without the path fits the message area, the whole one does not" \
    'known && [ "$GSHORT" -le "$(rec vim.v.echospace)" ] && [ "$GLEN" -gt "$(rec vim.v.echospace)" ]'
  crash_twice
  crash_to_guard
  guard_row 0
  log_on_row1
  holds "no hit-enter prompt stands on the screen" '! grep -qF "Press ENTER" "$WORK/guard.txt"'
  r="$(head -n 1 "$WORK/guard.txt")"
  holds "the first row is cut right after the path, and says so in its last column" \
    'known && [ "${#r}" -eq $((PE + 1)) ] && [ "${r:$PE:1}" = ">" ] && case "${r:0:$PE}" in *"; log: $LOGSHOWN") true ;; *) false ;; esac'
  holds "the cut takes the hint and not the path (the path comes first)" \
    '! head -n 1 "$WORK/guard.txt" | grep -qF ":JupynvimRecover"'
  messages_of
  holds "messages hold the guard line once" '[ "$(grep -cF "$GUARD" "$WORK/msgs.txt")" -eq 1 ]'
  holds "messages name :JupynvimRecover, which the first row has lost" 'grep -qF ":JupynvimRecover" "$WORK/msgs.txt"'
  holds "messages hold the line without the path (the first row has the path)" \
    'known && ! grep -qF -- "$LOGSHOWN" "$WORK/msgs.txt"'
  set_cols 60
  PREFIX=1 wait_row1 "$ROW_GUARD" 10
  screen > "$WORK/guard.txt"
  guard_row 0
  reap_old_kernels
}

# The guard in a 60 column window, where not even the line without the log
# path fits the message area. A hit-enter prompt cannot be avoided there, and
# the whole line, with the path, is what it shows. The first row is drawn
# before the message, so it names the guard while the prompt stands and after
# it is answered.
case_5() {
  begin 60
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  learn_log
  holds "precondition: the guard line without the path is wider than the message area" \
    'known && [ "$GSHORT" -gt "$(rec vim.v.echospace)" ]'
  crash_twice
  crash_to_guard
  holds "a hit-enter prompt stands (nothing fits a 60 column message area, so the whole line is shown in it)" \
    'grep -qF "Press ENTER" "$WORK/guard.txt"'
  holds "the prompt shows the whole log path (the line wraps over full rows)" \
    'known && tr -d "\n" < "$WORK/guard.txt" | grep -qF -- "$LOGSHOWN"'
  guard_row 0
  k Enter
  screen > "$WORK/answered.txt"
  holds "the first row names the guard after the prompt is answered" \
    '[ "$(head -n 1 "$WORK/answered.txt" | cut -c1-${#ROW_GUARD})" = "$ROW_GUARD" ]'
  holds "no hit-enter prompt stands after the answer" '! grep -qF "Press ENTER" "$WORK/answered.txt"'
  messages_of
  holds "messages hold the guard line once" '[ "$(grep -cF "$GUARD" "$WORK/msgs.txt")" -eq 1 ]'
  holds "messages hold the whole log path, once" 'known && [ "$(grep -cF -- "$LOGSHOWN" "$WORK/msgs.txt")" -eq 1 ]'
  reap_old_kernels
}

# The guard in a notebook window narrower than the screen: 120 columns, an
# empty window beside the notebook's, which is 80 wide. The message area has
# room for the line without the path, but that window cannot show the path
# on its first row, so the whole line is notified: it does not fit the
# message area either, and the hit-enter prompt shows the path, which the
# messages then hold.
case_6() {
  local r
  begin 120
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  split_nb 80
  learn_log
  holds "precondition: the notebook's window is too narrow to show the log path on its first row" \
    'known && [ 80 -lt $((PE + 1)) ]'
  holds "precondition: the guard line without the path fits the message area, the whole one does not" \
    'known && [ "$GSHORT" -le "$(rec vim.v.echospace)" ] && [ "$GLEN" -gt "$(rec vim.v.echospace)" ]'
  crash_twice
  crash_to_guard
  guard_row 0
  r="$(head -n 1 "$WORK/guard.txt")"
  holds "the notebook's window cuts the first row in its last column" '[ "${r:79:1}" = ">" ]'
  holds "a hit-enter prompt stands" 'grep -qF "Press ENTER" "$WORK/guard.txt"'
  holds "the prompt shows the whole log path (the line wraps over full rows)" \
    'known && tr -d "\n" < "$WORK/guard.txt" | grep -qF -- "$LOGSHOWN"'
  k Enter
  screen > "$WORK/answered.txt"
  holds "the first row names the guard after the prompt is answered" \
    '[ "$(head -n 1 "$WORK/answered.txt" | cut -c1-${#ROW_GUARD})" = "$ROW_GUARD" ]'
  holds "no hit-enter prompt stands after the answer" '! grep -qF "Press ENTER" "$WORK/answered.txt"'
  messages_of
  holds "messages hold the guard line once" '[ "$(grep -cF "$GUARD" "$WORK/msgs.txt")" -eq 1 ]'
  holds "messages hold the whole log path, once (the first row cannot)" \
    'known && [ "$(grep -cF -- "$LOGSHOWN" "$WORK/msgs.txt")" -eq 1 ]'
  holds "messages name :JupynvimRecover" 'grep -qF ":JupynvimRecover" "$WORK/msgs.txt"'
  reap_old_kernels
}

# The guard in a notebook window beside another one that is just wide enough
# for the log path (PE + 1 columns): its first row shows the whole path and
# the cut marker right after it. The message area has room for the line
# without the path and not for the whole one, so that line is notified and
# no hit-enter prompt stands.
case_7() {
  local r
  begin
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  learn_log
  set_cols $((PE + 23))
  split_nb $((PE + 1))
  holds "precondition: the guard line without the path fits the message area, the whole one does not" \
    'known && [ "$GSHORT" -le "$(rec vim.v.echospace)" ] && [ "$GLEN" -gt "$(rec vim.v.echospace)" ]'
  crash_twice
  crash_to_guard
  guard_row 0
  r="$(head -n 1 "$WORK/guard.txt")"
  holds "the notebook's window shows the whole log path on the first row, and the cut marker right after it" \
    'known && [ "${r:$PE:1}" = ">" ] && case "${r:0:$PE}" in *"; log: $LOGSHOWN") true ;; *) false ;; esac'
  holds "no hit-enter prompt stands on the screen" '! grep -qF "Press ENTER" "$WORK/guard.txt"'
  messages_of
  holds "messages hold the guard line once" '[ "$(grep -cF "$GUARD" "$WORK/msgs.txt")" -eq 1 ]'
  holds "messages name :JupynvimRecover, which the first row has lost" 'grep -qF ":JupynvimRecover" "$WORK/msgs.txt"'
  holds "messages hold the line without the path (the first row has the path)" \
    'known && ! grep -qF -- "$LOGSHOWN" "$WORK/msgs.txt"'
  reap_old_kernels
}

# Case 7's screen (PE + 23 columns, wide enough for the log path) with the
# notebook's window one column narrower than the path needs: the window, not
# the screen, decides. Its first row loses the end of the path, so the whole
# line is notified; it does not fit the message area, and the prompt shows
# the path, which the messages then hold.
case_8() {
  local r
  begin
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  learn_log
  set_cols $((PE + 23))
  split_nb "$PE"
  holds "precondition: the screen is wide enough for the log path, the notebook's window one column too narrow" \
    'known && [ "$(rec vim.o.columns)" -ge $((PE + 1)) ] && [ "$(rec "vim.api.nvim_win_get_width(0)")" -eq "$PE" ]'
  holds "precondition: the guard line without the path fits the message area, the whole one does not" \
    'known && [ "$GSHORT" -le "$(rec vim.v.echospace)" ] && [ "$GLEN" -gt "$(rec vim.v.echospace)" ]'
  crash_twice
  crash_to_guard
  guard_row 0
  r="$(head -n 1 "$WORK/guard.txt")"
  holds "the notebook's window cuts the first row in its last column, before the path ends" \
    'known && [ "${r:$((PE - 1)):1}" = ">" ] && ! printf "%s" "${r:0:$PE}" | grep -qF -- "; log: $LOGSHOWN"'
  holds "a hit-enter prompt stands" 'grep -qF "Press ENTER" "$WORK/guard.txt"'
  holds "the prompt shows the whole log path (the line wraps over full rows)" \
    'known && tr -d "\n" < "$WORK/guard.txt" | grep -qF -- "$LOGSHOWN"'
  k Enter
  screen > "$WORK/answered.txt"
  holds "no hit-enter prompt stands after the answer" '! grep -qF "Press ENTER" "$WORK/answered.txt"'
  messages_of
  holds "messages hold the guard line once" '[ "$(grep -cF "$GUARD" "$WORK/msgs.txt")" -eq 1 ]'
  holds "messages hold the whole log path, once (the first row cannot)" \
    'known && [ "$(grep -cF -- "$LOGSHOWN" "$WORK/msgs.txt")" -eq 1 ]'
  reap_old_kernels
}

# Quitting after a recovery leaves neither the last backend nor its kernels.
# (The backend also ends on its own when the editor's end of the pipe closes,
# so this case guards the result, no process left; the branch of the exit
# handler for a quitting editor is covered by restart_spec's "Neovim leaving".)
case_3() {
  local p last i n gone pid ident
  begin
  : > "$WORK/kernels"
  : > "$WORK/last"
  wait_rec "$NB_EXPR.kernel_started" true 30
  p="$(nb_pid)"
  crash_backend
  wait_new_backend "$p" 20
  wait_row1 "$ROW_RESTORED" 20
  last="$(nb_pid)"
  holds "a new backend serves the notebook" 'case "$last" in ""|*[!0-9]*) false ;; *) [ "$last" != "$p" ] ;; esac'
  record_proc "$WORK/last" "$last"
  record_kernels "$WORK/last" "$last"
  holds "the last backend has a kernel" '[ "$(grep -c "" "$WORK/last")" -ge 2 ]'
  k Escape; k ":qa" Enter
  jnv_wait_nvim_exit 15 || fail_later "nvim did not quit within 15 s of :qa"
  gone=0
  for i in $(seq 1 100); do
    n=0
    while IFS=$'\t' read -r pid ident; do
      [ -n "$pid" ] || continue
      if same_proc "$pid" "$ident"; then n=$((n + 1)); fi
    done < "$WORK/last"
    if [ "$n" -eq 0 ]; then gone=1; break; fi
    sleep 0.1
  done
  if [ "$gone" -eq 1 ]; then echo "ok the last backend and its kernels are gone"
  else
    n="$(stop_recorded "$WORK/last")"
    fail_later "$n process(es) of the last backend outlived :qa by 10 s (stopped by pid)"
  fi
  reap_old_kernels
}

# last_nonempty: the last row of a screen capture on stdin that has a
# character other than a blank, trailing blanks cut
last_nonempty() { awk 'NF { l = $0 } END { print l }' | sed 's/[[:space:]]*$//'; }
# last_row_is TEXT SECS: within SECS seconds the last non-empty screen row
# reads exactly TEXT. Nothing is typed meanwhile: a typed command would
# overwrite the message row.
last_row_is() {
  local end=$((SECONDS + $2)) last=""
  while :; do
    last="$(screen | last_nonempty)"
    [ "$last" = "$1" ] && return 0
    [ "$SECONDS" -ge "$end" ] && break
    sleep 0.2
  done
  fail_later "the last screen row never read '$1' within $2 s (last: '$last')"
  return 1
}

# last_row_ends TEXT SECS: within SECS seconds the last non-empty screen row
# ends with TEXT, after a blank: the line of a notice (M._notice) is held at the
# right edge of the row above the message row, whose left end is the
# statusline, and the message row is empty. Nothing is typed meanwhile.
last_row_ends() {
  local end=$((SECONDS + $2)) last=""
  while :; do
    last="$(screen | last_nonempty)"
    case "$last" in *" $1") return 0 ;; esac
    [ "$SECONDS" -ge "$end" ] && break
    sleep 0.2
  done
  fail_later "the last screen row never ended with '$1' within $2 s (last: '$last')"
  return 1
}

# cnt METHOD: how many requests of METHOD the editor wrote since __mark
cnt() { rec "__count('$1')"; }

# A backend that dies with no notebook open (the notebook's buffer is wiped;
# the backend and its kernels stay): the one warning on the message row names
# the signal, for SIGKILL, SIGTERM and SIGHUP, and never "code=". The Lua log
# holds the same line once and no "code=", and nothing starts a backend again:
# not as the editor's client, and not as a child of nvim at all (a respawn that
# did not register itself would pass the first test only).
case_9() {
  local sig p want l0 lualog n new nvim_pid kids
  begin
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  k ":bwipeout!" Enter
  lualog="$(rec "__lualog()")"
  holds "the Lua log file is known" '[ -n "$lualog" ] && [ "$lualog" != nil ]'
  nvim_pid="$(rec "vim.fn.getpid()")"
  holds "nvim's own pid is known" 'case "$nvim_pid" in ""|*[!0-9]*) false ;; *) true ;; esac'
  for sig in KILL TERM HUP; do
    p="$(nb_pid)"
    case "$p" in
      ''|*[!0-9]*)
        k ":lua require('jupynvim')._ensure_client()" Enter
        wait_rec '(require("jupynvim").client or {}).heard' true 10
        p="$(nb_pid)"
        ;;
    esac
    want="jupynvim-core (local) exited (SIG$sig)"
    record_kernels "$WORK/kernels" "$p"
    l0="$(wc -l < "$lualog" 2>/dev/null | tr -d ' ')"
    : "${l0:=0}"
    signal_backend "$sig" "$p"
    last_row_ends "$want" 10 || { screen > "$WORK/fail.txt"; tail -n 4 "$WORK/fail.txt"; }
    screen > "$WORK/sig.txt"
    holds "SIG$sig: the held row ends with exactly '$want'" \
      'case "$(last_nonempty < "$WORK/sig.txt")" in *" $want") true ;; *) false ;; esac'
    holds "SIG$sig: no screen row says code=" '! grep -qF "code=" "$WORK/sig.txt"'
    rec "vim.fn.execute('messages')" > "$WORK/msgs.txt"
    holds "SIG$sig: messages hold the line once" '[ "$(grep -cF -- "$want" "$WORK/msgs.txt")" -eq 1 ]'
    holds "SIG$sig: messages do not say code=" '! grep -qF "code=" "$WORK/msgs.txt"'
    new="$(tail -n +$((l0 + 1)) "$lualog" 2>/dev/null)"
    holds "SIG$sig: the new Lua log lines hold the line once" '[ "$(printf "%s\n" "$new" | grep -cF -- "$want")" -eq 1 ]'
    holds "SIG$sig: the new Lua log lines do not say code=" '! printf "%s\n" "$new" | grep -qF "code="'
    sleep 1
    n="$(nb_pid)"
    holds "SIG$sig: no backend was started again" 'case "$n" in ""|*[!0-9]*) true ;; *) false ;; esac'
    kids="$(pgrep -P "$nvim_pid" -f jupynvim-core 2>/dev/null)"
    holds "SIG$sig: nvim has no jupynvim-core child" '[ -z "$kids" ]'
  done
  reap_old_kernels
}

# 60 s of real editing with pauses: the editor sends the backend nothing but
# image and language server traffic (the model stays in the editor), and the
# one crash after it costs exactly one restore_session.
case_10() {
  local t0 secs i=0 holds_n moved
  begin
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  k ":set updatetime=300" Enter
  rec "__mark()" > /dev/null
  t0=$SECONDS
  while [ $((SECONDS - t0)) -lt 60 ]; do
    i=$((i + 1))
    k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 2)" Enter
    k Enter; k A; type_text " e$i"
    sleep 2
    k Escape; k Escape
    sleep 2
  done
  secs=$((SECONDS - t0))
  holds_n="$(rec "__holds")"
  moved="$(rec "__moved()")"
  echo "editing: $secs s, $i edits, $holds_n CursorHold events, moved: ${moved:-none}"
  holds "the editing lasted 60 s or more" '[ "$secs" -ge 60 ]'
  holds "CursorHold fired 10 times or more" 'case "$holds_n" in ""|*[!0-9]*) false ;; *) [ "$holds_n" -ge 10 ] ;; esac'
  holds "nothing but kitty_* and lsp_* was sent to the backend" '[ -z "$moved" ]'
  holds "no restore_session was sent" '[ "$(cnt restore_session)" = 0 ]'
  holds "no update_cell_source was sent" '[ "$(cnt update_cell_source)" = 0 ]'
  holds "no replace_cells was sent" '[ "$(cnt replace_cells)" = 0 ]'
  crash_backend
  wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 4 "$WORK/fail.txt"; }
  holds "the crash cost exactly one restore_session" '[ "$(cnt restore_session)" = 1 ]'
  holds "the last edit is still in cell 2" 'case "$(rec "__cell_first(2)")" in *" e$i") true ;; *) false ;; esac'
  reap_old_kernels
}

colors() { tmux capture-pane -t "$S" -p -e; }
# the rows above the message row of a capture are the same in two captures,
# color for color
same_rows() { diff <(sed -e '$d' "$1") <(sed -e '$d' "$2") > "$WORK/rows.diff"; }
# a row of a color capture that holds $2 has more than one foreground color
# (a keyword and a string, say), so it has real syntax colors to compare
syntax_colors() {
  [ "$(grep -F -- "$2" "$1" | head -n 1 | grep -oE $'\x1b\\[(38;[0-9;]+|3[0-7]|9[0-7])m' | sort -u | wc -l)" -ge 2 ]
}

# :e! on a blocked notebook, the usual way to ask for a reload: nothing can read
# it again, and it stays on the screen as it was, row for row and color for
# color, with the guard on the first row and its language clients attached. The
# message row names the way back, :w saves the edit made before the read, and
# :JupynvimRecover restores the notebook.
reread_blocked() {
  local variant="$1" end last="" clients answer
  start "$variant"
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  learn_log
  crash_twice
  crash_to_guard
  guard_row 1
  edit_cell 2 "  # through the read"
  clients="$(rec "__names()")"
  answer="$(rec "__complete()")"
  screen > "$WORK/before.txt"
  colors > "$WORK/before_c.txt"
  holds "[$variant] the kernel's client is attached before the read" \
    'case "$clients" in *jupynvim_kernel*) true ;; *) false ;; esac'
  holds "[$variant] a code row has syntax colors" 'syntax_colors "$WORK/before_c.txt" "hi4"'
  k ":e!" Enter
  end=$((SECONDS + 10))
  while :; do
    last="$(screen | awk 'NF { l = $0 } END { print l }')"
    case "$last" in "$BLOCKED_LINE"*) break ;; esac
    if [ "$SECONDS" -ge "$end" ]; then
      fail_later "the blocked line never reached the last row within 10 s (last: '$last')"
      break
    fi
    sleep 0.2
  done
  sleep 1
  screen > "$WORK/after.txt"
  colors > "$WORK/after_c.txt"
  holds "[$variant] the message row says the blocked line" \
    'awk "NF { l = \$0 } END { print l }" "$WORK/after.txt" | grep -qF "$BLOCKED_LINE"'
  holds "[$variant] the notebook is on the screen, row for row as before the read" \
    'same_rows "$WORK/before.txt" "$WORK/after.txt"'
  holds "[$variant] and color for color" 'same_rows "$WORK/before_c.txt" "$WORK/after_c.txt"'
  holds "[$variant] its language clients stay" '[ "$(rec "__names()")" = "$clients" ]'
  holds "[$variant] the kernel's client answers as before" '[ "$(rec "__complete()")" = "$answer" ]'
  # the image variant has a markdown cell, which has no frame to count
  [ "$variant" != plain ] || holds "[$variant] its frames stand" 'frames_aligned "$WORK/after.txt"'
  holds "[$variant] the first row still names the guard" '[ "$(row1 | cut -c1-${#ROW_GUARD})" = "$ROW_GUARD" ]'
  holds "[$variant] the edit is on the screen" 'grep -qF "# through the read" "$WORK/after.txt"'
  messages_of
  holds "[$variant] the messages hold none of the old errors" \
    'bad_words "$WORK/msgs.txt" ${BAD_WORDS[@]+"${BAD_WORDS[@]}"} "E676" "open failed"'
  save
  holds "[$variant] :w saves the edit" 'grep -qF "# through the read" "$WORK/nb.ipynb"'
  k ":JupynvimRecover" Enter
  wait_row1 "$ROW_RESTORED" 20
  holds "[$variant] :JupynvimRecover restores the notebook" '[ "$(row1)" = "$ROW_RESTORED" ]'
  wait_rec "$NB_EXPR.kernel_started" true 20
  holds "[$variant] the clients are still there" '[ "$(rec "__names()")" = "$clients" ]'
  reap_old_kernels
}
BLOCKED_LINE="jupynvim: the backend is not running; :JupynvimRecover restarts it"
case_11() { reread_blocked plain; }
case_12() { reread_blocked image; }

# :e! on a file a bad merge left, on a live backend, with a highlighter started
# on FileType: the rows keep their colors, the highlighter and the clients stay,
# and the kernel still completes. :w leaves that file, in one row of its own.
case_13() {
  local clients end last=""
  : > "$WORK/ts_on"
  start plain
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 4)" Enter
  sleep 2
  clients="$(rec "__names()")"
  holds "the highlighter runs before the read" '[ "$(rec "__ts()")" = true ]'
  # a new kernel answers its first completion once the editor's setup for it
  # (a silent %matplotlib inline) has run and its completer has loaded, which
  # on a loaded machine outlasts the backend's 2 s answer time
  wait_rec "__complete()" items 60
  holds "the kernel completes before the read" '[ "$(rec "__complete()")" = items ]'
  colors > "$WORK/before_c.txt"
  holds "a code row has syntax colors" 'syntax_colors "$WORK/before_c.txt" "hi4"'
  printf '<<<<<<< HEAD\n{ not a notebook\n' > "$WORK/nb.ipynb"
  cp "$WORK/nb.ipynb" "$WORK/bad.ipynb"
  k ":e!" Enter
  end=$((SECONDS + 10))
  while :; do
    last="$(screen | awk 'NF { l = $0 } END { print l }')"
    case "$last" in "jupynvim open failed"*) break ;; esac
    if [ "$SECONDS" -ge "$end" ]; then
      fail_later "the failed open never reached the last row within 10 s (last: '$last')"
      break
    fi
    sleep 0.2
  done
  sleep 1
  colors > "$WORK/after_c.txt"
  holds "the rows stay, color for color" 'same_rows "$WORK/before_c.txt" "$WORK/after_c.txt"'
  holds "the highlighter still runs" '[ "$(rec "__ts()")" = true ]'
  holds "the language clients stay" '[ "$(rec "__names()")" = "$clients" ]'
  holds "the kernel still completes" '[ "$(rec "__complete()")" = items ]'
  k ":w" Enter
  sleep 1
  screen > "$WORK/after.txt"
  holds ":w says the file was not read, on the last row" \
    'awk "NF { l = \$0 } END { print l }" "$WORK/after.txt" | grep -qF ":w! writes over it"'
  holds "in one row: no error header, nothing waits for Enter" \
    '! grep -qE "Error in BufWriteCmd|Press ENTER" "$WORK/after.txt"'
  holds ":w left the file" 'cmp -s "$WORK/nb.ipynb" "$WORK/bad.ipynb"'
  rm -f "$WORK/ts_on"
  reap_old_kernels
}

# Runs made while the restored notebook's kernel starts keep their order. The
# kernel start is slowed by 1.5 s (a sitecustomize.py on PYTHONPATH, so no
# plugin code is touched), so the notice says the kernel is restarting for a
# while; cell 1 defines what cell 2 prints, and a user runs them one after the
# other, 0.4 s apart. The runs are held for the kernel and sent together when
# it is ready; the backend takes them in the order they were made. Three
# crashes, one after the other, as a user whose backend keeps dying would see.
case_14() {
  local round counts one two end got
  mkdir -p "$WORK/site"
  printf 'import time\ntime.sleep(1.5)\n' > "$WORK/site/sitecustomize.py"
  begin
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  edit_cell 1 "; print('one')"
  edit_cell 2 "; print('got', a1 + 1)"
  k ":lua vim.env.PYTHONPATH = '$WORK/site'" Enter
  for round in 1 2 3; do
    # no output from an earlier round is left to be mistaken for this one's
    k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 1)" Enter
    k ":lua require('jupynvim').clear_cell_output(0)" Enter
    k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 2)" Enter
    k ":lua require('jupynvim').clear_cell_output(0)" Enter
    crash_backend
    wait_row1 "  jupynvim: backend restarted after a crash; restarting the kernel" 20 \
      || { screen > "$WORK/fail.txt"; head -n 4 "$WORK/fail.txt"; }
    # cell 1, then cell 2, 0.4 s apart, as typed
    tmux send-keys -t "$S" ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 1)" Enter
    sleep 0.2
    tmux send-keys -t "$S" ":JupynvimRunCell" Enter
    sleep 0.2
    tmux send-keys -t "$S" ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 2)" Enter
    sleep 0.2
    tmux send-keys -t "$S" ":JupynvimRunCell" Enter
    counts=""
    end=$((SECONDS + 40))
    while :; do
      got="$(rec "__x14()")"
      case "$got" in c1=*) counts="$got"; break ;; esac
      [ "$SECONDS" -ge "$end" ] && break
      sleep 0.3
    done
    [ -n "$counts" ] || fail_later "round $round: the two runs never both ended within 40 s (last: '$got')"
    one="$(printf '%s' "$counts" | sed -n 's/^c1=\([0-9a-z]*\) c2=.*/\1/p')"
    two="$(printf '%s' "$counts" | sed -n 's/^c1=.* c2=\([0-9a-z]*\)$/\1/p')"
    screen > "$WORK/x14.txt"
    holds "round $round: cell 1 ran before cell 2 (counts $counts)" \
      '[ -n "$one" ] && [ -n "$two" ] && [ "$one" -lt "$two" ] 2>/dev/null'
    holds "round $round: the screen shows cell 2's output, got 2" 'grep -qF "got 2" "$WORK/x14.txt"'
    holds "round $round: the screen shows no NameError" '! grep -qF "NameError" "$WORK/x14.txt"'
    wait_rec "$NB_EXPR.kernel_started" true 30
    # the next crash is a new one, not the third in a minute
    k ":lua require('jupynvim')._crash_log = {}" Enter
    reap_old_kernels
    : > "$WORK/kernels"
  done
}

# blocked_says NAME COMMAND [LINE]: COMMAND typed on a blocked notebook leaves
# LINE (the whole local line when not given) on the message row, in the warning
# color, with no hit-enter prompt on the screen, and opens no picker. The row
# is written over first, so the line read is this command's.
blocked_says() {
  local line="${3:-$BLOCKED_LINE}"
  k ":echo 'before $1'" Enter
  last_row_is "before $1" 10
  tmux send-keys -t "$S" "$2" Enter
  last_row_is "$line" 10
  colors | grep -aF "$line" | tail -n 1 > "$WORK/x15.ansi"
  holds "$1: the message row is the line, in the warning color" 'row1_color "$WORK/x15.ansi" "$line"'
  screen > "$WORK/x15.txt"
  holds "$1: no hit-enter prompt stands on the screen" '! grep -qF "Press ENTER" "$WORK/x15.txt"'
  holds "$1: no picker opens" '! grep -qF "Select kernel" "$WORK/x15.txt"'
}

# A notebook the guard blocked: its kernel is gone, and the keys a user tries
# next all say the same thing the same way.
case_15() {
  begin
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  learn_log
  crash_twice
  crash_to_guard
  guard_row 1
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 2)" Enter
  blocked_says "run" ":JupynvimRunCell"
  blocked_says "start" ":lua require('jupynvim').start_kernel(0)"
  blocked_says "pick" ":JupynvimKernel"
  reap_old_kernels
}

# past_prompt: a hit-enter prompt on the last rows is answered with Enter, so
# the keys after it reach the editor
past_prompt() {
  if screen | tail -n 3 | grep -qF "Press ENTER"; then k Enter; fi
  return 0
}

# case 16's remote notebook: the alias "fake" runs the backend binary itself
# (no ssh), so killing its pid is the backend dying; the guard stops at the
# first crash; with slurm set the alias counts as one in a Slurm job
cat >> "$WORK/init.lua" <<LUA
_G.__open_fake = function(slurm)
  local J = require("jupynvim")
  J.config.remote = J.config.remote or {}
  J.config.remote.fake = { host = "fake-host", transport_cmd = { "$BIN" } }
  J._crash_limit = 1
  if slurm then J._slurm_cache = { fake = "srun --jobid=1" } end
  J.open(vim.fn.getcwd() .. "/nb2.ipynb", { alias = "fake" })
end
_G.__fake_pid = function() return ((require("jupynvim").clients or {}).fake or {}).pid end
_G.__is_blocked = function()
  local nb = require("jupynvim.notebook").get(0)
  return nb ~= nil and nb.detached ~= nil and nb.detached.blocked == true
end
-- case 18's cell, set in the model and run; what it printed so far, whether its
-- notebook is shown or closed; the buffer of nb2.ipynb
local printing
_G.__printing_cell = function()
  local J, nb = require("jupynvim"), require("jupynvim.notebook").get(0)
  local CM = require("jupynvim.notebook.cellmode")
  printing = nb.cells[2]
  local r = CM.ranges(0)[2]
  vim.bo.modifiable = true
  vim.api.nvim_buf_set_lines(0, r.start, r.stop, false,
    { "import time", "for i in range(60):", "    print(i, flush=True)", "    time.sleep(0.25)" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
  vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
  J.run_cell(0, { advance = false })
end
_G.__printed = function()
  local n = 0
  for _, o in ipairs(printing and printing.outputs or {}) do
    local t = type(o.text) == "table" and table.concat(o.text) or tostring(o.text or "")
    n = n + #t
  end
  return n
end
local function closed() return vim.fn.bufnr("nb2.ipynb") end
_G.__closed_loaded = function() return vim.api.nvim_buf_is_loaded(closed()) end
_G.__closed_modified = function() return vim.bo[closed()].modified end
LUA

# remote_blocked SLURM: a notebook on the alias "fake" in a fresh 100 column
# session; its backend is killed, and a run, a kernel start and the picker each
# leave the short line on the message row. The Slurm round has the alias in a
# job before the kill.
remote_blocked() {
  local short="jupynvim: the fake backend is not running; :JupynvimRecover" pid label
  label="remote"
  [ "$1" = slurm ] && label="Slurm"
  begin 100
  : > "$WORK/kernels"
  k ":set showcmd" Enter
  wait_rec 'vim.o.showcmd' true 5
  wait_rec "$NB_EXPR.kernel_started" true 30
  cp "$WORK/nb.ipynb" "$WORK/nb2.ipynb"
  if [ "$1" = slurm ]; then k ":lua __open_fake(true)" Enter; else k ":lua __open_fake()" Enter; fi
  wait_rec '__fake_pid() ~= nil' true 30
  wait_rec "$NB_EXPR.kernel_started" true 30
  pid="$(rec '__fake_pid()')"
  case "$pid" in ''|*[!0-9]*) fail_later "$label: no pid for the fake backend ('$pid')"; return 1 ;; esac
  record_kernels "$WORK/kernels" "$pid"
  kill_backend "$pid"
  wait_rec '__is_blocked()' true 20
  sleep 1
  past_prompt
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 2)" Enter
  blocked_says "$label at 100 columns: run" ":JupynvimRunCell" "$short"
  blocked_says "$label at 100 columns: start" ":lua require('jupynvim').start_kernel(0)" "$short"
  blocked_says "$label at 100 columns: pick" ":JupynvimKernel" "$short"
  blocked_says "$label at 100 columns: :e!" ":e!" "$short"
  blocked_says "$label at 100 columns: open" ":JupynvimOpenRemote fake:nb3.ipynb" "$short"
  blocked_says "$label at 100 columns: grep" ":JupynvimGrep fake pattern" "$short"
  reap_old_kernels
}

# The blocked line at ordinary widths. With 'showcmd' on the last row has
# 12 columns less than the window, so the whole 66 cell local line fits from
# 78 columns and the short one (54 cells) from 66. Part 1 and 2: the local
# notebook at 80 and at 72 columns. Parts 3 and 4: a notebook on a remote
# alias at 100 columns, whose whole line is longer than the window, and the
# same in a Slurm job.
case_16() {
  local short="jupynvim: the backend is not running; :JupynvimRecover"
  begin 80
  : > "$WORK/kernels"
  k ":set showcmd" Enter
  wait_rec 'vim.o.showcmd' true 5
  wait_rec "$NB_EXPR.kernel_started" true 30
  learn_log
  crash_twice
  crash_to_guard
  past_prompt
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 2)" Enter
  blocked_says "80 columns: run" ":JupynvimRunCell"
  blocked_says "80 columns: start" ":lua require('jupynvim').start_kernel(0)"
  blocked_says "80 columns: pick" ":JupynvimKernel"
  set_cols 72
  blocked_says "72 columns: run" ":JupynvimRunCell" "$short"
  blocked_says "72 columns: start" ":lua require('jupynvim').start_kernel(0)" "$short"
  blocked_says "72 columns: pick" ":JupynvimKernel" "$short"
  blocked_says "72 columns: :e!" ":e!" "$short"
  blocked_says "72 columns: :JupynvimOpen" ":JupynvimOpen nb9.ipynb" "$short"
  blocked_says "72 columns: :edit" ":e nb8.ipynb" "$short"
  reap_old_kernels
  remote_blocked remote
  remote_blocked slurm
}

# The notice takes the palette's warn token: with warn set in the palette, the
# restored notice is painted in that color, not in WarningMsg's. The harness
# sets DiagnosticWarn, the token's source, to WarningMsg's color, so every other
# case reads the same color either way.
case_17() {
  begin
  : > "$WORK/kernels"
  k ":lua require('jupynvim.palette').setup({ warn = '#ff9e64' })" Enter
  wait_rec "$NB_EXPR.kernel_started" true 30
  crash_backend
  wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  wait_rec 'vim.api.nvim_get_hl(0, { name = "JupynvimRestartNotice" }).link' JupynvimPal_warn 10
  nv_sync
  tmux capture-pane -t "$S" -p -e > "$WORK/after17.ansi"
  holds "the notice is painted in the palette's warn color, 255;158;100" \
    'WANT_RGB="255 158 100" row1_color "$WORK/after17.ansi" "$RESTORED"'
  # with 'termguicolors' off the token, a gui color, would paint nothing: the
  # group goes to WarningMsg, whose cterm color shows, and back to the token
  # when it is on again
  k ":set notermguicolors" Enter
  wait_rec 'vim.api.nvim_get_hl(0, { name = "JupynvimRestartNotice" }).link' WarningMsg 10
  nv_sync
  tmux capture-pane -t "$S" -p -e > "$WORK/after17-cterm.ansi"
  holds "with termguicolors off the notice is painted in WarningMsg's cterm color, 93" \
    'WANT_SGR=93 row1_color "$WORK/after17-cterm.ansi" "$RESTORED"'
  k ":set termguicolors" Enter
  wait_rec 'vim.api.nvim_get_hl(0, { name = "JupynvimRestartNotice" }).link' JupynvimPal_warn 10
  nv_sync
  tmux capture-pane -t "$S" -p -e > "$WORK/after17-gui.ansi"
  holds "termguicolors on again paints the notice in the warn color, 255;158;100" \
    'WANT_RGB="255 158 100" row1_color "$WORK/after17-gui.ansi" "$RESTORED"'
  reap_old_kernels
}

# A cell prints on after its notebook was saved and closed with :bd!, and the
# user quits from the notebook they kept. The closed one holds nothing to write:
# no E37, no E162, no prompt, and it does not come back into the window.
case_18() {
  begin
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  record_kernels "$WORK/kernels" "$(rec 'require("jupynvim").client.pid')"
  cp "$WORK/nb.ipynb" "$WORK/nb2.ipynb"
  k ":JupynvimOpen nb2.ipynb" Enter
  wait_rec 'vim.fn.expand("%:t")' nb2.ipynb 10
  wait_rec "$NB_EXPR.kernel_started" true 30
  k ":lua __printing_cell()" Enter
  wait_rec '__printed() > 0' true 20
  k ":w" Enter
  nv_sync
  k ":b nb.ipynb" Enter
  wait_rec 'vim.fn.expand("%:t")' nb.ipynb 10
  k ":bd! nb2.ipynb" Enter
  wait_rec '__closed_loaded()' false 5
  local seen
  seen="$(rec '__printed()')"
  wait_rec "__printed() > $seen" true 10
  sleep 1
  holds "the closed notebook's buffer is not modified" '[ "$(rec "__closed_modified()")" = false ]'
  screen > "$WORK/x18-before.txt"
  k ":qa" Enter
  jnv_wait_nvim_exit 15 || fail_later "nvim did not quit within 15 s of :qa"
  screen > "$WORK/x18-after.txt"
  holds "no E37 or E162 on the screen" '! grep -qE "E37|E162" "$WORK/x18-after.txt"'
  holds "no hit-enter prompt on the screen" '! grep -qF "Press ENTER" "$WORK/x18-after.txt"'
  reap_old_kernels
}

# ---- case 19: lines that fit -----------------------------------------------
# A remote notebook in a Slurm job whose backend cannot start again (srun's
# error line, the job is gone), and the other lines of the editor's own, on a
# real screen. A line that names a way back is shown in the form that fits:
# the winbar's, per window (the exact forms are reference.md 12a's, computed
# by hand for the alias fake), and the message row's, with no hit-enter
# prompt. The failing respawn's reason is srun's own line.
SRUN_ERR="srun: error: Unable to confirm allocation for job 40962291: Invalid job id specified"
R108="jupynvim: the fake backend could not be restarted; :JupynvimUseJob fake <new jobid>, then :JupynvimRecover"
R78="jupynvim: fake not restarted; :JupynvimUseJob fake <jobid>, :JupynvimRecover"
R68="jupynvim: fake down; :JupynvimUseJob fake <jobid>, :JupynvimRecover"
S108="jupynvim: the fake backend could not be started; :JupynvimUseJob fake <new jobid> or :JupynvimConnect fake"
S68="jupynvim: fake did not start; :JupynvimUseJob fake <new jobid>"
C108="jupynvim: fake down, a copy was saved; :JupynvimConnect fake, then :JupynvimRecover, then :w"
C68="jupynvim: fake down, a copy was saved; :JupynvimRecover, then :w"
# two copies in one write: of the alias fake (a window wide enough for every
# form), and of fake and fakeb at 120 and 80 columns
CC_ONE="jupynvim: fake down, 2 copies were saved (paths in lua.log); :JupynvimConnect fake, then :JupynvimRecover, then :w"
CC_TWO108="jupynvim: fake, fakeb down, 2 copies were saved (paths in lua.log); :JupynvimRecover, then :w"
CC_TWO68="jupynvim: backends down, 2 copies saved; :JupynvimRecover, then :w"
# a write a failed :e! refuses, then a copy, in one write
UC108="jupynvim: the file on disk could not be read, and is not this notebook; :w! writes over it (+1 in lua.log)"
UC68="jupynvim: file on disk not read; :w! writes over it (+1 in lua.log)"
B58="jupynvim: the fake backend is not running; :JupynvimRecover"
STARTING54="jupynvim: kernel is still starting; run the cell again"
cat >> "$WORK/init.lua" <<LUA
-- case 19: a notebook on the alias fake, in a Slurm job, and the way to start
-- its backend again made to fail with srun's own error line
_G.__srun_profile = function(transport)
  local J = require("jupynvim")
  J.config.remote = J.config.remote or {}
  J.config.remote.fake = { host = "fake-host", transport_cmd = transport }
  J._binary_verified = J._binary_verified or {}
  J._binary_verified.fake = true
  J._slurm_cache = { fake = "srun --jobid=40962291 --overlap --unbuffered" }
end
_G.__srun_failing = { "/bin/sh", "-c", "echo '$SRUN_ERR' >&2; exit 1" }
_G.__open_srun = function()
  __srun_profile({ "$BIN" })
  require("jupynvim").open(vim.fn.getcwd() .. "/nb2.ipynb", { alias = "fake" })
end
_G.__srun_fails = function() require("jupynvim").config.remote.fake.transport_cmd = __srun_failing end
-- an open on the alias with no backend that starts and no notebook bound to it
_G.__open_srun_failing = function()
  __srun_profile(__srun_failing)
  require("jupynvim").open(vim.fn.getcwd() .. "/nb2.ipynb", { alias = "fake" })
end
-- a guard-tripped remote notebook (the first crash stops the restarts) with a
-- transport command, as a user of one has it
_G.__open_guarded = function()
  local J = require("jupynvim")
  J.config.remote = J.config.remote or {}
  J.config.remote.fake = { host = "fake-host", transport_cmd = { "$BIN" } }
  J._crash_limit = 1
  J.open(vim.fn.getcwd() .. "/nb2.ipynb", { alias = "fake" })
end
-- a fake ssh whose master is always up, so :JupynvimUseJob starts the backend
-- through the profile's transport and opens no terminal
_G.__fake_ssh_up = function()
  local bin = vim.fn.getcwd() .. "/fakebin"
  vim.fn.mkdir(bin, "p")
  vim.fn.writefile({ "#!/bin/sh", "exit 0" }, bin .. "/ssh")
  vim.fn.setfperm(bin .. "/ssh", "rwxr-xr-x")
  vim.env.PATH = bin .. ":" .. vim.env.PATH
end
_G.__use_job_profile = function()
  local J = require("jupynvim")
  J.config.remote = J.config.remote or {}
  J.config.remote.fake = { host = "fake-host", core_path = "$BIN", transport_cmd = { "/bin/sh", "-c", 'sleep 2; exec "\$@"', "sh", "$BIN" },
    slurm = "srun --partition=GPU-shared --time=01:00:00 --gres=gpu:v100-32:1 --ntasks=1" }
  J._binary_verified = J._binary_verified or {}
  J._binary_verified.fake = true
  J._slurm_cache = {}
end
-- part 8: the editor cannot build the notebook to restore it
_G.__restore_raises = function()
  __nb().to_model = function()
    error("model is not built for a reason that is long enough to need the cut of the reason at this width", 0)
  end
end
-- part 9: the filter a config puts around vim.notify, passing every line on
-- to Neovim's own, which it keeps in a local or in a global; or Neovim's own
-- put on the loop's next turn
local filtered
_G.__filter_notify = function(how)
  local notify = vim.notify
  if how == "scheduled" then
    filtered = vim.schedule_wrap(notify)
  elseif how == "global" then
    _G.__nvim_notify = notify
    filtered = function(msg, ...)
      if tostring(msg):match("offset_encodings") then return end
      __nvim_notify(msg, ...)
    end
  else
    filtered = function(msg, ...)
      if tostring(msg):match("offset_encodings") then return end
      notify(msg, ...)
    end
  end
  vim.notify = filtered
end
_G.__notify_filtered = function() return filtered ~= nil and vim.notify == filtered end
-- part 10: a remote notebook on an alias of its own, as __open_guarded opens
-- nb2.ipynb on fake; the backend of an alias; the remote notebooks that are
-- blocked
_G.__open_guarded_as = function(name, alias)
  local J = require("jupynvim")
  J.config.remote = J.config.remote or {}
  J.config.remote[alias] = { host = alias .. "-host", transport_cmd = { "$BIN" } }
  J._crash_limit = 1
  J.open(vim.fn.getcwd() .. "/" .. name, { alias = alias })
end
_G.__pid_of = function(alias) return ((require("jupynvim").clients or {})[alias] or {}).pid end
_G.__blocked_remote = function()
  local n = 0
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local nb = require("jupynvim.notebook").get(b)
    if nb and nb.alias and nb.detached and nb.detached.blocked then n = n + 1 end
  end
  return n
end
-- part 10: the changed buffers :wa writes
_G.__wa_pending = function()
  local n = 0
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].modified and vim.api.nvim_buf_get_name(b) ~= "" then n = n + 1 end
  end
  return n
end
_G.__starting_run = function()
  -- a kernel that was stopped, and a start the user is told is still on its
  -- way, begun while the run was on its way: a run asked for during a start
  -- waits for it and is not refused (v0.5.0 w2-fastopen), so the start begins
  -- as the run's execute goes out, and the backend's refusal finds it in flight
  local nb = require("jupynvim.notebook").get(0)
  local cl = require("jupynvim")._nb_client(nb)
  local own = rawget(cl, "call")
  local real = cl.call
  cl.call = function(self, method, params, cb, ...)
    if method == "execute" then
      cl.call = own
      nb.kernel_starting = true
    end
    return real(self, method, params, cb, ...)
  end
end
-- part 11: a remote notebook whose transport exits with a code once its
-- backend is killed (255 as ssh does when the session goes; 253 as srun does
-- for a step out of memory, on a Slurm alias), and a next backend that takes
-- a few seconds to answer; a backend with no notebook on an alias whose name
-- is long
_G.__open_exiting = function(code)
  local J = require("jupynvim")
  J.config.remote = J.config.remote or {}
  J.config.remote.fake = { host = "fake-host", transport_cmd = { "/bin/sh", "-c", '"\$@"; exit ' .. code, "sh", "$BIN" } }
  J._binary_verified = J._binary_verified or {}
  J._binary_verified.fake = true
  J._slurm_cache = code == 253 and { fake = "srun --jobid=40962291 --overlap --unbuffered" } or {}
  J.open(vim.fn.getcwd() .. "/nb2.ipynb", { alias = "fake" })
end
_G.__core_of = function(alias)
  local cl = (require("jupynvim").clients or {})[alias]
  return cl and cl.heard and cl.info and tonumber(cl.info.pid) or nil
end
_G.__slow_respawn = function()
  require("jupynvim").config.remote.fake.transport_cmd = { "/bin/sh", "-c", 'sleep 8; exec "\$@"', "sh", "$BIN" }
end
_G.__restored = function()
  local nb = __nb()
  return nb ~= nil and nb.notice ~= nil and nb.notice.kind == "restored"
end
_G.__start_long_alias = function()
  local J = require("jupynvim")
  local A = "bridges2-gpu-shared"
  J.config.remote = J.config.remote or {}
  J.config.remote[A] = { host = "fake-host", transport_cmd = { "/bin/sh", "-c", '"\$@"; exit 255', "sh", "$BIN" } }
  J._binary_verified = J._binary_verified or {}
  J._binary_verified[A] = true
  J.client_for(A)
end
LUA

# lines_fit FILE CELLS: no line of FILE that starts with "jupynvim: " is wider
# than CELLS screen cells (wide characters count two)
lines_fit() {
  python3 -I - "$1" "$2" <<'PY'
import sys, unicodedata
def width(s): return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in s)
room = int(sys.argv[2])
bad = [l for l in open(sys.argv[1], encoding="utf-8").read().splitlines() if l.startswith("jupynvim: ") and width(l) > room]
for l in bad: print("too wide: " + l)
sys.exit(1 if bad else 0)
PY
}
# fit_last NAME LINE [nocolor]: the message row reads LINE (in the warning color
# unless nocolor) and no hit-enter prompt stands on the screen
fit_last() {
  local line="$2"
  if ! last_row_is "$line" 10; then
    screen | tail -n 6 | sed 's/^/  screen: /' >&2
    return 0
  fi
  if [ "${3:-}" != nocolor ]; then
    colors | grep -aF "$line" | tail -n 1 > "$WORK/x19.ansi"
    holds "$1: the message row is the line, in the warning color" 'row1_color "$WORK/x19.ansi" "$line"'
  fi
  screen > "$WORK/x19.txt"
  holds "$1: no hit-enter prompt stands on the screen" '! grep -qF "Press ENTER" "$WORK/x19.txt"'
}
# fit_held NAME LINE [nocolor]: the held row (the last non-empty row, a notice's
# line at its right edge) ends with LINE (in the warning color unless nocolor)
# and no hit-enter prompt stands on the screen
fit_held() {
  local line="$2"
  if ! last_row_ends "$line" 10; then
    screen | tail -n 6 | sed 's/^/  screen: /' >&2
    return 0
  fi
  if [ "${3:-}" != nocolor ]; then
    colors | grep -aF "$line" | tail -n 1 > "$WORK/x19.ansi"
    holds "$1: the held row has the line, in the warning color" 'row1_color "$WORK/x19.ansi" "$line"'
  fi
  screen > "$WORK/x19.txt"
  holds "$1: no hit-enter prompt stands on the screen" '! grep -qF "Press ENTER" "$WORK/x19.txt"'
}
# the row of a screen capture on stdin right above its last non-empty row,
# trailing blanks cut
above_last() { awk '{ r[NR] = $0 } NF { l = NR } END { if (l > 1) print r[l - 1] }' | sed 's/[[:space:]]*$//'; }
# the last two rows of a screen capture on stdin up to its last non-empty row
last_two() { awk '{ r[NR] = $0 } NF { l = NR } END { if (l > 1) print r[l - 1]; print r[l] }'; }
# held_last NAME LINE: the line waits for a key under Neovim's own prompt.
# Within 40 s the last row reads "Press ENTER or type command to continue";
# the row above it is LINE, in the warning color unless WANT_RGB says another,
# and 3 s later both rows read the same. Answers 1 when the prompt never came
# (nothing is there to answer), else 0.
HIT_ENTER="Press ENTER or type command to continue"
held_last() {
  local name="$1" line="$2" end=$((SECONDS + 40)) last=""
  while :; do
    last="$(screen | last_nonempty)"
    [ "$last" = "$HIT_ENTER" ] && break
    if [ "$SECONDS" -ge "$end" ]; then
      fail_later "$name: the last screen row never read '$HIT_ENTER' within 40 s (last: '$last')"
      screen | tail -n 6 | sed 's/^/  screen: /' >&2
      return 1
    fi
    sleep 0.2
  done
  screen > "$WORK/h20.txt"
  holds "$name: the line stands right above Neovim's prompt" '[ "$(above_last < "$WORK/h20.txt")" = "$line" ]'
  colors | grep -aF "$line" | tail -n 1 > "$WORK/h20.ansi"
  holds "$name: the line is in the color it was said in" 'row1_color "$WORK/h20.ansi" "$line"'
  sleep 3
  screen > "$WORK/h20b.txt"
  holds "$name: 3 s later the line and the prompt still stand" '[ "$(last_two < "$WORK/h20b.txt")" = "$(last_two < "$WORK/h20.txt")" ]'
  return 0
}
# row1_is NAME LINE: the first row is the line, two blanks before it, in the warning color
row1_is() {
  local line="$2"
  wait_row1 "  $line" 20 || { screen > "$WORK/fail.txt"; head -n 3 "$WORK/fail.txt"; }
  colors | head -n 1 > "$WORK/r19.ansi"
  holds "$1: the first row is the line, in the warning color" 'row1_color "$WORK/r19.ansi" "$line"'
}
# no_prompt NAME: no hit-enter prompt on the screen
no_prompt() {
  screen > "$WORK/x19.txt"
  holds "$1: no hit-enter prompt stands on the screen" '! grep -qF "Press ENTER" "$WORK/x19.txt"'
}
# srun_open: the notebook on the alias fake, in a Slurm job, with its kernel up,
# and the way to start another backend made to fail; srun_kill kills its backend
# and types nothing after it, so the screen is read as the failure left it
srun_open() {
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  cp "$WORK/nb.ipynb" "$WORK/nb2.ipynb"
  k ":lua __open_srun()" Enter
  wait_rec '__fake_pid() ~= nil' true 30
  wait_rec "$NB_EXPR.kernel_started" true 30
  SRUN_PID="$(rec '__fake_pid()')"
  case "$SRUN_PID" in ''|*[!0-9]*) fail_later "no pid for the fake backend ('$SRUN_PID')"; return 1 ;; esac
  record_kernels "$WORK/kernels" "$SRUN_PID"
  k ":lua __srun_fails()" Enter
}
srun_kill() { kill_backend "$SRUN_PID"; }
# srun_blocked: both, and the notebook is blocked
srun_blocked() {
  srun_open && srun_kill
  wait_rec '__is_blocked()' true 20
  sleep 1
}
# the same for a guard-tripped notebook with a transport command
guarded_blocked() {
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  cp "$WORK/nb.ipynb" "$WORK/nb2.ipynb"
  k ":lua __open_guarded()" Enter
  wait_rec '__fake_pid() ~= nil' true 30
  wait_rec "$NB_EXPR.kernel_started" true 30
  SRUN_PID="$(rec '__fake_pid()')"
  record_kernels "$WORK/kernels" "$SRUN_PID"
  kill_backend "$SRUN_PID"
  wait_rec '__is_blocked()' true 20
  sleep 1
}

# Parts 1 and 2: a failed respawn at 120 columns, the winbar and the message row,
# then the editor resized to 80 and :JupynvimRecover failing again.
c19_part1() {
  begin 120
  k ":set showcmd" Enter
  wait_rec 'vim.o.showcmd' true 5
  srun_open && srun_kill
  row1_is "120 columns" "$R108"
  fit_last "120 columns" "$R108"
  wait_rec '__is_blocked()' true 20
  holds "120 columns: the notice stays the whole text" \
    '[ "$(rec "__nb().notice.text:find(\"if its job ended\", 1, true) ~= nil")" = true ]'
  set_cols 80
  row1_is "80 columns" "$R78"
  no_prompt "80 columns"
  # the failed respawn again, typed, at 80 columns: the line fits the message row
  k ":JupynvimRecover" Enter
  fit_last "80 columns, :JupynvimRecover fails again" "$R68"
  row1_is "80 columns, after :JupynvimRecover" "$R78"
  reap_old_kernels
}

# Part 7: a window narrowed by a split (Neovim's own WinResized), and a tab
# page that was not shown while the editor was resized (TabEnter).
c19_part7() {
  begin 120
  k ":set showcmd showtabline=0" Enter
  wait_rec 'vim.o.showcmd' true 5
  srun_blocked
  row1_is "before the split" "$R108"
  split_nb 72
  WINW=72 wait_row1 "  $R68" 20 || { screen > "$WORK/fail.txt"; head -n 3 "$WORK/fail.txt"; }
  holds "a split that narrows the window to 72 cells: its first row is the 67 cell form" \
    '[ "$(row1 | cut -c1-72 | sed "s/[[:space:]]*\$//")" = "  $R68" ]'
  k ":wincmd l" Enter
  k ":close" Enter
  wait_rec '#vim.api.nvim_tabpage_list_wins(0)' 1 10
  k ":tabnew" Enter
  wait_rec '#vim.api.nvim_list_tabpages()' 2 10
  set_cols 90
  k ":tabprevious" Enter
  wait_rec '#vim.api.nvim_list_tabpages() == 2 and vim.api.nvim_win_get_width(0)' 90 10
  row1_is "back in the tab page, the editor 90 columns wide" "$R78"
  reap_old_kernels
}

# Part 3: a remote open through the failing transport with no notebook bound
# to the alias: one line, in the form that fits, at 120 and 80 columns.
c19_part3() {
  local cols
  for cols in 120 80; do
    begin "$cols"
    k ":set showcmd" Enter
    wait_rec 'vim.o.showcmd' true 5
    : > "$WORK/kernels"
    wait_rec "$NB_EXPR.kernel_started" true 30
    cp "$WORK/nb.ipynb" "$WORK/nb2.ipynb"
    k ":lua __open_srun_failing()" Enter
    if [ "$cols" = 120 ]; then fit_held "$cols columns, a start that failed" "$S108"; else fit_held "$cols columns, a start that failed" "$S68"; fi
    messages_of
    # a notice is in the messages as the line shown and, once, as the whole line
    if [ "$cols" = 120 ]; then SHOWN="$S108"; else SHOWN="$S68"; fi
    holds "$cols columns, a start that failed: the messages hold the whole line once and the line shown once, and no other" \
      '[ "$(grep -cF -- "jupynvim: the fake backend could not be started (code=1" "$WORK/msgs.txt")" -eq 1 ] && [ "$(grep -cxF -- "$SHOWN" "$WORK/msgs.txt")" -eq 1 ] && [ "$(grep -cE "fake (did not start|backend could not be started)" "$WORK/msgs.txt")" -eq 2 ]'
    reap_old_kernels
  done
}

# Part 4: the copy line of a remote notebook the guard blocked, at 120 and 80
# columns, from a :w typed.
c19_part4() {
  local cols
  for cols in 120 80; do
    begin "$cols"
    k ":set showcmd" Enter
    wait_rec 'vim.o.showcmd' true 5
    guarded_blocked
    past_prompt
    k ":w" Enter
    if [ "$cols" = 120 ]; then fit_last "$cols columns, a copy" "$C108" nocolor; else fit_last "$cols columns, a copy" "$C68" nocolor; fi
    messages_of
    holds "$cols columns, a copy: the whole line, with the path, is in the Lua log" \
      'grep -qF "jupynvim: the fake backend is not running, so the notebook was saved to " "$(rec "__lualog()")"'
    reap_old_kernels
  done
}

# Part 5: part 1 at 'cmdheight' 0.
c19_part5() {
  begin 120
  k ":set showcmd cmdheight=0" Enter
  wait_rec 'vim.o.cmdheight' 0 5
  srun_blocked
  row1_is "'cmdheight' 0, 120 columns" "$R108"
  no_prompt "'cmdheight' 0, 120 columns"
  messages_of
  holds "'cmdheight' 0: the messages hold the 108 line, once" \
    '[ "$(grep -cF "$R108" "$WORK/msgs.txt")" -eq 1 ]'
  set_cols 80
  row1_is "'cmdheight' 0, 80 columns" "$R78"
  no_prompt "'cmdheight' 0, 80 columns"
  reap_old_kernels
}

# Part 6: the other lines a key reaches, at 80 columns: :e! and an open on a
# blocked alias, a run while the kernel is still starting, :JupynvimUseJob.
c19_part6() {
  begin 80
  k ":set showcmd" Enter
  wait_rec 'vim.o.showcmd' true 5
  srun_blocked
  past_prompt
  k ":echo 'before e'" Enter
  last_row_is "before e" 10
  tmux send-keys -t "$S" ":e!" Enter
  fit_last "80 columns, :e! on a blocked notebook" "$B58"
  k ":echo 'before open'" Enter
  last_row_is "before open" 10
  tmux send-keys -t "$S" ":JupynvimOpenRemote fake:nb3.ipynb" Enter
  fit_last "80 columns, an open on a blocked alias" "$B58"
  k ":b nb.ipynb" Enter
  wait_rec 'vim.fn.expand("%:t")' nb.ipynb 10
  wait_rec "$NB_EXPR.kernel_started" true 30
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 2)" Enter
  k ":lua require('jupynvim').stop_kernel(0)" Enter
  wait_rec "$NB_EXPR.kernel_started" false 15
  k ":lua __starting_run()" Enter
  k ":echo 'before run'" Enter
  last_row_is "before run" 10
  tmux send-keys -t "$S" ":JupynvimRunCell" Enter
  fit_last "80 columns, a run while the kernel is still starting" "$STARTING54"
  k ":lua __fake_ssh_up(); __use_job_profile()" Enter
  k ":echo 'before use job'" Enter
  last_row_is "before use job" 10
  tmux send-keys -t "$S" ":JupynvimUseJob fake" Enter
  sleep 4
  # the screen as the lines left it, before anything is pressed
  no_prompt "80 columns, :JupynvimUseJob"
  past_prompt
  messages_of
  # a notice is in the messages as the form shown and as its whole line; the
  # whole lines are the two the profile's slurm command makes
  USEJOB_W1="jupynvim: starting the fake backend with the profile's slurm command (srun --partition=GPU-shared --time=01:00:00 --gres=gpu:v100-32:1 --ntasks=1)"
  USEJOB_W2="jupynvim: fake -> the profile's slurm command (srun --partition=GPU-shared --time=01:00:00 --gres=gpu:v100-32:1 --ntasks=1)"
  holds "80 columns, :JupynvimUseJob: the messages hold each whole line once" \
    '[ "$(grep -cxF -- "$USEJOB_W1" "$WORK/msgs.txt")" -eq 1 ] && [ "$(grep -cxF -- "$USEJOB_W2" "$WORK/msgs.txt")" -eq 1 ]'
  grep -vxF -e "$USEJOB_W1" -e "$USEJOB_W2" "$WORK/msgs.txt" > "$WORK/msgs_shown.txt"
  holds "80 columns, :JupynvimUseJob: every other line of the editor's own in the messages fits 68 cells" \
    'lines_fit "$WORK/msgs_shown.txt" 68'
  holds "80 columns, :JupynvimUseJob: its lines are in the messages" 'grep -qF "jupynvim: fake -> the profile" "$WORK/msgs.txt"'
  holds "80 columns, :JupynvimUseJob: the line of the start, with no form that fits, is cut to the room, with no ..." \
    'grep -qxF "jupynvim: starting with the profile'"'"'s slurm command (srun --partitio" "$WORK/msgs.txt" && ! grep -qF "..." "$WORK/msgs_shown.txt"'
  reap_old_kernels
}

# Part 8: a restore that raises in the editor (the local backend), at 120 and
# 80 columns: the winbar and the message row are the forms that fit, and no
# prompt stands.
RR118="jupynvim: this notebook could not be restored (model is not built fo...). :JupynvimRecover tries again; :w still saves"
RR108="jupynvim: this notebook could not be restored. :JupynvimRecover tries again; :w still saves"
RR78="jupynvim: this notebook could not be restored; :JupynvimRecover"
c19_part8() {
  local cols
  for cols in 120 80; do
    begin "$cols"
    k ":set showcmd" Enter
    wait_rec 'vim.o.showcmd' true 5
    : > "$WORK/kernels"
    wait_rec "$NB_EXPR.kernel_started" true 30
    k ":lua __restore_raises()" Enter
    crash_backend
    if [ "$cols" = 120 ]; then
      row1_is "$cols columns, a restore that raised" "$RR118"
      fit_last "$cols columns, a restore that raised" "$RR108"
    else
      row1_is "$cols columns, a restore that raised" "$RR78"
      fit_last "$cols columns, a restore that raised" "$RR78"
    fi
    wait_rec '__is_blocked()' true 20
    messages_of
    holds "$cols columns, a restore that raised: the whole line is in the Lua log" \
      'grep -qF "jupynvim: this notebook could not be restored (model is not built for a reason" "$(rec "__lualog()")"'
    reap_old_kernels
  done
}

# Part 9: a filter the config puts around vim.notify (it passes every line on
# to Neovim's own, held in a local of the config, then in a global), and
# vim.schedule_wrap(vim.notify), which shows a line after the call: the lines
# are fitted as without them, at 80 columns, after a failed respawn with
# nothing typed and after :e! on the blocked notebook.
c19_part9() {
  local how
  for how in local global scheduled; do
    begin 80
    k ":set showcmd" Enter
    wait_rec 'vim.o.showcmd' true 5
    k ":lua __filter_notify('$how')" Enter
    wait_rec '__notify_filtered()' true 5
    srun_open && srun_kill
    row1_is "a filter around vim.notify ($how)" "$R78"
    fit_last "a filter around vim.notify ($how), a failed respawn" "$R68"
    wait_rec '__is_blocked()' true 20
    k ":echo 'before e'" Enter
    last_row_is "before e" 10
    tmux send-keys -t "$S" ":e!" Enter
    fit_last "a filter around vim.notify ($how), :e! on a blocked notebook" "$B58"
    holds "a filter around vim.notify ($how): the filter is still in place" '[ "$(rec "__notify_filtered()")" = true ]'
    reap_old_kernels
  done
}

# two_remote COLS A B: a window COLS wide with nb2.ipynb on the alias A and
# nb4.ipynb on the alias B, both backends killed (one backend when A is B),
# both notebooks blocked by the guard and changed; WA_LOG is the Lua log and
# WA_LOG0 the lines it has then
two_remote() {
  local a=$2 b=$3 pa pb
  begin "$1"
  k ":set showcmd" Enter
  wait_rec 'vim.o.showcmd' true 5
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  cp "$WORK/nb.ipynb" "$WORK/nb2.ipynb"; cp "$WORK/nb.ipynb" "$WORK/nb4.ipynb"
  k ":lua __open_guarded_as('nb2.ipynb', '$a')" Enter
  wait_rec 'vim.fn.expand("%:t")' nb2.ipynb 10
  wait_rec "__pid_of('$a') ~= nil" true 30
  wait_rec "$NB_EXPR.kernel_started" true 30
  k ":lua __open_guarded_as('nb4.ipynb', '$b')" Enter
  wait_rec 'vim.fn.expand("%:t")' nb4.ipynb 10
  wait_rec "__pid_of('$b') ~= nil" true 30
  wait_rec "$NB_EXPR.kernel_started" true 30
  pa="$(rec "__pid_of('$a')")"; pb="$(rec "__pid_of('$b')")"
  case "$pa$pb" in ''|*[!0-9]*) fail_later "no pid for the backends of $a and $b ('$pa', '$pb')"; return 1 ;; esac
  record_kernels "$WORK/kernels" "$pa"
  kill_backend "$pa"
  if [ "$pa" != "$pb" ]; then
    record_kernels "$WORK/kernels" "$pb"
    kill_backend "$pb"
  fi
  wait_rec '__blocked_remote()' 2 20
  sleep 1
  past_prompt
  edit_cell 2 "  # remote edit b"
  k ":b nb2.ipynb" Enter
  wait_rec 'vim.fn.expand("%:t")' nb2.ipynb 10
  edit_cell 2 "  # remote edit a"
  wait_rec '__wa_pending()' 2 10
  WA_LOG="$(rec "__lualog()")"
  WA_LOG0="$(wc -l < "$WA_LOG" | tr -d ' ')"
  k ":echo 'before wa'" Enter
  last_row_is "before wa" 10
}
# wa_two NAME LINE: :wa after two_remote shows LINE alone, with no prompt, and
# the Lua log has the whole line of each copy
wa_two() {
  tmux send-keys -t "$S" ":wa" Enter
  fit_last "$1" "$2" nocolor
  screen > "$WORK/x19wa.txt"
  holds "$1: no header of an autocommand error on the screen" '! grep -qF "BufWriteCmd Autocommands" "$WORK/x19wa.txt"'
  messages_of
  holds "$1: one line about the copies in the messages" \
    '[ "$(grep -cE "^jupynvim: .*cop(y|ies) " "$WORK/msgs.txt")" -eq 1 ]'
  holds "$1: the whole line of each copy, with its path, is in the Lua log" \
    '[ "$(tail -n +$((WA_LOG0 + 1)) "$WA_LOG" | grep -cE "so the notebook was saved to .*_nb[24]\.ipynb\. ")" -eq 2 ]'
  reap_old_kernels
}

# Part 10: :wa with the remote notebook the guard blocked (a lower buffer
# number) and a local notebook after it whose save waits for its backend, at
# 120 and 80 columns: the copy line is shown after the write, with no header
# of an autocommand and no prompt, and the local notebook is saved. Then two
# remote notebooks whose copies one write saves: one line for both.
c19_part10() {
  local cols
  for cols in 120 80; do
    begin "$cols"
    k ":set showcmd" Enter
    wait_rec 'vim.o.showcmd' true 5
    guarded_blocked
    past_prompt
    edit_cell 2 "  # remote edit"
    cp "$WORK/nb.ipynb" "$WORK/nb3.ipynb"
    k ":e nb3.ipynb" Enter
    wait_rec 'vim.fn.expand("%:t")' nb3.ipynb 10
    wait_rec "$NB_EXPR.kernel_started" true 30
    edit_cell 2 "  # local edit"
    wait_rec '__wa_pending()' 2 10
    k ":echo 'before wa'" Enter
    last_row_is "before wa" 10
    tmux send-keys -t "$S" ":wa" Enter
    if [ "$cols" = 120 ]; then fit_last "$cols columns, :wa" "$C108" nocolor; else fit_last "$cols columns, :wa" "$C68" nocolor; fi
    screen > "$WORK/x19wa.txt"
    holds "$cols columns, :wa: no header of an autocommand error on the screen" \
      '! grep -qF "BufWriteCmd Autocommands" "$WORK/x19wa.txt"'
    messages_of
    holds "$cols columns, :wa: no header of an autocommand error in the messages" \
      '! grep -qF "Error in BufWriteCmd" "$WORK/msgs.txt"'
    holds "$cols columns, :wa: the copy line is in the messages once" \
      '[ "$(grep -cE "^jupynvim: fake down, a copy was saved" "$WORK/msgs.txt")" -eq 1 ]'
    holds "$cols columns, :wa: the local notebook was saved" 'grep -qF "local edit" "$WORK/nb3.ipynb"'
    reap_old_kernels
  done
  # two notebooks of one alias, in a window wide enough for the form that
  # names each copy's path (the two lines differ there)
  two_remote 400 fake fake
  wa_two "400 columns, :wa of two notebooks of one alias" "$CC_ONE"
  # notebooks on two aliases
  for cols in 120 80; do
    two_remote "$cols" fake fakeb
    if [ "$cols" = 120 ]; then
      wa_two "$cols columns, :wa of notebooks on two aliases" "$CC_TWO108"
    else
      wa_two "$cols columns, :wa of notebooks on two aliases" "$CC_TWO68"
    fi
  done
  # two kinds of line in one write: the local notebook (the lower buffer
  # number) is one a failed :e! left unread, the remote one saves a copy
  for cols in 120 80; do
    begin "$cols"
    k ":set showcmd" Enter
    wait_rec 'vim.o.showcmd' true 5
    guarded_blocked
    past_prompt
    edit_cell 2 "  # remote edit"
    k ":b nb.ipynb" Enter
    wait_rec 'vim.fn.expand("%:t")' nb.ipynb 10
    edit_cell 2 "  # unread edit"
    k ":lua __nb().unread_file = true" Enter
    wait_rec '__nb().unread_file == true and __wa_pending()' 2 10
    k ":echo 'before wa'" Enter
    last_row_is "before wa" 10
    tmux send-keys -t "$S" ":wa" Enter
    if [ "$cols" = 120 ]; then
      fit_last "$cols columns, :wa of a refused write and a copy" "$UC108" nocolor
    else
      fit_last "$cols columns, :wa of a refused write and a copy" "$UC68" nocolor
    fi
    messages_of
    holds "$cols columns, :wa of a refused write and a copy: one line about them in the messages" \
      '[ "$(grep -cE "^jupynvim: (the file on disk|file on disk|fake down)" "$WORK/msgs.txt")" -eq 1 ]'
    holds "$cols columns, :wa of a refused write and a copy: both whole lines are in the Lua log" \
      'grep -qF "jupynvim: the file on disk could not be read, and is not this notebook; :w! writes over it" "$(rec "__lualog()")" && grep -qF "so the notebook was saved to " "$(rec "__lualog()")"'
    reap_old_kernels
  done
}

# Part 11: the lines an exit of a remote backend shows, at 80 columns. The
# restart line of a lost session (the transport exits 255, as ssh does when the
# session goes) and of a Slurm step out of memory (srun's 253) keeps its reason
# on the winbar and drops the note on the edits; the next backend takes a few
# seconds to answer, so the line stands meanwhile. An exit with no notebook
# open, on an alias with a long name, is said in the message row, fitted, with
# no hit-enter prompt.
X255="jupynvim: backend exited (session or connection lost); restarting it"
X253="jupynvim: backend exited (out of memory (SIGKILL)); restarting it"
XNONE="jupynvim-core (bridges2-gpu-shared) exited (session or connectio...)"
c19_part11() {
  local code line core
  for code in 255 253; do
    if [ "$code" = 255 ]; then line="$X255"; else line="$X253"; fi
    begin 80
    : > "$WORK/kernels"
    wait_rec "$NB_EXPR.kernel_started" true 30
    cp "$WORK/nb.ipynb" "$WORK/nb2.ipynb"
    k ":lua __open_exiting($code)" Enter
    wait_rec '__core_of("fake") ~= nil' true 30
    wait_rec "$NB_EXPR.kernel_started" true 30
    core="$(rec '__core_of("fake")')"
    case "$core" in ''|*[!0-9]*) fail_later "no pid for the fake backend ('$core')"; continue ;; esac
    record_kernels "$WORK/kernels" "$core"
    k ":lua __slow_respawn()" Enter
    nv_sync
    kill_backend "$core"
    row1_is "80 columns, a remote exit of $code" "$line"
    no_prompt "80 columns, a remote exit of $code"
    wait_rec '__restored()' true 60
    reap_old_kernels
  done
  begin 80
  k ":set showcmd" Enter
  wait_rec 'vim.o.showcmd' true 5
  k ":lua __start_long_alias()" Enter
  wait_rec '__core_of("bridges2-gpu-shared") ~= nil' true 30
  core="$(rec '__core_of("bridges2-gpu-shared")')"
  case "$core" in ''|*[!0-9]*) fail_later "no pid for the backend of bridges2-gpu-shared ('$core')"; return 0 ;; esac
  kill_backend "$core"
  fit_held "80 columns, an exit with no notebook open" "$XNONE"
}

# JNV_SCREEN_PARTS="4 7" runs only those parts of case 19 (all of them when unset)
case_19() {
  local p parts="${JNV_SCREEN_PARTS:-1 3 4 5 6 7 8 9 10 11}"
  for p in $parts; do "c19_part$p"; done
}

# Case 20: a failed write stops the rest of the typed line (#43). The notebook
# is guard-tripped with a transport command (the copy is made and the buffer
# stays modified); the editor is edited, then `LINE` is typed. The editor runs
# on (the notebook still in its window with [+], the copy line on the last row
# in the error color, no hit-enter prompt) and answers a command afterwards.
EC20="247 118 142"
# the copy line at 100 columns (88 cells of message area): the form that names the log for the path
C20="jupynvim: fake down, a copy was saved (path in lua.log); :JupynvimRecover, then :w"
c20_stopped() {   # c20_stopped NAME LINE
  local name="$1" line="$2"
  past_prompt
  tmux send-keys -t "$S" "$line" Enter
  WANT_RGB="$EC20" fit_last "$name" "$C20"
  screen > "$WORK/x20.txt"
  holds "$name: the notebook is in its window, modified" 'grep -qE "nb2\.ipynb \[\+" "$WORK/x20.txt"'
  holds "$name: the window shows the notebook's edited cell" 'grep -qF "remote edit" "$WORK/x20.txt"'
  wait_rec 'vim.fn.expand("%:t")' nb2.ipynb 10
  holds "$name: the editor runs on, the notebook is still modified" '[ "$(rec "vim.bo.modified")" = true ]'
  holds "$name: the edit is still in the buffer" '[ "$(rec "__has_text(\"remote edit\")")" = true ]'
}
c20_blocked() {   # a guard-tripped notebook, edited, at 100 columns
  begin 100
  k ":set showcmd" Enter
  wait_rec 'vim.o.showcmd' true 5
  k ":lua vim.api.nvim_set_hl(0, 'ErrorMsg', { fg = '#f7768e' })" Enter
  guarded_blocked
  past_prompt
  edit_cell 2 "  # remote edit"
  wait_rec 'vim.bo.modified' true 5
}
c20_part1() {
  c20_blocked
  c20_stopped "100 columns, :w | q!" ":w | q!"
  reap_old_kernels
}
c20_part4() {
  local line
  for line in ":wq" ":x"; do
    c20_blocked
    c20_stopped "100 columns, $line" "$line"
    reap_old_kernels
  done
}
# Part 6: a write nothing typed drives (an autosave timer, a nested autosave
# on FocusLost) fails like any other and says its copy line, and interrupts
# nothing: the callback's pcall answers true, no interrupt text is on the
# screen, the editor answers.
c20_part6() {
  c20_blocked
  past_prompt
  k ":lua _G.jnv_t = nil; vim.defer_fn(function() _G.jnv_t = tostring((pcall(vim.cmd, 'silent! write'))) end, 300)" Enter
  # the copy line first: a command typed after it takes the last row
  WANT_RGB="$EC20" fit_last "100 columns, an autosave timer" "$C20"
  screen > "$WORK/x20.txt"
  holds "an autosave timer: no interrupt or error text on the screen" '! grep -qiE "interrupt|Error executing|Error in" "$WORK/x20.txt"'
  wait_rec '_G.jnv_t' 'true' 15
  holds "an autosave timer: the notebook is still modified, with its edit" '[ "$(rec "vim.bo.modified")" = true ] && [ "$(rec "__has_text(\"remote edit\")")" = true ]'
  k ":lua vim.api.nvim_create_autocmd('FocusLost', { nested = true, callback = function() _G.jnv_f = tostring((pcall(vim.cmd, 'silent! write'))) end })" Enter
  k ":doautocmd FocusLost | lua _G.jnv_after = 1" Enter
  WANT_RGB="$EC20" fit_last "100 columns, a nested autosave" "$C20"
  screen > "$WORK/x20.txt"
  holds "a nested autosave: no interrupt or error text on the screen" '! grep -qiE "interrupt|Error executing|Error in" "$WORK/x20.txt"'
  wait_rec '_G.jnv_f' 'true' 15
  wait_rec '_G.jnv_after' 1 10
  holds "a nested autosave: the editor runs on, the notebook is still modified" '[ "$(rec "vim.bo.modified")" = true ]'
  reap_old_kernels
}
# Part 7: a save mapping pressed in Insert mode (<Cmd>w<CR>, <C-o>:w<CR>,
# <Cmd>w<CR><Cmd>q!<CR>, <Cmd>w<CR><Esc>) fails like the typed line and leaves
# the editor in Insert mode, as a failed write of a plain file does. Neovim
# draws "-- INSERT --" on the last row, so the copy line waits under Neovim's
# prompt, in the error color, until a key is pressed; after Enter the mode
# line is back, the editor is in Insert mode, the rest of the mapping did not
# run and the text typed after it is in the cell.
c20_part7() {
  local rhs name n
  for rhs in "<Cmd>w<CR>" "<C-o>:w<CR>" "<Cmd>w<CR><Cmd>q!<CR>" "<Cmd>w<CR><Esc>"; do
    name="100 columns, Insert mode $rhs"
    c20_blocked
    past_prompt
    k ":inoremap <C-s> $rhs" Enter
    k ":inoremap <F8> <Cmd>lua __rec(vim.fn.mode(1))<CR>" Enter
    # Insert mode at the end of the edited line
    k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 2)" Enter
    k Enter; k A
    k C-s
    if WANT_RGB="$EC20" held_last "$name" "$C20"; then
      k Enter
      holds "$name: after Enter the last row is the mode line again" 'last_row_is "-- INSERT --" 10'
    fi
    rm -f "$WORK/rec"
    k F8
    n=0; while [ ! -s "$WORK/rec" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
    holds "$name: the editor is in Insert mode after the failed write" '[ "$(cat "$WORK/rec" 2>/dev/null)" = i ]'
    type_text "abc"
    k Escape; k Escape
    screen > "$WORK/x20.txt"
    holds "$name: the notebook is in its window, modified" 'grep -qE "nb2\.ipynb \[\+" "$WORK/x20.txt"'
    holds "$name: the text typed after it is in the cell" '[ "$(rec "__has_text(\"remote editabc\")")" = true ]'
    holds "$name: the editor runs on, the notebook is still modified" '[ "$(rec "vim.bo.modified")" = true ]'
    reap_old_kernels
  done
}
case_20() {
  local p parts="${JNV_SCREEN_PARTS:-1 4 6 7}"
  for p in $parts; do "c20_part$p"; done
}

# ---- case 21: the cell box and the colors after a restart ---------------
# make_nb21 VARIANT: the notebook of a part, in nb.ipynb. plain: a code cell
# (its second line is long enough to wrap), a markdown cell and a code cell
# whose output is red (ANSI 31). mdfirst: the markdown cell first. busy: plain
# with a last cell that prints red and then sleeps. saved: a first cell and a
# last one with outputs that carry ANSI colors in the file (a stream and a
# traceback), never run.
make_nb21() {
  python3 - "$WORK/nb.ipynb" "$1" <<'PY'
import json, sys
variant = sys.argv[2]
def code(i, src, outs=()):
    return {"cell_type": "code", "id": f"c{i}", "metadata": {}, "source": src,
            "execution_count": 1 if outs else None, "outputs": list(outs)}
def md(i, src): return {"cell_type": "markdown", "id": f"c{i}", "metadata": {}, "source": src}
first = "a1 = 1\nb1 = 1  # " + "word " * 60
red = 'print("\\033[31mred\\033[0m")'
if variant == "mdfirst":
    cells = [md(1, "# Title\n\nsome text"), code(2, first), code(3, red)]
elif variant == "busy":
    cells = [code(1, first), md(2, "# Title\n\nsome text"),
             code(3, 'import time\nprint("\\033[31mred\\033[0m", flush=True)\ntime.sleep(60)')]
elif variant == "saved":
    stream = {"output_type": "stream", "name": "stdout",
              "text": "\x1b[31mred\x1b[0m and \x1b[1;32mbold green\x1b[0m\n"}
    err = {"output_type": "error", "ename": "ZeroDivisionError", "evalue": "division by zero",
           "traceback": ["\x1b[0;31m" + "-" * 40 + "\x1b[0m",
                         "\x1b[0;31mZeroDivisionError\x1b[0m                  \x1b[0;32mTraceback\x1b[0m (most recent call last)",
                         "\x1b[0;31mZeroDivisionError\x1b[0m: division by zero"]}
    cells = [code(1, first, [stream]), md(2, "# Title\n\nsome text"), code(3, "1/0", [err])]
else:
    cells = [code(1, first), md(2, "# Title\n\nsome text"), code(3, red)]
json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "python3", "display_name": "P", "language": "python"}}},
          open(sys.argv[1], "w"))
PY
}
# c21_top TXT ROW NUM SRC WIDTH: screen row ROW (0 is the first) is a cell's top
# border (a corner at each end, #NUM at the right) and the row under it holds
# SRC; WIDTH (0: the whole row) is the width of the window the cell is in
c21_top() {
  python3 -I - "$@" <<'PY'
import sys
txt, r, num, src, w = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], int(sys.argv[5])
lines = open(txt, encoding="utf-8").read().split("\n")
if w: lines = [l[:w] for l in lines]
l = lines[r].rstrip() if r < len(lines) else ""
if not (l.lstrip().startswith("╭") and l.endswith("╮") and ("#" + num) in l):
    print("FAIL row %d is not the top border of cell %s: %r" % (r + 1, num, l[:50] + " ... " + l[-14:])); sys.exit(1)
nxt = lines[r + 1] if r + 1 < len(lines) else ""
if src not in nxt:
    print("FAIL the row under the top border does not hold %r: %r" % (src, nxt[:50])); sys.exit(1)
print("ok the top border of cell %s is on row %d" % (num, r + 1))
PY
}
# c21_boxes TXT WIDTH [PARTIAL]: each cell box (a top border to a bottom border)
# has at least its two code cells, and every row of it ends in a border
# character in the column the top border's corner is in; with PARTIAL the last
# box may be cut by the window's last row and one box is enough
c21_boxes() {
  python3 -I - "$@" <<'PY'
import sys
w = int(sys.argv[2])
partial = len(sys.argv) > 3 and sys.argv[3] == "1"
lines = [(l[:w] if w else l).rstrip() for l in open(sys.argv[1], encoding="utf-8").read().split("\n")]
boxes, rows, col, bad = 0, 0, None, []
for n, l in enumerate(lines):
    if col is None:
        if "╭" in l and l.endswith("╮"):
            col, boxes, rows = len(l) - 1, boxes + 1, rows + 1
        continue
    rows += 1
    if len(l) - 1 != col or l[-1] not in "│╯":
        bad.append("row %d: %r" % (n + 1, l[-14:]))
    if l.endswith("╯"):
        col = None
if col is not None and not partial:
    bad.append("a box with no bottom border")
if bad:
    print("FAIL %d of %d box rows without the right border in its column: %s" % (len(bad), rows, "; ".join(bad[:4]))); sys.exit(1)
if boxes < (1 if partial else 2):
    print("FAIL %d cell boxes on the screen, %d wanted" % (boxes, 1 if partial else 2)); sys.exit(1)
print("ok %d cell boxes, %d rows, every one with its right border" % (boxes, rows))
PY
}
# c21_fg ANSI TEXT KIND [WIDTH]: the first row (cut to WIDTH cells when given)
# outside the cell boxes that holds TEXT as a word has all its cells in one
# 24-bit foreground, a red (KIND red: red well above green and blue) or a green;
# prints "ok R;G;B"
c21_fg() {
  python3 -I - "$@" <<'PY'
import re, sys
sgr = re.compile(r"\x1b\[([0-9;:]*)m")
def cells(line):
    out, state, i = [], None, 0
    while i < len(line):
        m = sgr.match(line, i)
        if m:
            p = [int(x) if x else 0 for x in re.split(r"[;:]", m.group(1))] if m.group(1) else [0]
            j = 0
            while j < len(p):
                c = p[j]
                if c in (0, 39):
                    state = None
                elif 30 <= c <= 37 or 90 <= c <= 97:
                    state = ("idx", c)
                elif c == 38:
                    n = 4 if j + 1 < len(p) and p[j + 1] == 2 else 2 if j + 1 < len(p) and p[j + 1] == 5 else 0
                    state = tuple(p[j:j + n + 1]); j += n
                elif c in (48, 58):
                    j += 4 if j + 1 < len(p) and p[j + 1] == 2 else 2
                j += 1
            i = m.end(); continue
        out.append((line[i], state)); i += 1
    return out
raw = open(sys.argv[1], encoding="utf-8", errors="replace").read().split("\n")
text, kind = sys.argv[2], sys.argv[3]
width = int(sys.argv[4]) if len(sys.argv) > 4 else 0
for line in raw:
    cs = cells(line)
    if width: cs = cs[:width]
    plain = "".join(c for c, _ in cs)
    if "│" in plain:
        continue
    for m in re.finditer(re.escape(text), plain):
        a, b = m.start(), m.end()
        if (a and plain[a - 1].isalnum()) or (b < len(plain) and plain[b].isalnum()):
            continue
        states = {s for _, s in cs[a:b]}
        if len(states) != 1:
            print("FAIL the cells of %r have %d different colors: %r" % (text, len(states), sorted(map(str, states)))); sys.exit(1)
        s = next(iter(states))
        if not (s and len(s) == 5 and s[:2] == (38, 2)):
            print("FAIL the cells of %r are not a 24-bit foreground: %r" % (text, s)); sys.exit(1)
        r, g, bl = s[2:]
        good = (r >= 150 and g <= 110 and bl <= 110) if kind == "red" else (g >= 120 and g >= r + 60 and g >= bl + 30)
        if not good:
            print("FAIL the cells of %r are not a %s: %r" % (text, kind, s)); sys.exit(1)
        print("ok %d;%d;%d" % (r, g, bl)); sys.exit(0)
print("FAIL no row outside the cell boxes holds %r" % text)
sys.exit(1)
PY
}
# c21_edges ANSI: the foregrounds of the right border glyphs of the rows inside
# each cell box, one line per box: "box N: <colors>"
c21_edges() {
  python3 -I - "$1" <<'PY'
import re, sys
sgr = re.compile(r"\x1b\[([0-9;:]*)m")
def last_fg(line):
    state, i, last = None, 0, None
    while i < len(line):
        m = sgr.match(line, i)
        if m:
            p = [int(x) if x else 0 for x in re.split(r"[;:]", m.group(1))] if m.group(1) else [0]
            j = 0
            while j < len(p):
                c = p[j]
                if c in (0, 39): state = None
                elif c == 38:
                    n = 4 if j + 1 < len(p) and p[j + 1] == 2 else 2
                    state = tuple(p[j:j + n + 1]); j += n
                elif c in (48, 58): j += 4 if j + 1 < len(p) and p[j + 1] == 2 else 2
                j += 1
            i = m.end(); continue
        last = (line[i], state); i += 1
    return last
n, cur = 0, None
for l in open(sys.argv[1], encoding="utf-8", errors="replace").read().split("\n"):
    plain = sgr.sub("", l).rstrip()
    if cur is None:
        if "╭" in plain and plain.endswith("╮"):
            n += 1; cur = set()
        continue
    ch = last_fg(l.rstrip())
    if ch and ch[0] == "│":
        cur.add(ch[1])
    if plain.endswith("╯"):
        print("box %d: %s" % (n, sorted(map(str, cur)))); cur = None
PY
}
# c21_rel FILE inside|apart: the lines of c21_edges in FILE are two boxes; inside:
# every color of the second box's borders is one of the first box's (an idle
# cell's, which also has a wrapped line's dimmer rows); apart: none is
c21_rel() {
  python3 -I - "$1" "$2" <<'PY'
import ast, sys
sets = []
for l in open(sys.argv[1]).read().split("\n"):
    if l.startswith("box "):
        sets.append(set(ast.literal_eval(l.split(": ", 1)[1])))
if len(sets) != 2 or not all(sets):
    print("FAIL %d boxes with colors: %r" % (len(sets), sets)); sys.exit(1)
a, b = sets
good = b <= a if sys.argv[2] == "inside" else not (a & b)
print(("ok" if good else "FAIL") + " box 2 %s, box 1 %s" % (sorted(b), sorted(a)))
sys.exit(0 if good else 1)
PY
}
# c21_row FILE: the notice's row (row C21_OFF + 1) of the capture FILE, cut to the
# window's width C21_W (0: all), its trailing blanks gone
c21_row() {
  local r w="${C21_W:-0}"
  r="$(sed -n "$((${C21_OFF:-0} + 1))p" "$1")"
  if [ "$w" != 0 ]; then r="${r:0:$w}"; fi
  printf '%s' "${r%"${r##*[! ]}"}"
}
# c21_want: that row as the notice of C21_NOTICE (1 restored, 2 the guard's)
# shows in a window C21_W wide: all of it, or its start and a > where it is cut
c21_want() {
  local w="${C21_W:-0}" t="$ROW_RESTORED"
  [ "$C21_NOTICE" = 2 ] && t="$ROW_GUARD"
  if [ "$w" != 0 ]; then cut_to "$t" "$w"; else printf '%s' "$t"; fi
}
# c21_ok: the screen in c21.txt and c21.ansi is whole. C21_NOTICE: 0 no notice,
# 1 the restored notice, 2 the guard's, 3 any line of the editor's own; it is on
# row C21_OFF + 1 (C21_OFF is 1 under a tab line), and a cell's top border is on
# the row under it. C21_NUM is that cell's number (0: none to look for),
# C21_SRC its first source line, C21_W the width of the window (0: all). The
# boxes have their right borders, and each TEXT:KIND of the array C21_FGS has
# its foreground
c21_ok() {
  local top="${C21_OFF:-0}" w="${C21_W:-0}" want row1 f
  if [ "$C21_NOTICE" != 0 ]; then
    top=$((top + 1))
    row1="$(c21_row "$WORK/c21.txt")"
    want="$(c21_want)"
    if [ "$C21_NOTICE" = 1 ]; then [ "$row1" = "$want" ] || return 1
    elif [ "$C21_NOTICE" = 3 ]; then case "$row1" in "  jupynvim: "*) ;; *) return 1 ;; esac
    else case "$row1" in "$want"*) ;; *) return 1 ;; esac; fi
  fi
  [ "$C21_NUM" = 0 ] || c21_top "$WORK/c21.txt" "$top" "$C21_NUM" "$C21_SRC" "$w" > /dev/null || return 1
  c21_boxes "$WORK/c21.txt" "$w" "${C21_PARTIAL:-0}" > /dev/null || return 1
  for f in ${C21_FGS[@]+"${C21_FGS[@]}"}; do
    c21_fg "$WORK/c21.ansi" "${f%:*}" "${f#*:}" "$w" > /dev/null || return 1
  done
}
# c21_look SECS: captures the screen (c21.txt plain, c21.ansi with colors) until
# c21_ok holds or SECS seconds are over; the last capture stays
c21_look() {
  local end=$((SECONDS + $1))
  while :; do
    tmux capture-pane -t "$S" -p > "$WORK/c21.txt"
    tmux capture-pane -t "$S" -p -e > "$WORK/c21.ansi"
    c21_ok && return 0
    [ "$SECONDS" -ge "$end" ] && return 1
    sleep 0.3
  done
}
# c21_holds NAME: the checks of c21_ok, one line each, over the last capture;
# C21_COLORS (set by c21_learn) holds the colors the output had before the crash
c21_holds() {
  local top="${C21_OFF:-0}" w="${C21_W:-0}" f i=0
  if [ "$C21_NOTICE" = 1 ]; then
    top=$((top + 1))
    holds "$1: the notice is on the winbar row, two blanks before it" '[ "$(c21_row "$WORK/c21.txt")" = "$(c21_want)" ]'
    holds "$1: the notice is painted in the warning color and no other" \
      'sed -n "$((${C21_OFF:-0} + 1))p" "$WORK/c21.ansi" > "$WORK/c21.row"; row1_color "$WORK/c21.row" "$RESTORED"'
  elif [ "$C21_NOTICE" = 2 ]; then
    top=$((top + 1))
    holds "$1: the guard's notice is on the winbar row, two blanks before it" \
      'case "$(c21_row "$WORK/c21.txt")" in "$(c21_want)"*) true ;; *) false ;; esac'
  elif [ "$C21_NOTICE" = 3 ]; then
    top=$((top + 1))
    holds "$1: a line of the editor's own is on the winbar row, two blanks before it" \
      'case "$(c21_row "$WORK/c21.txt")" in "  jupynvim: "*) true ;; *) false ;; esac'
  fi
  if [ "$C21_NUM" != 0 ]; then
    holds "$1: the top border of cell $C21_NUM is on row $((top + 1)), its first source line under it" \
      'c21_top "$WORK/c21.txt" "$top" "$C21_NUM" "$C21_SRC" "$w"'
  fi
  holds "$1: the right border is on every row of each cell box" 'c21_boxes "$WORK/c21.txt" "$w" "${C21_PARTIAL:-0}"'
  for f in ${C21_FGS[@]+"${C21_FGS[@]}"}; do
    holds "$1: the cells of '${f%:*}' are painted in a 24-bit ${f#*:}" '[ "$(c21_fg "$WORK/c21.ansi" "${f%:*}" "${f#*:}" "$w" | cut -c1-2)" = ok ]'
    if [ -n "${C21_COLORS[$i]:-}" ]; then
      holds "$1: and in the color they had before the crash" \
        '[ "$(c21_fg "$WORK/c21.ansi" "${f%:*}" "${f#*:}" "$w")" = "ok ${C21_COLORS[$i]}" ]'
    fi
    i=$((i + 1))
  done
}
# c21_learn: the colors the output has now, kept for the checks after the crash
c21_learn() {
  local f out i=0
  C21_COLORS=()
  for f in ${C21_FGS[@]+"${C21_FGS[@]}"}; do
    out="$(c21_fg "$WORK/c21.ansi" "${f%:*}" "${f#*:}" "${C21_W:-0}")"
    C21_COLORS[$i]="${out#ok }"
    [ "$out" != "${out#ok }" ] || C21_COLORS[$i]=""
    i=$((i + 1))
  done
}
# c21_restored: waits until the notebook of buffer 1, which no window may show,
# has the restored notice
c21_restored() {
  wait_rec "(function() local n = require('jupynvim.notebook').get(1) return n and n.notice and n.notice.kind or 'none' end)()" restored 20
}
# c21_open VARIANT [COLS]: a fresh notebook of the variant with its kernel up
c21_open() {
  stop_session; make_nb21 "$1"; rm -rf "$WORK/state"; launch
  [ -z "${2:-}" ] || set_cols "$2"
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 30
  C21_NOTICE=0; C21_OFF=0; C21_W=0; C21_PARTIAL=0; C21_NUM=1; C21_SRC="a1 = 1"; C21_FGS=(); C21_COLORS=()
}
# c21_goto N: the cursor is on cell N of the current notebook. The buffer is
# named by its number: cellmode caches ranges by the number it is given, and
# 0 would be the cache of whichever notebook was current when it was filled.
c21_goto() {
  k ":lua local b = vim.api.nvim_get_current_buf() require('jupynvim.notebook.cellmode').goto_cell(b, $1)" Enter
  wait_rec "require('jupynvim.notebook.cellmode').selected_idx(vim.api.nvim_get_current_buf())" "$1" 10
}
c21_run3() {
  c21_goto 3
  k ":JupynvimRunCell" Enter
}

# Part 1: a code cell, a markdown cell and a code cell with a red output: the
# box, the notice, the colors, an edit, :w and a run after the kill.
c21_part1() {
  c21_open plain
  C21_FGS=("red:red")
  c21_run3
  c21_look 30 || true
  holds "before the crash: the output red is painted in a 24-bit red" '[ "$(c21_fg "$WORK/c21.ansi" red red 0 | cut -c1-2)" = ok ]'
  c21_learn
  c21_holds "before the crash"
  crash_backend
  wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  C21_NOTICE=1
  c21_look 10 || true
  c21_holds "after the restore"
  # an edit lands in the first cell: the edit box has its top border under the
  # notice too, and Esc gives the box back
  c21_goto 1
  k Enter; k A; type_text "  # after crash"
  c21_look 10 || true
  holds "editing after the restore: the edit box's top border is on row 2 and the typed text is in it" \
    'c21_top "$WORK/c21.txt" 1 1 "# after crash" 0 > /dev/null'
  holds "editing after the restore: the right border is on every row of each cell box" 'c21_boxes "$WORK/c21.txt" 0'
  k Escape; k Escape
  save
  c21_look 10 || true
  c21_holds "after the edit and :w"
  python3 -I - "$WORK/nb.ipynb" > "$WORK/c21.file" <<'PY'
import json, sys
nb = json.load(open(sys.argv[1]))
cs = nb["cells"]
src = lambda c: "".join(c["source"]) if isinstance(c["source"], list) else c["source"]
out = "".join("".join(o.get("text", "")) for o in cs[2].get("outputs", []))
ok = ([c["id"] for c in cs] == ["c1", "c2", "c3"] and src(cs[0]).startswith("a1 = 1  # after crash\nb1 = 1  # word ")
      and src(cs[1]) == "# Title\n\nsome text" and src(cs[2]) == 'print("\\033[31mred\\033[0m")'
      and out == "\x1b[31mred\x1b[0m\n")
print("ok" if ok else "FAIL %r" % (([c["id"] for c in cs], [src(c) for c in cs], out),))
PY
  holds ":w wrote the three cells in order, the edit and the red output" '[ "$(cat "$WORK/c21.file")" = ok ]'
  # a run clears the notice: the winbar row goes back and the border with it
  c21_run3
  wait_rec "tostring($NB_EXPR.notice == nil)" true 20
  C21_NOTICE=0
  c21_look 20 || true
  c21_holds "after a run clears the notice"
  reap_old_kernels
}

# Part 2: the markdown cell first. Its rendered rows come under the notice, and
# a cell entered after the restore has its edit box's top border on row 2.
c21_part2() {
  c21_open mdfirst
  C21_NUM=0; C21_FGS=("red:red")
  c21_run3
  c21_look 30 || true
  c21_learn
  c21_holds "markdown first, before the crash"
  crash_backend
  wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  C21_NOTICE=1
  c21_look 10 || true
  c21_holds "markdown first, after the restore"
  holds "markdown first, after the restore: its rendered title is on the screen" 'grep -qF "Title" "$WORK/c21.txt"'
  c21_goto 1
  k Enter
  C21_NUM=1; C21_SRC="# Title"
  c21_look 10 || true
  holds "markdown first, entered after the restore: the edit box's top border is on row 2, its first source line under it" \
    'c21_top "$WORK/c21.txt" 1 1 "# Title" 0'
  holds "markdown first, entered after the restore: the right border is on every row of each cell box" 'c21_boxes "$WORK/c21.txt" 0'
  k Escape; k Escape
  C21_NUM=0
  c21_look 10 || true
  holds "markdown first, left again: row 2 is no top border, the title is rendered" \
    '! c21_top "$WORK/c21.txt" 1 1 "# Title" 0 > /dev/null && grep -qF "Title" "$WORK/c21.txt"'
  c21_holds "markdown first, left again"
  reap_old_kernels
}

# Part 3: a crash in a running cell. The cell is idle again after the restore,
# so its border has the color of an idle cell's, the output it printed keeps
# its red, and a run after the restore takes the busy color again.
c21_part3() {
  c21_open busy
  C21_FGS=("red:red")
  c21_run3
  wait_rec "tostring($NB_EXPR.cell_state.c3 ~= nil and $NB_EXPR.cell_state.c3.exec_state)" busy 20
  c21_look 20 || true
  c21_learn
  c21_holds "running, before the crash"
  c21_edges "$WORK/c21.ansi" > "$WORK/c21.edges"; sed "s/^/  border colors: /" "$WORK/c21.edges"
  holds "running: the border of the running cell is not an idle cell's color" 'c21_rel "$WORK/c21.edges" apart'
  crash_backend
  wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  C21_NOTICE=1
  c21_look 10 || true
  c21_holds "after the restore"
  c21_edges "$WORK/c21.ansi" > "$WORK/c21.edges"; sed "s/^/  border colors: /" "$WORK/c21.edges"
  holds "after the restore: the cell that was running has an idle cell's border color again" 'c21_rel "$WORK/c21.edges" inside'
  holds "after the restore: it shows no running label" '! grep -qF "(running)" "$WORK/c21.txt"'
  wait_rec "$NB_EXPR.kernel_started" true 20
  c21_run3
  wait_rec "tostring($NB_EXPR.cell_state.c3 ~= nil and $NB_EXPR.cell_state.c3.exec_state)" busy 20
  C21_NOTICE=0
  c21_look 20 || true
  c21_edges "$WORK/c21.ansi" > "$WORK/c21.edges"; sed "s/^/  border colors: /" "$WORK/c21.edges"
  holds "a run after the restore: its border takes the running color again" 'c21_rel "$WORK/c21.edges" apart'
  c21_holds "a run after the restore"
  reap_old_kernels
}

# Part 4: outputs with ANSI colors that came from the file and were never run:
# the stream's red and bold green and the traceback's red stand after the
# restore, and :w writes them as they were.
c21_part4() {
  c21_open saved
  C21_SRC="a1 = 1"; C21_FGS=("red:red" "bold green:green" "Traceback:green")
  c21_look 20 || true
  c21_learn
  c21_holds "saved outputs, before the crash"
  crash_backend
  wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  C21_NOTICE=1
  c21_look 10 || true
  c21_holds "saved outputs, after the restore"
  save
  python3 -I - "$WORK/nb.ipynb" > "$WORK/c21.file" <<'PY'
import json, sys
cs = json.load(open(sys.argv[1]))["cells"]
t = lambda o: "".join(o) if isinstance(o, list) else o
o1, o3 = cs[0]["outputs"], cs[2]["outputs"]
ok = (len(o1) == 1 and t(o1[0]["text"]) == "\x1b[31mred\x1b[0m and \x1b[1;32mbold green\x1b[0m\n"
      and len(o3) == 1 and o3[0]["ename"] == "ZeroDivisionError"
      and "".join(o3[0]["traceback"]).count("\x1b[0;31m") == 3)
print("ok" if ok else "FAIL %r" % ((o1, o3),))
PY
  holds ":w wrote the colored outputs as they were" '[ "$(cat "$WORK/c21.file")" = ok ]'
  reap_old_kernels
}

# Part 5: the crash comes while the cursor is in an edit box, in Insert mode.
# The restore leaves it there: what is typed goes into the cell, under the
# notice, with the box whole.
c21_part5() {
  c21_open plain
  C21_FGS=("red:red")
  c21_run3
  c21_look 30 || true
  c21_learn
  CRASHED="$(nb_pid)"
  case "$CRASHED" in ''|*[!0-9]*) fail_later "no backend pid ('$CRASHED')" ;; esac
  record_kernels "$WORK/kernels" "$CRASHED"
  c21_goto 1
  k Enter; k A; type_text "  # typed"
  kill_backend "$CRASHED"
  wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  type_text "  # more"
  C21_NOTICE=1; C21_SRC="# typed  # more"
  c21_look 10 || true
  c21_holds "Insert mode at the crash, after the restore"
  k Escape; k Escape
  save
  python3 -I - "$WORK/nb.ipynb" > "$WORK/c21.file" <<'PY'
import json, sys
cs = json.load(open(sys.argv[1]))["cells"]
src = "".join(cs[0]["source"]) if isinstance(cs[0]["source"], list) else cs[0]["source"]
print("ok" if src.startswith("a1 = 1  # typed  # more\nb1 = 1  # word ") else "FAIL %r" % src)
PY
  holds ":w wrote what was typed before and after the crash" '[ "$(cat "$WORK/c21.file")" = ok ]'
  reap_old_kernels
}

# Part 6: the notebook's window is 100 columns wide, with another window beside it
c21_part6() {
  c21_open plain
  C21_FGS=("red:red")
  c21_run3
  split_nb 100
  c21_goto 3
  C21_W=100
  c21_look 30 || true
  c21_learn
  c21_holds "beside another window, before the crash"
  crash_backend
  WINW=100 wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  C21_NOTICE=1
  c21_look 10 || true
  c21_holds "beside another window, after the restore"
  reap_old_kernels
}

# Part 7: the notebook is in a tab page that is not shown when the backend dies
c21_part7() {
  c21_open plain
  C21_FGS=("red:red")
  c21_run3
  c21_look 30 || true
  c21_learn
  k ":tabnew" Enter
  crash_backend
  c21_restored
  k ":tabprevious" Enter
  C21_NOTICE=1; C21_OFF=1
  c21_look 10 || true
  c21_holds "in another tab page, after the restore and the way back"
  reap_old_kernels
}

# Part 8: the notebook is a hidden buffer when the backend dies
c21_part8() {
  c21_open plain
  C21_FGS=("red:red")
  c21_run3
  c21_look 30 || true
  c21_learn
  k ":set hidden" Enter
  k ":enew" Enter
  crash_backend
  c21_restored
  k ":buffer 1" Enter
  C21_NOTICE=1
  c21_look 10 || true
  c21_holds "as a hidden buffer, after the restore and the way back"
  reap_old_kernels
}

# Part 9: a second crash, then the guard's: the notebook is blocked and its box
# stands under the guard's line; :JupynvimRecover restores it as a crash does.
c21_part9() {
  c21_open plain
  C21_FGS=("red:red")
  c21_run3
  c21_look 30 || true
  c21_learn
  crash_backend
  wait_new_backend "$CRASHED" 20
  wait_rec "__kind()" restored 20
  crash_backend
  wait_new_backend "$CRASHED" 20
  wait_rec "__kind()" restored 20
  C21_NOTICE=1
  c21_look 10 || true
  c21_holds "after a second crash"
  crash_to_guard
  C21_NOTICE=2
  c21_look 10 || true
  c21_holds "under the guard's line"
  k ":JupynvimRecover" Enter
  wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  C21_NOTICE=1
  c21_look 10 || true
  c21_holds "after :JupynvimRecover"
  reap_old_kernels
}

# Part 10: a window too short for the notebook (14 rows). After the restore G
# and gg, k and the other motions that bring the view back to the top find the
# first cell's top border on the row under the notice, as at an open.
c21_part10() {
  c21_open plain
  tmux resize-window -t "=$S:" -x 200 -y 14
  wait_rec "vim.o.lines" 14 10
  C21_PARTIAL=1
  c21_look 20 || true
  crash_backend
  wait_row1 "$ROW_RESTORED" 20 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  C21_NOTICE=1
  c21_look 10 || true
  c21_holds "a short window, after the restore"
  k G
  nv_sync
  tmux capture-pane -t "$S" -p > "$WORK/c21.txt"
  holds "a short window, G: the view moved down, row 2 is no longer the first cell's top border" \
    '! c21_top "$WORK/c21.txt" 1 1 "a1 = 1" 0 > /dev/null'
  holds "a short window, G: the notice stays on the first row" '[ "$(c21_row "$WORK/c21.txt")" = "$(c21_want)" ]'
  k gg
  c21_look 10 || true
  c21_holds "a short window, G then gg"
  k G
  k k k k k k k k
  c21_look 10 || true
  c21_holds "a short window, G then k up to the first cell"
  reap_old_kernels
}

# Part 11: a notebook on a remote alias (the backend run by the harness itself,
# case 16's "fake"). Its backend dies, the notebook is blocked at the first
# crash, the box stands under the line that says so, and :JupynvimRecover
# restores it as the local one is.
c21_part11() {
  c21_open plain
  cp "$WORK/nb.ipynb" "$WORK/nb2.ipynb"
  k ":lua __open_fake()" Enter
  wait_rec '__fake_pid() ~= nil' true 30
  wait_rec 'vim.fn.expand("%:t")' nb2.ipynb 30
  wait_rec "$NB_EXPR.kernel_started" true 30
  past_prompt
  C21_FGS=("red:red")
  c21_run3
  c21_look 30 || true
  c21_learn
  c21_holds "a remote notebook, before the crash"
  local pid
  pid="$(rec '__fake_pid()')"
  case "$pid" in ''|*[!0-9]*) fail_later "no pid for the fake backend ('$pid')"; return 1 ;; esac
  record_kernels "$WORK/kernels" "$pid"
  kill_backend "$pid"
  wait_rec '__is_blocked()' true 20
  past_prompt
  C21_NOTICE=3
  c21_look 10 || true
  c21_holds "a remote notebook, blocked"
  k ":JupynvimRecover" Enter
  wait_row1 "$ROW_RESTORED" 30 || { screen > "$WORK/fail.txt"; head -n 8 "$WORK/fail.txt"; }
  C21_NOTICE=1
  c21_look 10 || true
  c21_holds "a remote notebook, after :JupynvimRecover"
  reap_old_kernels
}

case_21() {
  local p parts="${JNV_SCREEN_PARTS:-1 2 3 4 5 6 7 8 9 10 11}"
  for p in $parts; do "c21_part$p"; done
}

# Case 22: the plots an open never fetched come back after a crash (F36). The
# 40 plots of image_measure.py nb-open at 120 x 40: the plots past the first
# screen are stand-ins (their bytes only in the backend that opened the file,
# and in the file). The backend is killed; after the restored notice, G goes
# to the last plot (zt brings the rows under its last line into view), whose
# rows show its placeholder cells (U+10EEEE in the
# foreground of its image id, read from tmux capture-pane -e) within 10 s: its
# bytes came from the restored session, which read them back from the file.
# :w then writes every plot as the file had it.
case_22() {
  local py id
  stop_session
  py="$(jnv_vkitty_python)" || { fail_later "case 22: no python with Pillow for image_measure.py nb-open"; return 1; }
  "$py" -I -B "$ROOT/tests/lib/outputs/image_measure.py" nb-open "$WORK/plots.ipynb" "$ROOT/tests/fixtures/images" 40 plots c22 \
    || { fail_later "case 22: image_measure.py nb-open failed"; return 1; }
  cp "$WORK/plots.ipynb" "$WORK/plots.orig"
  rm -rf "$WORK/state"
  rm -f "$WORK/rec" "$WORK/kernel" "$WORK/addr"
  tmux new-session -d -s "$S" -x 120 -y 40
  tmux set-option -t "$S" status off
  nvim_in_pane "$WORK/init.lua" plots.ipynb
  wait_screen "# cell 1" "$SCREEN_WAIT" "nvim on plots.ipynb" || return 1
  : > "$WORK/kernels"
  wait_rec "$NB_EXPR.kernel_started" true 60
  holds "precondition: the last plot is a stand-in (no window came near it)" \
    '[ "$(rec "require(\"jupynvim.notebook.image\").is_lazy(__nb().cells[40].outputs[1].data[\"image/png\"])")" = true ]'
  crash_backend
  wait_row1 "$ROW_RESTORED" 60
  k Escape
  # G, then zt: the last line of the notebook at the top of the window, so
  # the rows of its output (drawn under that line) are in view
  k G
  k z t
  local end=$((SECONDS + 10)) ok=1
  while :; do
    id="$(rec "require('jupynvim.notebook.image').image_id_of(require('jupynvim.notebook.image').output_key(require('jupynvim.notebook.image').output_owner(vim.api.nvim_get_current_buf(), __nb().cells[40].id), 1))")"
    case "$id" in ''|*[!0-9]*) ;; *)
      tmux capture-pane -t "$S" -p -e > "$WORK/c22.ansi"
      if python3 -I - "$WORK/c22.ansi" "$id" > "$WORK/c22.out" <<'PY'
import re, sys
image_id = int(sys.argv[2])
want = "38;2;%d;%d;%d" % ((image_id >> 16) & 255, (image_id >> 8) & 255, image_id & 255)
n = 0
for line in open(sys.argv[1], encoding="utf-8").read().split("\n"):
    fg = None
    for tok in re.finditer(r"\x1b\[([0-9;:]*)m|\U0010eeee", line):
        if tok.group(0) == "\U0010eeee":
            if fg == want:
                n += 1
        else:
            params = tok.group(1)
            m = re.search(r"38;2;\d+;\d+;\d+", params)
            if m:
                fg = m.group(0)
            elif params in ("", "0") or params.startswith("0;"):
                fg = None
print("%d placeholder cells of image %d" % (n, image_id))
sys.exit(0 if n > 0 else 1)
PY
      then ok=0; break; fi ;;
    esac
    [ "$SECONDS" -ge "$end" ] && break
    sleep 0.3
  done
  holds "after the restore, G shows the last plot's placeholder cells in its image id's color within 10 s ($(cat "$WORK/c22.out" 2>/dev/null || echo "no image id: '$id'"))" '[ "$ok" = 0 ]'
  save
  holds "the :w after the restore wrote every plot as the file had it" 'python3 -I - "$WORK/plots.orig" "$WORK/plots.ipynb" <<'"'"'PY'"'"'
import json, sys
def members(p):
    t = []
    for c in json.load(open(p, encoding="utf-8"))["cells"]:
        for o in c.get("outputs", []):
            v = o.get("data", {}).get("image/png")
            if v is not None:
                t.append("".join(v) if isinstance(v, list) else v)
    return t
a, b = members(sys.argv[1]), members(sys.argv[2])
sys.exit(0 if len(a) == 40 and a == b else 1)
PY'
  reap_old_kernels
}

run_cases "$@"
finish "restart screen"
