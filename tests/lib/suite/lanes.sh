# shellcheck shell=bash
# One test script run as lanes: each a bash of its own, so a section takes as
# long as its longest lane. Source it after test_env.sh.
#
#   run_lanes TITLE VAR SCRIPT N [CAP]
#
# runs SCRIPT N times at once, with VAR set to 1 to N, each under a hard time
# cap of CAP seconds (3600). Each lane's lines come out together, in order,
# when all are done. Then a line for each lane that did not exit 0, which is
# all a lane that was killed or ran out of its cap has to say, and the
# verdict, "TITLE: ALL OK" or "TITLE: FAILED". Returns 0 when every lane did.
# A signal to the caller ends the lanes.
LANE_PIDS=()
LANES_DIR=
lanes_stop() {
  [ "${#LANE_PIDS[@]}" = 0 ] || kill -TERM ${LANE_PIDS[@]+"${LANE_PIDS[@]}"} 2>/dev/null
  [ -z "$LANES_DIR" ] || rm -rf "$LANES_DIR"
}
run_lanes() {
  local title="$1" var="$2" script="$3" n="$4" cap="${5:-3600}" lane st rc=0 said=
  LANES_DIR="$(mktemp -d "$TMPDIR/jupynvim_lanes.XXXXXX")"
  jnv_on_exit lanes_stop
  for ((lane = 1; lane <= n; lane++)); do
    env "$var=$lane" perl -e 'alarm shift; exec @ARGV' "$cap" bash "$script" > "$LANES_DIR/$lane" 2>&1 &
    LANE_PIDS+=("$!")
  done
  for ((lane = 1; lane <= n; lane++)); do
    wait "${LANE_PIDS[$((lane - 1))]}"
    st=$?
    [ "$st" = 0 ] && continue
    rc=1
    if [ "$st" -gt 128 ]; then said+="FAIL $title: lane $lane was stopped by signal $((st - 128))"$'\n'
    else said+="FAIL $title: lane $lane exited $st"$'\n'; fi
  done
  LANE_PIDS=()
  for ((lane = 1; lane <= n; lane++)); do cat "$LANES_DIR/$lane"; done
  rm -rf "$LANES_DIR"
  LANES_DIR=
  echo
  printf '%s' "$said"
  if [ "$rc" = 0 ]; then echo "$title: ALL OK"; else echo "$title: FAILED"; fi
  return "$rc"
}
