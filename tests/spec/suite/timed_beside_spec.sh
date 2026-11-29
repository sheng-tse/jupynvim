#!/usr/bin/env bash
# The timed checks of the stream tests beside other sections. In a parallel
# suite a section's first run has others of the same suite running at once,
# so a 1-minute load under the CPU count does not mean a quiet host, and a
# timed check judged there fails on noise (rpc_reader_spec B3 did, at a load
# of 14.6 on 16 CPUs). The runner gives each such first run JNV_SECTION_QUIET
# (tests/lib/suite/sections.sh): a run that cannot decide writes one line to
# that file and ends 0, and the suite runs it again alone, where it decides.
# This spec runs each kind of timed check with JNV_COALESCE_FORCE_OVER=1
# (every timed run reads as over its limit) and JNV_SECTION_QUIET set: the
# run must end 0, print a DEFERRED line, write exactly one line naming the
# checks to that file, and fail nothing. Kinds: the budget() of the three
# Lua specs (rpc_reader_spec, rpc_garbage_spec, stream_text_spec), the
# budgeted() of the five language-server specs that have a budget
# (bridge_text_spec B1 to B3, B18 to B21 and B23, kernel_wait_spec B22, translate_spec B3, edit_spec B9, B13, B25 and B26, save_spec B14, B15 and B24, save_plugins_spec B16 and B17, answers_spec B10 and B12,
# env_spec E6, root_spec B8; bridge_notebook_spec has none), the B6 lateness of redraw_rate.py, the S1
# bound and the S8 count of stream_batches.py and a case of kernel_stall.py.
#
#   bash tests/spec/suite/timed_beside_spec.sh
#
# Needs the binary and the library (cd core && cargo build --release) and the
# conda env jupynvim active for the python drivers, as the suite has them.
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$JNV_REPO"
cd "$ROOT" || exit 1
# a suite's own variables must not steer the runs below
unset JNV_SECTION_QUIET JNV_COALESCE_DECIDE JNV_SPEC_LOGS
D="$(mktemp -d "$TMPDIR/beside.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }
fails=0
chk() { if [ "$2" = 0 ]; then echo "  ok $1"; else echo "FAIL $1${3:+  -- $3}"; fails=$((fails + 1)); fi; }
# run NAME WANT CMD...: CMD with the file and the seam; WANT is a word each check the file names has
run() {
  local name="$1" want="$2" out rc lines
  shift 2
  : > "$D/$name.quiet"
  out=$(JNV_SECTION_QUIET="$D/$name.quiet" JNV_COALESCE_FORCE_OVER=1 \
    perl -e 'alarm 600; exec { $ARGV[0] } @ARGV or do { print STDERR "exec $ARGV[0]: $!\n"; exit 127 }' "$@" 2>&1)
  rc=$?
  printf '%s\n' "$out" > "$D/$name.out"
  # (the failed checks are named: the outputs go with the run, and a failure on a loaded CI runner has nothing else)
  chk "$name: the run ends 0 beside other sections with every timed check over its limit" "$rc" \
    "rc $rc, last line: $(printf '%s\n' "$out" | tail -1); failed: $(printf '%s\n' "$out" | grep -E '^FAIL|\[FAIL\]' | head -4 | cut -c1-240 | tr '\n' '|')"
  printf '%s\n' "$out" | grep -q 'DEFERRED'
  chk "$name: it says which checks it deferred (a DEFERRED line)" $?
  # (kernel_stall prints a failed case's checks before its rule takes the case back, as it does on a busy host)
  printf '%s\n' "$out" | awk '/DEFERRED/ { d = NR } /^FAIL|\[FAIL\]/ { f = NR } END { exit !(f == 0 || f < d) }'
  chk "$name: no check failed that a deferral did not take back" $? "$(printf '%s\n' "$out" | grep -E '^FAIL|\[FAIL\]' | tail -2)"
  lines=$(wc -l < "$D/$name.quiet" | tr -d ' ')
  [ "$lines" = 1 ] && grep -qE "^[0-9]+ timing check\(s\) over their limit beside other sections: .*$want" "$D/$name.quiet"
  chk "$name: one line in JNV_SECTION_QUIET names the deferred checks ($want)" $? "$lines lines: $(head -c 200 "$D/$name.quiet")"
}

run rpc_reader_spec "B3" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/backend/rpc_reader_spec.lua" -c 'cquit 3'
run rpc_garbage_spec "G2" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/backend/rpc_garbage_spec.lua" -c 'cquit 3'
run stream_text_spec "B4" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/outputs/stream_text_spec.lua" -c 'cquit 3'
run redraw_rate "R2 B6" python -u tests/e2e/redraw_rate.py
run stream_batches "S1.*S8" python -u tests/e2e/stream_batches.py s1 s8
run kernel_stall "k2" python -u tests/e2e/kernel_stall.py k2
run bridge_text_spec "B1.*B21.*B23" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/lsp/bridge_text_spec.lua" -c 'cquit 3'
run kernel_wait_spec "B22" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/lsp/kernel_wait_spec.lua" -c 'cquit 3'
run translate_spec "B3" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/lsp/translate_spec.lua" -c 'cquit 3'
run edit_spec "B9.*B13.*B25.*B26" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/lsp/edit_spec.lua" -c 'cquit 3'
run save_spec "B14.*B15.*B24" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/lsp/save_spec.lua" -c 'cquit 3'
run save_plugins_spec "B16.*B17" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/lsp/save_plugins_spec.lua" -c 'cquit 3'
run answers_spec "B10.*B12" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/lsp/answers_spec.lua" -c 'cquit 3'
run env_spec "E6 B5" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/lsp/env_spec.lua" -c 'cquit 3'
run root_spec "B8" nvim --headless -u NONE -c "luafile $ROOT/tests/spec/lsp/root_spec.lua" -c 'cquit 3'

if [ "$fails" = 0 ]; then
  echo
  echo "ALL TIMED BESIDE CHECKS PASSED"
  exit 0
fi
echo
echo "$fails TIMED BESIDE CHECKS FAILED (outputs in $D, removed with the run; JNV_KEEP_RUN=1 keeps them)"
exit 1
