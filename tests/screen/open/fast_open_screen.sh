#!/usr/bin/env bash
# Fast open on a real screen: how long a notebook takes to show, and how long its kernel takes
# to be ready, in a real Neovim in a pane of the private tmux server, with budgets.
#
# A run starts a 160x45 pane with Neovim and opens the reference notebook (tests/fixtures/
# fast_open/nb.ipynb: BASELINE's three cells, kernelspec python3). Time zero (t0) is the moment
# the `:e` keys are sent (edit sets), or the moment the launcher execs Neovim (launch sets).
#
#   paint  t0 to the first capture of the pane that shows the framed notebook: a line with a
#          box side and the first cell's source, and a box's top-left corner on the screen
#          (the midpoint of the capture's start and end; an unframed frame never counts).
#          The poll captures the pane without sleeping (a capture costs about 5 ms).
#   ready  t0 to the `ready` mark: the kernel answered kernel_info and is idle
#          (jupynvim._kernel_became_ready, tests/lib/open/fast_open_hooks.lua).
#
#   set        config                  open                    plain .py runs
#   min-edit   a minimal init          :e                      none
#   lv-edit    the LazyVim fixture     :e                      5
#   lv-launch  the LazyVim fixture     nvim nb.ipynb           5
#
# Each set runs one warm-up and then JNV_FASTOPEN_RUNS (10) measured runs, each in a Neovim of
# its own; a set keeps its state and cache dirs (undo files, the probe cache) from run to run, as a
# user's do, so the warm-up fills them. The LazyVim sets open the plain `ref.py` with the same
# code in between, in the same mode. A run follows the pane's processes with tests/lib/open/
# fast_open.py sample (CPU time, time waiting for a CPU, time on efficiency cores; of the pane's
# processes, the tmux server and this script's poll) and is clean when the host did not disturb it. Each run keeps its marks, its trace of what waited and
# what was asked of the backend, and its core.log.
#
# What it decides (tests/lib/open/fast_open.py verdict):
#   medians   paint under 200 ms; ready under 600 ms, at most 500 ms with JNV_FASTOPEN_TARGET=1.
#             A median within its limit passes; over it, 6 or more clean runs decide on their
#             median; with fewer the script runs 10 more, then calls the figure UNDECIDED (a pass
#             with a note; JNV_FASTOPEN_DECIDE=1 makes it a FAIL, as on a host you know is quiet)
#   per run   a clean run over 250 ms (paint) or 800 ms (ready) fails; a disturbed one is noted
#   always    on every measured run: nothing of jupynvim's waits from the BufReadCmd to the return
#             of open (no vim.wait, call_sync, vim.fn.system or vim.system():wait()); no
#             kitty_attach with a tty and no call_sync before the kernel is ready; the first open
#             request carries start_kernel and no start_kernel request is sent; the notebook is on
#             screen before the kernel is ready; core.log: connected at most 50 ms after the ports
#             were written back, no gap of 1 s or more between the phases of the start; no
#             interpreter run with -c (the site-packages probe) after the warm-up; with
#             lv-launch VeryLazy after open returned
#   plain     with LazyVim the notebook's median paint is at most the plain .py's, by the same rule
#
# The verdict's own rules (medians, clean runs, UNDECIDED, every structural check) run first on
# made-up runs (fast_open.py selftest).
#
# Knobs: JNV_FASTOPEN_SETS (the sets to run, default all three), JNV_FASTOPEN_RUNS (10),
# JNV_FASTOPEN_PYRUNS (5), JNV_FASTOPEN_MORE (1, the rounds of 10 more runs a busy host gets; 0
# makes it UNDECIDED at once), JNV_FASTOPEN_NVIM (another nvim, as 0.11.5), JNV_FASTOPEN_TARGET=1
# (ready at most 500 ms), JNV_FASTOPEN_DECIDE=1, JNV_FASTOPEN_KEEP=DIR (copies every set there
# when it ends), and the proofs that the budgets bite:
#   JNV_FASTOPEN_INJECT=paint:MS   the BufReadCmd sleeps MS ms: paint and ready fail
#   JNV_FASTOPEN_INJECT=kernel:MS  the kernelspec sleeps MS ms before it starts the kernel
#                                  (jnv-fastopen-delayed, the sh -c form): ready fails, paint does not
#
# Quiet-host numbers (proof a on Neovim 0.12.6, an M-series Mac at load 3 on 16 cores,
# JNV_FASTOPEN_DECIDE=1 JNV_FASTOPEN_TARGET=1, 10 clean runs per set; median and slowest run, ms, with
# the limits they must meet: paint median under 200 and no clean run over 250, ready median at most
# 500 with the target (under 600 without) and no clean run over 800):
#   set        paint (median, max)   ready (median, max)   plain .py paint median
#   min-edit      49   51               284   294              none
#   lv-edit      139  144               338   347              166
#   lv-launch     94  102               336   341              152
# core.log: connected at most 2 ms after the ports were written back, idle at most 47 ms after
# connected. Other full runs of proof a, at load 3 to 32, gave medians of 49 to 88 ms (min-edit), 139
# to 183 ms (lv-edit) and 92 to 98 ms (lv-launch) for paint and 284 to 310, 338 to 369 and 322 to 350
# ms for ready; Neovim 0.11.5 gave 49, 137 and 91 ms paint and 282, 335 and 323 ms ready. The first run
# of a set (the warm-up) is not judged: it reads the version of the backend, probes the interpreter
# and fills the caches, 130 to 270 ms to paint. t0 includes the delivery of the `:e` keys through tmux
# (the `read` column of the table: 6 to 30 ms minimal, 30 to 75 ms with LazyVim), which the limits carry.
#
#   bash tests/screen/open/fast_open_screen.sh
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
source "$ROOT/tests/lib/open/lazyvim.sh"

FO_PY="$ROOT/tests/lib/open/fast_open.py"
FO_FIX="$ROOT/tests/fixtures/fast_open"
FO_HOOKS="$ROOT/tests/lib/open/fast_open_hooks.lua"
FO_NVIM="${JNV_FASTOPEN_NVIM:-nvim}"
FO_RUNS="${JNV_FASTOPEN_RUNS:-10}"
FO_PYRUNS="${JNV_FASTOPEN_PYRUNS:-5}"
FO_MORE="${JNV_FASTOPEN_MORE:-1}"
FO_SETS="${JNV_FASTOPEN_SETS:-min-edit lv-edit lv-launch}"
FO_INJECT="${JNV_FASTOPEN_INJECT:-}"
FO_READY_CAP=10
# a box side and the first cell's source on one line; a plain file's source line
FO_RE_NB=$'│[^\n]*print\\("READY", 6\\*7\\)'
FO_RE_PY=$'print\\("READY", 6\\*7\\)'

# fo_clock: FO_NOW is the clock in microseconds (EPOCHREALTIME where bash has it, else perl)
fo_clock() {
  if [ -n "${EPOCHREALTIME:-}" ]; then
    FO_NOW="${EPOCHREALTIME/[.,]/}"
  else
    FO_NOW="$(perl -MTime::HiRes=time -e 'printf "%d", time * 1e6')"
  fi
}

# fo_has_mark FILE NAME: the hooks wrote a line that starts with NAME
fo_has_mark() {
  local a rest
  [ -s "$1" ] || return 1
  while IFS=' ' read -r a rest; do
    [ "$a" = "$2" ] && return 0
  done < "$1"
  return 1
}

# fo_wait_mark FILE NAME SECS: poll every 20 ms
fo_wait_mark() {
  local end=$((SECONDS + $3))
  while :; do
    fo_has_mark "$1" "$2" && return 0
    [ "$SECONDS" -ge "$end" ] && return 1
    sleep 0.02
  done
}

# fo_shows KIND TEXT: TEXT, a capture of the pane, shows what a run waits for. nb: the framed
# notebook, a box side and the first cell's source on one line and a box's top-left corner on
# the screen, so a frame with the cells' text and no boxes (or a side with no top) is not it;
# py: the plain file's source line.
fo_shows() {
  if [ "$1" = nb ]; then
    [[ $2 =~ $FO_RE_NB ]] && [[ $2 == *╭* ]]
  else
    [[ $2 =~ $FO_RE_PY ]]
  fi
}

# fo_poll_paint KIND SECS: capture the pane without sleeping until it shows the notebook (nb) or
# the plain file's source line (py). FO_A and FO_B are the clock before and after that capture.
fo_poll_paint() {
  local kind="$1" end out
  end=$((SECONDS + $2))
  while :; do
    fo_clock; FO_A="$FO_NOW"
    out="$(tmux capture-pane -t "=$S:" -p 2>/dev/null)"
    fo_clock; FO_B="$FO_NOW"
    fo_shows "$kind" "$out" && return 0
    [ "$SECONDS" -ge "$end" ] && return 1
  done
}

# the LazyVim fixture's home, once
fo_lv_setup() {
  [ -n "${LV_HOME:-}" ] && return 0
  LV_SITE="${XDG_DATA_HOME:-}/nvim/site"
  jnv_lazyvim_home || { fail_later "fast open: the LazyVim fixture could not be set up"; return 1; }
  LV_HOME="$JNV_LAZYVIM_HOME"
}

# fo_delayed_kernel: the kernelspec of JNV_FASTOPEN_INJECT=kernel:MS, found through JUPYTER_PATH
fo_delayed_kernel() {
  local ms="$1" secs
  secs="$(python3 -I -c 'import sys; print("%g" % (int(sys.argv[1]) / 1000.0))' "$ms")"
  mkdir -p "$WORK/jupyter/kernels/jnv-fastopen-delayed"
  python3 -I - "$WORK/jupyter/kernels/jnv-fastopen-delayed/kernel.json" "$JNV_KERNEL_PYTHON" "$secs" <<'PY'
import json, sys
json.dump({"argv": ["/bin/sh", "-c", 'sleep %s; exec "$0" -m ipykernel_launcher -f "$1"' % sys.argv[3],
                    sys.argv[2], "{connection_file}"],
           "display_name": "jnv-fastopen-delayed", "language": "python"}, open(sys.argv[1], "w"))
PY
}

# fo_write_launcher RUNDIR SETDIR CONFIG FILE: the script the pane runs. It exports what the run
# needs, writes t0 and execs Neovim in the same process.
fo_write_launcher() {
  local rd="$1" setdir="$2" cfg="$3" file="$4" init="" fq=""
  [ -n "$file" ] && fq="'$file'"
  {
    echo "#!/bin/sh"
    echo "export JNV_REPO='$ROOT' JNV_FASTOPEN_HOOKS='$FO_HOOKS'"
    echo "export JNV_FASTOPEN_MARKS='$rd/marks.txt' JNV_FASTOPEN_TRACE='$rd/trace.json'"
    echo "export JUPYNVIM_LOG_DIR='$rd/log'"
    echo "export XDG_STATE_HOME='$setdir/state' XDG_CACHE_HOME='$setdir/cache'"
    case "$FO_INJECT" in
      paint:*) echo "export JNV_FASTOPEN_INJECT='$FO_INJECT'" ;;
      kernel:*) echo "export JUPYTER_PATH='$WORK/jupyter':\"\${JUPYTER_PATH:-}\"" ;;
    esac
    if [ "$cfg" = lv ]; then
      echo "export XDG_CONFIG_HOME='$LV_HOME/config' XDG_DATA_HOME='$LV_HOME/data' JNV_TS_SITE_DIR='$LV_SITE'"
    else
      init="-u '$FO_FIX/init.lua'"
    fi
    echo "cd '$setdir'"
    echo "exec perl -MTime::HiRes=time -e 'open(my \$f, \">\", \$ARGV[0]) or die; printf \$f \"%.6f\\n\", time; close \$f; exec @ARGV[1..\$#ARGV]' '$rd/t0' '$FO_NVIM' $init $fq"
  } > "$rd/launch.sh"
}

# fo_run SETDIR CONFIG MODE KIND IDX WARM: one run in a Neovim of its own. It writes SETDIR/run-KIND-IDX/.
fo_run() {
  local setdir="$1" cfg="$2" mode="$3" kind="$4" idx="$5" warm="$6"
  local rd file wait_mark t0 err="" sp srv i
  rd="$setdir/run-$kind-$(printf '%02d' "$idx")"
  mkdir -p "$rd/log"
  if [ "$kind" = nb ]; then file="$setdir/nb.ipynb"; else file="$setdir/ref.py"; fi
  # edit mode starts Neovim with no file; launch mode with the file
  if [ "$mode" = edit ]; then fo_write_launcher "$rd" "$setdir" "$cfg" ""; else fo_write_launcher "$rd" "$setdir" "$cfg" "$file"; fi
  if [ "$cfg" = lv ]; then wait_mark=verylazy; else wait_mark=vimenter; fi
  srv="$(_jnv_server_pid)"
  [ -n "$srv" ] || { fail_later "fast open: no tmux server"; return 1; }
  # the sampler first, so it follows the pane from its start; it follows this script too (the poll
  # of the pane is part of the measurement: a poll that waited for a CPU makes the run disturbed)
  perl -e 'alarm 150; exec @ARGV' python3 -I "$FO_PY" sample --root "$srv" --also "$$" --out "$rd/procs.json" \
    --stop "$rd/stop" --ready "$rd/sampler.ready" --begin "$rd/begin" > "$rd/sampler.log" 2>&1 &
  sp=$!
  i=0
  while [ ! -e "$rd/sampler.ready" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  stop_session
  tmux new-session -d -s "$S" -x 160 -y 45 "exec sh '$rd/launch.sh'" || { fail_later "fast open: the pane did not start"; return 1; }
  if [ "$mode" = edit ]; then
    if ! fo_wait_mark "$rd/marks.txt" "$wait_mark" 60; then
      err="nvim did not reach $wait_mark within 60 s"
    else
      sleep 0.5
      fo_clock; t0="$FO_NOW"
      : > "$rd/begin"
      # the file's name as a user types it (the pane's directory is the set's): a typed path
      # of a hundred characters costs a LazyVim command line (noice) tens of ms per keystroke
      tmux send-keys -t "=$S:" ":e ${file##*/}" Enter
    fi
  else
    i=0
    while [ ! -s "$rd/t0" ] && [ "$i" -lt 400 ]; do sleep 0.025; i=$((i + 1)); done
    read -r t0 < "$rd/t0" 2>/dev/null
    t0="${t0/./}"
    [ -n "$t0" ] || err="the launcher wrote no t0"
  fi
  local a="" b=""
  if [ -z "$err" ]; then
    if fo_poll_paint "$kind" 60; then
      a="$FO_A"; b="$FO_B"
    else
      err="no paint within 60 s"
    fi
  fi
  if [ -z "$err" ]; then
    if [ "$kind" = nb ]; then
      # (a run with no ready keeps the screen it ended on: the verdict prints what held it, a prompt say)
      fo_wait_mark "$rd/marks.txt" ready "$FO_READY_CAP" \
        || { err="no ready within $FO_READY_CAP s"; tmux capture-pane -t "=$S:" -p > "$rd/screen.txt" 2>/dev/null; }
    else
      sleep 0.3
    fi
  fi
  : > "$rd/stop"
  wait "$sp" 2>/dev/null
  {
    echo "kind=$kind"
    echo "warm=$warm"
    echo "mode=$mode"
    echo "t0_us=${t0:-}"
    echo "a_us=$a"
    echo "b_us=$b"
    echo "error=$err"
  } > "$rd/run.txt"
  # quit, and wait for the trace the hooks write at VimLeavePre
  tmux send-keys -t "=$S:" Escape
  tmux send-keys -t "=$S:" ":qa!" Enter
  jnv_wait_nvim_exit 20 || fail_later "fast open: nvim did not quit within 20 s of :qa! ($rd)"
  stop_session
  [ -z "$err" ]
}

# fo_set NAME CONFIG MODE: the runs of a set and its verdict
fo_set() {
  local name="$1" cfg="$2" mode="$3" setdir i rc extra=0 more=0 args lv="" out
  setdir="$WORK/set-$name"
  mkdir -p "$setdir/state" "$setdir/cache"
  cp "$FO_FIX/nb.ipynb" "$setdir/nb.ipynb"
  cp "$FO_FIX/ref.py" "$setdir/ref.py"
  [ "$cfg" = lv ] && lv=1
  case "$FO_INJECT" in
    kernel:*)
      fo_delayed_kernel "${FO_INJECT#kernel:}"
      python3 -I - "$setdir/nb.ipynb" <<'PY'
import json, sys
nb = json.load(open(sys.argv[1]))
nb["metadata"]["kernelspec"] = {"name": "jnv-fastopen-delayed", "display_name": "jnv-fastopen-delayed", "language": "python"}
json.dump(nb, open(sys.argv[1], "w"), indent=1)
PY
      ;;
  esac
  echo
  echo "== $name: $cfg, $mode, $FO_RUNS runs$([ -n "$lv" ] && echo " and $FO_PYRUNS plain .py runs") after the warm-up =="
  fo_run "$setdir" "$cfg" "$mode" nb 0 1
  [ -n "$lv" ] && fo_run "$setdir" "$cfg" "$mode" py 0 1
  for i in $(seq 1 "$FO_RUNS"); do
    fo_run "$setdir" "$cfg" "$mode" nb "$i" 0
    if [ -n "$lv" ] && [ "$i" -le "$FO_PYRUNS" ]; then fo_run "$setdir" "$cfg" "$mode" py "$i" 0; fi
  done
  while :; do
    args=(--set "$setdir" --mode "$mode" --can-add $((FO_MORE - more)))
    [ -n "$lv" ] && args+=(--lv)
    [ "${JNV_FASTOPEN_TARGET:-0}" = 1 ] && args+=(--target)
    [ "${JNV_FASTOPEN_DECIDE:-0}" = 1 ] && args+=(--decide)
    out="$WORK/verdict-$name-$more.txt"
    python3 -I "$FO_PY" verdict ${args[@]+"${args[@]}"} > "$out" 2>&1
    rc=$?
    sed "s/^/  $name /" "$out"
    if [ "$rc" -eq 3 ] && [ "$more" -lt "$FO_MORE" ]; then
      more=$((more + 1))
      echo "  $name: too few clean runs, 10 more (round $more)"
      for i in $(seq 1 10); do
        fo_run "$setdir" "$cfg" "$mode" nb $((FO_RUNS + (more - 1) * 10 + i)) 0
        if [ -n "$lv" ] && [ "$i" -le "$((FO_PYRUNS > 5 ? 5 : FO_PYRUNS))" ]; then
          fo_run "$setdir" "$cfg" "$mode" py $((FO_PYRUNS + (more - 1) * 5 + i)) 0
        fi
      done
      continue
    fi
    break
  done
  [ "$rc" -eq 3 ] && rc=0
  if [ "$rc" -ne 0 ]; then fail_later "fast open $name: the verdict failed (the FAIL lines above)"; fi
  if [ -n "${JNV_FASTOPEN_KEEP:-}" ]; then
    mkdir -p "$JNV_FASTOPEN_KEEP" && cp -R "$setdir" "$JNV_FASTOPEN_KEEP/set-$name"
  fi
}

# the verdict's own rules, on made-up runs, and what the poll takes for the notebook, on made-up captures
case_1() {
  local box=$'╭────╮\n│ print("READY", 6*7)\n╰────╯' bad=0
  if python3 -I "$FO_PY" selftest > "$WORK/selftest.txt" 2>&1; then
    echo "ok the verdict's rules ($(grep -c '^  ok ' "$WORK/selftest.txt") cases)"
  else
    cat "$WORK/selftest.txt" >&2
    fail_later "fast open: the verdict's own cases failed"
  fi
  fo_shows nb "$box" || { bad=1; fail_later "fast open: the framed notebook is not taken for the notebook"; }
  fo_shows nb $'print("READY", 6*7)\n# Heading' && { bad=1; fail_later "fast open: a frame with no boxes is taken for the notebook"; }
  fo_shows nb $'│ print("READY", 6*7)\n│ y = 2' && { bad=1; fail_later "fast open: a box side with no top-left corner is taken for the notebook"; }
  fo_shows nb $'╭────╮\n│ other\nprint("READY", 6*7)' && { bad=1; fail_later "fast open: a box side and the source on two lines is taken for the notebook"; }
  fo_shows nb $':e nb.ipynb\n╭────╮' && { bad=1; fail_later "fast open: a command line is taken for the notebook"; }
  fo_shows py $'print("READY", 6*7)\n# Heading' || { bad=1; fail_later "fast open: the plain file's source line is not taken"; }
  fo_shows py $':e ref.py\n~' && { bad=1; fail_later "fast open: a command line is taken for the plain file"; }
  [ "$bad" -eq 0 ] && echo "ok what the poll takes for the notebook (7 captures)"
}

case_2() {
  local s
  for s in $FO_SETS; do
    case "$s" in
      min-edit) fo_set min-edit min edit ;;
      lv-edit) fo_lv_setup && fo_set lv-edit lv edit ;;
      lv-launch) fo_lv_setup && fo_set lv-launch lv launch ;;
      *) fail_later "fast open: no set called $s" ;;
    esac
  done
}

run_cases "$@"
finish "fast-open screen"
