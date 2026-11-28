# shellcheck shell=bash
# jnv_shard_range N: which of N cases this run takes. JNV_SHARD="S/K" (set
# by tests/lib/suite/sections.sh when a section's cases are split over K runs)
# means block S of K: contiguous, in case order, sizes differing by at most
# one, so the K blocks take every case exactly once. Sets JNV_SHARD_LO and
# JNV_SHARD_HI (1-based positions, inclusive; LO > HI for an empty block)
# and JNV_SHARD_DESC ("" when JNV_SHARD is unset or empty: then every case).
# Returns 1 with a message on stderr when JNV_SHARD is not S/K with
# 1 <= S <= K. Bash 3.2 compatible.
jnv_shard_range() {
  local n="$1" s k
  JNV_SHARD_LO=1
  JNV_SHARD_HI="$n"
  JNV_SHARD_DESC=""
  [ -n "${JNV_SHARD:-}" ] || return 0
  case "$JNV_SHARD" in
    [0-9]*/[0-9]*) s="${JNV_SHARD%%/*}"; k="${JNV_SHARD#*/}" ;;
    *) s=""; k="" ;;
  esac
  case "$s" in ''|*[!0-9]*) s="" ;; esac
  case "$k" in ''|*[!0-9]*) k="" ;; esac
  if [ -z "$s" ] || [ -z "$k" ] || [ "$((10#$k))" -lt 1 ] || [ "$((10#$s))" -lt 1 ] \
    || [ "$((10#$s))" -gt "$((10#$k))" ]; then
    echo "JNV_SHARD=$JNV_SHARD is not S/K with 1 <= S <= K" >&2
    return 1
  fi
  s=$((10#$s)); k=$((10#$k))
  JNV_SHARD_LO=$(( (s - 1) * n / k + 1 ))
  JNV_SHARD_HI=$(( s * n / k ))
  if [ "$JNV_SHARD_LO" -le "$JNV_SHARD_HI" ]; then
    JNV_SHARD_DESC="part $s of $k: cases $JNV_SHARD_LO to $JNV_SHARD_HI of $n"
  else
    JNV_SHARD_DESC="part $s of $k: none of the $n cases"
  fi
  return 0
}
