#!/usr/bin/env bash
# The proof of backend restart recovery (#43): a headless spec kills the
# backend with SIGKILL (case C, two notebooks) and SIGTERM (case D), then runs
# a cell and saves. On a tree from before the feature it fails (the notebooks
# lose their session: "no session" at :w); on this tree it passes.
#
#   bash tests/lib/restart/restart_before_after.sh PRE_TREE
#
# PRE_TREE is a checkout from before the feature with lua/jupynvim/ and a
# built core/target/release/jupynvim-core. The spec, its helpers (with the PNG
# maker they use) and its fixture are always this tree's; only the plugin's
# Lua and the backend binary come from PRE_TREE for the "before" half. Not
# part of tests/run_all.sh: it needs that pre-feature build.
#
# Prints ok/FAIL lines and ends with RESTART BEFORE/AFTER: ALL OK (exit 0) or
# RESTART BEFORE/AFTER: <n> FAILED (exit 1). Usage errors exit 2.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
PRE_TREE="${1:-}"
if [ -z "$PRE_TREE" ] || [ ! -d "$PRE_TREE/lua/jupynvim" ] || [ ! -x "$PRE_TREE/core/target/release/jupynvim-core" ]; then
  echo "usage: bash tests/lib/restart/restart_before_after.sh PRE_TREE" >&2
  echo "  PRE_TREE needs lua/jupynvim/ and a built core/target/release/jupynvim-core from before the feature" >&2
  exit 2
fi
PRE_TREE="$(cd "$PRE_TREE" && pwd)"
if [ "$PRE_TREE" = "$ROOT" ]; then
  echo "PRE_TREE is this tree; it has to be a build from before the feature" >&2
  exit 2
fi

# shellcheck source=test_env.sh
source "$ROOT/tests/lib/suite/test_env.sh"

# in the run's temp dir with an explicit template (macOS mktemp ignores TMPDIR
# without one); the run removes it when the script ends
W="$(mktemp -d "$TMPDIR/jnv_restart_ba.XXXXXX")"

# The "before" workspace: the pre-feature plugin with this tree's spec.
mkdir -p "$W/tests/lib" "$W/tests/fixtures" "$W/tests/lib/outputs" "$W/tests/lib/restart" "$W/tests/spec/restart"
cp -R "$PRE_TREE/lua" "$W/lua"
cp "$ROOT/tests/spec/restart/restart_spec.lua" "$W/tests/spec/restart/restart_spec.lua"
cp "$ROOT/tests/lib/outputs/png_fixture.lua" "$W/tests/lib/outputs/png_fixture.lua"
cp "$ROOT/tests/lib/restart/restart_helpers.lua" "$W/tests/lib/restart/restart_helpers.lua"
cp -R "$ROOT/tests/fixtures/restart" "$W/tests/fixtures/restart"

export JNV_RESTART_CASES="C D"

run_spec() {   # run_spec DIR CORE LOG: the spec in DIR with the backend CORE; prints nothing
  local dir="$1" core="$2" log="$3"
  ( cd "$dir" && JUPYNVIM_TEST_CORE="$core" perl -e 'alarm 900; exec @ARGV' \
      nvim --headless -u NONE -c "luafile tests/spec/restart/restart_spec.lua" -c "cquit 3" ) > "$log" 2>&1
  echo $? > "$log.rc"
}

echo "before: cases C and D on $PRE_TREE (plugin and backend from before the feature)"
run_spec "$W" "$PRE_TREE/core/target/release/jupynvim-core" "$W/before.log"
BEFORE_RC="$(cat "$W/before.log.rc")"
echo "after: cases C and D on $ROOT"
run_spec "$ROOT" "$ROOT/core/target/release/jupynvim-core" "$W/after.log"
AFTER_RC="$(cat "$W/after.log.rc")"

failed=0
check() {   # check NAME CONDITION(0 = holds)
  if [ "$2" -eq 0 ]; then echo "  ok $1"; else echo "FAIL $1"; failed=$((failed + 1)); fi
}
has() { grep -q -- "$2" "$1"; }

echo
echo "before (rc $BEFORE_RC):"
check "before: the spec fails on the pre-feature tree (rc not 0)" "$([ "$BEFORE_RC" != 0 ]; echo $?)"
# a FAIL line can follow image escapes on the same log line (a backslash ends them)
fail_lines() { grep -aoE '(^|\\)FAIL[: ].*' "$1" | sed 's/^\\//'; }
check "before: a FAIL C line says no session" "$(fail_lines "$W/before.log" | grep '^FAIL C ' | grep -q 'no session'; echo $?)"
check "before: a FAIL D line exists" "$(fail_lines "$W/before.log" | grep -q '^FAIL D '; echo $?)"
check "before: a FAIL D line says no session" "$(fail_lines "$W/before.log" | grep '^FAIL D ' | grep -q 'no session'; echo $?)"
echo "before: the lines that say no session:"
grep 'no session' "$W/before.log" | sed -n 1,10p | cut -c1-240

echo
echo "after (rc $AFTER_RC):"
check "after: the spec passes on this tree (rc 0)" "$([ "$AFTER_RC" = 0 ]; echo $?)"
check "after: ALL RESTART CHECKS PASSED" "$(has "$W/after.log" 'ALL RESTART CHECKS PASSED'; echo $?)"
check "after: C's probe runs on the new kernel" "$(has "$W/after.log" '^  ok C probe runs on the new kernel'; echo $?)"
check "after: C's :w after the recovery wrote the file" "$(has "$W/after.log" '^  ok C :w after the recovery wrote the file'; echo $?)"
check "after: D's probe cell runs" "$(has "$W/after.log" '^  ok D the probe cell runs'; echo $?)"
check "after: D's :w wrote the file" "$(has "$W/after.log" '^  ok D :w wrote the file'; echo $?)"
check "after: nothing says no session" "$(has "$W/after.log" 'no session'; r=$?; [ "$r" -ne 0 ]; echo $?)"

if [ "$failed" -ne 0 ]; then
  echo
  echo "first FAIL lines of the before run:"
  fail_lines "$W/before.log" | sed -n 1,40p | cut -c1-240
  echo "first FAIL lines of the after run:"
  fail_lines "$W/after.log" | sed -n 1,40p | cut -c1-240
fi

echo
if [ "$failed" -eq 0 ]; then
  echo "RESTART BEFORE/AFTER: ALL OK"
  exit 0
fi
echo "RESTART BEFORE/AFTER: $failed FAILED"
exit 1
