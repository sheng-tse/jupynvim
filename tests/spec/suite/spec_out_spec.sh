#!/usr/bin/env bash
# spec_out, the function run_all.sh hands every headless spec's output to,
# taken from the file that defines it and run on made-up spec outputs: what
# it prints and what it keeps. A failed headless spec must name its failing
# checks in the suite's output (its FAIL lines, or its last lines when it
# stopped before any), and its whole output must be kept in the run dir and,
# with JNV_SPEC_LOGS, beside it. Without this check a rewrite of run_all.sh
# could drop that and the suite would only say which spec failed. The
# suite's table hands spec_out a spec's output through marker_spec and
# exit_spec, which name the spec by its path: they run here too, on a
# made-up nvim, and must keep that output under the spec's name.
#
#   bash tests/spec/suite/spec_out_spec.sh
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$JNV_REPO"
# a suite run with JNV_SPEC_LOGS set must not get these made-up outputs, and
# a suite's run id must not steer them
unset JNV_SPEC_LOGS JNV_SPEC_RUN_ID

src=""
for f in "$ROOT/tests/run_all.sh" "$ROOT"/tests/lib/*/*.sh; do
  if [ -f "$f" ] && grep -q '^spec_out() {$' "$f"; then src="$f"; break; fi
done
if [ -z "$src" ]; then
  echo "FAIL no spec_out() in tests/run_all.sh or tests/lib/*/*.sh"
  exit 1
fi
echo "spec_out() from ${src#"$ROOT"/}"
eval "$(sed -n '/^spec_out() {$/,/^}$/p' "$src")"

# inside the run dir, which test_env.sh removes
D="$(mktemp -d "$TMPDIR/specout.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }
fails=0
chk() { if [ "$2" = 0 ]; then echo "  ok $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

pass_out=$(printf '%s\n' "-- A" "  ok A1 one" "" "ALL X CHECKS PASSED")
got=$(JNV_RUN_ROOT="$D" spec_out passing 0 "$pass_out")
[ "$got" = "ALL X CHECKS PASSED" ]; chk "a passing spec shows its last line only" $?
cmp -s <(printf '%s\n' "$pass_out") "$D/specs/passing.log"; chk "and its whole output is kept in specs/passing.log" $?

fail_out=$(printf '%s\n' "  ok A1 one" "FAIL D6 submit on the UI thread p99 under 20 us  -- run1 p99 21 us" "  ok D7" \
  "FAIL: H2 named" "" "NATIVE: 2 CHECK(S) FAILED")
got=$(JNV_RUN_ROOT="$D" spec_out failing 1 "$fail_out")
want=$(printf '%s\n' "FAIL D6 submit on the UI thread p99 under 20 us  -- run1 p99 21 us" "FAIL: H2 named" \
  "NATIVE: 2 CHECK(S) FAILED")
[ "$got" = "$want" ]; chk "a failing spec shows its FAIL lines, then its last line" $?
cmp -s <(printf '%s\n' "$fail_out") "$D/specs/failing.log"; chk "and its whole output is kept" $?

# a check's line can follow image escapes on the same log line, which end in a backslash
esc_out=$(printf '%s\n' "  ok A1 one" '_Ga=d,d=i,i=7,q=2\_Ga=p,U=1,i=7,p=1,c=48,r=16,q=2\FAIL G18 notice -- late' \
  "FAIL G19 plain" "" "2 RESTART GUARD CHECKS FAILED")
got=$(JNV_RUN_ROOT="$D" spec_out escaped 1 "$esc_out")
want=$(printf '%s\n' "FAIL G18 notice -- late" "FAIL G19 plain" "2 RESTART GUARD CHECKS FAILED")
[ "$got" = "$want" ]; chk "a FAIL line after image escapes is shown too, without them" $?

crash_out=$(for i in $(seq 1 30); do echo "line $i"; done; echo "E5113: Error while calling lua chunk: x.lua:3: boom")
got=$(JNV_RUN_ROOT="$D" spec_out crashed 3 "$crash_out")
want=$(printf '%s\n' "$crash_out" | tail -n 15)
[ "$got" = "$want" ]; chk "a spec that stopped before any FAIL line shows its last 15 lines" $?

# a measurement over its limit on a GitHub runner, within 3 times it, prints a REPORT line and passes
# (tests/lib/suite/machine_factor.lua): tests/ci/check_log.py lists it, so the suite's log must have it
rep="REPORT B1 a figure: 20 ms over its limit 10 ms, within 3 times it on a GitHub runner: reported, not failed"
rep_out=$(printf '%s\n' "  ok A1 one" "$rep" "  ok B1 a figure" '_Ga=d,q=2\'"$rep 2" "" "ALL X CHECKS PASSED")
got=$(JNV_RUN_ROOT="$D" spec_out reported 0 "$rep_out")
want=$(printf '%s\n' "$rep" "$rep 2" "ALL X CHECKS PASSED")
[ "$got" = "$want" ]; chk "a passing spec shows its REPORT lines (after image escapes too), then its last line" $?
got=$(JNV_RUN_ROOT="$D" spec_out reportfail 1 "$(printf '%s\n' "$rep" "FAIL C1 other" "" "1 CHECK FAILED")")
want=$(printf '%s\n' "$rep" "FAIL C1 other" "1 CHECK FAILED")
[ "$got" = "$want" ]; chk "a failing spec shows its REPORT lines, its FAIL lines, then its last line" $?
got=$(JNV_RUN_ROOT="$D" spec_out quoted 0 "$(printf '%s\n' "  ok R1 a REPORT line is printed" "ALL X CHECKS PASSED")")
[ "$got" = "ALL X CHECKS PASSED" ]; chk "a line that only quotes the word REPORT is not one" $?
[ ! -e "$D/keep" ]; chk "without JNV_SPEC_LOGS nothing is written outside the run dir" $?

got=$(JNV_RUN_ROOT="$D" JNV_SPEC_LOGS="$D/keep" JNV_RUN_ID=abc spec_out kept 0 "$pass_out")
[ "$got" = "ALL X CHECKS PASSED" ]; chk "with JNV_SPEC_LOGS a spec still shows its last line" $?
cmp -s <(printf '%s\n' "$pass_out") "$D/keep/abc/kept.log"; chk "and its output is also kept in JNV_SPEC_LOGS/<run id>/kept.log" $?
cmp -s <(printf '%s\n' "$pass_out") "$D/specs/kept.log"; chk "and in the run dir" $?

JNV_RUN_ROOT="$D" JNV_SPEC_LOGS="$D/keep" JNV_RUN_ID=sec1 JNV_SPEC_RUN_ID=suite1 spec_out insuite 0 "$pass_out" > /dev/null
cmp -s <(printf '%s\n' "$pass_out") "$D/keep/suite1/insuite.log"; chk "in a section's run of a suite it is kept under the suite's run id (JNV_SPEC_RUN_ID)" $?
[ ! -e "$D/keep/sec1" ]; chk "and not under the section run's own id" $?

# The suite's table runs a headless spec through marker_spec or exit_spec,
# which name it by its path under tests/ without .lua (spec/cells/cellui_spec).
# Each hands spec_out the spec's name, the last part of that path, so its
# output is kept as NAME.log in the run dir and in JNV_SPEC_LOGS/<run id>, as
# for a spec the suite runs by its name. Taken from the file that defines
# them and run with a made-up nvim (nv) that prints a passing spec's output.
for fn in marker_spec exit_spec; do
  hsrc=""
  for f in "$ROOT/tests/run_all.sh" "$ROOT"/tests/lib/*/*.sh; do
    if [ -f "$f" ] && grep -q "^$fn() {\$" "$f"; then hsrc="$f"; break; fi
  done
  if [ -z "$hsrc" ]; then
    chk "$fn() is defined in tests/run_all.sh or tests/lib/*/*.sh" 1
    continue
  fi
  # the pattern in a variable first: bash 3.2 brace-expands {\$/,/^} inside the nested quotes
  pat="/^$fn() {\$/,/^}\$/p"
  eval "$(sed -n "$pat" "$hsrc")"
done
nv() { printf '%s\n' "-- made-up spec" "  ok one" "ALL MADE-UP CHECKS PASSED"; }
tbl_out=$(nv)
if declare -F exit_spec > /dev/null; then
  JNV_RUN_ROOT="$D" JNV_SPEC_LOGS="$D/keep" JNV_RUN_ID=tbl exit_spec spec/area/byexit > "$D/byexit.out" 2> "$D/byexit.err"
  cmp -s <(printf '%s\n' "$tbl_out") "$D/specs/byexit.log" && cmp -s <(printf '%s\n' "$tbl_out") "$D/keep/tbl/byexit.log"
  chk "exit_spec spec/area/byexit keeps its output as byexit.log in the run dir and in JNV_SPEC_LOGS/<run id>" $?
  [ ! -s "$D/byexit.err" ]; chk "and prints nothing on stderr" $?
fi
if declare -F marker_spec > /dev/null; then
  JNV_RUN_ROOT="$D" JNV_SPEC_LOGS="$D/keep" JNV_RUN_ID=tbl marker_spec spec/area/bymarker "ALL MADE-UP CHECKS PASSED" \
    > "$D/bymarker.out" 2> "$D/bymarker.err"
  cmp -s <(printf '%s\n' "$tbl_out") "$D/specs/bymarker.log" && cmp -s <(printf '%s\n' "$tbl_out") "$D/keep/tbl/bymarker.log"
  chk "marker_spec spec/area/bymarker keeps its output as bymarker.log in the run dir and in JNV_SPEC_LOGS/<run id>" $?
  [ ! -s "$D/bymarker.err" ]; chk "and prints nothing on stderr" $?
fi

if [ "$fails" = 0 ]; then
  echo "ALL SPEC_OUT CHECKS PASSED"
  exit 0
fi
echo "$fails SPEC_OUT CHECKS FAILED"
exit 1
