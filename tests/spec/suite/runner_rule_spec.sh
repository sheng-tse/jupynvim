#!/usr/bin/env bash
# The runner rule of a measurement (tests/lib/suite/machine_factor.lua M.report, machine_factor.py report,
# machine_factor.sh jnv_mf_report; the Rust one, machine_factor.rs report_line, has its own unit tests that
# `cargo test` runs): on a GitHub runner (GITHUB_ACTIONS=true) a figure over its limit but within 3 times it prints a
# REPORT line and passes, beyond 3 times it fails, and anywhere else a figure over its limit fails as always. Each
# language on the same made-up figures, at a factor pinned to 1 and to 4.10, and the three lines the same.
#
#   bash tests/spec/suite/runner_rule_spec.sh
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$JNV_REPO"
MF="$ROOT/tests/lib/suite"
source "$MF/machine_factor.sh"
unset GITHUB_ACTIONS

D="$(mktemp -d "$TMPDIR/runnerrule.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }
fails=0
chk() { if [ "$2" = 0 ]; then echo "  ok $1"; else echo "FAIL $1${3:+  -- $3}"; fails=$((fails + 1)); fi; }
TAIL=", within 3 times it on a GitHub runner: reported, not failed"

# Each language prints one line per case: "<verdict> <the REPORT line or ->", the verdict pass (reported) or fail.
# The cases: runner (1 for GITHUB_ACTIONS=true), figure, limit, base.
CASES="1 20 10 0
1 35 10 0
0 11 10 0
0 20 10 0
1 30 10 0
1 1.205 1.118 1
1 1.4 1.118 1
1 12.7 8.2 0
1 10125.4 4000 0
1 nan 10 0"

cat > "$D/rule.lua" <<'EOF'
local MF = dofile(arg[1])
for line in io.lines(arg[2]) do
  local r, f, l, b = line:match("^(%S+) (%S+) (%S+) (%S+)$")
  local fig = f == "nan" and 0 / 0 or tonumber(f)
  local said
  local ok, got = MF.report("B1 a figure", fig, tonumber(l), {
    unit = b == "1" and "" or " ms", base = tonumber(b), runner = r == "1", say = function(s) said = s end })
  io.write(ok and "pass " or "fail ", got or "-", "\n")
  if (got or nil) ~= said then io.write("the line said differs from the line returned\n") end
end
-- with no runner given it reads GITHUB_ACTIONS
local ok = MF.report("B2 env", 20, 10, { say = function() end })
io.write("env ", ok and "pass" or "fail", "\n")
EOF
cat > "$D/rule.py" <<'EOF'
import sys
sys.path.insert(0, sys.argv[1])
import machine_factor as mf
for line in open(sys.argv[2]):
    r, f, l, b = line.split()
    said = []
    ok = mf.report("B1 a figure", float(f), float(l), unit="" if b == "1" else " ms", base=float(b), runner=r == "1",
                   say=said.append)
    print(("pass " if ok else "fail ") + (said[0] if said else "-"))
print("env " + ("pass" if mf.report("B2 env", 20, 10, say=lambda s: None) else "fail"))
EOF
rule_sh() {
  local r f l b got
  while read -r r f l b; do
    if got=$(if [ "$r" = 1 ]; then export GITHUB_ACTIONS=true; else unset GITHUB_ACTIONS; fi
             jnv_mf_report "B1 a figure" "$f" "$l" "$([ "$b" = 1 ] || echo " ms")" "$b"); then
      echo "pass $got"
    else
      echo "fail ${got:--}"
    fi
  done < "$1"
  if (jnv_mf_report "B2 env" 20 10 > /dev/null); then echo "env pass"; else echo "env fail"; fi
}
printf '%s\n' "$CASES" > "$D/cases"
# run_env unset|true CMD...: CMD with GITHUB_ACTIONS unset or true
run_env() {
  local e="$1"
  shift
  if [ "$e" = true ]; then env GITHUB_ACTIONS=true "$@"; else env -u GITHUB_ACTIONS "$@"; fi
}

for fac in 1.00 4.10; do
  note=""
  [ "$fac" = 1.00 ] || note=" (x$fac for this machine)"
  want="pass REPORT B1 a figure: 20 ms over its limit 10 ms$note$TAIL
fail -
fail -
fail -
pass REPORT B1 a figure: 30 ms over its limit 10 ms$note$TAIL
pass REPORT B1 a figure: 1.205 over its limit 1.118$note$TAIL
fail -
pass REPORT B1 a figure: 12.7 ms over its limit 8.2 ms$note$TAIL
pass REPORT B1 a figure: 10125 ms over its limit 4000 ms$note$TAIL
fail -"
  for envr in unset true; do
    if [ "$envr" = true ]; then envw="env pass"; else envw="env fail"; fi
    lua_out=$(run_env "$envr" JNV_MACHINE_FACTOR="$fac" perl -e 'alarm 60; exec @ARGV' "${JNV_NVIM:-nvim}" --clean --headless \
      -l "$D/rule.lua" "$MF/machine_factor.lua" "$D/cases" 2>&1)
    py_out=$(run_env "$envr" JNV_MACHINE_FACTOR="$fac" perl -e 'alarm 60; exec @ARGV' python3 -I "$D/rule.py" "$MF" \
      "$D/cases" 2>&1)
    sh_out=$(if [ "$envr" = true ]; then export GITHUB_ACTIONS=true; fi; JNV_MACHINE_FACTOR="$fac" rule_sh "$D/cases")
    for lang in lua py sh; do
      eval "got=\$${lang}_out"
      [ "$got" = "$want
$envw" ]
      chk "$lang at a factor of $fac, GITHUB_ACTIONS $envr: on a runner 2x and 3x report and pass, 3.5x fails, a ratio counts its margin over 1; off a runner 1.1x and 2x fail" $? \
        "$(printf '%s' "$got" | diff <(printf '%s\n%s\n' "$want" "$envw") - | tr '\n' '|')"
    done
  done
done

if [ "$fails" -gt 0 ]; then
  echo "$fails RUNNER RULE CHECKS FAILED"
  exit 1
fi
echo "ALL RUNNER RULE CHECKS PASSED"
