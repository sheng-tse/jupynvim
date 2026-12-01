#!/usr/bin/env bash
# The measured budgets of the image pipeline (spec 3 and 8, the proposal's "The image pipeline, rewritten in
# Rust"), each decided the way tests/lib/vkitty/perfclock.py decides: a limit missed on a run the host did not
# disturb fails, a limit missed on a run it did is UNDECIDED and the case runs again (three tries at most), and no
# limit is ever relaxed. On a GitHub runner a figure of big_png, open_time, latency_60k, the PREPARE or image_perf.rs over its
# limit but within 3 times it is reported (a REPORT line) and passes (tests/lib/suite/machine_factor.py report;
# image_measure.py measure-rule-check and open-rule-check run that rule first). The editor, the backend, the
# library and the terminal under test are the tree this file sits in; the tree before the pipeline is measured by
# running this file in a copy of it (tests/ put over its own).
#
#   1  before_after  IP-01, IP-11: the numbers of the tree before at 0.5, 2 and 5 MB (escape chunking, tmux wrapping,
#                    the Lua reader's concatenation, ImageMagick and chafa per call when installed) from exact
#                    copies of its functions, then the tree under test: library chunking and TMUX_WRAP of 5 MB each
#                    under 1 ms (the library's own test), the wrapping through the editor under 1 ms and byte for
#                    byte the old wrapping
#   2  noproc        FO-08, IP-10: a demo notebook (what examples/demo.ipynb holds as far as images go: a plot, the
#                    60 frame GIF, a JPEG, an SVG) opened in graphics mode and again in text mode with a fake magick,
#                    convert, chafa, identify and gm first on PATH: nothing started, the GIF animating with no byte
#                    sent, its PREPARE under 150 ms from the submit to the answer
#   3  offscreen     FO-03, LB-14: the animation of that notebook scrolled out of view for 30 s: 0 APC bytes,
#                    0 placeholder changes, the editor's swap ticks unchanged
#   4  big_png       LB-13: ten different 5 MB PNG outputs from a kernel (a photograph-like picture each). Five as the
#                    editor is: the median time from the arrival of the cell event in Lua to the picture on the
#                    screen of the pixel harness, under 40 ms. Five with the garbage the Lua reader's concatenation
#                    leaves (about 220 MB for one output, which the allocations that follow pay for in steps of the
#                    collector) collected before the clock starts: the median of the UI thread's Lua time, under 2 ms.
#                    The five as the editor is are judged too: the UI thread's Lua time (the pipeline's calls, the
#                    collector's work that lands in them included), its median under 2 ms, and the pipe's reads of
#                    the frame (the RPC frame read: what the editor's reader costs, its copies and decoding of the
#                    frame; a reader that copies the growing frame at every read fails it), its median at most 7 ms
#   5  open_time     IP-14: a notebook of 40 plots against the same cells with text outputs, and one of 160 against
#                    160, each written as Jupyter writes a notebook (nbformat's lists of lines, sorted keys, an indent
#                    of one, a final newline; checked first by image_measure.py nb-form), nine alternating runs of
#                    each in sessions of their own. Each session opens its notebook
#                    (`nvim notebook.ipynb`), then another of the same kind with :edit, typed once the editor has
#                    worked for 300 ms (IM_EDIT_WARM_MS; 0 with IM_DIAG): a thread woken after the second of idle
#                    before it runs on the efficiency cores, or at about half the clock, for tens of ms, the whole
#                    window of the :edit's first render. Each session records the CPU's state of its windows (the
#                    editor's and the backend's time on the efficiency cores and the performance cores' clock, from
#                    the system's counters on macOS), and every figure is judged on the sessions that state left
#                    clean (at most 5 % of the window plus 0.2 ms on the efficiency cores, at least 80 % of the
#                    attempt's highest cold-open clock; a window on the efficiency cores alone is the steady state
#                    of a machine whose factor is above 1, a process clamped below the default QoS, and clean): at
#                    least nine of each kind, with more alternating pairs up to 27; fewer is undecided and the
#                    attempt runs again; the limit is unchanged. The rule's own check (image_measure.py
#                    open-rule-check, made-up sessions) runs first. Every figure is judged, each a median ratio at
#                    most 1.10 on this Mac (elsewhere the margin over 1 times the run's machine factor, at most 1.5:
#                    image_measure.py open_limit, never narrower): to the first render (the notebook on the screen) and to the
#                    last of the open, from the start of the session, from the read of the file and from the :edit. The
#                    backend's pipe is read the way the editor reads it, and the editor's reader is linear (the Lua
#                    reader of lua/jupynvim/rpc.lua joins the reads of a message once, and the library's reader takes
#                    over once it has loaded; the hook's own linear reader only stands in for a tree whose reader
#                    copies the message at every read); three pairs read by the editor's own reader, and what the pipe
#                    costs the UI thread until the first render, are printed beside them. The pipe's reads of those
#                    runs with plots (from the read and from the :edit) are judged too: at most 7 ms to the first
#                    render at every count. Printed as well, for each figure each stage's share, plots against text
#                    (the "stages" lines: the read's line count, the answer to open with the backend's open from its
#                    own log line and the pipe's reads, the early render, the image calls with IM_DIAG, the rest of
#                    the editor, the start of the session before the read and the time after the first render where
#                    the figure has them, the answer's size and the backend's fill after it), so that a miss names
#                    its stage. The first render is timed at the end of Neovim's redraw that draws it, never by
#                    the loop's timer, which comes after whatever else the loop takes first (the last render is the
#                    timer's: its images go to the terminal outside the redraw); the clock's own check
#                    (im_open_clock) holds the loop 40 ms after that redraw and expects the render timed before it
#   6  latency_60k   G3-131, G3-132: 20 keys typed in the cell above a 480 x 320, 16 frame, 80 ms GIF over a 60 KB/s
#                    link: the echo's median at most 40 ms and its 90th percentile at most 80 ms beyond the same keys
#                    typed with no GIF in the notebook
#   7  swap011       G3-123: Neovim 0.11.5, nonstop scrolling beside a GIF in swap mode (the editor redraws and does
#                    not pause for 150 ms): at least 90 % of the GIF's own frame rate over 5 s and no cut escape
#                    sequence
#   8  rust          the budgets of core/native/tests/image_perf.rs (PROBE, PREPARE, text runs, SVG, fc-match,
#                    tmux wrap, chunking), run once and printed, each held at the machine factor (the runner rule)
#
# Needs tmux, the harness python (tests/lib/vkitty/requirements.txt), the built backend, and a Neovim 0.11.5 for
# case 7 (JNV_NVIM_0115, or the folder env/nvim-0.11.5/nvim-macos-arm64/bin of a parent of the tree: with neither
# the case prints one SKIP line). IM_DEMO_NB names a notebook for cases 2 and 3 in place of the one made from the
# fixtures (examples/demo.ipynb is a playground the repository does not hold). IM_KEEP=DIR keeps the recordings;
# IM_TRIES (3) is the number of attempts of a case the host leaves undecided; IM_OPEN_N (9) the runs of each kind of
# case 5 before it adds pairs, IM_OPEN_COUNTS ("40 160") its numbers of cells and IM_EDIT_WARM_MS (300; 0 with IM_DIAG)
# the editor's work before its :edit, and IM_KEEP=DIR also keeps its sessions' files (DIR/open_COUNT_aATTEMPT/);
# IM_UP_WAIT (300) the seconds case 6 waits for the
# animation to be up; IM_DIAG=1 and IM_PROFILE=1 say where the time of cases 4 and 5 goes
# (tests/lib/outputs/image_measure.lua).
#
#   bash tests/spec/outputs/image_measure.sh [case numbers or names...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
# Beside other sections of a parallel suite (JNV_SECTION_QUIET names a file, given by tests/lib/suite/sections.sh
# to a section's first run) the figures cannot be decided: under the full phase the open-time rule finds too few
# clean sessions and perfclock too few undisturbed runs, so such a run always asks to be run again. It asks at
# once instead and the suite runs this file alone, where every figure and every count is judged against the same
# limits. Nothing else runs here. With no JNV_SECTION_QUIET (JNV_JOBS=1, --section NAME, the second run) every
# case runs as before. tests/spec/suite/image_beside_spec.sh runs this.
if [ -n "${JNV_SECTION_QUIET:-}" ]; then
  IM_ALONE="its timed figures are judged alone (perfclock and D36 decide on a quiet host)"
  printf '%s\n' "$IM_ALONE" > "$JNV_SECTION_QUIET"
  echo "$IM_ALONE"
  exit 0
fi
source "$ROOT/tests/lib/screen/vk_screen.sh"
IMG="$ROOT/tests/fixtures/images"
IMLIB="$ROOT/tests/lib/outputs"
IM_TRIES="${IM_TRIES:-3}"

# IMPY ARGS: the harness python on image_measure.py
IMPY() { "$VKPY" -I -B "$IMLIB/image_measure.py" "$@"; }

# im_init NAME [OPTS [AFTER]]: the editor's init for the run NAME (the recording's name: __align asks its relay for
# marks). OPTS is more fields for setup(), AFTER Lua run after it.
im_init() {
  local name="$1"
  shift
  cat > "$WORK/im_init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
local IM = dofile("$ROOT/tests/lib/outputs/image_measure.lua")
IM.hooks({ out = "$WORK", ctl = "$WORK/ctl_$name", open = ${IM_OPEN:-false}, edit = ${IM_EDIT:-nil}, reader = "${IM_READER:-asis}",
           keys = ${IM_KEYS:-false}, late_redraw_ms = ${IM_LATE_REDRAW_MS:-nil} })
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false, image_scale = 1${1:-} })
${2:-}
LUA
  VK_INIT="$WORK/im_init.lua"
}

# im_keep NAME: IM_KEEP=DIR keeps the recording of NAME in DIR
im_keep() { [ -z "${IM_KEEP:-}" ] || { mkdir -p "$IM_KEEP"; cp -R "$WORK/rec_$1" "$IM_KEEP/" 2>/dev/null; }; }

# the sampler of the host's waits (tests/lib/stream/stream_sampler.py) follows the private tmux server and the
# pane's processes while a run lasts; im_mark names the steps in its readings and in the recording
SAMPLER_PID=""
im_run_begin() {
  RUN="$WORK/run_$1"
  rm -rf "$RUN"; mkdir -p "$RUN"; : > "$RUN/marks.log"
  local roots
  roots="$(tmux display-message -p '#{pid}') $(tmux display-message -p -t "=$S:" '#{pane_pid}' 2>/dev/null)"
  # shellcheck disable=SC2086
  perl -e 'alarm 1800; exec @ARGV' "$VKPY" -I "$ROOT/tests/lib/stream/stream_sampler.py" "$RUN" $roots \
    > "$RUN/sampler.log" 2>&1 &
  SAMPLER_PID=$!
}
im_run_end() {
  [ -n "$SAMPLER_PID" ] || return 0
  touch "$RUN/end"
  _jnv_poll 20 bash -c "! kill -0 $SAMPLER_PID 2>/dev/null" || kill "$SAMPLER_PID" 2>/dev/null
  wait "$SAMPLER_PID" 2>/dev/null
  SAMPLER_PID=""
}
im_mark() {
  vk_mark "$1" "$2" || return 1
  printf '%s\n' "$2" >> "$RUN/marks.log"
}
jnv_on_exit im_run_end

# im_state NAME: the library's state, written to $WORK/state_NAME.json
im_state() {
  rm -f "$WORK/state_$1.json"
  tmux send-keys -t "$S" ":lua __state('$1')" Enter
  _jnv_poll 20 test -s "$WORK/state_$1.json" || { fail_later "image_measure $1: the state of the library was not written"; return 1; }
}
im_get() {
  "$VKPY" -I -B -c 'import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$WORK/state_$1.json" "$2" 2>/dev/null
}

# im_open NAME NB TEXT: the notebook shown in a pane under the relay, TEXT on the screen
im_open() {
  local name="$1" nb="$2" text="$3"
  vk_launch "$name" "$nb" 0
  vk_wait_text "$text" 30 || {
    tmux capture-pane -t "=$S:" -p | cut -c1-120 | head -n 30 >&2
    fail_later "image_measure $name: the notebook did not show '$text' within 30 s"
    return 1
  }
  nv_sync
}

# im_tries NAME CMD...: run CMD (a whole attempt of a case) until it is decided; its status is 0 ok, 1 failed and
# 3 undecided (the host was busy, or for open_time the CPU's state left too few clean sessions); an undecided attempt
# runs again, and still undecided after IM_TRIES it is a failure
IM_ATTEMPT=1
im_tries() {
  local name="$1" t rc
  shift
  for t in $(seq 1 "$IM_TRIES"); do
    IM_ATTEMPT=$t
    "$@"; rc=$?
    case "$rc" in
      0) return 0 ;;
      3) echo "note $name: attempt $t was undecided (the host was busy, or the CPU's state disturbed the sessions: lines above)" ;;
      *) fail_later "image_measure $name: a limit was missed on a run the host did not disturb (lines above)"; return 1 ;;
    esac
  done
  fail_later "image_measure $name: undecided in $IM_TRIES attempts: the host, or the CPU's state, never let the runs decide the limits (the limits are not relaxed)"
  return 1
}

# ------------------------------------------------------------------------------ 8 rust (image_perf.rs)
# im_cargo ARGS: cargo with no conda environment in sight (the suite activates one before its later sections: its CC,
# LD and LDFLAGS are for a clang whose linker cannot read this macOS SDK, so a build that has to relink fails there)
im_cargo() {
  local p="" d IFS=:
  for d in $PATH; do
    case "$d" in "${CONDA_PREFIX:-/nonexistent-conda}"|"${CONDA_PREFIX:-/nonexistent-conda}"/*) ;; *) p="${p:+$p:}$d" ;; esac
  done
  env -u CC -u CXX -u LD -u LDFLAGS -u CFLAGS -u CPPFLAGS -u SDKROOT -u CONDA_BUILD_SYSROOT -u CONDA_PREFIX \
    -u CONDA_DEFAULT_ENV -u CONDA_SHLVL PATH="$p" "$@"
}
RUST_LOG=""
RUST_X=""
RUST_OVER=""
# im_rust: image_perf.rs run once. It holds each limit at the run's machine factor (tests/lib/suite/machine_factor.rs:
# the x column of its table) and follows the runner rule (a row over its held limit within 3 times it on a GitHub
# runner prints a REPORT line and passes); the case reads the table again against the limits so held (the budget
# column times x, the 100 Mpx lines), by the same rule, and a run with a row over its held limit (beyond 3 times it on
# a runner), or with the test failing on a slow host (x over 1.15), is run again (IM_TRIES times), never accepted.
# The REPORT lines of the run it keeps are printed once. At a factor of 1 the held limits are the written ones
im_rust() {
  local t
  [ -n "$RUST_LOG" ] && return 0
  RUST_LOG="$WORK/image_perf.log"
  for t in $(seq 1 "$IM_TRIES"); do
    ( cd "$ROOT/core" && im_cargo perl -e 'alarm 1500; exec @ARGV' cargo test --release -p libjupynvim --test image_perf -- --nocapture --test-threads=1 ) \
      > "$RUST_LOG" 2>&1
    echo "$?" > "$WORK/image_perf.rc"
    RUST_X="$(sed -n 's/^PROBE 5 MB PNG .* \([0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' "$RUST_LOG" | head -n 1)"
    RUST_OVER="$(im_rust_over)"
    if [ "$(cat "$WORK/image_perf.rc")" = 0 ] && [ -n "$RUST_X" ] && [ -z "$RUST_OVER" ]; then break; fi
    [ "$(cat "$WORK/image_perf.rc")" != 0 ] && [ -n "$RUST_X" ] && [ "$(awk -v x="$RUST_X" 'BEGIN { print (x <= 1.15) }')" = 1 ] && [ -z "$RUST_OVER" ] && break
    echo "note rust: attempt $t: x ${RUST_X:-none}, rows over their held limit: ${RUST_OVER:-none} (not a measurement, or a miss: run again)"
  done
  grep '^REPORT ' "$RUST_LOG"
}
# im_rust_over: the rows of $RUST_LOG over their limit held at the factor (the budget column times the x column; the
# 100 Mpx lines' limit times their x), beyond RUNNER_SLACK times it on a GitHub runner (the runner rule)
im_rust_over() {
  local runner=0
  [ "${GITHUB_ACTIONS:-}" != true ] || runner=1
  awk -v r="$runner" -v s="$JNV_MF_RUNNER_SLACK" 'NF >= 4 && $NF ~ /^[0-9.]+$/ && $(NF-1) ~ /^[0-9.]+$/ && $(NF-2) ~ /^[0-9.]+$/ {
    lim = $(NF-1) * $NF; v = $(NF-2) + 0; if (v > lim && !(r && v <= s * lim)) print }' "$RUST_LOG"
  sed -n 's/^\(PREPARE 100 Mpx [A-Z]*\): \([0-9]*\) ms (limit \([0-9]*\) ms x\([0-9.]*\)).*/\1 \2 \3 \4/p' "$RUST_LOG" |
    awk -v r="$runner" -v s="$JNV_MF_RUNNER_SLACK" '{ lim = $(NF-1) * $NF; v = $(NF-2) + 0; if (v > lim && !(r && v <= s * lim)) print }'
}
im_rust_decided() { # the table has no row over its held limit and the test printed it
  [ -n "$RUST_X" ] && [ -z "$RUST_OVER" ]
}
case_8() {
  VK_RAN=$((VK_RAN + 1))
  im_rust
  sed -n '/^case  *cpu ms/,/^$/p' "$RUST_LOG" | head -40
  if [ "$(cat "$WORK/image_perf.rc")" = 0 ] && im_rust_decided; then
    echo "ok rust: every budget of image_perf.rs holds (its limits at x $RUST_X, the run's machine factor)"
  else
    grep -E "over budget|FAILED|panicked|^error" "$RUST_LOG" | head -10
    [ -z "$RUST_OVER" ] || printf 'over its held limit: %s\n' "$RUST_OVER"
    fail_later "image_measure rust: image_perf.rs missed a budget ($RUST_LOG)"
  fi
}

# ---------------------------------------------------------------------------------------- 1 before_after
case_1() {
  VK_RAN=$((VK_RAN + 1))
  local out="$WORK/before_after.out" rc t
  for t in $(seq 1 "$IM_TRIES"); do
    IM_ROOT="$ROOT" IM_CASE=before_after IM_FIX="$IMG" \
      perl -e 'alarm 600; exec @ARGV' nvim --headless -u NONE -c "luafile $IMLIB/image_measure.lua" > "$out" 2>&1
    rc=$?
    cat "$out"
    grep -q UNDECIDED "$out" && { echo "note before_after: attempt $t was undecided"; continue; }
    break
  done
  [ "$rc" -eq 0 ] && ! grep -q '^FAIL' "$out" || fail_later "image_measure before_after: the editor's side missed (lines above)"
  # the library's own part: chunking and wrapping of 5 MB each under 1 ms, from image_perf.rs
  im_rust
  local rows ok=1
  rows="$(grep -E '^(tmux_wrap 5 MB|chunk 5 MB \(4096 byte APCs\)) {2,}[0-9]' "$RUST_LOG")"
  printf '%s\n' "$rows"
  [ "$(printf '%s\n' "$rows" | grep -c .)" = 2 ] || { fail_later "image_measure before_after: image_perf.rs printed no row for the chunking and the wrapping of 5 MB"; ok=0; }
  if [ "$(cat "$WORK/image_perf.rc")" = 0 ] && im_rust_decided; then
    [ "$ok" = 1 ] && echo "ok before_after: library chunking and TMUX_WRAP of 5 MB, each under 1 ms (image_perf.rs, x $RUST_X of the calibration workload)"
  else
    fail_later "image_measure before_after: image_perf.rs missed a budget ($RUST_LOG)"
  fi
}

# ------------------------------------------------------------------------------------------ 4 big_png
IM_BIG_N=5
# the first five runs as the editor is (arrival to the screen is judged on them), the next five with the garbage of
# the Lua reader collected before the clock starts (the UI thread's Lua time is judged on them)
im_big_attempt() {
  local name="big_png_$IM_ATTEMPT" i
  rm -f "$WORK"/big_*.json "$WORK"/align.json
  im_init "$name"
  im_open "$name" "$WORK/nb_big.ipynb" "big_n" 30 || return 1
  im_run_begin "$name"
  im_mark "$name" a0 || return 1
  for i in 1 2 3 4 5; do
    tmux send-keys -t "$S" ":lua __align($i)" Enter
    nv_sync || return 1
  done
  for i in $(seq 1 $((2 * IM_BIG_N))); do
    tmux send-keys -t "$S" ":lua __arm($i, $([ "$i" -gt "$IM_BIG_N" ] && echo true || echo false))" Enter
    nv_sync || return 1
    tmux send-keys -t "$S" ":JupynvimRunCell" Enter
    _jnv_poll 90 test -s "$WORK/big_$i.json" || { fail_later "image_measure $name: run $i: the 5 MB output did not arrive within 90 s"; return 1; }
    sleep 1.5
  done
  im_mark "$name" a1 || return 1
  im_run_end
  vk_quit "$name"
  im_keep "$name"
  IMPY big-report "$WORK/rec_$name" "$RUN" "$WORK" "$((2 * IM_BIG_N))"
}
case_4() {
  VK_RAN=$((VK_RAN + 1))
  # the runner rule's own check first: made-up figures through big-report's and latency-report's checks
  IMPY measure-rule-check || { fail_later "image_measure big_png: the runner rule's own check failed (lines above)"; return 0; }
  IMPY bigpngs "$WORK/big" "$((2 * IM_BIG_N))" || { fail_later "image_measure big_png: cannot make the pictures"; return 0; }
  IMPY nb-big "$WORK/nb_big.ipynb" "$WORK/big" "$((2 * IM_BIG_N))" || { fail_later "image_measure big_png: cannot write the notebook"; return 0; }
  im_tries big_png im_big_attempt
}

# ----------------------------------------------------------------------- the demo notebook, 2 and 3
# im_demo_nb PATH: the notebook of cases 2 and 3: IM_DEMO_NB when it names one, else the demo made from the fixtures
im_demo_nb() {
  if [ -n "${IM_DEMO_NB:-}" ] && [ -f "$IM_DEMO_NB" ]; then cp "$IM_DEMO_NB" "$1"; return 0; fi
  IMPY nb-demo "$1" "$IMG" || { fail_later "image_measure: cannot write the demo notebook"; return 1; }
}

# im_anim_up NAME [SECS]: the animation of the notebook is up in the library (its frames uploaded)
im_anim_up() {
  local name="$1" secs="${2:-90}" i n=0
  for i in $(seq 1 "$secs"); do
    im_state "$name" || return 1
    n="$(im_get "$name" 'len(d["anims"])')"
    [ "$n" -ge 1 ] 2>/dev/null && return 0
    sleep 1
  done
  fail_later "image_measure $name: no animation is up after $secs s"
  return 1
}

# im_fakes: fake magick, convert, chafa, identify and gm in $WORK/fakebin; each appends its command line to
# $WORK/fake_record and fails, so a tree that calls one gets nothing and leaves a line
im_fakes() {
  local p
  mkdir -p "$WORK/fakebin"
  : > "$WORK/fake_record"
  for p in magick convert chafa identify gm; do
    printf '#!/bin/sh\necho "%s $*" >> "%s"\nexit 1\n' "$p" "$WORK/fake_record" > "$WORK/fakebin/$p"
    chmod +x "$WORK/fakebin/$p"
  done
}

# ---------------------------------------------------------------------------------------- 2 noproc
# im_noproc_run NAME OPTS: the demo notebook opened with the fakes first on PATH; the GIF animating (graphics) or
# the block characters drawn (text mode)
im_noproc_run() {
  local name="$1" opts="$2" mode="$3"
  im_fakes
  im_demo_nb "$WORK/nb_$name.ipynb" || return 1
  im_init "$name" "$opts"
  VK_ENV="PATH=$WORK/fakebin:$PATH"
  im_open "$name" "$WORK/nb_$name.ipynb" "img1" 40 || { VK_ENV=""; return 1; }
  VK_ENV=""
  im_run_begin "$name"
  im_mark "$name" n0 || return 1
  if [ "$mode" = graphics ]; then
    vk_wait_placeholders 40 || fail_later "image_measure $name: no placeholder appeared within 40 s"
    im_anim_up "$name" 90 || true
    sleep 2
    im_mark "$name" play0 || return 1
    sleep 4
    im_mark "$name" play1 || return 1
  else
    _jnv_poll 40 ic_has_half_block || fail_later "image_measure $name: no block character appeared within 40 s"
    sleep 3
  fi
  im_state "$name" || true
  im_mark "$name" n1 || return 1
  im_run_end
  vk_quit "$name"
  im_keep "$name"
  # the fakes were first on PATH in the editor (a call would have reached one)
  local fake
  fake="$(im_get "$name" 'd.get("magick", "")')"
  case "$fake" in
    "$WORK"/fakebin/*) echo "ok $name: the editor resolves magick to the fake ($fake)" ;;
    *) fail_later "image_measure $name: magick resolves to '$fake' in the editor, not to the fake: the check proves nothing" ;;
  esac
  if [ -s "$WORK/fake_record" ]; then
    echo "$(grep -c '' "$WORK/fake_record") calls of the fake programs:" >&2
    head -n 12 "$WORK/fake_record" >&2
    fail_later "image_measure $name: $(grep -c '' "$WORK/fake_record") process(es) of magick, convert, chafa, identify or gm were started opening the notebook"
  else
    echo "ok $name: no magick, convert, chafa, identify or gm was started"
  fi
  if [ "$mode" = graphics ]; then
    IMPY anim-window "$WORK/rec_$name" play0 play1 apc-max=0 changes-min=8 \
      || fail_later "image_measure $name: the GIF in view did not animate with no bytes (anim-window play0..play1)"
    IMPY prepare-report "$WORK/prepare.jsonl" "$RUN" n0 n1 gif 150
  else
    [ "$(im_get "$name" 'd.get("renderer", "")')" = text ] \
      && echo "ok $name: the renderer is the text one" \
      || fail_later "image_measure $name: the renderer is '$(im_get "$name" 'd.get("renderer", "")')', not text"
  fi
}
im_noproc_attempt() {
  rm -f "$WORK/prepare.jsonl"
  im_noproc_run "noproc_g$IM_ATTEMPT" "" graphics || return 1
  im_noproc_run "noproc_t$IM_ATTEMPT" ", image_renderer = 'text'" text
}
ic_has_half_block() { tmux capture-pane -t "=$S:" -p | grep -q "$(printf '\xe2\x96\x80')"; }
case_2() {
  VK_RAN=$((VK_RAN + 1))
  im_tries noproc im_noproc_attempt
}

# -------------------------------------------------------------------------------------- 3 offscreen
im_offscreen_attempt() {
  local name=offscreen t0 t1
  im_demo_nb "$WORK/nb_$name.ipynb" || return 1
  im_init "$name"
  im_open "$name" "$WORK/nb_$name.ipynb" "img1" 40 || return 1
  vk_wait_placeholders 40 || fail_later "image_measure $name: no placeholder appeared within 40 s"
  im_anim_up "$name" 90 || true
  sleep 2
  im_run_begin "$name"
  im_mark "$name" play0 || return 1
  sleep 4
  im_mark "$name" play1 || return 1
  k ":$" Enter
  nv_sync || return 1
  sleep 2
  im_state "$name" || true
  cp "$WORK/state_$name.json" "$WORK/state_${name}_off0.json" 2>/dev/null
  im_mark "$name" off0 || return 1
  sleep 30
  im_mark "$name" off1 || return 1
  im_state "$name" || true
  cp "$WORK/state_$name.json" "$WORK/state_${name}_off1.json" 2>/dev/null
  im_run_end
  vk_quit "$name"
  im_keep "$name"
  IMPY anim-window "$WORK/rec_$name" play0 play1 changes-min=8 \
    || fail_later "image_measure $name: the GIF in view did not animate (anim-window play0..play1)"
  IMPY anim-window "$WORK/rec_$name" off0 off1 apc-max=0 changes-max=0 \
    || fail_later "image_measure $name: the GIF off screen sent bytes or changed in 30 s (anim-window off0..off1)"
  t0="$(im_get "${name}_off0" 'd.get("swap_ticks", "none")')"; t1="$(im_get "${name}_off1" 'd.get("swap_ticks", "none")')"
  case "$t0$t1" in
    *none*|"") fail_later "image_measure $name: the library counts no swap ticks" ;;
    *) if [ "$t0" = "$t1" ]; then echo "ok $name: no swap tick off screen in 30 s ($t0 ticks before, $t1 after)"
       else fail_later "image_measure $name: $((t1 - t0)) swap ticks in 30 s with the GIF off screen"; fi ;;
  esac
  return 0
}
case_3() {
  VK_RAN=$((VK_RAN + 1))
  im_offscreen_attempt
}

# ------------------------------------------------------------------------------------------ 5 open_time
IM_OPEN_N=${IM_OPEN_N:-9}
IM_OPEN_CLEAN=9          # the clean sessions of each kind a figure is judged on (image_measure.py OPEN_CLEAN)
IM_OPEN_MAX_PAIRS=27     # the most pairs an attempt runs to get them (image_measure.py OPEN_MAX_PAIRS)
IM_OPEN_ASIS_N=${IM_OPEN_ASIS_N:-3}
IM_OPEN_COUNTS=${IM_OPEN_COUNTS:-40 160}
# im_open_one KIND I COUNT READER: the notebook of KIND (plots or text) with COUNT cells opened in a session of its own,
# then its twin opened with :edit in that running editor; their open times in $WORK/open_KIND_COUNT_I.json and
# $WORK/edit_KIND_COUNT_I.json (the editor's clock from the read to the first render and to the last). READER linear:
# the backend's pipe read by the linear stand-in for this tree's Lua reader (tests/lib/outputs/image_measure.lua,
# o.reader), as the open is judged; asis: by the editor's own reader, the figure printed beside it (I is then asis<n>)
im_open_one() {
  local kind="$1" i="$2" n="$3" reader="${4:-linear}" name="open_${1}_${3}_${2}_$IM_ATTEMPT" f
  rm -f "$WORK/open.json" "$WORK/edit.json"
  IM_OPEN=true IM_READER="$reader" IM_EDIT="'$WORK/nb_${kind}_${n}_e.ipynb'" im_init "$name"
  vk_launch "$name" "$WORK/nb_${kind}_${n}.ipynb" 0
  _jnv_poll 90 test -s "$WORK/edit.json" || {
    tmux capture-pane -t "=$S:" -p | cut -c1-120 >&2
    for f in open edit; do [ -f "$WORK/${f}_stuck.json" ] && { echo "--- the $f has not settled:"; cut -c1-20000 "$WORK/${f}_stuck.json"; echo; }; done
    fail_later "image_measure open_time: $kind $n $i: no open time$([ -s "$WORK/open.json" ] && echo " of the :edit") within 90 s"
    return 1
  }
  cp "$WORK/open.json" "$WORK/open_${kind}_${n}_${i}.json"
  cp "$WORK/edit.json" "$WORK/edit_${kind}_${n}_${i}.json"
  for f in open edit; do
    if [ -f "$WORK/${f}_by.json" ]; then
      echo "--- the $f of $kind $n $i: the time of the calls before its first render (IM_DIAG, ms)"; cat "$WORK/${f}_by.json"; echo
      rm -f "$WORK/${f}_by.json"
    fi
    if [ -f "$WORK/${f}_profile.txt" ]; then
      echo "--- the $f of $kind $n $i, where its first 100 ms go (IM_PROFILE)"; cut -c1-260 "$WORK/${f}_profile.txt"
      rm -f "$WORK/${f}_profile.txt"
    fi
  done
  vk_quit "$name"
  # when the first picture comes after the notebook's text (the waits of the pipeline before its first upload)
  [ "$kind" = plots ] && [ "$i" != 0 ] && [ "$reader" = linear ] && IMPY open-first-image "$WORK/rec_$name" "$WORK/first_image_${n}_$i.json"
  return 0
}
# im_open_pair TAG COUNT READER K: the K-th pair of alternating sessions, tagged TAG (plots first when K is odd, text
# first when it is even)
im_open_pair() {
  local tag="$1" n="$2" reader="$3" first=plots second=text
  [ $(($4 % 2)) -eq 1 ] || { first=text; second=plots; }
  im_open_one "$first" "$tag" "$n" "$reader" && im_open_one "$second" "$tag" "$n" "$reader"
}
# im_open_attempt COUNT: IM_OPEN_N (nine) alternating pairs of sessions at COUNT cells, after one pair that is not
# counted; then one more pair at a time while the CPU's state (D36, image_measure.py open-clean) has left fewer than nine
# sessions of either kind clean, up to 27 pairs; then three alternating pairs with the editor's own reader (printed).
# Every figure is judged on the clean sessions (fewer than nine of a kind: undecided, and the attempt runs again).
im_open_attempt() {
  local n="$1" i pairs counts
  # (the files of an earlier attempt go: the report and IM_KEEP read this attempt's sessions only)
  rm -f "$WORK"/open_*_"$n"_*.json "$WORK"/edit_*_"$n"_*.json "$WORK"/first_image_"$n"_*.json
  im_run_begin "open_${n}_$IM_ATTEMPT"
  # one pair that is not counted: the files, the library and the backend are in the caches
  im_open_one plots 0 "$n" && im_open_one text 0 "$n" || return 1
  echo o0 >> "$RUN/marks.log"
  for pairs in $(seq 1 "$IM_OPEN_N"); do
    im_open_pair "$pairs" "$n" linear "$pairs" || return 1
  done
  counts="$(IMPY open-clean "$WORK" "$n" $(seq 1 "$pairs"))" || return 1
  while ! im_open_enough "$counts" && [ "$pairs" -lt "$IM_OPEN_MAX_PAIRS" ]; do
    pairs=$((pairs + 1))
    im_open_pair "$pairs" "$n" linear "$pairs" || return 1
    counts="$(IMPY open-clean "$WORK" "$n" $(seq 1 "$pairs"))" || return 1
  done
  echo "note open_time $n: $pairs pairs run, $counts clean"
  echo o1 >> "$RUN/marks.log"
  for i in $(seq 1 "$IM_OPEN_ASIS_N"); do
    im_open_pair "asis$i" "$n" asis "$i" || return 1
  done
  sleep 0.3
  im_run_end
  if [ -n "${IM_KEEP:-}" ]; then
    mkdir -p "$IM_KEEP/open_${n}_a$IM_ATTEMPT"
    cp "$WORK"/open_*_"$n"_*.json "$WORK"/edit_*_"$n"_*.json "$IM_KEEP/open_${n}_a$IM_ATTEMPT/"
  fi
  IMPY open-report "$WORK" "$RUN" "$n" "$IM_OPEN_ASIS_N" $(seq 1 "$pairs")
}
# im_open_clock COUNT: the clock's own check. One session of text at COUNT cells and its :edit, the loop held 40 ms right
# after the redraw that draws the first render of each (IM_LATE_REDRAW_MS): the first render is timed at the end of that
# redraw, before the hold, where the loop's timer comes only after it (image_measure.py open-clock-check). The timer's
# moment once split a runner's sessions into two groups about 14 ms apart.
im_open_clock() {
  local n="$1" name="open_clock_$1"
  rm -f "$WORK/open.json" "$WORK/edit.json"
  IM_LATE_REDRAW_MS=40 IM_OPEN=true IM_READER=linear IM_EDIT="'$WORK/nb_text_${n}_e.ipynb'" im_init "$name"
  vk_launch "$name" "$WORK/nb_text_${n}.ipynb" 0
  if ! _jnv_poll 90 test -s "$WORK/edit.json"; then
    vk_quit "$name"
    echo "FAIL image_measure open_time: the clock's own check had no open time within 90 s"
    return 1
  fi
  vk_quit "$name"
  IMPY open-clock-check "$WORK/open.json" "$WORK/edit.json" 40
}
# im_open_enough "plots=P text=T": at least nine clean sessions of each kind
im_open_enough() {
  local p t
  p="${1#plots=}"; p="${p%% *}"; t="${1##*text=}"
  [ "$p" -ge "$IM_OPEN_CLEAN" ] 2>/dev/null && [ "$t" -ge "$IM_OPEN_CLEAN" ] 2>/dev/null
}
case_5() {
  VK_RAN=$((VK_RAN + 1))
  local n
  # the session rule's own check first: made-up sessions through open-report (image_measure.py open-rule-check)
  IMPY open-rule-check || { fail_later "image_measure open_time: the session rule's own check failed (lines above)"; return 0; }
  for n in $IM_OPEN_COUNTS; do
    IMPY nb-open "$WORK/nb_plots_$n.ipynb" "$IMG" "$n" plots a && IMPY nb-open "$WORK/nb_text_$n.ipynb" "$IMG" "$n" text a \
      && IMPY nb-open "$WORK/nb_plots_${n}_e.ipynb" "$IMG" "$n" plots e && IMPY nb-open "$WORK/nb_text_${n}_e.ipynb" "$IMG" "$n" text e \
      || { fail_later "image_measure open_time: cannot write the notebooks of $n cells"; return 0; }
    # (both kinds as Jupyter writes a notebook: the figures compare what users open)
    IMPY nb-form "$WORK/nb_plots_$n.ipynb" "$WORK/nb_text_$n.ipynb" "$WORK/nb_plots_${n}_e.ipynb" "$WORK/nb_text_${n}_e.ipynb" \
      || { fail_later "image_measure open_time: the notebooks of $n cells are not as Jupyter writes them (lines above)"; return 0; }
    if [ "$n" = "${IM_OPEN_COUNTS%% *}" ]; then
      im_open_clock "$n" || { fail_later "image_measure open_time: the clock's own check failed (lines above)"; return 0; }
    fi
    im_tries "open_time_$n" im_open_attempt "$n"
  done
}

# im_sync_slow: nv_sync for a TUI whose output waits in front of a 60 KB/s link: a key reaches the editor behind what the link
# still holds, so the barrier is asked up to three times, 40 s each (a barrier is setup here, not the thing measured: the
# echo of the typed keys is)
im_sync_slow() {
  local t n
  for t in 1 2 3; do
    [ -f "$WORK/sync_n" ] && read -r _JNV_SYNC < "$WORK/sync_n"
    n=$((${_JNV_SYNC:-0} + 1))
    printf '%s\n' "$n" > "$WORK/sync_n"
    tmux send-keys -t "$S" ":lua __sync($n)" Enter
    jnv_wait_file_eq "$WORK/sync" "$n" 40 && return 0
  done
  IM_BARRIER_FAILED=1
  echo "note: the editor took no command in 120 s (a barrier before the keys are typed); its screen and status:"
  tmux capture-pane -t "=$S:" -p | cut -c1-150 | grep -v '^ *$' | tail -n 6
  cut -c1-400 "$WORK/status.json" 2>/dev/null
  return 1
}
IM_BARRIER_FAILED=0
# im_quit_slow NAME: quit the editor behind the slow link (vk_quit's Escape before the colon is read as Alt-colon when the
# link delivers both in one read)
im_quit_slow() {
  local name="$1"
  tmux send-keys -t "$S" C-c
  sleep 0.5
  tmux send-keys -t "$S" ":qa!" Enter
  jnv_wait_file_eq "$WORK/rec_$name/done" done 60 \
    || fail_later "image_measure $name: the recording did not finish within 60 s of :qa!"
  stop_session
}

# ---------------------------------------------------------------------------------------- 6 latency_60k
# im_status_up: the editor's status file (written every 300 ms by its own timer) says the animation is up
im_status_up() {
  "$VKPY" -I -B -c 'import json, sys
try:
    d = json.load(open(sys.argv[1]))
    sys.exit(0 if any(i.get("state") == "up" and i.get("anim") for i in d.get("imgs", [])) else 1)
except Exception:
    sys.exit(1)' "$WORK/status.json" 2>/dev/null
}
IM_TYPED_N=20
# im_lat_run TAG KIND: the notebook (with its animation: KIND gif, without: none) on a 60 KB/s link, twenty letters
# typed into the cell above it; the editor's clock for each letter and the recording go to the report
im_lat_run() {
  local tag="$1" kind="$2" name="lat_${1}_$IM_ATTEMPT" script i letters="abcdefghjklmnpqrstuv" n=0
  rm -f "$WORK/keys.json" "$WORK/align.json"
  # 16 frames of 480 x 320 at 80 ms, a gradient and a moving circle: the frames deflate to a few KB each, which a
  # 60 KB/s link takes in seconds (the fixture anim.gif is noise-like and takes minutes)
  [ -f "$WORK/lat.gif" ] || "$VKPY" -I -B "$IMLIB/make_gif.py" "$WORK/lat.gif" 480 320 16 8 \
    || { fail_later "image_measure latency_60k: cannot make the GIF"; return 1; }
  IMPY nb-type "$WORK/nb_$tag.ipynb" "$WORK/lat.gif" "$kind" || { fail_later "image_measure latency_60k: cannot write the notebook"; return 1; }
  IM_KEYS=true im_init "$name"
  script="$WORK/launch_$name.sh"
  printf '%s\n' "cd $WORK && $VKPY -I $VK/relay.py --rec $WORK/rec_$name --ctl $WORK/ctl_$name --respond ghostty --no-shm --no-file -- $VKPY -I -B $ROOT/tests/lib/stream/tty_relay.py --out-rate 60 -- env XDG_STATE_HOME=$WORK/state nvim -u $WORK/im_init.lua $WORK/nb_$tag.ipynb" > "$script"
  stop_session
  tmux new-session -d -s "$S" -x 160 -y 50
  tmux send-keys -t "$S" "sh $script" Enter
  vk_wait_text "type below" 90 || { tmux capture-pane -t "=$S:" -p | cut -c1-120 >&2; fail_later "image_measure $name: the notebook did not show within 90 s"; return 1; }
  if [ "$kind" = gif ]; then
    # the 16 frames cross the link at 60 KB/s and the editor takes no key while they do: the animation is up when
    # the editor's own status file says it holds them
    _jnv_poll "${IM_UP_WAIT:-300}" im_status_up || { fail_later "image_measure $name: the animation was not up within ${IM_UP_WAIT:-300} s (the editor's status: $(cat "$WORK/status.json" 2>/dev/null))"; im_keep "$name"; }
  fi
  sleep 3
  im_sync_slow || return 1
  for i in 1 2 3 4 5; do
    tmux send-keys -t "$S" ":lua __align($i)" Enter
    im_sync_slow || return 1
  done
  tmux send-keys -t "$S" ":lua __keys(true)" Enter
  im_sync_slow || return 1
  im_mark "$name" k0 || return 1
  tmux send-keys -t "$S" o
  sleep 0.8
  while [ "$n" -lt "$IM_TYPED_N" ]; do
    tmux send-keys -t "$S" -l "${letters:$n:1}"
    sleep 0.7
    n=$((n + 1))
  done
  sleep 1
  im_mark "$name" k1 || return 1
  # (C-c leaves insert mode: an Escape that the link delivers in the same read as the colon after it is read as Alt-colon,
  # and what follows is typed into the cell)
  tmux send-keys -t "$S" C-c
  sleep 0.5
  tmux send-keys -t "$S" ":lua __keys(false)" Enter
  im_sync_slow || return 1
  cp "$WORK/keys.json" "$WORK/keys_$tag.json" && cp "$WORK/align.json" "$WORK/align_$tag.json" \
    || { fail_later "image_measure $name: the editor wrote no key times"; return 1; }
  im_quit_slow "$name"
  im_keep "$name"
}
im_lat_attempt() {
  IM_BARRIER_FAILED=0
  im_run_begin "lat_$IM_ATTEMPT"
  echo b0 >> "$RUN/marks.log"
  if ! im_lat_run gif gif || ! im_lat_run none none; then
    # an editor that takes no command while the host starves the relay and the link in front of it is a disturbed run (the
    # sampler says whether the processes of the run waited for a CPU), else a failure
    echo b1 >> "$RUN/marks.log"
    sleep 0.3
    im_run_end
    if [ "$IM_BARRIER_FAILED" = 1 ] && ! IMPY host-busy "$RUN" b0 b1; then return 3; fi
    [ "$IM_BARRIER_FAILED" = 1 ] && fail_later "image_measure latency_60k: the editor took no command in 120 s with the host quiet (a barrier before the keys are typed)"
    return 1
  fi
  im_run_end
  IMPY latency-report "$WORK" "$RUN" "$WORK/rec_lat_gif_$IM_ATTEMPT" "$WORK/rec_lat_none_$IM_ATTEMPT" "$IM_TYPED_N"
}
case_6() {
  VK_RAN=$((VK_RAN + 1))
  IMPY measure-rule-check || { fail_later "image_measure latency_60k: the runner rule's own check failed (lines above)"; return 0; }
  im_tries latency_60k im_lat_attempt
}

# ------------------------------------------------------------------------------------------ 7 swap011
# im_nvim_0115_dir: the folder of a Neovim 0.11.5 (JNV_NVIM_0115 names it; else the isolated copy of a folder env/
# that a parent of the tree holds), or nothing
im_nvim_0115_dir() {
  local p d
  if [ -n "${JNV_NVIM_0115:-}" ]; then
    [ -x "$JNV_NVIM_0115/nvim" ] && printf '%s' "$JNV_NVIM_0115"
    return 0
  fi
  p="$ROOT"
  while [ "$p" != "/" ] && [ -n "$p" ]; do
    d="$p/env/nvim-0.11.5/nvim-macos-arm64/bin"
    if [ -x "$d/nvim" ]; then printf '%s' "$d"; return 0; fi
    p="$(dirname "$p")"
  done
  return 0
}
# im_mark_async NAME MARK: ask the relay for a mark and go on at once (the ack is waited for later)
im_mark_async() {
  rm -f "$WORK/ctl_$1.ack"
  perl -e 'alarm 10; open(my $f, ">", $ARGV[0]) or exit 1; print $f "mark $ARGV[1]\n"; close $f' "$WORK/ctl_$1" "$2"
  printf '%s\n' "$2" >> "$RUN/marks.log"
}
im_swap_attempt() {
  local name="swap011_$IM_ATTEMPT" nv="$1" start
  IMPY nb-anim "$WORK/nb_$name.ipynb" "$IMG/anim.gif" || { fail_later "image_measure swap011: cannot write the notebook"; return 1; }
  im_init "$name"
  VK_ENV="PATH=$nv:$PATH"
  im_open "$name" "$WORK/nb_$name.ipynb" "img1" 40 || { VK_ENV=""; return 1; }
  VK_ENV=""
  vk_wait_placeholders 40 || fail_later "image_measure $name: no placeholder appeared within 40 s"
  im_anim_up "$name" 90 || true
  sleep 3
  im_run_begin "$name"
  im_mark "$name" p0 || return 1
  sleep 2
  tmux send-keys -t "$S" ":lua __redraws(true)" Enter
  nv_sync || return 1
  im_mark_async "$name" s0
  start=$SECONDS
  # Six scroll keys every 0.1 s: a held key's pace (60 a second, twice a usual key repeat), which keeps the editor
  # redrawing with no pause of 150 ms. Sent with no pause at all, the keys come as fast as this machine starts tmux
  # clients: about 2000 a second in an Ubuntu container, more than the editor takes, which then works off a backlog
  # of typed keys for 13 to 15 s, and while keys wait Neovim (0.11.5 and 0.12.6 alike) draws none of the highlight
  # changes a timer makes: the GIF read 0 and 1 frame changes there, and 72 and 73 of 72.5 paced.
  while [ $((SECONDS - start)) -lt 6 ]; do
    tmux send-keys -t "$S" C-e C-e C-e C-y C-y C-y
    sleep 0.1
  done
  im_mark_async "$name" s1
  jnv_wait_file_eq "$WORK/ctl_$name.ack" s1 40 || fail_later "image_measure $name: the relay did not acknowledge mark s1"
  im_run_end
  # the keys still queued in the editor drain before it quits; the redraws it counted are read after them
  nv_sync || true
  tmux send-keys -t "$S" ":lua __redraws(false)" Enter
  nv_sync || true
  vk_quit "$name"
  im_keep "$name"
  IMPY anim-rate "$WORK/rec_$name" s0 s1 80 0.9 0 "$RUN" "$WORK/redraws.json"
}
case_7() {
  VK_RAN=$((VK_RAN + 1))
  local nv
  nv="$(im_nvim_0115_dir)"
  if [ -z "$nv" ]; then
    echo "SKIP swap011: no Neovim 0.11.5 (JNV_NVIM_0115 names its folder)"
    return 0
  fi
  im_tries swap011 im_swap_attempt "$nv"
}

run_names() {
  local args=() a
  for a in "$@"; do
    case "$a" in
      before_after) a=1 ;; noproc) a=2 ;; offscreen) a=3 ;; big_png) a=4 ;; open_time) a=5 ;;
      latency_60k) a=6 ;; swap011) a=7 ;; rust) a=8 ;;
    esac
    args+=("$a")
  done
  run_cases ${args[@]+"${args[@]}"}
}

run_names "$@"
[ "$VK_RAN" -gt 0 ] || [ -n "${JNV_SHARD:-}" ] || fail_later "no case selected"
finish "image measure"
