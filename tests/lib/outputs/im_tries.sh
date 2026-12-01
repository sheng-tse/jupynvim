# shellcheck shell=bash
# im_tries NAME CMD...: run CMD (a whole attempt of a case of tests/spec/outputs/image_measure.sh) until it is decided;
# its status is 0 ok, 1 failed and 3 undecided (the host was busy, or for open_time the CPU's state left too few clean
# sessions). An undecided attempt runs again, and still undecided after IM_TRIES (3) attempts it is a failure. A limit
# missed on a run the host did not disturb fails at once, except on a GitHub runner (GITHUB_ACTIONS=true): there the
# case runs once more, as a section that failed does (tests/lib/suite/sections.sh), and that attempt decides. Met, the
# case passes and says "FLAKY CASE: image_measure NAME missed a limit on a quiet host and met it when run again (GitHub
# runner)", a line tests/ci/check_log.py lists; missed again, it fails. Each attempt's number is IM_ATTEMPT. Needs
# fail_later (tests/lib/screen/screen_lib.sh).
IM_ATTEMPT=1
im_tries() {
  local name="$1" t=0 undecided=0 rc missed=""
  shift
  while :; do
    t=$((t + 1))
    IM_ATTEMPT=$t
    "$@"; rc=$?
    case "$rc" in
      0)
        [ -z "$missed" ] || echo "FLAKY CASE: image_measure $name missed a limit on a quiet host and met it when run again (GitHub runner)"
        return 0 ;;
      3)
        undecided=$((undecided + 1))
        echo "note $name: attempt $t was undecided (the host was busy, or the CPU's state disturbed the sessions: lines above)"
        if [ "$undecided" -ge "${IM_TRIES:-3}" ]; then
          fail_later "image_measure $name: undecided in ${IM_TRIES:-3} attempts: the host, or the CPU's state, never let the runs decide the limits (the limits are not relaxed)"
          return 1
        fi ;;
      *)
        if [ -z "$missed" ] && [ "${GITHUB_ACTIONS:-}" = true ]; then
          missed=1
          echo "note $name: attempt $t missed a limit on a run the host did not disturb (lines above); on a GitHub runner the case runs once more, and that attempt decides"
        else
          fail_later "image_measure $name: a limit was missed on a run the host did not disturb (lines above)${missed:+, and again when run once more}"
          return 1
        fi ;;
    esac
  done
}
