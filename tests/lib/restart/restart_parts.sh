# shellcheck shell=bash
# The parts the long restart specs run in. tests/run_all.sh gives every
# headless spec one hang guard (an alarm); a spec whose cases start real
# backends and kernels takes several times longer on a loaded machine, so a
# long one runs as parts, each a run of its own with the whole guard.
#
#   jnv_restart_bounds NAME   the first words of the cases a new part starts
#                             at, in case order (nothing: the spec runs whole)
#   jnv_restart_parts NAME    one line "FROM BEFORE" per part ("-": none);
#                             the lines share their words, so the parts take
#                             every case exactly once
#   jnv_restart_label SPEC FROM
#                             the section name of the part of tests/SPEC.lua
#                             that starts at FROM ("-": the first case): the
#                             spec's name for a spec that runs whole, else
#                             <name>.<FROM or start>
#   jnv_restart_part SPEC FROM BEFORE
#                             a section's command: runs the part of
#                             tests/SPEC.lua from FROM up to BEFORE ("-":
#                             none), or the whole spec when it has no words,
#                             through the caller's nv and spec_out (tests/
#                             run_all.sh defines them), prints the run's part
#                             line, keeps its output under the part's label,
#                             and exits with the run's status. A part of a
#                             spec in parts then lists its own cases: it
#                             fails unless it ran as many as it lists, and
#                             more than none
#   jnv_restart_count SPEC    a section's command, for a spec in parts: lists
#                             the cases of each part and of the whole spec,
#                             prints "<name>: <n> cases in its parts, <all>
#                             listed", and fails unless both are the same and
#                             more than none. With every part's own count,
#                             this says the parts ran every case once
#
# tests/run_all.sh gives every part one line of its table of sections (tests/
# lib/suite/sections.sh), named by jnv_restart_label and running
# jnv_restart_part, and every spec in parts one more, named "<name>: its parts
# take every case" and running jnv_restart_count: each runs in a run of its
# own, and the sections run several at a time, so a part counts its own cases
# and the count section the parts' lists. restart_parts_spec.sh checks that
# the table holds exactly these lines, in order, for every restart spec.
#
# A part runs the cases from FROM up to, and not including, BEFORE
# (JNV_RESTART_FROM and JNV_RESTART_BEFORE, read by H.part() in
# tests/lib/restart/restart_helpers.lua). A word no case has fails that part,
# and tests/spec/restart/restart_parts_spec.sh checks the parts against the
# spec's own list of cases. To split a part further, add the first word of
# the case its second half starts at, and the line of the new part to the
# table of tests/run_all.sh.
jnv_restart_bounds() {
  case "$1" in
    restart_spec) echo "I3 I3c I3e I3g I3i I3m I3q stall J S X3 BD R50" ;;
    restart_guard_spec) echo "G9" ;;
    restart_guard2_spec) echo "G26e G31 G38 G40b G41 G42 G43 G44 G49" ;;
  esac
}

jnv_restart_parts() {
  local from="-" b
  for b in $(jnv_restart_bounds "$1"); do
    echo "$from $b"
    from="$b"
  done
  echo "$from -"
}

jnv_restart_label() {
  local name="${1##*/}" from="$2"
  [ "$from" = "-" ] && from=""
  if [ -z "$(jnv_restart_bounds "$name")" ]; then echo "$name"; else echo "$name.${from:-start}"; fi
}

# _jnv_restart_listed SPEC FROM BEFORE: how many cases the part lists (both
# words empty: the whole spec)
_jnv_restart_listed() {
  JNV_RESTART_FROM="$2" JNV_RESTART_BEFORE="$3" JNV_RESTART_LIST=1 \
    nv --headless -u NONE -c "luafile $JNV_REPO/tests/$1.lua" -c 'cquit 3' 2>&1 | grep -a -c '^case '
}

jnv_restart_part() {
  local spec="$1" from="$2" before="$3" name="${1##*/}" label out rc line n listed
  [ "$from" = "-" ] && from=""
  [ "$before" = "-" ] && before=""
  label="$(jnv_restart_label "$spec" "${from:--}")"
  out=$(JNV_RESTART_FROM="$from" JNV_RESTART_BEFORE="$before" JNV_RESTART_LIST="" \
    nv --headless -u NONE -c "luafile $JNV_REPO/tests/$spec.lua" -c 'cquit 3' 2>&1)
  rc=$?
  # the run's own line: its cases, its time and the load it ran at
  line="$(printf '%s\n' "$out" | grep -a '^  \.\. part ' | tail -n 1)"
  [ -z "$line" ] || echo "$line"
  spec_out "$label" "$rc" "$out"
  [ -n "$(jnv_restart_bounds "$name")" ] || return "$rc"
  n="$(printf '%s\n' "$line" | sed -n 's/^  \.\. part .*: \([0-9][0-9]*\) cases,.*/\1/p')"
  listed="$(_jnv_restart_listed "$spec" "$from" "$before")"
  echo "  $label: ${n:-0} cases ran, $listed listed"
  [ "$rc" -eq 0 ] || return "$rc"
  [ "${n:-0}" -gt 0 ] && [ "${n:-0}" = "$listed" ]
}

jnv_restart_count() {
  local spec="$1" name="${1##*/}" from before sum=0 n all
  while read -r from before; do
    [ "$from" = "-" ] && from=""
    [ "$before" = "-" ] && before=""
    n="$(_jnv_restart_listed "$spec" "$from" "$before")"
    sum=$((sum + ${n:-0}))
  done < <(jnv_restart_parts "$name")
  all="$(_jnv_restart_listed "$spec" "" "")"
  echo "  $name: $sum cases in its parts, $all listed"
  [ "$sum" -gt 0 ] && [ "$sum" = "$all" ]
}
