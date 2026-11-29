# shellcheck shell=bash
# The machine factor of the timed checks, for the shell (source it; not an entry point). One number for a whole suite
# run: how much slower this machine runs than the 16 core M3 Max the limits were set on (tests/lib/suite/machine_factor.lua
# measures it and says what it is made of). 1.00 on that Mac at rest.
#
#   jnv_machine_factor   JNV_MACHINE_FACTOR and JNV_MACHINE_INFO set and exported: as they are when set (the suite's
#                        reading, or one set by hand), else from the run's kept reading ($JNV_RUN_ROOT/machine_factor),
#                        else measured now (a Neovim of its own) and kept there; 1.00 when no Neovim gives a reading
#   jnv_mf_scale N       N times the factor, rounded to a whole number (a limit in ms, a wait in s)
#   jnv_mf_note          " (x<f> for this machine)", or nothing at 1.00
#
# tests/run_all.sh calls jnv_machine_factor before its first step and prints JNV_MACHINE_INFO in its header; every
# section it starts inherits the two variables.

_JNV_MF_LUA="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/machine_factor.lua"

jnv_machine_factor() {
  local kept="" line="" info="" text
  [ -z "${JNV_MACHINE_FACTOR:-}" ] || { export JNV_MACHINE_FACTOR JNV_MACHINE_INFO="${JNV_MACHINE_INFO:-$JNV_MACHINE_FACTOR (set)}"; return 0; }
  [ -z "${JNV_RUN_ROOT:-}" ] || kept="$JNV_RUN_ROOT/machine_factor"
  if [ -n "$kept" ] && [ -s "$kept" ]; then
    text="$(cat "$kept")"
  else
    text="$(perl -e 'alarm 90; exec @ARGV' "${JNV_NVIM:-nvim}" --clean --headless -l "$_JNV_MF_LUA" --measure 2>/dev/null)"
    case "$text" in [0-9]*) [ -z "$kept" ] || printf '%s\n' "$text" > "$kept" ;; *) text="" ;; esac
  fi
  line="$(printf '%s\n' "$text" | sed -n 1p)"
  info="$(printf '%s\n' "$text" | sed -n 2p)"
  if [ -z "$line" ]; then
    JNV_MACHINE_FACTOR=1.00
    JNV_MACHINE_INFO="1.00 (no reading: no Neovim answered, so every limit is as written)"
  else
    JNV_MACHINE_FACTOR="${line%% *}"
    JNV_MACHINE_INFO="${info:-$line}"
  fi
  export JNV_MACHINE_FACTOR JNV_MACHINE_INFO
}

jnv_mf_scale() {
  awk -v v="$1" -v f="${JNV_MACHINE_FACTOR:-1}" 'BEGIN { if (f + 0 < 1) f = 1; printf "%d\n", v * f + 0.5 }'
}

jnv_mf_note() {
  awk -v f="${JNV_MACHINE_FACTOR:-1}" 'BEGIN { if (f + 0 > 1) printf " (x%.2f for this machine)", f }'
}
