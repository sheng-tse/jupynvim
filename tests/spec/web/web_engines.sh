#!/usr/bin/env bash
# The web engine's own test suites (core/web/tests), as tests/run_all.sh
# runs them:
#
#   bash tests/spec/web/web_engines.sh --cases    every engine case, the helper's unit
#                                        tests, client and raw_protocol
#   bash tests/spec/web/web_engines.sh --timing   the timing budgets of each engine
#
# Plain `cargo test -p jupynvim-web` runs the same tests, one case at a time:
# every case in a process holds support::client::TEST_LOCK (the client tests
# count that process's descriptors), so most of its minutes are waits. Here
# each case is a process of its own, with its own descriptors and statics,
# and each listed engine a queue of its own, so nothing about a case changes.
#
# --cases: the engine suite's cases but the ignored ones, in one queue per
# listed engine (the cases of module <engine> or <engine>_mac, run with
# JNV_WEB_ENGINES=<engine>) and one for the rest (run with the full list).
# A real engine runs JNV_WEB_LANES cases at once, the test engine and the
# rest at most 2, longest first; chrome::e29, which measures an idle Chrome,
# runs before the other Chrome cases and alone among them. WebKitGTK runs one
# case at a time: its cases share one X display, and a selection made with
# the mouse is that display's PRIMARY selection, which WebKitGTK clears when
# another client takes it (another case's mouse selection). With 2 lanes or
# more the queues and the whole executables run at the same time; with 1,
# one process at a time. A case passes when it exits 0 and says `1 passed`.
# The crash reports are compared across the whole run (report_baseline,
# then no_new_reports, in core/web/tests/engines.rs).
#
# On a GitHub runner (JNV_SUITE_RERUN=1, which tests/ci/run_suite.sh gives
# there and nothing else does) a case that failed beside the others runs once
# more, alone, after every queue ended (before no_new_reports, so its crash
# reports count), with the engines of its queue, and that run decides: its
# log is cases/NAME.alone.txt beside the first, and the case gets the line
# "FLAKY: web engine case NAME failed beside other cases and passed alone"
# (counted as passed) or "FAIL: web engine case NAME failed beside other
# cases and again alone" (failed, with the second run's last lines), each
# printed and also written to $JNV_STEP_RERUNS when set (tests/run_all.sh
# names the file and its summary prints it). The whole executables (units,
# client, raw_protocol) are not run again. Anywhere else nothing is.
#
# --timing: `timing` once per listed engine, that engine alone in
# JNV_WEB_ENGINES, at the same time with 2 lanes or more; its budget lines
# are printed.
#
# Exit 1 on any failure, with each failure's name and last 40 lines. The last
# line says what ran:
#   web engine: <n> cases (<engines>), <f> failed, lanes <k>, <s> s
# (and ", <m> flaky" before the lanes when cases passed only alone)
#   web timing: <engines>, <s> s
#
# Environment:
#   JNV_WEB_ENGINES    the engines (default: core/web/tests/support/fixtures.rs)
#   JUPYNVIM_CHROME    the Chrome to test, passed on
#   JNV_WEB_LANES      cases of an engine at once (default: a quarter of the
#                      cores, at most 4, shared among JNV_SUITE_COPIES, at
#                      least 1)
#   JNV_SUITE_COPIES   suites started at the same moment on this machine
#                      (tests/run_concurrent.sh sets it; default 1)
#   JNV_WEB_CASE_CAP   seconds a case may take on the Mac the limits were set
#                      on (default 180), held at the run's machine factor
#                      (JNV_MACHINE_FACTOR, tests/lib/suite/machine_factor.sh):
#                      a case runs that many times as long on a slower
#                      machine (chrome::e56 177 s on a GitHub macOS runner,
#                      x4.1, against 57 s on Ubuntu, x1.18), and the cap
#                      only ends a hang
#   JNV_WEB_TEST_BINS  a directory with the executables engines, client,
#                      raw_protocol, timing and units: no cargo step
#                      (tests/spec/web/web_engines_spec.sh, or a cross build)
#   JNV_SPEC_LOGS      also keep every log in
#                      JNV_SPEC_LOGS/<run id>/web-engines-<cases|timing>
set -u

# One case, started by xargs below, in the run its parent made.
# JNV_WE_ALONE=1: the run again alone of a case that failed (its own log and
# results file).
if [ "${1:-}" = --one ]; then
  alone=""
  [ "${JNV_WE_ALONE:-}" != 1 ] || alone=.alone
  log="$JNV_WE_DIR/cases/$(printf %s "$3" | tr ':' '_')$alone.txt"
  JNV_WEB_ENGINES=$2 perl -e 'alarm shift; exec @ARGV' "$JNV_WE_CAP" "$JNV_WE_BINS/engines" --exact "$3" --nocapture > "$log" 2>&1 < /dev/null
  rc=$?
  if [ "$rc" = 0 ] && ! grep -q '1 passed' "$log"; then rc=no-pass; fi
  echo "$rc $3" >> "$JNV_WE_DIR/results$alone"
  exit 0
fi

source "$(dirname "$0")/../../lib/suite/test_env.sh"
source "$(dirname "$0")/../../lib/suite/machine_factor.sh"
ROOT="$JNV_REPO"
SELF="$ROOT/tests/spec/web/web_engines.sh"
mode=${1:-}
case "$mode" in
  --cases|--timing) ;;
  *) echo "usage: bash tests/spec/web/web_engines.sh --cases | --timing" >&2; exit 2 ;;
esac

D="$(mktemp -d "$TMPDIR/web-engines.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }
mkdir -p "$D/cases"
: > "$D/results"

lanes=${JNV_WEB_LANES:-}
if [ -z "$lanes" ]; then
  lanes=$(( $(getconf _NPROCESSORS_ONLN) / 4 ))
  [ "$lanes" -le 4 ] || lanes=4
  lanes=$(( lanes / ${JNV_SUITE_COPIES:-1} ))
  [ "$lanes" -ge 1 ] || lanes=1
fi
case "$lanes" in
  ''|*[!0-9]*|0) echo "FAIL JNV_WEB_LANES is $lanes, not a number of lanes"; exit 1 ;;
esac
small=$lanes
[ "$small" -le 2 ] || small=2

BINS=${JNV_WEB_TEST_BINS:-}
if [ -z "$BINS" ]; then
  BINS="$D/bins"
  mkdir -p "$BINS"
  # Workspace wide, as run_all.sh's builds: a build of one package (-p)
  # resolves its dependencies' features differently, so it would compile
  # libjupynvim and the helper again and leave its own helper in place.
  if ! ( cd "$ROOT/core" && cargo test --release --workspace --no-run --message-format=json ) > "$D/cargo.json" 2> "$D/cargo.err"; then
    echo "FAIL the test build"
    tail -n 40 "$D/cargo.err"
    exit 1
  fi
  python3 -I - "$D/cargo.json" "$BINS" <<'PY' || { echo "FAIL the test build named no executables"; exit 1; }
import json, os, sys

want = {"engines": "engines", "client": "client", "raw_protocol": "raw_protocol", "timing": "timing", "jupynvim-web": "units"}
for line in open(sys.argv[1]):
    m = json.loads(line)
    if m.get("reason") != "compiler-artifact" or not m.get("executable") or not m["profile"]["test"]:
        continue
    if not m["manifest_path"].endswith("/web/Cargo.toml"):
        continue
    name = want.get(m["target"]["name"])
    if name:
        os.symlink(m["executable"], os.path.join(sys.argv[2], name))
PY
fi
for b in engines client raw_protocol timing units; do
  if [ ! -x "$BINS/$b" ]; then
    echo "FAIL no executable $b in $BINS"
    exit 1
  fi
done
cap=${JNV_WEB_CASE_CAP:-180}
case "$cap" in
  ''|*[!0-9]*|0) echo "FAIL JNV_WEB_CASE_CAP is $cap, not a number of seconds"; exit 1 ;;
esac
jnv_machine_factor
export JNV_WE_DIR="$D" JNV_WE_BINS="$BINS" JNV_WE_CAP="$(jnv_mf_scale "$cap")"
[ "$mode" = --timing ] || echo "case cap: $cap s$(jnv_mf_note): $JNV_WE_CAP s"

# Cargo runs a package's tests in its directory.
cd "$ROOT/core/web" || exit 1

LIST="$("$BINS/engines" --exact engine_list --ignored --nocapture 2>&1 < /dev/null | sed -n 's/.*engine_list: //p' | head -n 1)"
if [ -z "$LIST" ]; then
  echo "FAIL no engine listed"
  exit 1
fi
export JNV_WEB_ENGINES="$LIST"
ENGINES="$(printf %s "$LIST" | tr ',' ' ')"

# The logs outlive the run on request.
keep_logs() {
  [ -n "${JNV_SPEC_LOGS:-}" ] || return 0
  local d="$JNV_SPEC_LOGS/$JNV_RUN_ID/web-engines-${mode#--}"
  mkdir -p "$d" && cp -R "$D/cases" "$D/results" "$d/" && cp "$D"/*.txt "$d/" 2>/dev/null
  [ ! -f "$D/results.alone" ] || cp "$D/results.alone" "$d/"
  return 0
}

# failed <name> <rc> <log>: a failure's name and last lines.
failed() {
  echo "FAIL $1 (${2:-no result})"
  [ ! -f "$3" ] || tail -n 40 "$3"
  nfail=$((nfail + 1))
}

# result <name> [file]: its line in results (or in file), or nothing.
result() { awk -v n="$1" '$2 == n { print $1; exit }' "${2:-$D/results}"; }

# rerun_line <line>: a case's FLAKY or FAIL line, printed and kept for the
# suite's summary.
rerun_line() {
  echo "$1"
  [ -z "${JNV_STEP_RERUNS:-}" ] || printf '%s\n' "$1" >> "$JNV_STEP_RERUNS"
}

nfail=0

if [ "$mode" = --timing ]; then
  timing() { # timing <engine>
    JNV_WEB_ENGINES=$1 perl -e 'alarm 300; exec @ARGV' "$BINS/timing" > "$D/timing-$1.txt" 2>&1 < /dev/null
    local rc=$?
    if [ "$rc" = 0 ] && ! grep -q 'every budget holds' "$D/timing-$1.txt"; then rc=no-pass; fi
    echo "$rc $1" >> "$D/results"
  }
  for e in $ENGINES; do
    if [ "$lanes" -ge 2 ]; then timing "$e" & else timing "$e"; fi
  done
  wait
  for e in $ENGINES; do
    rc="$(result "$e")"
    grep 'budget' "$D/timing-$e.txt"
    [ "$rc" = 0 ] || failed "$e" "$rc" "$D/timing-$e.txt"
  done
  keep_logs
  echo "web timing: $LIST, $SECONDS s"
  [ "$nfail" = 0 ]
  exit $?
fi

# The cases of the list, ignored ones left out.
"$BINS/engines" --list --format terse < /dev/null | sed -n 's/: test$//p' | sort > "$D/all"
"$BINS/engines" --ignored --list --format terse < /dev/null | sed -n 's/: test$//p' | sort > "$D/ignored"
comm -23 "$D/all" "$D/ignored" > "$D/names"

export JNV_WEB_REPORTS_BEFORE="$D/reports-before"
"$BINS/engines" --exact report_baseline --ignored --nocapture > "$D/report_baseline.txt" 2>&1 < /dev/null
rc=$?
if [ "$rc" != 0 ] || [ ! -f "$JNV_WEB_REPORTS_BEFORE" ]; then
  failed report_baseline "$rc" "$D/report_baseline.txt"
  exit 1
fi

# Longest first, so the queue does not end on one long case.
order() {
  awk 'BEGIN { n = split("e34 e31 e37 e30 e33 e16 e10 e35 e25 e13", o, " "); for (i = 1; i <= n; i++) r[o[i]] = i }
       { split($0, a, "::"); split(a[2], b, "_"); print ((b[1] in r) ? r[b[1]] : n + 1), $0 }' | sort -k1,1n -k2,2 | cut -d' ' -f2-
}

# queued: every case; engine-of: "<engines> <case>", what its queue runs it with
: > "$D/queued"
: > "$D/engine-of"
for e in $ENGINES; do
  grep -E "^$e(_mac)?::" "$D/names" | order > "$D/queue-$e"
  cat "$D/queue-$e" >> "$D/queued"
  sed "s/^/$e /" "$D/queue-$e" >> "$D/engine-of"
done
grep -vE '^(fake|wkwebview|chrome|chrome_mac|webkitgtk|wpe)::' "$D/names" | order > "$D/queue-rest"
cat "$D/queue-rest" >> "$D/queued"
sed "s/^/$LIST /" "$D/queue-rest" >> "$D/engine-of"

pool() { # pool <engines> <lanes> <queue file>
  xargs -P "$2" -I{} "$BASH" "$SELF" --one "$1" {} < "$3"
}

engine_queue() { # engine_queue <engine>
  local k=$lanes first
  [ "$1" != fake ] || k=$small
  [ "$1" != webkitgtk ] || k=1
  if [ "$1" = chrome ]; then
    first="$(grep -m 1 '^chrome::e29' "$D/queue-$1")"
    if [ -n "$first" ]; then
      "$BASH" "$SELF" --one chrome "$first"
      grep -vxF "$first" "$D/queue-$1" > "$D/queue-$1.rest"
      pool "$1" "$k" "$D/queue-$1.rest"
      return
    fi
  fi
  pool "$1" "$k" "$D/queue-$1"
}

whole() { # whole <executable>
  perl -e 'alarm 600; exec @ARGV' "$BINS/$1" > "$D/$1.txt" 2>&1 < /dev/null
  local rc=$?
  if [ "$rc" = 0 ] && ! grep -q 'test result: ok' "$D/$1.txt"; then rc=no-pass; fi
  echo "$rc $1" >> "$D/results"
}

if [ "$lanes" -ge 2 ]; then
  for e in $ENGINES; do engine_queue "$e" & done
  pool "$LIST" "$small" "$D/queue-rest" &
  whole units &
  whole client &
  whole raw_protocol &
  wait
else
  for e in $ENGINES; do engine_queue "$e"; done
  pool "$LIST" "$small" "$D/queue-rest"
  whole units
  whole client
  whole raw_protocol
fi

# On a runner, each case that failed runs once more, alone (see the top).
if [ "${JNV_SUITE_RERUN:-}" = 1 ]; then
  : > "$D/results.alone"
  while IFS= read -r c; do
    rc="$(result "$c")"
    [ "$rc" != 0 ] || continue
    echo "web engine: $c is run again alone: it failed beside other cases (${rc:-no result})"
    JNV_WE_ALONE=1 "$BASH" "$SELF" --one "$(awk -v n="$c" '$2 == n { print $1; exit }' "$D/engine-of")" "$c"
  done < "$D/queued"
fi

"$BINS/engines" --exact no_new_reports --ignored --nocapture > "$D/no_new_reports.txt" 2>&1 < /dev/null
rc=$?
if [ "$rc" = 0 ] && ! grep -q '1 passed' "$D/no_new_reports.txt"; then rc=no-pass; fi
echo "$rc no_new_reports" >> "$D/results"

# Every queued case must have a result, whatever happened to its queue. One
# that failed and ran again alone has the second run's verdict.
n=0
nflaky=0
while IFS= read -r c; do
  n=$((n + 1))
  rc="$(result "$c")"
  [ "$rc" != 0 ] || continue
  log="$D/cases/$(printf %s "$c" | tr ':' '_')"
  if [ -f "$D/results.alone" ]; then
    rc2="$(result "$c" "$D/results.alone")"
    if [ "$rc2" = 0 ]; then
      echo "web engine: $c failed beside other cases (${rc:-no result}) and passed alone; the first run's last lines:"
      [ ! -f "$log.txt" ] || tail -n 40 "$log.txt"
      rerun_line "FLAKY: web engine case $c failed beside other cases and passed alone"
      nflaky=$((nflaky + 1))
      continue
    fi
    rerun_line "FAIL: web engine case $c failed beside other cases and again alone"
    failed "$c" "${rc2:-$rc}" "$log.alone.txt"
    continue
  fi
  failed "$c" "$rc" "$log.txt"
done < "$D/queued"
for w in units client raw_protocol no_new_reports; do
  rc="$(result "$w")"
  [ "$rc" = 0 ] || failed "$w" "$rc" "$D/$w.txt"
done
keep_logs
flaky=""
[ "$nflaky" = 0 ] || flaky=", $nflaky flaky"
echo "web engine: $n cases ($LIST), $nfail failed$flaky, lanes $lanes, $SECONDS s"
[ "$nfail" = 0 ]
exit $?
