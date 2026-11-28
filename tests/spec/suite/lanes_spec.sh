#!/usr/bin/env bash
# tests/lib/suite/lanes.sh, which runs signing_screen.sh, on stand-in lanes: a
# failure in any lane must fail the section, and a lane that printed no
# summary of its own must still be named.
#
#   L1 every lane exits 0: status 0, ALL OK, each lane's lines, in order
#   L2 a lane that exits 1 after its summary: status 1, FAILED, that lane
#      named, the others' lines kept
#   L3 a lane killed with KILL, no summary: status 1, FAILED, named by the
#      signal
#   L4 a lane out of its time cap: the same, by the alarm's signal
#   L5 a TERM to the section: it ends at once, with every lane, and nothing
#      stays in the temp dir
#   L6 signing_screen.sh runs a lane for each lane it has, six: a lane it
#      has but does not start would pass by never running
#
#   bash tests/spec/suite/lanes_spec.sh
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
HERE="$(cd "$(dirname "$0")" && pwd)"
W="$(mktemp -d "$TMPDIR/jupynvim_lanes_spec.XXXXXX")"
jnv_on_exit "rm -rf '$W'"
FAILS=0
holds() { if eval "$2"; then echo "ok $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi; }

# A lane by what the case names for it in $W/mode-N: pass, fail, kill, hang.
cat > "$W/lane.sh" <<SH
echo "lane \$LANE says hello"
case "\$(cat '$W/mode-'\$LANE)" in
  pass) echo "lane \$LANE: ALL OK" ;;
  fail) echo "lane \$LANE: 1 FAILED"; exit 1 ;;
  kill) kill -KILL \$\$ ;;
  hang) echo \$\$ > '$W/pid-'\$LANE; exec sleep 30 ;;
esac
SH
# The section as signing_screen.sh runs it.
cat > "$W/section.sh" <<SH
source '$HERE/../../lib/suite/test_env.sh'
source '$HERE/../../lib/suite/lanes.sh'
TMPDIR='$W/tmp'; mkdir -p "\$TMPDIR"
run_lanes "the section" LANE '$W/lane.sh' 3 "\${1:-}"
SH
modes() { local n=1 m; for m in "$@"; do printf '%s\n' "$m" > "$W/mode-$n"; n=$((n + 1)); done; }
section() { bash "$W/section.sh" "$@" > "$W/out" 2>&1; rc=$?; }
says() { grep -qxF -- "$1" "$W/out"; }

modes pass pass pass
section
holds "L1 every lane passes: status 0 ($rc)" '[ "$rc" = 0 ]'
holds "L1 the verdict is ALL OK" 'says "the section: ALL OK"'
holds "L1 each lane's lines come out in order" \
  '[ "$(grep -c "says hello" "$W/out")" = 3 ] && [ "$(grep -n "says hello" "$W/out" | cut -d" " -f2 | tr -d "\n")" = 123 ]'
holds "L1 no lane is named" '! grep -q "^FAIL" "$W/out"'

modes pass fail pass
section
holds "L2 a lane that fails fails the section ($rc)" '[ "$rc" = 1 ]'
holds "L2 the verdict is FAILED" 'says "the section: FAILED"'
holds "L2 it is named" 'says "FAIL the section: lane 2 exited 1"'
holds "L2 and only it" '[ "$(grep -c "^FAIL" "$W/out")" = 1 ]'
holds "L2 the others' lines are kept" 'says "lane 1: ALL OK" && says "lane 3: ALL OK"'

modes pass pass kill
section
holds "L3 a lane killed before its summary fails the section ($rc)" '[ "$rc" = 1 ]'
holds "L3 it is named, by the signal" 'says "FAIL the section: lane 3 was stopped by signal 9"'
holds "L3 the verdict is FAILED" 'says "the section: FAILED"'

modes hang pass pass
section 1
holds "L4 a lane out of its cap fails the section ($rc)" '[ "$rc" = 1 ]'
holds "L4 it is named, by the alarm's signal" 'says "FAIL the section: lane 1 was stopped by signal 14"'

modes hang hang hang
bash "$W/section.sh" > "$W/out" 2>&1 &
SEC=$!
for _ in $(seq 1 200); do [ -s "$W/pid-1" ] && [ -s "$W/pid-2" ] && [ -s "$W/pid-3" ] && break; perl -e 'select(undef, undef, undef, 0.02)'; done
PIDS="$(cat "$W/pid-1" "$W/pid-2" "$W/pid-3" 2>/dev/null | tr '\n' ' ')"
kill -TERM "$SEC"
wait "$SEC"
rc=$?
holds "L5 a TERM ends the section ($rc)" '[ "$rc" = 143 ]'
left() { local p; for p in $PIDS; do kill -0 "$p" 2>/dev/null && return 0; done; return 1; }
for _ in $(seq 1 100); do left || break; perl -e 'select(undef, undef, undef, 0.02)'; done
holds "L5 and every lane with it ($PIDS)" '! left'
holds "L5 and nothing stays in the temp dir" '[ -z "$(find "$W/tmp" -mindepth 1 2>/dev/null)" ]'

SCREEN="$HERE/../../screen/signing/signing_screen.sh"
n_run="$(sed -n 's/^  run_lanes "signing screen" JNV_SIGNING_LANE "\$0" \([0-9][0-9]*\)$/\1/p' "$SCREEN")"
n_has="$(grep -c '^if \[ "\$JNV_SIGNING_LANE" = [0-9][0-9]* \]; then$' "$SCREEN")"
holds "L6 signing_screen.sh starts six lanes, one for each it has ($n_run started, $n_has there)" \
  '[ "$n_run" = 6 ] && [ "$n_has" = 6 ]'

echo
if [ "$FAILS" = 0 ]; then echo "lanes: ALL OK"; else echo "lanes: $FAILS FAILED"; fi
exit $((FAILS > 0))
