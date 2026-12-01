#!/usr/bin/env bash
# The timed checks of the image tests beside other sections. In a parallel suite
# a section's first run has others of the same suite running at once, so a check
# whose verdict is a duration (the fetch of one PNG in 3 ms, the line count of a
# 10 MB notebook in 0.8 ms, the rows of a 160 x 60 picture in 16 ms) fails there
# on noise that is not the code's. The runner gives each first run
# JNV_SECTION_QUIET (tests/lib/suite/sections.sh): a run that cannot decide
# writes one line to that file and ends 0, and the suite runs it again alone,
# where the same limit decides (tests/lib/outputs/timed_beside.lua).
#
# This spec runs the specs that have timed checks with JNV_IMAGE_FORCE_OVER=1
# (every timed check reads as over its limit):
#   a  with JNV_SECTION_QUIET set (beside other sections): the run ends 0, prints
#      a DEFERRED line, writes one line naming every timed check of that spec to
#      the file, and fails nothing. image_lazy_spec (L8d, L16c), image_open_spec
#      (O5d) and image_pipeline_spec (HLy6, I2b, R3). image_anim_spec has no
#      timed check (its clock is a fake one: Image._now_ms), so with the same
#      variables it ends 0 and writes nothing
#   b  with no JNV_SECTION_QUIET (JNV_JOBS=1, --section NAME, the second run
#      alone): image_lazy_spec ends 1 with a FAIL line for each of its timed
#      checks, the limit deciding as it always did
#   c  image_measure.sh with JNV_SECTION_QUIET set asks for its alone run at once:
#      it ends 0 within 10 s, writes its line to the file, runs no case
#   d  the checks of image_screen.sh whose verdict is a duration (nvim gone within 500 ms
#      of :qa!, the GIF's first change within 2 s of the open, the first transmit
#      within 1500 ms), in a real screen run: case 18 (noxtv) with both variables
#      ends 0 and writes one line naming its three, with JNV_IMAGE_FORCE_OVER=1 alone
#      it ends 1 with a FAIL line for each; case 21 (local_file011, Neovim 0.11.5)
#      defers its transmit check the same way where a Neovim 0.11.5 is found
#   e  stream_writer_spec.lua's M8 (the cost of the probe of a cell in view), H11f (the ps
#      way, which waits for ps: a host busy with other sections answers late and the answer is
#      then no) and W1's scan time: with both variables it ends 0 and writes one line naming
#      the three, with JNV_IMAGE_FORCE_OVER=1 alone it ends 1 with a FAIL line for each
#
#   f  image_measure.sh's attempts of a case (tests/lib/outputs/im_tries.sh) with made-up attempts: on a
#      GitHub runner a missed limit runs the case once more and that attempt decides (a FLAKY CASE line when
#      it is met), undecided attempts do not use that up; anywhere else a missed limit fails at once
#
#   bash tests/spec/suite/image_beside_spec.sh
#
# Needs the binary and the library (cd core && cargo build --release), as the
# suite has them.
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$JNV_REPO"
cd "$ROOT" || exit 1
# a suite's own variables must not steer the runs below
unset JNV_SECTION_QUIET JNV_IMAGE_FORCE_OVER JNV_SPEC_LOGS
D="$(mktemp -d "$TMPDIR/image_beside.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }
fails=0
chk() { if [ "$2" = 0 ]; then echo "  ok $1"; else echo "FAIL $1${3:+  -- $3}"; fails=$((fails + 1)); fi; }

# spec_start FILE TAG [VAR=VALUE...]: the spec tests/spec/FILE.lua in a run of its own, its output and rc under $D, in the
# background (the runs go side by side: each is a headless editor, and what is asked of them is not a time)
spec_start() {
  local file="$1" tag="$2"
  shift 2
  ( env "$@" perl -e 'alarm 300; exec { $ARGV[0] } @ARGV or do { print STDERR "exec $ARGV[0]: $!\n"; exit 127 }' \
      nvim --headless -u NONE -c "luafile $ROOT/tests/spec/$file.lua" -c 'cquit 3' > "$D/$tag.out" 2>&1
    echo $? > "$D/$tag.rc" ) &
}

# One editor first, alone: it makes the plugin's cache folder, which the lua log's mkdir of this tree makes without a
# guard (a second editor that starts at the same instant gets E739 "file already exists": main's lua/jupynvim/log.lua
# guards it, and the merge brings that); the runs below start together.
nvim --headless -u NONE -c "set rtp+=$ROOT" -c 'lua require("jupynvim.log")' -c 'qa!' > /dev/null 2>&1
# the runs of a and b, side by side
for s in image_lazy_spec image_anim_spec image_open_spec image_pipeline_spec; do
  : > "$D/$s.quiet"
  spec_start "outputs/$s" "a_$s" JNV_IMAGE_FORCE_OVER=1 JNV_SECTION_QUIET="$D/$s.quiet"
done
spec_start outputs/image_lazy_spec b_image_lazy_spec JNV_IMAGE_FORCE_OVER=1
# e: stream_writer_spec's H11f (the ps way waits for ps, which a busy host answers late)
: > "$D/e.quiet"
spec_start stream/stream_writer_spec e_quiet JNV_IMAGE_FORCE_OVER=1 JNV_SECTION_QUIET="$D/e.quiet"
spec_start stream/stream_writer_spec e_judged JNV_IMAGE_FORCE_OVER=1
# d: the screen's cases, each a run of its own beside the rest (a private tmux server each)
screen_start() {
  local tag="$1" case_="$2"
  shift 2
  ( env "$@" perl -e 'alarm 600; exec { $ARGV[0] } @ARGV or do { print STDERR "exec $ARGV[0]: $!\n"; exit 127 }' \
      bash "$ROOT/tests/screen/outputs/image_screen.sh" "$case_" > "$D/$tag.out" 2>&1
    echo $? > "$D/$tag.rc" ) &
}
: > "$D/d18.quiet"; : > "$D/d21.quiet"
screen_start d18_quiet 18 JNV_IMAGE_FORCE_OVER=1 JNV_SECTION_QUIET="$D/d18.quiet"
screen_start d18_judged 18 JNV_IMAGE_FORCE_OVER=1
screen_start d21_quiet 21 JNV_IMAGE_FORCE_OVER=1 JNV_SECTION_QUIET="$D/d21.quiet"
wait

# a: WANT is a word of the file's line for each timed check of the spec ("" : none, the file stays empty)
check_a() {
  local name="$1" want="$2" rc out lines n=0 w
  rc="$(cat "$D/a_$name.rc" 2>/dev/null || echo none)"
  out="$(cat "$D/a_$name.out" 2>/dev/null)"
  chk "$name: the run ends 0 beside other sections with every timed check over its limit" "$([ "$rc" = 0 ]; echo $?)" "rc $rc, last line: $(printf '%s\n' "$out" | tail -1)"
  printf '%s\n' "$out" | grep -qE '^FAIL'
  chk "$name: no check failed" "$([ $? -ne 0 ]; echo $?)" "$(printf '%s\n' "$out" | grep -E '^FAIL' | head -3)"
  lines="$(wc -l < "$D/$name.quiet" | tr -d ' ')"
  if [ -z "$want" ]; then
    printf '%s\n' "$out" | grep -q 'DEFERRED'
    chk "$name: it has no timed check, so it defers nothing (no DEFERRED line)" "$([ $? -ne 0 ]; echo $?)"
    chk "$name: and JNV_SECTION_QUIET stays empty" "$([ "$lines" = 0 ]; echo $?)" "$lines lines: $(head -c 200 "$D/$name.quiet")"
    return
  fi
  printf '%s\n' "$out" | grep -q 'TIMING CHECK(S) DEFERRED'
  chk "$name: it says it deferred (a DEFERRED line)" $?
  for w in $want; do
    printf '%s\n' "$out" | grep -qE "^  deferred $w[ :]"
    chk "$name: $w is named in a deferred line" $?
    n=$((n + 1))
  done
  [ "$lines" = 1 ] && grep -qE "^$n timing check\(s\) over their limit beside other sections: " "$D/$name.quiet"
  chk "$name: one line in JNV_SECTION_QUIET counts the $n deferred checks" $? "$lines lines: $(head -c 300 "$D/$name.quiet")"
  for w in $want; do
    grep -qE "(: |; )$w[ :]" "$D/$name.quiet"
    chk "$name: and that line names $w" $? "$(head -c 300 "$D/$name.quiet")"
  done
}
check_a image_lazy_spec "L8d L16c"
check_a image_anim_spec ""
check_a image_open_spec "O5d"
check_a image_pipeline_spec "HLy6 I2b R3"

# b: no JNV_SECTION_QUIET: the limit decides, each timed check of image_lazy_spec fails
rc="$(cat "$D/b_image_lazy_spec.rc" 2>/dev/null || echo none)"
out="$(cat "$D/b_image_lazy_spec.out" 2>/dev/null)"
chk "image_lazy_spec: with no JNV_SECTION_QUIET and every timed check over its limit the run ends 1" "$([ "$rc" = 1 ]; echo $?)" "rc $rc, last line: $(printf '%s\n' "$out" | tail -1)"
for w in L8d L16c; do
  printf '%s\n' "$out" | grep -qE "^FAIL $w "
  chk "image_lazy_spec: and $w is a FAIL line" $? "$(printf '%s\n' "$out" | grep -E '^FAIL' | head -3)"
done
printf '%s\n' "$out" | grep -q 'DEFERRED'
chk "image_lazy_spec: and nothing is deferred" "$([ $? -ne 0 ]; echo $?)"

# c: image_measure.sh beside other sections asks for its alone run at once. It takes a second or two; a run that
# executes its cases takes minutes and never ends under 10 s, so the best of three runs is held to the 10 s (a host
# that is busy beside this section can make one run slow, not all three)
: > "$D/measure.quiet"
for _ in 1 2 3; do
  t0=$SECONDS
  out="$(JNV_SECTION_QUIET="$D/measure.quiet" perl -e 'alarm 30; exec @ARGV' bash "$ROOT/tests/spec/outputs/image_measure.sh" 2>&1)"
  rc=$?
  took=$((SECONDS - t0))
  [ "$rc" = 0 ] && [ "$took" -lt 10 ] && break
done
chk "image_measure.sh: with JNV_SECTION_QUIET it ends 0" "$([ "$rc" = 0 ]; echo $?)" "rc $rc, last line: $(printf '%s\n' "$out" | tail -1)"
chk "image_measure.sh: within 10 s" "$([ "$took" -lt 10 ]; echo $?)" "$took s"
[ "$(wc -l < "$D/measure.quiet" | tr -d ' ')" = 1 ] && grep -q 'judged alone' "$D/measure.quiet"
chk "image_measure.sh: its line is in the file" $? "$(head -c 300 "$D/measure.quiet")"
printf '%s\n' "$out" | grep -qE '^(  ok|ok |FAIL)'
chk "image_measure.sh: no case ran (no ok or FAIL line)" "$([ $? -ne 0 ]; echo $?)" "$(printf '%s\n' "$out" | head -3)"

# e: stream_writer_spec.lua
rc="$(cat "$D/e_quiet.rc" 2>/dev/null || echo none)"
out="$(cat "$D/e_quiet.out" 2>/dev/null)"
chk "stream_writer_spec: beside other sections with M8, H11f and W1 over their limits the run ends 0" "$([ "$rc" = 0 ]; echo $?)" "rc $rc, last line: $(printf '%s\n' "$out" | tail -1)"
for w in M8 H11f W1; do
  printf '%s\n' "$out" | grep -qE "^  deferred $w "
  chk "stream_writer_spec: $w is named in a deferred line" $?
done
printf '%s\n' "$out" | grep -qE '^FAIL'
chk "stream_writer_spec: and nothing failed" "$([ $? -ne 0 ]; echo $?)" "$(printf '%s\n' "$out" | grep -E '^FAIL' | head -3)"
lines="$(wc -l < "$D/e.quiet" | tr -d ' ')"
[ "$lines" = 1 ] && grep -qE '^3 timing check\(s\) over their limit beside other sections: M8 .*; H11f .*; W1 ' "$D/e.quiet"
chk "stream_writer_spec: one line in JNV_SECTION_QUIET names M8, H11f and W1" $? "$lines lines: $(head -c 300 "$D/e.quiet")"
rc="$(cat "$D/e_judged.rc" 2>/dev/null || echo none)"
out="$(cat "$D/e_judged.out" 2>/dev/null)"
chk "stream_writer_spec: with no JNV_SECTION_QUIET and M8, H11f and W1 over their limits the run ends 1" "$([ "$rc" = 1 ]; echo $?)" "rc $rc, last line: $(printf '%s\n' "$out" | tail -1)"
for w in M8 H11f W1; do
  printf '%s\n' "$out" | grep -qE "^FAIL $w "
  chk "stream_writer_spec: and $w is a FAIL line" $?
done

# d: image_screen.sh
rc="$(cat "$D/d18_quiet.rc" 2>/dev/null || echo none)"
out="$(cat "$D/d18_quiet.out" 2>/dev/null)"
if printf '%s\n' "$out" | grep -q '^SKIP'; then
  echo "  ok image_screen.sh case 18: skipped here ($(printf '%s\n' "$out" | grep -m1 '^SKIP'))"
else
  chk "image_screen.sh case 18: beside other sections with every timed check over its limit it ends 0" "$([ "$rc" = 0 ]; echo $?)" "rc $rc, last line: $(printf '%s\n' "$out" | tail -1)"
  printf '%s\n' "$out" | grep -q 'TIMING CHECK(S) DEFERRED'
  chk "image_screen.sh case 18: it says it deferred (a DEFERRED line)" $?
  printf '%s\n' "$out" | grep -qE '^FAIL|: [1-9][0-9]* FAILED'
  chk "image_screen.sh case 18: and nothing failed" "$([ $? -ne 0 ]; echo $?)" "$(printf '%s\n' "$out" | grep -E '^FAIL' | head -3)"
  lines="$(wc -l < "$D/d18.quiet" | tr -d ' ')"
  [ "$lines" = 1 ] && grep -qE '^3 timing check\(s\) over their limit beside other sections: ' "$D/d18.quiet"
  chk "image_screen.sh case 18: one line in JNV_SECTION_QUIET counts the 3 deferred checks" $? "$lines lines: $(head -c 300 "$D/d18.quiet")"
  for w in "nox: nvim quits within 500 ms" "plain: nvim quits within 500 ms" "nox: the GIF starts within 2 s"; do
    grep -qF "$w" "$D/d18.quiet"
    chk "image_screen.sh case 18: and that line names '$w'" $? "$(head -c 300 "$D/d18.quiet")"
  done
  rc="$(cat "$D/d18_judged.rc" 2>/dev/null || echo none)"
  out="$(cat "$D/d18_judged.out" 2>/dev/null)"
  chk "image_screen.sh case 18: with no JNV_SECTION_QUIET and every timed check over its limit it ends 1" "$([ "$rc" = 1 ]; echo $?)" "rc $rc, last line: $(printf '%s\n' "$out" | tail -1)"
  for w in "nvim did not quit within 500 ms" "the GIF did not start within 2 s"; do
    printf '%s\n' "$out" | grep -q "^FAIL .*$w"
    chk "image_screen.sh case 18: and '$w' is a FAIL line" $? "$(printf '%s\n' "$out" | grep -E '^FAIL' | head -3)"
  done
  printf '%s\n' "$out" | grep -q 'DEFERRED'
  chk "image_screen.sh case 18: and nothing is deferred" "$([ $? -ne 0 ]; echo $?)"
fi
rc="$(cat "$D/d21_quiet.rc" 2>/dev/null || echo none)"
out="$(cat "$D/d21_quiet.out" 2>/dev/null)"
if printf '%s\n' "$out" | grep -q '^SKIP'; then
  echo "  ok image_screen.sh case 21: skipped here ($(printf '%s\n' "$out" | grep -m1 '^SKIP'))"
else
  chk "image_screen.sh case 21: beside other sections with its timed check over its limit it ends 0" "$([ "$rc" = 0 ]; echo $?)" "rc $rc, last line: $(printf '%s\n' "$out" | tail -1)"
  [ "$(wc -l < "$D/d21.quiet" | tr -d ' ')" = 1 ] && grep -qF "lf011: the first transmit within its limit" "$D/d21.quiet"
  chk "image_screen.sh case 21: and JNV_SECTION_QUIET names the transmit check" $? "$(head -c 300 "$D/d21.quiet")"
fi

# f: image_measure.sh's attempts of a case (tests/lib/outputs/im_tries.sh), with made-up attempts that end with the
# statuses of TRIES_SEQ in turn (0 ok, 1 a missed limit on a quiet host, 3 undecided): on a GitHub runner a missed limit
# runs the case once more and that attempt decides, with a FLAKY CASE line when it is met; anywhere else it fails at once
tries_run() { # OUT GITHUB_ACTIONS SEQ...: the attempts' count, the status and what was said, into OUT
  local out="$1" gha="$2"
  shift 2
  ( export GITHUB_ACTIONS="$gha" IM_TRIES=3 TRIES_SEQ="$*"
    source "$ROOT/tests/lib/outputs/im_tries.sh"
    fail_later() { echo "FAILED_LATER $*"; }
    n=0
    attempt() { n=$((n + 1)); set -- $TRIES_SEQ; eval "return \${$n}"; }
    im_tries fakecase attempt
    rc=$?
    echo "RC=$rc ATTEMPTS=$n" ) > "$out" 2>&1
}
tries_run "$D/f1" true 1 0
grep -qx "RC=0 ATTEMPTS=2" "$D/f1" && grep -qx "FLAKY CASE: image_measure fakecase missed a limit on a quiet host and met it when run again (GitHub runner)" "$D/f1" \
  && ! grep -q FAILED_LATER "$D/f1"
chk "im_tries: on a runner a missed limit runs the case once more, which passes it with a FLAKY CASE line" $? "$(tr '\n' '|' < "$D/f1")"
tries_run "$D/f2" true 1 1
grep -qx "RC=1 ATTEMPTS=2" "$D/f2" && grep -q "^FAILED_LATER image_measure fakecase: a limit was missed .*, and again when run once more$" "$D/f2" && ! grep -q "FLAKY CASE" "$D/f2"
chk "im_tries: on a runner a limit missed again fails the case, no FLAKY CASE line" $? "$(tr '\n' '|' < "$D/f2")"
tries_run "$D/f3" "" 1 0
grep -qx "RC=1 ATTEMPTS=1" "$D/f3" && grep -q "^FAILED_LATER image_measure fakecase: a limit was missed on a run the host did not disturb (lines above)$" "$D/f3"
chk "im_tries: off a runner a missed limit fails at once, one attempt" $? "$(tr '\n' '|' < "$D/f3")"
tries_run "$D/f4" true 3 1 3 0
grep -qx "RC=0 ATTEMPTS=4" "$D/f4" && grep -q "^FLAKY CASE: " "$D/f4"
chk "im_tries: undecided attempts do not use up the one run again" $? "$(tr '\n' '|' < "$D/f4")"
tries_run "$D/f5" true 3 3 3 0
grep -qx "RC=1 ATTEMPTS=3" "$D/f5" && grep -q "^FAILED_LATER image_measure fakecase: undecided in 3 attempts" "$D/f5"
chk "im_tries: still undecided after IM_TRIES attempts it fails, on a runner too" $? "$(tr '\n' '|' < "$D/f5")"
tries_run "$D/f6" "" 0
grep -qx "RC=0 ATTEMPTS=1" "$D/f6" && ! grep -q "FLAKY CASE\|FAILED_LATER" "$D/f6"
chk "im_tries: a case met at once passes with nothing more said" $? "$(tr '\n' '|' < "$D/f6")"

if [ "$fails" = 0 ]; then
  echo
  echo "ALL IMAGE TIMED BESIDE CHECKS PASSED"
  exit 0
fi
echo
echo "IMAGE TIMED BESIDE: $fails FAILED (outputs in $D, removed with the run; JNV_KEEP_RUN=1 keeps them)"
exit 1
