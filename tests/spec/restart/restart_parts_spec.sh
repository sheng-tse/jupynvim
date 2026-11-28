#!/usr/bin/env bash
# The parts the long restart specs run in (tests/lib/restart/restart_parts.sh):
# the parts of a spec take every one of its cases exactly once, in order; a
# boundary word no case has, or one that comes before its part's start, fails
# that part; a part runs only its own cases, and JNV_RESTART_CASES picks
# among them; every restart spec builds its cases with H.part(), so each case
# says its time and each run its part line; a case of restart_spec that
# raises fails and the next one starts clean, I3's one-round cases too;
# tests/run_all.sh's table has one section per part of every restart spec and
# one count section per spec in parts; and their commands give every part its
# words, its label and its own count of the cases it ran, and the count
# section the parts' lists. The cases are listed, not run
# (JNV_RESTART_LIST=1), but for a few small parts.
#
#   bash tests/spec/restart/restart_parts_spec.sh
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$JNV_REPO"
cd "$ROOT" || exit 2
source "$ROOT/tests/lib/restart/restart_parts.sh"

fails=0
ok() { echo "ok $1"; }
bad() { echo "FAIL $1${2:+ -- $2}"; fails=$((fails + 1)); }

# run SPEC FROM BEFORE [LIST [CASES]]: OUT is what the spec printed, RC its
# exit status. A run that does not end in CAP seconds is stopped: a spec that
# does not know JNV_RESTART_LIST would run every case.
CAP=60
run() {
  local spec="$1" from="$2" before="$3" list="${4-1}" cases="${5-}"
  [ "$from" = "-" ] && from=""
  [ "$before" = "-" ] && before=""
  OUT=$(JNV_RESTART_FROM="$from" JNV_RESTART_BEFORE="$before" JNV_RESTART_LIST="$list" JNV_RESTART_CASES="$cases" \
    perl -e 'alarm shift; exec @ARGV' "$CAP" nvim --headless -u NONE \
    -c "luafile $ROOT/tests/spec/restart/$spec.lua" -c 'cquit 3' 2>&1)
  RC=$?
}
names() { printf '%s\n' "$OUT" | sed -n 's/^case //p'; }
ran() { printf '%s\n' "$OUT" | grep -a -c -E '(^|\\)(  ok |FAIL )'; }

parted=""
for file in "$ROOT"/tests/spec/restart/*_spec.lua; do
  spec="$(basename "$file" .lua)"
  bounds="$(jnv_restart_bounds "$spec")"
  [ -n "$bounds" ] || continue
  parted="$parted $spec"
  run "$spec" - -
  whole="$(names)"
  if [ "$RC" != 0 ] || [ -z "$whole" ] || [ "$(ran)" != 0 ]; then
    bad "$spec: it lists its cases and runs none" "rc=$RC, $(printf '%s\n' "$whole" | grep -c .) names, $(ran) checks"
    continue
  fi
  ok "$spec: it lists its cases and runs none ($(printf '%s\n' "$whole" | grep -c .))"
  dup="$(printf '%s\n' $bounds | sort | uniq -d | tr '\n' ' ')"
  if [ -z "$dup" ]; then ok "$spec: no boundary word twice"; else bad "$spec: no boundary word twice" "$dup"; fi
  joined=""
  nparts=0
  while read -r from before; do
    nparts=$((nparts + 1))
    run "$spec" "$from" "$before"
    part="$(names)"
    if [ "$RC" = 0 ] && [ -n "$part" ]; then
      ok "$spec: the part $from to $before lists cases ($(printf '%s\n' "$part" | grep -c .))"
    else
      bad "$spec: the part $from to $before lists cases" "rc=$RC: $(printf '%s\n' "$OUT" | grep -a FAIL | head -n 2 | tr '\n' ' ')"
    fi
    joined="$joined${joined:+$'\n'}$part"
  done < <(jnv_restart_parts "$spec")
  if [ "$joined" = "$whole" ]; then
    ok "$spec: its $nparts parts take every case once, in order"
  else
    bad "$spec: its $nparts parts take every case once, in order" \
      "$(diff <(printf '%s\n' "$whole") <(printf '%s\n' "$joined") | head -n 6 | tr '\n' ' ')"
  fi
done

# a boundary word that is wrong fails its part: on the spec with the most words
spec=""
most=0
for s in $parted; do
  set -- $(jnv_restart_bounds "$s")
  if [ "$#" -gt "$most" ]; then most="$#"; spec="$s"; fi
done
if [ "$most" -lt 2 ]; then
  bad "a restart spec runs in three parts or more" "$parted"
else
  set -- $(jnv_restart_bounds "$spec")
  first="$1"
  second="$2"
  run "$spec" NoSuchCase -
  if [ "$RC" != 0 ] && [ -z "$(names)" ] && printf '%s\n' "$OUT" | grep -a -q 'FAIL part: a case named NoSuchCase starts it'; then
    ok "$spec: a start word no case has fails the part and takes no case"
  else
    bad "$spec: a start word no case has fails the part and takes no case" "rc=$RC"
  fi
  run "$spec" - NoSuchCase
  if [ "$RC" != 0 ] && printf '%s\n' "$OUT" | grep -a -q 'FAIL part: a case named NoSuchCase ends it'; then
    ok "$spec: an end word no case has fails the part"
  else
    bad "$spec: an end word no case has fails the part" "rc=$RC"
  fi
  run "$spec" "$second" "$first"
  if [ "$RC" != 0 ] && printf '%s\n' "$OUT" | grep -a -q "FAIL part: a case named $first ends it.* -- it comes first"; then
    ok "$spec: an end word that comes before the start fails the part"
  else
    bad "$spec: an end word that comes before the start fails the part" "rc=$RC"
  fi
fi

# one part that is run: G35 of restart_guard2_spec checks a pure function
run restart_guard2_spec G35 G36 ""
other="$(printf '%s\n' "$OUT" | grep -a -E '(^|\\)(  ok |FAIL )' | grep -a -v -c -E '(  ok |FAIL )(G35 |part: )')"
if [ "$RC" = 0 ] && [ "$(ran)" -gt 0 ] && [ "$other" = 0 ]; then
  ok "a part that is run runs its own cases only ($(ran) checks of G35)"
else
  bad "a part that is run runs its own cases only" "rc=$RC, $(ran) checks, $other of another case"
fi
if printf '%s\n' "$OUT" | grep -a -q -E '^  \.\. part G35 to G36: 1 cases, [0-9]+ s, 1-minute load [0-9.]+ to [0-9.]+$'; then
  ok "a part says its cases, its time and the load"
else
  bad "a part says its cases, its time and the load" "$(printf '%s\n' "$OUT" | grep -a 'part ' | head -n 2 | tr '\n' ' ')"
fi
if [ "$(printf '%s\n' "$OUT" | grep -a -c -E '^  \.\. time G35 [0-9.]+ s$')" = 1 ]; then
  ok "a case that ran says its time"
else
  bad "a case that ran says its time"
fi

# Every restart spec builds its case with H.part() and ends with the part's
# report: its first case run alone as a part says its time (a time line per
# case the part ran) and the run says its part line with that count. A
# graphics escape the editor writes may sit before a time line on its line.
for file in "$ROOT"/tests/spec/restart/*_spec.lua; do
  spec="$(basename "$file" .lua)"
  run "$spec" - -
  set -- $(names | awk '{ print $1 }' | awk '!seen[$0]++' | head -n 2)
  first="${1:-}"
  second="${2:--}"
  label="$spec: its first case says its time and the run its part line"
  if [ -z "$first" ]; then
    bad "$label" "no case listed, rc=$RC"
    continue
  fi
  run "$spec" "$first" "$second" ""
  times="$(printf '%s\n' "$OUT" | grep -a -o -E "(^|\\\\)  \.\. time $first [0-9.]+ s\$" | grep -c .)"
  n="$(printf '%s\n' "$OUT" | sed -n "s/^  \.\. part $first to ${second/#-/end}: \([0-9][0-9]*\) cases, [0-9][0-9]* s, 1-minute load [0-9.][0-9.]* to [0-9.][0-9.]*\$/\1/p")"
  if [ "$RC" = 0 ] && [ "$times" -gt 0 ] && [ "$n" = "$times" ]; then
    ok "$label ($first, $n)"
  else
    bad "$label" "rc=$RC, $times time lines of $first, part line: $(printf '%s\n' "$OUT" | grep -a '  \.\. part ' | head -n 1)"
  fi
done

# a blank word is no word (an empty value is unset in Neovim already; one of
# spaces is taken as unset too): the run lists every case
run restart_guard2_spec - -
all_g2="$(names)"
run restart_guard2_spec "  " "  "
if [ "$RC" = 0 ] && [ -n "$all_g2" ] && [ "$(names)" = "$all_g2" ]; then
  ok "a blank word is no word"
else
  bad "a blank word is no word" "rc=$RC, $(names | grep -c .) cases listed of $(printf '%s\n' "$all_g2" | grep -c .)"
fi

# a word with spaces around it names the same case
run restart_guard2_spec " G35 " " G36 "
if [ "$RC" = 0 ] && [ "$(names | awk '{ print $1 }' | sort -u | tr '\n' ' ')" = "G35 " ]; then
  ok "a word with spaces around it names the same case"
else
  bad "a word with spaces around it names the same case" "rc=$RC: $(names | tr '\n' '|')"
fi

# JNV_RESTART_CASES inside a part picks among the part's own cases: a case it
# names in another part does not run, and nothing fails for it. Through the
# guard library's case (restart_guard2_spec) and restart_spec's own.
run restart_guard2_spec G35 G37 "" "G36 G41"
words="$(printf '%s\n' "$OUT" | grep -a -o -E '  \.\. time [^ ]+ ' | sed 's/^  \.\. time //; s/ $//' | tr '\n' ' ')"
if [ "$RC" = 0 ] && [ "$words" = "G36 " ] && printf '%s\n' "$OUT" | grep -a -q -E '^  \.\. part G35 to G37: 2 cases, '; then
  ok "JNV_RESTART_CASES picks among a part's cases (restart_guard2_spec)"
else
  bad "JNV_RESTART_CASES picks among a part's cases (restart_guard2_spec)" "rc=$RC, ran: $words"
fi
run restart_spec A B2 "" "B G41"
words="$(printf '%s\n' "$OUT" | grep -a -o -E '  \.\. time [^ ]+ ' | sed 's/^  \.\. time //; s/ $//' | tr '\n' ' ')"
if [ "$RC" = 0 ] && [ "$words" = "B " ] && printf '%s\n' "$OUT" | grep -a -q -E '^  \.\. part A to B2: 2 cases, '; then
  ok "JNV_RESTART_CASES picks among a part's cases (restart_spec)"
else
  bad "JNV_RESTART_CASES picks among a part's cases (restart_spec)" "rc=$RC, ran: $words"
fi

# tests/run_all.sh's table, as the runner reads it (its --list: group, name,
# cost, shards, command): for every restart spec, in the order of its parts,
# one section per part, named by jnv_restart_label and running
# jnv_restart_part with that part's words, and for a spec in parts one more,
# "<name>: its parts take every case", running jnv_restart_count; no other
# section names a restart spec, but the section "restart parts", which runs
# this spec. run_all.sh sources restart_parts.sh above its case line, which
# every section's run reads it up to, so each run has the commands.
RA="$ROOT/tests/run_all.sh"
LIST="$(perl -e 'alarm shift; exec @ARGV' 120 bash "$RA" --list 2>/dev/null)"
TAB="$(printf '\t')"
rows="$(printf '%s\n' "$LIST" | awk -F '\t' '$5 ~ /(^| )spec\/restart\/[a-z0-9_]+_spec( |$)/ { print $2 "\t" $5 }')"
missing=""
order_bad=""
want_all=""
for file in "$ROOT"/tests/spec/restart/*_spec.lua; do
  spec="spec/restart/$(basename "$file" .lua)"
  name="${spec##*/}"
  want=""
  while read -r from before; do
    want="$want$(jnv_restart_label "$spec" "$from")${TAB}jnv_restart_part $spec $from $before"$'\n'
  done < <(jnv_restart_parts "$name")
  [ -z "$(jnv_restart_bounds "$name")" ] || want="$want$name: its parts take every case${TAB}jnv_restart_count $spec"$'\n'
  want_all="$want_all$want"
  # this spec's rows of the table, in table order
  got="$(printf '%s\n' "$rows" | awk -F '\t' -v s="$spec" '{ split($2, w, " "); if (w[2] == s) print }')"
  [ "$got" = "${want%$'\n'}" ] || order_bad="$order_bad [$name: $(printf '%s' "$got" | tr '\n\t' '|:') vs $(printf '%s' "${want%$'\n'}" | tr '\n\t' '|:')]"
done
extra="$(comm -13 <(printf '%s' "$want_all" | sort) <(printf '%s\n' "$rows" | grep . | sort))"
if [ -n "$LIST" ] && [ -z "$order_bad" ] && [ -z "$extra" ]; then
  ok "run_all.sh's table has a section for every part of every restart spec and a count for every spec in parts, in order, and no other restart spec line"
else
  bad "run_all.sh's table has a section for every part of every restart spec and a count for every spec in parts, in order, and no other restart spec line" \
    "list: $(printf '%s\n' "$LIST" | grep -c .) rows; $(printf '%s' "$order_bad" | head -c 600); extra: $(printf '%s' "$extra" | tr '\n\t' '|:' | head -c 300)"
fi
src="$(grep -n -x -F 'source "$ROOT/tests/lib/restart/restart_parts.sh"' "$RA" | head -n 1 | cut -d: -f1)"
at="$(grep -n -F 'case "${1:-}" in' "$RA" | head -n 1 | cut -d: -f1)"
sect="$(printf '%s\n' "$LIST" | awk -F '\t' '$2 == "restart parts" { print $5 }')"
case "$sect" in
  bash\ */tests/spec/restart/restart_parts_spec.sh) sect_ok=1 ;;
  *) sect_ok=0 ;;
esac
if [ -n "$src" ] && [ -n "$at" ] && [ "$src" -lt "$at" ] && [ "$sect_ok" = 1 ]; then
  ok "run_all.sh sources restart_parts.sh above its case line and runs this spec as the section restart parts"
else
  bad "run_all.sh sources restart_parts.sh above its case line and runs this spec as the section restart parts" "source line ${src:-none}, case line ${at:-none}, restart parts: ${sect:-none}"
fi

D="$(mktemp -d "$TMPDIR/restart_parts.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }

# A case of restart_spec that raises fails, and the case after it starts
# clean, I3's cases too: one() of i3_cases runs its round under pcall, puts
# PYTHONPATH and vim.ui.select back, and raises the error again; the next
# case checks it starts with the spec's path and picker. A copy of the spec
# (in this run's own folder) whose case I3g changes both and raises first
# thing, run as the part I3g to I3i: I3g fails, I3h runs and passes.
label="a case of restart_spec that raises fails, and the next one starts clean (I3g, I3h)"
sed 's/^  one("I3g [^"]*", function() /&vim.ui.select = function() end vim.env.PYTHONPATH = "raised" error("a round raises") /' \
  "$ROOT/tests/spec/restart/restart_spec.lua" > "$D/raise_spec.lua"
if [ "$(grep -c 'error("a round raises")' "$D/raise_spec.lua")" != 1 ]; then
  bad "$label" "no line one(\"I3g ...\", function() ... in restart_spec.lua to make raise"
else
  OUT=$(JNV_RESTART_FROM=I3g JNV_RESTART_BEFORE=I3i JNV_RESTART_LIST="" JNV_RESTART_CASES="" \
    perl -e 'alarm shift; exec @ARGV' 150 nvim --headless -u NONE \
    -c "luafile $D/raise_spec.lua" -c 'cquit 3' 2>&1)
  RC=$?
  fl="$(printf '%s\n' "$OUT" | grep -a -E '(^|\\)FAIL ')"
  if [ "$RC" = 1 ] && [ "$(printf '%s\n' "$fl" | grep -c .)" = 1 ] \
    && printf '%s\n' "$fl" | grep -a -q -E '(^|\\)FAIL I3g [^\\]* completed -- .*: a round raises$' \
    && printf '%s\n' "$OUT" | grep -a -q -E '(^|\\)  \.\. time I3h [0-9.]+ s$' \
    && printf '%s\n' "$OUT" | grep -a -q -E '^  \.\. part I3g to I3i: 2 cases, '; then
    ok "$label"
  else
    # each failed check by its start and its end (where the reason is)
    bad "$label" "rc=$RC: $(printf '%s\n' "$fl" | head -n 3 | awk '{ s = $0; if (length(s) > 190) s = substr(s, 1, 60) " ... " substr(s, length(s) - 119); printf "%s | ", s }')$(printf '%s\n' "$OUT" | grep -a '^  \.\. part ')"
  fi
fi

# The section commands (jnv_restart_label, jnv_restart_part and
# jnv_restart_count), with the suite's nv and spec_out replaced by stand-ins
# that write down what they were given: a spec in three parts whose cases are
# "a one", "b two" and "c three" (the words b and c), and a spec with no
# boundary word. A stand-in run prints a part line of per_run cases ("none":
# no part line) and exits run_rc; a stand-in list prints the cases from its
# FROM up to its BEFORE, none of them with list_none=1, one case more for the
# part that starts at the word skew, and none for the part that starts at gap.
calls="$D/calls"
per_run=1
run_rc=0
list_none=0
skew=""
gap=""
nv() {
  echo "nv from=[$JNV_RESTART_FROM] before=[$JNV_RESTART_BEFORE] list=[$JNV_RESTART_LIST]" >> "$calls"
  if [ "$JNV_RESTART_LIST" = 1 ]; then
    if [ "$list_none" != 1 ] && { [ -z "$gap" ] || [ "$JNV_RESTART_FROM" != "$gap" ]; }; then
      local on=0 c w
      [ -z "$JNV_RESTART_FROM" ] && on=1
      for c in "a one" "b two" "c three"; do
        w="${c%% *}"
        [ "$on" = 0 ] && [ "$w" = "$JNV_RESTART_FROM" ] && on=1
        if [ "$on" = 1 ] && [ -n "$JNV_RESTART_BEFORE" ] && [ "$w" = "$JNV_RESTART_BEFORE" ]; then break; fi
        [ "$on" = 1 ] && echo "case $c"
      done
      [ -n "$skew" ] && [ "$JNV_RESTART_FROM" = "$skew" ] && echo "case z one more"
    fi
    printf '%s\n' "ALL X CHECKS PASSED"
    return 0
  fi
  echo "  ok a 1"
  [ "$per_run" = none ] || echo "  .. part ${JNV_RESTART_FROM:-start} to ${JNV_RESTART_BEFORE:-end}: $per_run cases, 3 s, 1-minute load 1.0 to 2.0"
  echo "ALL X CHECKS PASSED"
  return "$run_rc"
}
spec_out() { echo "spec_out $1 $2" >> "$calls"; }
jnv_restart_bounds() { case "$1" in fake_spec) echo "b c" ;; esac; }

got="$(jnv_restart_label spec/restart/fake_spec -) $(jnv_restart_label spec/restart/fake_spec b) $(jnv_restart_label spec/restart/whole_spec -)"
if [ "$got" = "fake_spec.start fake_spec.b whole_spec" ]; then
  ok "a part's label is its spec's name and its start word, or the bare name for a spec that runs whole"
else
  bad "a part's label is its spec's name and its start word, or the bare name for a spec that runs whole" "$got"
fi

: > "$calls"
said="$(JNV_RESTART_FROM=zz JNV_RESTART_BEFORE=zz JNV_RESTART_LIST=1 jnv_restart_part spec/restart/fake_spec - b)"
rc=$?
said2="$(jnv_restart_part spec/restart/fake_spec b c)"
rc2=$?
want_calls="$(printf '%s\n' \
  "nv from=[] before=[b] list=[]" "spec_out fake_spec.start 0" "nv from=[] before=[b] list=[1]" \
  "nv from=[b] before=[c] list=[]" "spec_out fake_spec.b 0" "nv from=[b] before=[c] list=[1]")"
if [ "$rc" = 0 ] && [ "$rc2" = 0 ] && [ "$(cat "$calls")" = "$want_calls" ]; then
  ok "a part's command gives the run its words, keeps its output under its label, then lists its own cases"
else
  bad "a part's command gives the run its words, keeps its output under its label, then lists its own cases" "rc=$rc,$rc2: $(tr '\n' '|' < "$calls")"
fi
want_said="$(printf '%s\n' \
  "  .. part start to b: 1 cases, 3 s, 1-minute load 1.0 to 2.0" \
  "  fake_spec.start: 1 cases ran, 1 listed")"
if [ "$said" = "$want_said" ] && [ "$said2" = "$(printf '%s\n' "  .. part b to c: 1 cases, 3 s, 1-minute load 1.0 to 2.0" "  fake_spec.b: 1 cases ran, 1 listed")" ]; then
  ok "a part's command prints the run's part line and its count"
else
  bad "a part's command prints the run's part line and its count" "$(printf '%s' "$said" | tr '\n' '|') / $(printf '%s' "$said2" | tr '\n' '|')"
fi

per_run=3
jnv_restart_part spec/restart/fake_spec b c > /dev/null
rc=$?
per_run=none
jnv_restart_part spec/restart/fake_spec b c > /dev/null
rc2=$?
per_run=0
list_none=1
jnv_restart_part spec/restart/fake_spec b c > /dev/null
rc3=$?
list_none=0
per_run=1
run_rc=1
jnv_restart_part spec/restart/fake_spec b c > /dev/null
rc4=$?
run_rc=0
if [ "$rc" != 0 ]; then ok "a part that ran 3 cases of the 1 it lists fails"; else bad "a part that ran 3 cases of the 1 it lists fails" "rc=$rc"; fi
if [ "$rc2" != 0 ]; then ok "a part whose run printed no part line fails"; else bad "a part whose run printed no part line fails" "rc=$rc2"; fi
if [ "$rc3" != 0 ]; then ok "a part that ran no case of none listed fails"; else bad "a part that ran no case of none listed fails" "rc=$rc3"; fi
if [ "$rc4" = 1 ]; then ok "a part whose run failed fails with its status"; else bad "a part whose run failed fails with its status" "rc=$rc4"; fi

: > "$calls"
per_run=7
said="$(jnv_restart_part spec/restart/whole_spec - -)"
rc=$?
run_rc=1
jnv_restart_part spec/restart/whole_spec - - > /dev/null
rc2=$?
run_rc=0
want_calls="$(printf '%s\n' "nv from=[] before=[] list=[]" "spec_out whole_spec 0" "nv from=[] before=[] list=[]" "spec_out whole_spec 1")"
if [ "$rc" = 0 ] && [ "$rc2" = 1 ] && [ "$(cat "$calls")" = "$want_calls" ] \
  && [ "$said" = "  .. part start to end: 7 cases, 3 s, 1-minute load 1.0 to 2.0" ]; then
  ok "a spec with no boundary word runs once, under its own name, with its status and no count"
else
  bad "a spec with no boundary word runs once, under its own name, with its status and no count" "rc=$rc,$rc2: $(tr '\n' '|' < "$calls") said: $said"
fi

: > "$calls"
per_run=1
said="$(JNV_RESTART_FROM=zz JNV_RESTART_BEFORE=zz jnv_restart_count spec/restart/fake_spec)"
rc=$?
want_calls="$(printf '%s\n' \
  "nv from=[] before=[b] list=[1]" "nv from=[b] before=[c] list=[1]" "nv from=[c] before=[] list=[1]" \
  "nv from=[] before=[] list=[1]")"
if [ "$rc" = 0 ] && [ "$(cat "$calls")" = "$want_calls" ] && [ "$said" = "  fake_spec: 3 cases in its parts, 3 listed" ]; then
  ok "the count lists each part's cases and the whole spec's, and prints both numbers"
else
  bad "the count lists each part's cases and the whole spec's, and prints both numbers" "rc=$rc: $(tr '\n' '|' < "$calls") said: $said"
fi
skew=b
said="$(jnv_restart_count spec/restart/fake_spec)"
rc=$?
skew=""
gap=c
said2="$(jnv_restart_count spec/restart/fake_spec)"
rc2=$?
gap=""
list_none=1
said3="$(jnv_restart_count spec/restart/fake_spec)"
rc3=$?
list_none=0
if [ "$rc" != 0 ] && [ "$said" = "  fake_spec: 4 cases in its parts, 3 listed" ]; then
  ok "parts that list 4 cases of 3 fail the count"
else
  bad "parts that list 4 cases of 3 fail the count" "rc=$rc: $said"
fi
if [ "$rc2" != 0 ] && [ "$said2" = "  fake_spec: 2 cases in its parts, 3 listed" ]; then
  ok "parts that leave a case out fail the count"
else
  bad "parts that leave a case out fail the count" "rc=$rc2: $said2"
fi
if [ "$rc3" != 0 ] && [ "$said3" = "  fake_spec: 0 cases in its parts, 0 listed" ]; then
  ok "parts that list no case of none listed fail the count"
else
  bad "parts that list no case of none listed fail the count" "rc=$rc3: $said3"
fi
rm -rf "$D"

if [ "$fails" = 0 ]; then
  echo "ALL RESTART PARTS CHECKS PASSED"
  exit 0
fi
echo "$fails RESTART PARTS CHECKS FAILED"
exit 1
