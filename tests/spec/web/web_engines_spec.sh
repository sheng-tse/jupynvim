#!/usr/bin/env bash
# tests/spec/web/web_engines.sh on stub test executables (JNV_WEB_TEST_BINS), so what
# it schedules and what it reports is checked without an engine:
#
#   1  all pass: rc 0, every non-ignored case of a listed engine ran from
#      core/web, and the summary line counts them
#   2  a failing case: rc 1, its name and its last lines printed; a failing
#      whole executable too
#   3  a case that prints 0 passed: rc 1
#   4  a hung case with JNV_WEB_CASE_CAP=1: rc 1, the process ended; 4b the
#      cap held at the machine factor (JNV_MACHINE_FACTOR=3: a 2 s case
#      under JNV_WEB_CASE_CAP=1 passes, the cap line says 3 s; 180 s by
#      default); 4c a cap that is not a number fails before any case
#   5  JNV_WEB_LANES=3: at most 3 cases of an engine at once, and more than
#      one at some moment; chrome::e29 overlaps no other chrome case; 5c
#      webkitgtk's cases one at a time, while chrome's still overlap
#   6  an engine not listed runs nothing; an engine's cases see that engine
#      alone, the cases outside the engine modules the full list;
#      JUPYNVIM_CHROME is passed on
#   7  --timing: each engine alone in JNV_WEB_ENGINES, at the same time, its
#      budget lines printed; one failing gives rc 1
#   8  no_new_reports failing gives rc 1
#   9  JNV_WEB_LANES=1: no two processes overlap, with --cases and --timing
#  10  JNV_SPEC_LOGS keeps the case logs past the run
#  11  on a runner (JNV_SUITE_RERUN=1) a failed case runs once more alone,
#      after every other case and before no_new_reports, with its queue's
#      engines, and decides: FLAKY when it passes (rc 0), FAIL when it fails
#      again (rc 1), each line also in JNV_STEP_RERUNS; off a runner the
#      same case fails once and runs once
#
#   bash tests/spec/web/web_engines_spec.sh
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$JNV_REPO"
S="$ROOT/tests/spec/web/web_engines.sh"
if [ ! -f "$S" ]; then
  echo "FAIL no tests/spec/web/web_engines.sh"
  exit 1
fi
# what a run of the real suite was given must not reach the stubs
unset JNV_SPEC_LOGS JNV_WEB_ENGINES JNV_WEB_LANES JNV_WEB_CASE_CAP JUPYNVIM_CHROME JNV_SUITE_COPIES JNV_SUITE_RERUN JNV_STEP_RERUNS
# and every cap is as written (case 4b sets its own factor)
export JNV_MACHINE_FACTOR=1.00 JNV_MACHINE_INFO="1.00 (web_engines_spec.sh)"

D="$(mktemp -d "$TMPDIR/web-engines-spec.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }
export JNV_WEB_TEST_BINS="$D/bins"
export STUB_DIR="$D/stub"
mkdir -p "$JNV_WEB_TEST_BINS" "$STUB_DIR"
fails=0
chk() { if [ "$2" = 0 ]; then echo "  ok $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

# The stand-in for a test executable. It lists what $STUB_DIR/<name>.all and
# .ignored hold, records each run in $STUB_DIR/rec (time, start or end, its
# name, the case, the engines, JUPYNVIM_CHROME, its directory) and does what
# the files fail, zero and hang say for the case; a case in flaky fails the
# first time it runs and passes after.
cat > "$JNV_WEB_TEST_BINS/engines" <<'STUB'
#!/bin/sh
me=${0##*/}
at() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
listed() { grep -qxF "$1" "$STUB_DIR/$2" 2>/dev/null; }
case " $* " in
  *" --ignored --list "*) cat "$STUB_DIR/$me.ignored" 2>/dev/null; exit 0 ;;
  *" --list "*) cat "$STUB_DIR/$me.all" 2>/dev/null; exit 0 ;;
esac
name=$me
[ "${1:-}" = --exact ] && name=$2
case $name in
  engine_list)
    echo "test engine_list ... engine_list: ${JNV_WEB_ENGINES:-fake,wkwebview,chrome}"
    exit 0 ;;
  report_baseline)
    : > "$JNV_WEB_REPORTS_BEFORE"
    echo "test result: ok. 1 passed; 0 failed"
    exit 0 ;;
esac
rec() { echo "$(at) $1 $me $name ${JNV_WEB_ENGINES:--} ${JUPYNVIM_CHROME:--} $PWD" >> "$STUB_DIR/rec"; }
rec start
if listed "$name" hang; then
  echo $$ > "$STUB_DIR/hang.pid"
  exec sleep 30
fi
sleep "${STUB_SLEEP:-0}"
! listed "$name" slow || sleep 2
rec end
if listed "$name" flaky && [ ! -f "$STUB_DIR/flaked.$name" ]; then
  : > "$STUB_DIR/flaked.$name"
  echo "flaky $name, failing once"
  exit 101
fi
if listed "$name" fail; then
  echo "first line of $name"
  n=0
  while [ $n -lt 60 ]; do echo "line $n"; n=$((n + 1)); done
  [ "$me" = timing ] && echo "$JNV_WEB_ENGINES B6 warm: 9.00 ms (budget 5 ms) OVER"
  echo "last line of $name"
  exit 101
fi
if listed "$name" zero; then
  echo "test result: ok. 0 passed; 0 failed"
  exit 0
fi
if [ "$me" = timing ]; then
  echo "== $JNV_WEB_ENGINES"
  echo "$JNV_WEB_ENGINES B6 warm: 1.00 ms (budget 5 ms) ok"
  echo "timing: every budget holds"
  exit 0
fi
echo "test result: ok. 1 passed; 0 failed"
STUB
chmod +x "$JNV_WEB_TEST_BINS/engines"
for b in client raw_protocol timing units; do
  cp "$JNV_WEB_TEST_BINS/engines" "$JNV_WEB_TEST_BINS/$b"
done

E29=chrome::e29_two_views
{
  for m in fake wkwebview chrome; do
    for c in e01_a e02_b e10_c e13_d e34_e e35_f; do echo "$m::$c: test"; done
  done
  echo "$E29: test"
  echo "chrome_mac::e24_app: test"
  echo "chrome_mac::e37_updater: test"
  echo "wpe::e01_a: test"
  echo "wpe::e34_e: test"
  for c in e01_a e70_g e71_h; do echo "webkitgtk::$c: test"; done
  echo "fake::e99_ignored: test"
  echo "restricted::sandbox: test"
  echo "named_engines_have_tests: test"
  echo "process_arguments: test"
  echo "engine_list: test"
  echo "report_baseline: test"
  echo "no_new_reports: test"
} > "$STUB_DIR/engines.all"
{
  echo "fake::e99_ignored: test"
  echo "restricted::sandbox: test"
  echo "engine_list: test"
  echo "report_baseline: test"
  echo "no_new_reports: test"
} > "$STUB_DIR/engines.ignored"

# reset: no behaviour set, nothing recorded
reset() { rm -f "$STUB_DIR/rec" "$STUB_DIR/fail" "$STUB_DIR/zero" "$STUB_DIR/hang" "$STUB_DIR/hang.pid" "$STUB_DIR/slow" "$STUB_DIR/flaky" "$STUB_DIR"/flaked.*; : > "$STUB_DIR/rec"; }
run() { out="$("$BASH" "$S" "$@" 2>&1)"; rc=$?; last="$(printf '%s\n' "$out" | tail -n 1)"; }
ran() { awk -v n="$1" '$2 == "start" && $4 == n' "$STUB_DIR/rec" | wc -l | tr -d ' '; }

# How the runs in rec overlap: "peak <module> <n>" per engine module,
# "e29 <n>" chrome cases that overlap chrome::e29, "any <n>" pairs of
# processes that overlap at all.
cat > "$D/over.py" <<'PY'
import sys
start, spans = {}, []
for line in open(sys.argv[1]):
    w = line.split()
    key = (w[2], w[3], w[4])
    if w[1] == "start":
        start[key] = float(w[0])
    else:
        spans.append((start[key], float(w[0]), w[2], w[3]))
def mod(name):
    return name.split("::")[0].replace("_mac", "") if "::" in name else ""
def meet(a, b):
    return a[0] < b[1] and b[0] < a[1]
peak = {}
for a in spans:
    m = mod(a[3])
    if m:
        peak[m] = max(peak.get(m, 0), sum(1 for b in spans if mod(b[3]) == m and a[0] >= b[0] and a[0] < b[1]))
for m, n in sorted(peak.items()):
    print("peak", m, n)
e29 = [a for a in spans if a[3].startswith("chrome::e29")]
print("e29", sum(1 for a in e29 for b in spans if mod(b[3]) == "chrome" and b is not a and meet(a, b)))
print("any", sum(1 for i, a in enumerate(spans) for b in spans[i + 1:] if meet(a, b)))
PY
over() { python3 -I "$D/over.py" "$STUB_DIR/rec" | awk -v k="$1" -v m="${2:-}" '$1 == k && (m == "" || $2 == m) { print $NF }'; }

LIST=fake,wkwebview,chrome
LISTED_CASES=$((6 + 6 + 6 + 3 + 2))

echo "-- 1 all pass"
reset
JNV_WEB_LANES=2 run --cases
[ "$rc" = 0 ]; chk "1 rc 0 ($rc): $last" $?
for c in fake::e01_a wkwebview::e34_e chrome::e13_d "$E29" chrome_mac::e37_updater named_engines_have_tests process_arguments; do
  [ "$(ran "$c")" = 1 ]; chk "1 $c ran once" $?
done
[ "$(awk '$2 == "start" && $3 == "engines"' "$STUB_DIR/rec" | wc -l | tr -d ' ')" = "$((LISTED_CASES + 1))" ]
chk "1 the listed engines' cases, the rest and no_new_reports ran, and nothing else" $?
[ "$(ran fake::e99_ignored)" = 0 ] && [ "$(ran restricted::sandbox)" = 0 ]; chk "1 an ignored case does not run" $?
for b in units client raw_protocol; do [ "$(ran "$b")" = 1 ]; chk "1 $b ran once" $?; done
case "$last" in
  "web engine: $LISTED_CASES cases ($LIST), 0 failed, lanes 2, "*" s") r=0 ;;
  *) r=1 ;;
esac
chk "1 the summary counts every case" "$r"
[ -z "$(awk '$2 == "start" && $NF !~ /\/core\/web$/' "$STUB_DIR/rec")" ]; chk "1 everything ran in core/web" $?

echo "-- 2 a failing case"
reset
echo wkwebview::e10_c > "$STUB_DIR/fail"
JNV_WEB_LANES=2 run --cases
[ "$rc" = 1 ]; chk "2 rc 1 ($rc)" $?
printf '%s\n' "$out" | grep -q '^FAIL wkwebview::e10_c'; chk "2 its name is printed" $?
printf '%s\n' "$out" | grep -q '^last line of wkwebview::e10_c$'; chk "2 and its last lines" $?
printf '%s\n' "$out" | grep -q '^first line of wkwebview::e10_c$'; [ $? != 0 ]; chk "2 only its last 40 lines" $?
case "$last" in "web engine: $LISTED_CASES cases ($LIST), 1 failed, lanes 2, "*) r=0 ;; *) r=1 ;; esac
chk "2 the summary says so: $last" "$r"
reset
echo client > "$STUB_DIR/fail"
JNV_WEB_LANES=2 run --cases
[ "$rc" = 1 ] && printf '%s\n' "$out" | grep -q '^FAIL client'; chk "2 a failing whole executable: rc 1, named ($rc)" $?

echo "-- 3 a case that ran nothing"
reset
echo fake::e02_b > "$STUB_DIR/zero"
JNV_WEB_LANES=2 run --cases
[ "$rc" = 1 ] && printf '%s\n' "$out" | grep -q '^FAIL fake::e02_b'; chk "3 0 passed is a failure ($rc)" $?

echo "-- 4 a hung case"
reset
echo chrome::e01_a > "$STUB_DIR/hang"
t0=$SECONDS
JNV_WEB_LANES=2 JNV_WEB_CASE_CAP=1 run --cases
took=$((SECONDS - t0))
[ "$rc" = 1 ] && printf '%s\n' "$out" | grep -q '^FAIL chrome::e01_a'; chk "4 rc 1, named ($rc)" $?
[ "$took" -lt 20 ]; chk "4 the cap ended it ($took s)" $?
hung="$(cat "$STUB_DIR/hang.pid" 2>/dev/null)"
[ -n "$hung" ] && ! kill -0 "$hung" 2>/dev/null; chk "4 its process is gone" $?

echo "-- 4b the cap held at the machine factor"
reset
echo chrome::e13_d > "$STUB_DIR/slow"
JNV_MACHINE_FACTOR=3 JNV_WEB_LANES=2 JNV_WEB_CASE_CAP=1 run --cases
[ "$rc" = 0 ]; chk "4b a 2 s case under a 1 s cap at x3 passes ($rc): $last" $?
printf '%s\n' "$out" | grep -qxF "case cap: 1 s (x3.00 for this machine): 3 s"; chk "4b the cap line says 3 s" $?
[ "$(awk '$2 == "end" && $4 == "chrome::e13_d"' "$STUB_DIR/rec" | wc -l | tr -d ' ')" = 1 ]; chk "4b the slow case ran to its end" $?
reset
JNV_WEB_LANES=2 run --cases
printf '%s\n' "$out" | grep -qxF "case cap: 180 s: 180 s"; chk "4b 180 s by default, at x1" $?

echo "-- 4c a cap that is not a number"
reset
JNV_WEB_LANES=2 JNV_WEB_CASE_CAP=3m run --cases
[ "$rc" = 1 ] && [ "$last" = "FAIL JNV_WEB_CASE_CAP is 3m, not a number of seconds" ] && [ "$(ran fake::e01_a)" = 0 ]
chk "4c rc 1, said, nothing ran ($rc): $last" $?

echo "-- 5 lanes"
reset
JNV_WEB_LANES=3 STUB_SLEEP=0.3 run --cases
[ "$rc" = 0 ]; chk "5 rc 0 ($rc)" $?
for m in chrome wkwebview; do
  p="$(over peak "$m")"
  [ "$p" -le 3 ] && [ "$p" -gt 1 ]; chk "5 $m: at most 3 at once, more than one at some moment ($p)" $?
done
p="$(over peak fake)"
[ "$p" -le 2 ] && [ "$p" -gt 1 ]; chk "5 fake: at most 2 at once ($p)" $?
[ "$(over e29)" = 0 ]; chk "5 chrome::e29 overlaps no other chrome case" $?

echo "-- 5c WebKitGTK one case at a time"
reset
JNV_WEB_ENGINES=fake,webkitgtk,chrome JNV_WEB_LANES=3 STUB_SLEEP=0.3 run --cases
[ "$rc" = 0 ]; chk "5c rc 0 ($rc)" $?
[ "$(ran webkitgtk::e01_a)" = 1 ] && [ "$(ran webkitgtk::e70_g)" = 1 ] && [ "$(ran webkitgtk::e71_h)" = 1 ]
chk "5c each webkitgtk case ran once" $?
p="$(over peak webkitgtk)"
[ "$p" = 1 ]; chk "5c webkitgtk: one at a time with 3 lanes ($p)" $?
p="$(over peak chrome)"
[ "$p" -le 3 ] && [ "$p" -gt 1 ]; chk "5c chrome: more than one at once still ($p)" $?

echo "-- 5b lanes shared among copies"
reset
base=$(( $(getconf _NPROCESSORS_ONLN) / 4 ))
[ "$base" -le 4 ] || base=4
[ "$base" -ge 1 ] || base=1
run --cases
case "$last" in *", lanes $base, "*) r=0 ;; *) r=1 ;; esac
chk "5b one suite: lanes $base ($last)" "$r"
reset
share=$(( $(getconf _NPROCESSORS_ONLN) / 4 ))
[ "$share" -le 4 ] || share=4
share=$(( share / 2 ))
[ "$share" -ge 1 ] || share=1
JNV_SUITE_COPIES=2 run --cases
case "$last" in *", lanes $share, "*) r=0 ;; *) r=1 ;; esac
chk "5b two copies: lanes $share ($last)" "$r"
reset
JNV_SUITE_COPIES=2 JNV_WEB_LANES=3 run --cases
case "$last" in *", lanes 3, "*) r=0 ;; *) r=1 ;; esac
chk "5b JNV_WEB_LANES wins ($last)" "$r"
grep -q 'JNV_SUITE_COPIES="$N"' "$JNV_REPO/tests/run_concurrent.sh"; chk "5b run_concurrent tells each copy" $?

echo "-- 6 the engine list"
reset
JNV_WEB_ENGINES=fake,chrome JUPYNVIM_CHROME=/x/chrome JNV_WEB_LANES=2 run --cases
[ "$rc" = 0 ]; chk "6 rc 0 ($rc)" $?
[ -z "$(awk '$4 ~ /^(wkwebview|wpe)::/' "$STUB_DIR/rec")" ]; chk "6 an engine not listed runs nothing" $?
[ -z "$(awk '$2 == "start" && $4 ~ /^chrome(_mac)?::/ && $5 != "chrome"' "$STUB_DIR/rec")" ]; chk "6 chrome's cases see chrome alone" $?
[ -z "$(awk '$2 == "start" && $4 ~ /^fake::/ && $5 != "fake"' "$STUB_DIR/rec")" ]; chk "6 fake's cases see fake alone" $?
[ "$(awk '$2 == "start" && $4 == "named_engines_have_tests" { print $5 }' "$STUB_DIR/rec")" = fake,chrome ]; chk "6 a case outside the engines sees the full list" $?
[ -z "$(awk '$2 == "start" && $6 != "/x/chrome"' "$STUB_DIR/rec")" ]; chk "6 JUPYNVIM_CHROME is passed on" $?

echo "-- 7 --timing"
reset
JNV_WEB_LANES=2 STUB_SLEEP=0.3 run --timing
[ "$rc" = 0 ]; chk "7 rc 0 ($rc)" $?
for e in fake wkwebview chrome; do
  [ "$(awk -v e="$e" '$2 == "start" && $3 == "timing" && $5 == e' "$STUB_DIR/rec" | wc -l | tr -d ' ')" = 1 ]; chk "7 $e alone in JNV_WEB_ENGINES" $?
  printf '%s\n' "$out" | grep -q "^$e B6 warm: 1.00 ms (budget 5 ms) ok\$"; chk "7 $e's budget lines" $?
done
[ "$(awk '$2 == "start"' "$STUB_DIR/rec" | wc -l | tr -d ' ')" = 3 ]; chk "7 nothing else ran" $?
[ "$(over any)" = 3 ]; chk "7 at the same time ($(over any))" $?
case "$last" in "web timing: $LIST, "*" s") r=0 ;; *) r=1 ;; esac
chk "7 the summary: $last" "$r"
reset
echo timing > "$STUB_DIR/fail"
JNV_WEB_ENGINES=chrome JNV_WEB_LANES=2 run --timing
[ "$rc" = 1 ]; chk "7 a failing engine gives rc 1 ($rc)" $?
printf '%s\n' "$out" | grep -q '^FAIL chrome'; chk "7 and it is named" $?
printf '%s\n' "$out" | grep -q '^chrome B6 warm: 9.00 ms (budget 5 ms) OVER$'; chk "7 with its budget lines" $?

echo "-- 8 no_new_reports"
reset
echo no_new_reports > "$STUB_DIR/fail"
JNV_WEB_LANES=2 run --cases
[ "$rc" = 1 ] && printf '%s\n' "$out" | grep -q '^FAIL no_new_reports'; chk "8 rc 1, named ($rc)" $?

echo "-- 9 one lane"
reset
JNV_WEB_LANES=1 STUB_SLEEP=0.02 run --cases
[ "$rc" = 0 ]; chk "9 --cases rc 0 ($rc): $last" $?
[ "$(over any)" = 0 ]; chk "9 no two processes overlap ($(over any))" $?
reset
JNV_WEB_LANES=1 STUB_SLEEP=0.05 run --timing
[ "$rc" = 0 ] && [ "$(over any)" = 0 ]; chk "9 --timing: one after another too ($rc, $(over any))" $?

echo "-- 10 kept logs"
reset
JNV_SPEC_LOGS="$D/keep" JNV_WEB_LANES=2 run --cases
f="$D/keep/$JNV_RUN_ID/web-engines-cases/cases/fake__e01_a.txt"
[ -f "$f" ] && grep -q '1 passed' "$f"; chk "10 a case's log is kept" $?

echo "-- 11 a failed case runs again alone on a runner"
# what the runs alone were: "<n> <after> <apart> <before> <case>=<engines> ...", from rec (the second start of a
# case is its run alone; after: each began once every first run had ended; apart: no two overlap; before: each ended
# before no_new_reports began)
cat > "$D/alone.py" <<'PY'
import sys
start, spans = {}, []
for w in (line.split() for line in open(sys.argv[1])):
    key = (w[2], w[3])
    if w[1] == "start":
        start.setdefault(key, []).append(float(w[0]))
    else:
        spans.append((start[key].pop(0), float(w[0]), w[2], w[3], w[4]))
seen, alone = {}, []
for a in sorted(spans):
    seen[a[2:4]] = seen.get(a[2:4], 0) + 1
    if a[2] == "engines" and seen[a[2:4]] == 2:
        alone.append(a)
firsts = [a for a in spans if a not in alone and a[3] != "no_new_reports"]
nnr = [a for a in spans if a[3] == "no_new_reports"]
after = all(b[0] >= max(f[1] for f in firsts) for b in alone)
apart = all(not (x[0] < y[1] and y[0] < x[1]) for i, x in enumerate(alone) for y in alone[i + 1:])
before = bool(nnr) and all(b[1] <= nnr[0][0] for b in alone)
print(len(alone), int(after), int(apart), int(before), " ".join("%s=%s" % (a[3], a[4]) for a in alone))
PY
reset
echo chrome::e13_d > "$STUB_DIR/flaky"
echo fake::e01_a > "$STUB_DIR/fail"
: > "$D/reruns"
JNV_SUITE_RERUN=1 JNV_STEP_RERUNS="$D/reruns" JNV_WEB_LANES=2 run --cases
[ "$rc" = 1 ]; chk "11 a case that fails again alone gives rc 1 ($rc)" $?
FL="FLAKY: web engine case chrome::e13_d failed beside other cases and passed alone"
FA="FAIL: web engine case fake::e01_a failed beside other cases and again alone"
printf '%s\n' "$out" | grep -qxF "$FL"; chk "11 the case that passed alone has its FLAKY line" $?
printf '%s\n' "$out" | grep -qxF "$FA"; chk "11 the case that failed again has its FAIL line" $?
[ "$(grep -cxF "$FL" "$D/reruns")" = 1 ] && [ "$(grep -cxF "$FA" "$D/reruns")" = 1 ] && [ "$(wc -l < "$D/reruns" | tr -d ' ')" = 2 ]
chk "11 both lines, and nothing else, in JNV_STEP_RERUNS" $?
[ "$(ran chrome::e13_d)" = 2 ] && [ "$(ran fake::e01_a)" = 2 ] && [ "$(ran chrome::e01_a)" = 1 ]
chk "11 each failed case ran twice, a passing one once" $?
case "$last" in "web engine: $LISTED_CASES cases ($LIST), 1 failed, 1 flaky, lanes 2, "*" s") r=0 ;; *) r=1 ;; esac
chk "11 the summary counts the verdicts of the runs alone: $last" "$r"
read -r n_alone after apart before engines < <(python3 -I "$D/alone.py" "$STUB_DIR/rec")
[ "$n_alone" = 2 ] && [ "$after" = 1 ]; chk "11 the runs alone came after every other case ended ($n_alone, $after)" $?
[ "$apart" = 1 ]; chk "11 one at a time" $?
[ "$before" = 1 ]; chk "11 and before no_new_reports" $?
case " $engines " in *" chrome::e13_d=chrome "*) r=0 ;; *) r=1 ;; esac
case " $engines " in *" fake::e01_a=fake "*) ;; *) r=1 ;; esac
chk "11 each with its queue's engines ($engines)" "$r"
reset
echo chrome::e13_d > "$STUB_DIR/flaky"
: > "$D/reruns"
JNV_SUITE_RERUN=1 JNV_STEP_RERUNS="$D/reruns" JNV_WEB_LANES=2 run --cases
[ "$rc" = 0 ] && grep -qxF "$FL" "$D/reruns"; chk "11 a case that only passed alone: rc 0, FLAKY ($rc): $last" $?
reset
echo chrome::e13_d > "$STUB_DIR/flaky"
: > "$D/reruns"
JNV_STEP_RERUNS="$D/reruns" JNV_WEB_LANES=2 run --cases
[ "$rc" = 1 ] && [ "$(ran chrome::e13_d)" = 1 ] && [ ! -s "$D/reruns" ] && ! printf '%s\n' "$out" | grep -qE 'FLAKY|run again alone'
chk "11 off a runner the case fails once and runs once, no line ($rc, $(ran chrome::e13_d) runs)" $?

echo
if [ "$fails" -gt 0 ]; then
  echo "WEB_ENGINES SPEC: $fails CHECK(S) FAILED"
  exit 1
fi
echo "ALL WEB_ENGINES SPEC CHECKS PASSED"
