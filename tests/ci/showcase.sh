#!/usr/bin/env bash
# Every comparison the CI workflow promises, in one run, without GitHub:
#
#   bash tests/ci/showcase.sh OUT
#   bash tests/ci/showcase.sh --selftest OUT    (0) alone: no docker, minutes
#
# OUT is a new folder for the logs (steps.log and jupynvim-ci-logs/ of each
# container run, and numbers.txt with the times and result lines). Needs docker
# and python3, and takes as long as two whole suites. Not part of run_all.sh.
#
# The workflow runs the suite on Linux in PARTS parts, a job each
# (JNV_SUITE_PART; on macOS in more), so a pass below is one Linux container
# run for each part (container.sh --part K/N, each a job's steps, each capped
# at the workflow's timeout-minutes) and the check of their logs as one run, as
# the workflow's job whole checks them.
#
#   (0) the log checks below catch what they claim (made-up logs, one fault each)
#   (a) actionlint 1.7.12 finds nothing in either workflow
#   (b) tests/spec/ci/ci_spec.py passes every time it runs, the fastest of up to three
#       runs in under 3 s
#   (c) the suite whole in clean arm64 containers, one for each part: the
#       kernel environment is made, ipywidgets 8.1.8 and tqdm 4.70.0 are in it,
#       the tools env has node v26.10.0, every part is green, the widget, math
#       grammar, stream and ansi sections pass in one of them, there is no SKIP
#       line at all, and tests/ci/check_log.py --dir finds the parts' logs one
#       whole run (every step and section ran exactly once)
#   (d) the same container image run again with no network for each part: the
#       environment is reused and nothing is downloaded, the provision step
#       takes under 10 s, the suite is whole again
#   (e) the same on amd64 (the runner's architecture), provisioning only
#   (f) the volumes and images these runs made are removed
#
# Two runs of this script would share the labels below (the containers, volumes
# and images of one are the other's to remove), so a run holds a lock for as
# long as it lasts and one that finds the lock held ends at once. The lock is a
# kernel lock on one file of the system temp dir (take_lock below), so it holds
# across shells whatever TMPDIR they have, and it ends with the run however the
# run ends.
#
# Ends with ALL CI SHOWCASE CHECKS PASSED (exit 0) or N CI SHOWCASE CHECKS
# FAILED (exit 1).
set -u
ROOT="$(CDPATH='' cd "$(dirname "$0")/../.." && pwd -P)"
SELFTEST=""
if [ "$#" -eq 2 ] && [ "$1" = --selftest ]; then SELFTEST=1; shift; fi
[ "$#" -eq 1 ] || { echo "usage: bash tests/ci/showcase.sh [--selftest] OUT" >&2; exit 2; }
if ! mkdir -p "$1" || ! OUT="$(CDPATH='' cd "$1" && pwd -P)"; then
  echo "showcase.sh: cannot make $1" >&2
  exit 1
fi
cd "$ROOT" || exit 2

FAILED=0
ok() { echo "ok $*"; }
bad() { echo "FAIL $*"; FAILED=$((FAILED + 1)); }
note() { echo "$*" | tee -a "$OUT/numbers.txt"; }
: > "$OUT/numbers.txt"

PROVISION_MAX=10
SPEC_MAX_MS=3000
CACHE_MAX_KB=3670016
ARM=w1ci-arm
AMD=w1ci-amd
# the parts the workflow runs the suite in on Linux (its ubuntu-24.04 matrix rows, parts 1 to PARTS; tests/spec/ci/ci_spec.py W4)
PARTS=4

has() { grep -q -F -- "$2" "$1"; }

# The seconds step N of a container run took, from the line container.sh writes
# when the step ends green.
step_seconds() { sed -n "s/^== step $2 rc=0 after \\([0-9][0-9]*\\) s\$/\\1/p" "$1" | tail -n 1; }

# spec_time_verdict MAX MS...: `under BEST` when the fastest of the runs took at
# most MAX ms, else `over BEST` (load and a cold disk only add time, so the
# fastest run is the one that shows what the spec costs)
spec_time_verdict() {
  local max="$1" best="" m
  shift
  for m in "$@"; do
    if [ -z "$best" ] || [ "$m" -lt "$best" ]; then best="$m"; fi
  done
  if [ "$best" -le "$max" ]; then echo "under $best"; else echo "over $best"; fi
}

# The lock is an flock on one file in the system temp dir, whatever TMPDIR says,
# since the docker daemon behind the labels is the same for every shell of the
# machine. take_lock FILE takes it on fd 7 of the calling shell and holds it
# until the last holder of that fd ends (the kernel drops it then, however the
# run ends, so none is left behind and none is taken over; a child still running,
# such as a docker run that still uses the labels, keeps it until it ends). It
# returns 0 when taken (and writes this run's pid into FILE.pid for the message
# of a refused run), 1 when another process holds it, 2 when it cannot tell; it
# never waits. The run calls it in its own shell: in a $( ) the lock would end
# with the subshell.
#
# Every account may put something at FILE first (a link, a pipe, a folder, a
# hard link to a file of the runner), so the shell never opens FILE by its name
# and nothing is ever written into it. A first perl makes FILE when nothing is
# there (never through a link, and readable and writable by every account, so
# that another account's run takes the same lock), links whatever is at FILE
# into a new folder only this account may change (one it makes itself, so a name
# that is already there ends the take), and names that link only when it is a
# plain file; the shell opens the link on fd 7, and a second perl takes the flock
# only when fd 7, the link and FILE are one file, and removes the folder before
# it writes the pid. So 2 comes back when FILE is not a plain file, when it
# cannot be made, linked, read or locked (a flock that fails for another reason
# than a lock somebody holds), when it changed during the take, and when the
# folder FILE is in is another account's, or is not sticky while another account
# may write it. The owner of a folder can take away or replace every name in
# it, and so can every account that may write a folder that is not sticky, so
# there nothing a take has checked would stay as it was. The first perl looks at
# that folder before it makes anything. The system temp dir is root's and
# sticky.
#
# Once the take's own folder is gone its name is free again for every account,
# and a link put there must never be followed. So the second perl prints one
# byte before it removes anything, and the shell uses the name again (to remove
# the folder of a perl that died) only when nothing was printed: the take's
# folder is still there then, and still this account's.
#
# The pid has a file of its own, FILE.pid, because the links of other takes are
# names of FILE: with the pid in FILE, a take that ran beside another one, or
# after one that was stopped, could not tell their links from a hard link to a
# file of the runner. Only perl opens FILE.pid, never through a link and never
# waiting on a pipe, and the pid goes only into a plain file with no other name:
# a hard link to a file of the runner is one more name of that file, and in a
# folder a take accepts the account that put it there cannot take it away again.
# What a take cannot write it leaves as it is and says nothing.
lock_file() {
  echo "$(env -u TMPDIR -u TEMP -u TMP python3 -I -c 'import tempfile; print(tempfile.gettempdir())')/jnv-ci-showcase.flock"
}
take_lock() {
  local p r m
  p="$(perl -MFcntl=:DEFAULT,:mode -e '
    my $f = $ARGV[0];
    my @d = stat($f =~ m{^(.*/)} ? $1 : "./");
    exit 2 if ($d[4] && $d[4] != $>) || ($d[2] & 022 && !($d[2] & 01000));
    if (sysopen(my $n, $f, O_WRONLY | O_CREAT | O_EXCL, 0666)) { chmod 0666, $n }
    my $p = sprintf("%s.take.%d.%d", $f, $$, int(rand(1e9)));
    mkdir($p, 0700) or exit 2;
    my @l = link($f, "$p/l") ? lstat("$p/l") : ();
    unless (@l && S_ISREG($l[2])) { unlink("$p/l"); rmdir($p); exit 2 }
    print $p' "$1")" || return 2
  { exec 7< "$p/l"; } 2>/dev/null
  m="$(perl -MFcntl=:DEFAULT,:flock,:mode -e '
    my ($f, $p, $pid) = @ARGV;
    my @l = lstat("$p/l");
    open(my $h, "<&=", 7);
    my @h = stat($h);
    my @f = lstat($f);
    my $r = $h[0] == $l[0] && $h[1] == $l[1] && $f[1] == $l[1] ? (flock($h, LOCK_EX | LOCK_NB) ? 0 : $!{EWOULDBLOCK} ? 1 : 2) : 2;
    syswrite(STDOUT, "x");
    unlink("$p/l");
    rmdir($p);
    exit $r if $r;
    if (sysopen($w, "$f.pid", O_WRONLY | O_CREAT | O_EXCL, 0666)) { chmod 0666, $w }
    else { sysopen($w, "$f.pid", O_WRONLY | O_NOFOLLOW | O_NONBLOCK) }
    my @w = stat($w);
    syswrite($w, "$pid\n") if S_ISREG($w[2]) && $w[3] == 1' "$1" "$p" "$$")"
  r=$?
  if [ -z "$m" ]; then
    rm -f "$p/l"
    rmdir "$p"
  fi
  case $r in
    0) return 0 ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}
# lock_holder FILE: the pid on the first line of FILE.pid when that process is
# there (another account's too), else nothing: the file keeps the pid of the
# last run, so one read between another run's take and its write finds a pid
# that is gone, and a refused run names the holder only when it knows it.
# FILE.pid is read without following a link or waiting on a pipe, and no further
# than its first 32 bytes, whatever its length. A number past the largest pid is
# nobody: kill cuts it to 32 bits, so 4294967296 would ask about this run's own
# process group.
lock_holder() {
  perl -MFcntl -e '
    sysopen(my $f, "$ARGV[0].pid", O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    sysread($f, my $l, 32);
    print "$1\n" if $l =~ /\A([1-9][0-9]*)\n/ && $1 < 2147483648 && (kill("ZERO", $1) || $!{EPERM})' "$1"
}

# --- the log checks: each prints one line per problem and nothing when the log is right

SKIP_LINE='^[[:space:]]*SKIP([^[:alnum:]_]|$)'
WIDGETS_LINE='^provision: python [^ ]+ ipykernel [^ ]+ jupyter_client [^ ]+ ipywidgets 8\.1\.8 tqdm 4\.70\.0$'
NODE_LINE='^provision: node v26\.10\.0$'
REUSED_LINE='^provision: kernel env reused \([0-9a-f]{64}\), nothing downloaded$'
# the line tests/ci/check_log.py ends a part's own check with, in the suite step's output
PART_TAIL='of the suite ran whole: RESULTS: [0-9]+ passed, 0 failed \(the whole run is checked with every part.s log\)$'
# the line it ends the check of every part's log together with
WHOLE_LINE='^the suite ran whole in [0-9]+ parts: '
# a PASS of each widget, math grammar, stream and ansi section the tools env and the widget packages exist for, in
# one of the parts
WANT_PASS="widget protocol|widget_spec|widget_e2e|widget screen|math grammar spec|stream-order screen|stream-measure screen|ansi screen"

# The lines the provision step prints from the two envs it made, or reused.
tool_problems() { # STEPS.LOG
  grep -q -E "$WIDGETS_LINE" "$1" || echo "steps.log does not print ipywidgets 8.1.8 and tqdm 4.70.0 from the kernel env"
  grep -q -E "$NODE_LINE" "$1" || echo "steps.log does not print node v26.10.0 from the tools env"
}

# The log tests/ci/run_suite.sh keeps of part K (suite-partK.log): one RESULTS line with no failed section, no SKIP
# line at all, and parsers.
part_log_problems() { # LOG
  local log="$1" f="${1##*/}" n line
  [ -f "$log" ] || { echo "no $f at $log"; return; }
  n="$(grep -c -E '^[[:space:]]*RESULTS: [0-9]+ passed, 0 failed[[:space:]]*$' "$log")"
  [ "$n" = 1 ] || echo "$f has $n RESULTS lines with 0 failed, want exactly 1"
  if grep -q -E '^[[:space:]]*RESULTS: [0-9]+ passed, [1-9][0-9]* failed' "$log"; then echo "$f has a RESULTS line with failed sections"; fi
  grep -E "$SKIP_LINE" "$log" | while IFS= read -r line; do
    echo "$f has a SKIP line: ${line#"${line%%[![:space:]]*}"}"
  done
  if grep -q -E '^[[:space:]]*(-- )?parsers:[[:space:]]+none[[:space:]]*$' "$log"; then echo "$f: the suite ran with no treesitter parsers"; fi
}

# The steps.log of the first run of LABEL; KIND is part (provision and part K of the suite, its log suite-partK.log)
# or one (provision only).
first_problems() { # DIR LABEL KIND [K]
  local d="$1" label="$2" kind="$3" k="${4:-}" s="$1/steps.log"
  [ -f "$s" ] || { echo "no steps.log in $d"; return; }
  [ "$(tail -n 1 "$s")" = "container $label rc=0" ] || echo "the last line of steps.log is not 'container $label rc=0'"
  has "$s" 'provision: making the kernel env' || echo "steps.log has no 'provision: making the kernel env'"
  [ -n "$(step_seconds "$s" 0)" ] || echo "the provision step did not end green"
  tool_problems "$s"
  if [ "$kind" = part ]; then
    [ -n "$(step_seconds "$s" 1)" ] || echo "the suite step did not end green"
    grep -q -E "^part $k/$PARTS $PART_TAIL" "$s" || echo "steps.log has no 'part $k/$PARTS of the suite ran whole' line"
    part_log_problems "$d/jupynvim-ci-logs/suite-part$k.log"
  elif grep -q '^== step 1' "$s"; then echo "more than the provision step ran"; fi
}

# The steps.log of the second run of LABEL, which has no network.
second_problems() { # DIR LABEL KIND [K]
  local d="$1" label="$2" kind="$3" k="${4:-}" s="$1/steps.log" t
  [ -f "$s" ] || { echo "no steps.log in $d"; return; }
  [ "$(tail -n 1 "$s")" = "container $label second rc=0" ] || echo "the last line of steps.log is not 'container $label second rc=0'"
  grep -q -E "$REUSED_LINE" "$s" || echo "steps.log has no 'provision: kernel env reused (STAMP), nothing downloaded'"
  if has "$s" 'provision: making the kernel env'; then echo "the second run made the kernel env again"; fi
  tool_problems "$s"
  t="$(step_seconds "$s" 0)"
  if [ -z "$t" ]; then echo "the provision step did not end green"
  elif [ "$t" -gt "$PROVISION_MAX" ]; then echo "provision with a matching cache took $t s, over $PROVISION_MAX s"; fi
  if [ "$kind" = part ]; then
    [ -n "$(step_seconds "$s" 1)" ] || echo "the suite step did not end green"
    grep -q -E "^part $k/$PARTS $PART_TAIL" "$s" || echo "steps.log has no 'part $k/$PARTS of the suite ran whole' line"
    part_log_problems "$d/jupynvim-ci-logs/suite-part$k.log"
  elif grep -q '^== step 1' "$s"; then echo "more than the provision step ran"; fi
}

# A pass: the container runs of every part, PASS/part1 to PASS/partPARTS, each checked as WHICH (first or second)
# runs are, then their logs as one run: a PASS of each of WANT_PASS in one of the parts, and tests/ci/check_log.py
# --dir on them (every part green, every step and section of the plan run exactly once, its REQUIRED sections), with
# Linux's rules, the containers' system.
pass_problems() { # PASS LABEL WHICH
  local d="$1" label="$2" which="$3" k=1 sec out
  while [ "$k" -le "$PARTS" ]; do
    "${which}_problems" "$d/part$k" "$label" part "$k" | sed "s/^/part $k: /"
    k=$((k + 1))
  done
  printf '%s\n' "$WANT_PASS" | tr '|' '\n' | while IFS= read -r sec; do
    cat "$d"/part*/jupynvim-ci-logs/suite-part*.log 2>/dev/null | grep -q -E "^[[:space:]]*PASS: ${sec}[[:space:]]*\$" \
      || echo "no part's log has 'PASS: $sec'"
  done
  out="$(python3 -I "$ROOT/tests/ci/check_log.py" --system Linux --dir "$d" 2>&1)"
  if [ "$?" != 0 ] || ! printf '%s\n' "$out" | grep -q -E "$WHOLE_LINE"; then
    echo "check_log.py --dir does not find the parts one whole run: $(printf '%s\n' "$out" | grep -v '^allowed' | head -n 3 | tr '\n' ' ')"
  fi
}

# --- (0) the checks above, on made-up logs

ST="$OUT/selftest"
STAMP=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
mkdir -p "$ST"

# The made-up run is in PARTS parts, as the workflow's, whose plan puts these in part 1 and part 2, one made-up
# section in each part after those, and the build and the leftover check in every part (styler screen and the made-up
# sections are ones that neither the checks above nor check_log.py require).
FAKE_P1="cargo test|widget protocol|widget_spec|widget_e2e|widget screen|math grammar spec"
FAKE_P2="backend integration|lua e2e|cell-ui spec|frame layout|stream-order screen|stream-measure screen|ansi screen|styler screen"
fake_own() { # K: the sections the made-up plan puts in part K, one per line
  case "$1" in
    1) printf '%s\n' "$FAKE_P1" | tr '|' '\n' ;;
    2) printf '%s\n' "$FAKE_P2" | tr '|' '\n' ;;
    *) echo "made-up section $1" ;;
  esac
}
fake_suite() { # DIR K: the suite-partK.log and suite-partK.rc a green part K leaves
  local d="$1/jupynvim-ci-logs" k="$2" n all j
  mkdir -p "$d"
  n=$(( $(fake_own "$k" | wc -l) + 2 ))
  all=2
  j=1
  while [ "$j" -le "$PARTS" ]; do all=$(( all + $(fake_own "$j" | wc -l) )); j=$((j + 1)); done
  {
    echo "  parsers:  /site"
    echo "==================================================="
    echo "  RESULTS: $n passed, 0 failed"
    echo "    PASS: cargo build"
    fake_own "$k" | sed 's/^/    PASS: /'
    echo "    PASS: no leftover processes"
    echo "  PART $k/$PARTS of the suite (JNV_SUITE_PART): where each of its $all steps and sections runs"
    echo "    in every part: cargo build"
    j=1
    while [ "$j" -le "$PARTS" ]; do fake_own "$j" | sed "s|^|    in part $j/$PARTS: |"; j=$((j + 1)); done
    echo "    in every part: no leftover processes"
    echo "==================================================="
  } > "$d/suite-part$k.log"
  echo 0 > "$d/suite-part$k.rc"
}
fake_first() { # DIR LABEL KIND [K]
  mkdir -p "$1"
  {
    echo "== step 0: bash tests/ci/provision.sh"
    echo "provision: making the kernel env ($STAMP)"
    echo "provision: python 3.14.10 ipykernel 7.1.0 jupyter_client 8.6.3 ipywidgets 8.1.8 tqdm 4.70.0"
    echo "provision: node v26.10.0"
    echo "== step 0 rc=0 after 31 s"
    if [ "$3" = part ]; then
      echo "== step 1: bash tests/ci/run_suite.sh"
      echo "part $4/$PARTS of the suite ran whole: RESULTS: 9 passed, 0 failed (the whole run is checked with every part's log)"
      echo "== step 1 rc=0 after 1384 s"
    fi
    echo "container $2 rc=0"
  } > "$1/steps.log"
  if [ "$3" = part ]; then fake_suite "$1" "$4"; fi
}
fake_second() { # DIR LABEL KIND [K]
  mkdir -p "$1"
  {
    echo "== step 0: bash tests/ci/provision.sh"
    echo "provision: kernel env reused ($STAMP), nothing downloaded"
    echo "provision: python 3.14.10 ipykernel 7.1.0 jupyter_client 8.6.3 ipywidgets 8.1.8 tqdm 4.70.0"
    echo "provision: node v26.10.0"
    echo "== step 0 rc=0 after 3 s"
    if [ "$3" = part ]; then
      echo "== step 1: bash tests/ci/run_suite.sh"
      echo "part $4/$PARTS of the suite ran whole: RESULTS: 9 passed, 0 failed (the whole run is checked with every part's log)"
      echo "== step 1 rc=0 after 1384 s"
    fi
    echo "container $2 second rc=0"
  } > "$1/steps.log"
  if [ "$3" = part ]; then fake_suite "$1" "$4"; fi
}
fake_pass() { # DIR LABEL WHICH: the runs of every part of a right pass
  local k=1
  while [ "$k" -le "$PARTS" ]; do fake_"$3" "$1/part$k" "$2" part "$k"; k=$((k + 1)); done
}

right() { # NAME CHECK...: the check finds nothing in a right log
  local name="$1" got
  shift
  got="$("$@")"
  if [ -z "$got" ]; then ok "selftest $name: a right log passes"
  else bad "selftest $name: a right log fails: $got"; fi
}
caught() { # NAME CHECK...: the check names a problem in a log with one fault
  local name="$1" got
  shift
  got="$("$@")"
  if [ -n "$got" ]; then ok "selftest $name: caught ($(printf '%s\n' "$got" | head -n 1))"
  else bad "selftest $name: the check let it pass"; fi
}
# fault KIND NAME FILE SED: a copy of the right pass of KIND (first or second) with FILE (under the pass, partK/...)
# edited by SED; an empty SED removes FILE
fault() {
  local kind="$1" name="$2" file="$3" script="$4" src="$ST/f1"
  if [ "$kind" = second ]; then src="$ST/s2"; fi
  rm -rf "$ST/m" && cp -R "$src" "$ST/m" || return
  if [ -z "$script" ]; then rm -f "$ST/m/$file"; else sed "$script" "$src/$file" > "$ST/m/$file"; fi
  caught "$kind $name" pass_problems "$ST/m" t "$kind"
}

# ran_suite SRC CHECK NAME: a copy of the right log of a run that was to stop after the provision
# step (SRC) with the suite step's line before the container's last line, which stays
ran_suite() {
  rm -rf "$ST/m" && cp -R "$1" "$ST/m"
  awk '/^container /{print "== step 1: bash tests/ci/run_suite.sh"} {print}' "$1/steps.log" > "$ST/m/steps.log"
  caught "$3" "$2" "$ST/m" t one
}

rm -rf "$ST/f1" "$ST/o1" "$ST/s1" "$ST/s2"
fake_pass "$ST/f1" t first
fake_first "$ST/o1" t one
fake_second "$ST/s1" t one
fake_pass "$ST/s2" t second
right first-pass pass_problems "$ST/f1" t first
right first-one first_problems "$ST/o1" t one
right second-one second_problems "$ST/s1" t one
right second-pass pass_problems "$ST/s2" t second

L1=part1/jupynvim-ci-logs/suite-part1.log
L2=part2/jupynvim-ci-logs/suite-part2.log
fault first "no making line" part1/steps.log '/making the kernel env/d'
fault first "old ipywidgets" part2/steps.log 's/ipywidgets 8.1.8/ipywidgets 7.8.5/'
fault first "old tqdm" part1/steps.log 's/tqdm 4.70.0/tqdm 4.66.0/'
fault first "no part line" part2/steps.log '/of the suite ran whole/d'
fault first "the line of another part" part1/steps.log "s|^part 1/$PARTS of the suite|part 2/$PARTS of the suite|"
fault first "red container" part2/steps.log 's/^container t rc=0$/container t rc=1/'
fault first "provision not green" part1/steps.log '/^== step 0 rc=0/d'
fault first "suite not green" part2/steps.log '/^== step 1 rc=0/d'
fault first "no widget screen" "$L1" '/PASS: widget screen/d'
fault first "no widget protocol" "$L1" '/PASS: widget protocol/d'
fault first "a failed section" "$L2" 's/10 passed, 0 failed/9 passed, 1 failed/'
fault first "no RESULTS" "$L1" '/RESULTS/d'
fault first "a SKIP" "$L2" 's/^  RESULTS/SKIP stream_order_screen: no tmux\
  RESULTS/'
fault first "no math grammar spec" "$L1" '/PASS: math grammar spec/d'
fault first "no stream-order screen" "$L2" '/PASS: stream-order screen/d'
fault first "no stream-measure screen" "$L2" '/PASS: stream-measure screen/d'
fault first "no ansi screen" "$L2" '/PASS: ansi screen/d'
fault first "no node line" part2/steps.log '/^provision: node /d'
fault first "an old node" part1/steps.log 's/^provision: node v26.10.0$/provision: node v22.1.0/'
fault first "no parsers" "$L2" 's/^  RESULTS/  parsers:  none\
  RESULTS/'
fault first "a section that ran in no part" "$L2" '/PASS: styler screen/d; s/10 passed/9 passed/'
fault first "a section that ran in both parts" "$L1" 's/^    PASS: cargo build$/    PASS: cargo build\
    PASS: styler screen/; s/8 passed/9 passed/'
fault first "the parts' plans differ" "$L1" "/in part 2\\/$PARTS: styler screen/d"
fault first "no log of the last part" "part$PARTS/jupynvim-ci-logs/suite-part$PARTS.log" ''
fault first "no log of part 2" "$L2" ''
fault first "a red part's status" part1/jupynvim-ci-logs/suite-part1.rc 's/^0$/1/'
ran_suite "$ST/o1" first_problems "first one: the suite step ran"
fault second "not reused" part1/steps.log 's/, nothing downloaded//'
fault second "made again" part2/steps.log 's/^provision: kernel env reused/provision: making the kernel env (x)\
provision: kernel env reused/'
fault second "slow provision" part1/steps.log 's/^== step 0 rc=0 after 3 s/== step 0 rc=0 after 11 s/'
fault second "the label of a first run" part2/steps.log 's/^container t second rc=0$/container t rc=0/'
fault second "no widgets line" part1/steps.log '/^provision: python/d'
fault second "no node line" part2/steps.log '/^provision: node /d'
fault second "an old node" part1/steps.log 's/^provision: node v26.10.0$/provision: node v22.1.0/'
fault second "no ansi screen" "$L2" '/PASS: ansi screen/d'
fault second "no part line" part1/steps.log '/of the suite ran whole/d'
fault second "a SKIP" "$L1" 's/^  RESULTS/SKIP widget_e2e: no kernel\
  RESULTS/'
fault second "a section that ran in no part" "$L2" '/PASS: styler screen/d; s/10 passed/9 passed/'
ran_suite "$ST/s1" second_problems "second one: the suite step ran"
rm -rf "$ST/m"

# the spec's time: the fastest of the runs decides
spec_verdict_is() { # WANT MAX MS...
  local want="$1" got
  shift
  got="$(spec_time_verdict "$@")"
  if [ "$got" = "$want" ]; then ok "selftest spec time $*: $got"
  else bad "selftest spec time $*: '$got', want '$want'"; fi
}
spec_verdict_is "under 1180" 3000 3150 1180
spec_verdict_is "over 3100" 3000 3150 3100 3300
spec_verdict_is "under 3000" 3000 3000

# the lock: one file whatever TMPDIR says, a free lock taken and naming this run, a held one
# refused at once and naming its holder, free again when the holder is gone, one winner of two
# takers at once (each take in a ( ) so that it ends with it), a take that cannot tell, what
# another account may put at the lock path, at the pid path and at the name of a take's folder,
# a take beside the links of other takes, and the holder's name (the folder of these files is
# made this account's alone: one that is not sticky and that others may write gives 2, and so
# does one of another account)
LK="$ST/lock"
LKF="$LK/showcase.flock"
rm -rf "$LK"
mkdir -p "$LK/t1" "$LK/t2"
chmod 700 "$LK"
a="$(TMPDIR="$LK/t1" lock_file)"
b="$(TMPDIR="$LK/t2" lock_file)"
case "$a" in
  "$ST"/*) under=y ;;
  *) under=n ;;
esac
if [ -n "$a" ] && [ "$a" = "$b" ] && [ "$under" = n ]; then ok "selftest lock: one lock file whatever TMPDIR says ($a)"
else bad "selftest lock: the lock file depends on TMPDIR ('$a' with one, '$b' with another)"; fi
( take_lock "$LKF" )
rc=$?
if [ "$rc" = 0 ] && [ "$(lock_holder "$LKF")" = "$$" ]; then ok "selftest lock: a free lock is taken and names this run"
else bad "selftest lock: a free lock: rc $rc, named '$(lock_holder "$LKF")', want 0 and $$"; fi
mode="$(perl -e 'printf "%o", (stat $ARGV[0])[2] & 07777' "$LKF")"
if [ "$mode" = 666 ]; then ok "selftest lock: the file it makes is open to every account (666), so another account's run takes the same lock"
else bad "selftest lock: the file it makes has mode $mode, want 666"; fi
mode="$(perl -e 'printf "%o", (stat $ARGV[0])[2] & 07777' "$LKF.pid")"
if [ "$mode" = 666 ]; then ok "selftest lock: the pid file it makes is open to every account too (666), so another account's run names itself there"
else bad "selftest lock: the pid file it makes has mode $mode, want 666"; fi
perl -MFcntl=:flock -e 'alarm 30; open(my $f, "<", $ARGV[0]) or exit 2; flock($f, LOCK_EX) or exit 2; if (open(my $g, ">", "$ARGV[0].pid")) { print {$g} "$$\n"; close $g } open(my $h, ">", $ARGV[1]) or exit 2; close $h; sleep 30' "$LKF" "$LK/held" &
holder=$!
n=0
while [ ! -e "$LK/held" ] && [ "$n" -lt 200 ]; do
  n=$((n + 1))
  sleep 0.05
done
t=$SECONDS
( take_lock "$LKF" )
rc=$?
took=$((SECONDS - t))
if [ "$rc" = 1 ] && [ "$took" -le 2 ] && [ "$(lock_holder "$LKF")" = "$holder" ]; then
  ok "selftest lock: a lock a live process holds is refused at once, naming it ($holder)"
else bad "selftest lock: a lock process $holder holds: rc $rc after $took s, named '$(lock_holder "$LKF")'"; fi
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
( take_lock "$LKF" )
rc=$?
if [ "$rc" = 0 ]; then ok "selftest lock: the lock is free again once its holder is gone"
else bad "selftest lock: the lock was not free after its holder ended (rc $rc)"; fi
rm -f "$LK/rc1" "$LK/rc2"
pids=""
for k in 1 2; do
  (
    take_lock "$LKF"
    echo $? > "$LK/rc$k"
    n=0
    while { [ ! -e "$LK/rc1" ] || [ ! -e "$LK/rc2" ]; } && [ "$n" -lt 200 ]; do
      n=$((n + 1))
      sleep 0.05
    done
  ) &
  pids="$pids $!"
done
# shellcheck disable=SC2086 # the two pids are split into words on purpose
wait $pids
rcs="$(cat "$LK/rc1" "$LK/rc2" 2>/dev/null | sort | tr '\n' ' ')"
if [ "$rcs" = "0 1 " ]; then ok "selftest lock: of two takers at once exactly one gets it"
else bad "selftest lock: two takers at once gave '$rcs', want '0 1 '"; fi
# a take that cannot tell is not a take and not a refusal: no dir for the file, no perl
err="$( ( take_lock "$LK/no/such/dir/showcase.flock" ) 2>&1 )"
rc=$?
if [ "$rc" = 2 ] && [ -z "$err" ]; then ok "selftest lock: a file that cannot be made or read gives 2 and says nothing, not a take or a refusal"
else bad "selftest lock: a file in a dir that is not there: rc $rc, said '$err', want 2 and nothing"; fi
( PATH="$LK/no/bin"; take_lock "$LK/noperl.flock" ) 2>/dev/null
rc=$?
if [ "$rc" = 2 ]; then ok "selftest lock: a take with no perl to run gives 2, not a refusal"
else bad "selftest lock: a take with no perl gave rc $rc, want 2"; fi
# a take whose first perl could not go on ends there: it made no name of its own, and neither the
# second perl nor the shell may ever work with an empty one (a function named perl notes each run)
(
  perl() {
    echo run >> "$LK/first.runs"
    command perl "$@"
  }
  take_lock "$LK/no/such/dir/showcase.flock"
) 2>/dev/null
rc=$?
runs="$(cat "$LK/first.runs" 2>/dev/null | wc -l | tr -d ' ')"
if [ "$rc" = 2 ] && [ "$runs" = 1 ]; then ok "selftest lock: a take whose first perl could not go on gives 2 and runs nothing after it"
else bad "selftest lock: a take whose first perl could not go on: rc $rc after $runs runs of perl, want 2 after 1"; fi
# a file this account may read but not write is still taken, silently
: > "$LK/ro.flock"
chmod 444 "$LK/ro.flock"
err="$( ( take_lock "$LK/ro.flock" ) 2>&1 )"
rc=$?
if [ "$rc" = 0 ] && [ -z "$err" ]; then ok "selftest lock: a file that can be read but not written is taken, with nothing said"
else bad "selftest lock: a file that cannot be written: rc $rc, said '$err', want 0 and nothing"; fi
# what another account may put at the lock path first is never followed, waited on or written
printf 'precious\n' > "$LK/victim"
ln -s "$LK/victim" "$LK/sym.flock"
( take_lock "$LK/sym.flock" ) 2>/dev/null
rc=$?
if [ "$rc" = 2 ] && [ "$(cat "$LK/victim")" = precious ]; then ok "selftest lock: a link to a file at the lock path gives 2 and leaves the file as it was"
else bad "selftest lock: a link to a file: rc $rc, the file now '$(cat "$LK/victim")', want 2 and 'precious'"; fi
ln -s "$LK/made" "$LK/dangling.flock"
( take_lock "$LK/dangling.flock" ) 2>/dev/null
rc=$?
if [ "$rc" = 2 ] && [ ! -e "$LK/made" ]; then ok "selftest lock: a link to nothing at the lock path gives 2 and makes nothing"
else bad "selftest lock: a link to nothing: rc $rc, its target made: $([ -e "$LK/made" ] && echo yes || echo no)"; fi
# a pipe: a take or a read that waits on it is let go after 2 s (the pipe held open both ways for a
# while) and stopped, so that no process of it is left waiting
let_go() { # PIPE PID
  perl -MFcntl -e 'sysopen(my $f, $ARGV[0], O_RDWR | O_NONBLOCK) and select(undef, undef, undef, 2)' "$1"
  kill "$2" 2>/dev/null
}
mkfifo "$LK/pipe.flock"
( take_lock "$LK/pipe.flock"; echo $? > "$LK/pipe.rc" ) 2>/dev/null &
p=$!
n=0
while [ ! -s "$LK/pipe.rc" ] && [ "$n" -lt 40 ]; do
  n=$((n + 1))
  sleep 0.05
done
got="$(cat "$LK/pipe.rc" 2>/dev/null)"
[ -n "$got" ] || let_go "$LK/pipe.flock" "$p"
wait "$p" 2>/dev/null
if [ "$got" = 2 ]; then ok "selftest lock: a pipe at the lock path gives 2 at once, never a wait"
else bad "selftest lock: a pipe at the lock path: '$got' after 2 s, want 2 at once"; fi
mkdir "$LK/dir.flock"
( take_lock "$LK/dir.flock" ) 2>/dev/null
rc=$?
if [ "$rc" = 2 ]; then ok "selftest lock: a folder at the lock path gives 2"
else bad "selftest lock: a folder at the lock path gave rc $rc, want 2"; fi
printf 'precious line 1\nline 2\n' > "$LK/own"
ln "$LK/own" "$LK/hard.flock"
( take_lock "$LK/hard.flock" ) 2>/dev/null
rc=$?
if [ "$rc" = 0 ] && [ "$(cat "$LK/own")" = "$(printf 'precious line 1\nline 2')" ]; then
  ok "selftest lock: a hard link to a file of this account is taken but never written"
else bad "selftest lock: a hard link to a file: rc $rc, the file now '$(cat "$LK/own")', want 0 and the file as it was"; fi
# a file the shell cannot open leaves fd 7 as it was, and a take never uses that fd (root reads any file)
: > "$LK/zero.flock"
chmod 000 "$LK/zero.flock"
: > "$LK/other"
err="$( ( exec 7< "$LK/other"; take_lock "$LK/zero.flock" ) 2>&1 )"
rc=$?
if [ "$(id -u)" = 0 ]; then want=0; else want=2; fi
if [ "$rc" = "$want" ] && [ -z "$err" ]; then ok "selftest lock: a file this run cannot read gives 2 and says nothing, whatever fd 7 was before (rc $rc)"
else bad "selftest lock: a file this run cannot read, fd 7 open before: rc $rc, said '$err', want $want and nothing"; fi
chmod 600 "$LK/zero.flock"
# FILE changed between the two steps: a function named perl runs perl and then puts a new file at FILE once
: > "$LK/swap.flock"
: > "$LK/swap.new"
(
  perl() {
    command perl "$@"
    local r=$?
    if [ -e "$LK/swap.new" ]; then mv -f "$LK/swap.new" "$LK/swap.flock"; fi
    return $r
  }
  take_lock "$LK/swap.flock"
) 2>/dev/null
rc=$?
if [ "$rc" = 2 ]; then ok "selftest lock: a lock file that changed during the take gives 2"
else bad "selftest lock: a lock file that changed during the take gave rc $rc, want 2"; fi
rcs=""
for m in 777 775 757; do
  mkdir "$LK/w$m"
  chmod "$m" "$LK/w$m"
  ( take_lock "$LK/w$m/x.flock" ) 2>/dev/null
  rcs="$rcs$?"
  [ -e "$LK/w$m/x.flock" ] && rcs="${rcs}made"
  rcs="$rcs "
done
( cd "$LK/w777" && take_lock y.flock ) 2>/dev/null
rcs="$rcs$?"
[ -e "$LK/w777/y.flock" ] && rcs="${rcs}made"
if [ "$rcs" = "2 2 2 2" ]; then ok "selftest lock: a folder that is not sticky and that others may write gives 2 and nothing is made in it (777 775 757, and a name with no folder in 777)"
else bad "selftest lock: folders of mode 777 775 757 and a bare name in 777 gave '$rcs', want '2 2 2 2'"; fi
mkdir "$LK/sticky"
chmod 1777 "$LK/sticky"
( take_lock "$LK/sticky/x.flock" ) 2>/dev/null
rc=$?
if [ "$rc" = 0 ]; then ok "selftest lock: a sticky folder every account may write (1777, as the system temp dir) is taken"
else bad "selftest lock: a sticky folder of mode 1777 gave rc $rc, want 0"; fi
# nor is a folder of another account taken, sticky or not, since its owner can take every name in it
# away. Only root can make such a folder, so a module loaded into the take's perl sets the owner that
# stat names: a sticky folder of root (the system temp dir) is taken, one of another account gives 2
# and nothing is made in it
mkdir "$LK/pm" "$LK/roots" "$LK/theirs"
chmod 1777 "$LK/roots" "$LK/theirs"
cat > "$LK/pm/JnvOwner.pm" <<'PM'
package JnvOwner;
BEGIN { *CORE::GLOBAL::stat = sub { my @s = CORE::stat($_[0]); $s[4] = $ENV{JNV_OWNER} if @s; @s } }
1;
PM
( JNV_OWNER=0 PERL5LIB="$LK/pm" PERL5OPT=-MJnvOwner take_lock "$LK/roots/x.flock" ) 2>/dev/null
rcs="$?"
err="$( ( JNV_OWNER=$(($(id -u) + 1)) PERL5LIB="$LK/pm" PERL5OPT=-MJnvOwner take_lock "$LK/theirs/x.flock" ) 2>&1 )"
rcs="$rcs $? $(find "$LK/theirs" -mindepth 1 | wc -l | tr -d ' ')"
if [ "$rcs" = "0 2 0" ] && [ -z "$err" ]; then
  ok "selftest lock: a sticky folder of root is taken, and a folder of another account gives 2, with nothing said and nothing made in it"
else bad "selftest lock: a sticky folder of root, then one of another account: '$rcs' (the two statuses and the names made in the second), said '$err', want '0 2 0' and nothing"; fi
# the pid path: what is there is never followed, waited on or written unless it is a plain file
# with no other name, and the take goes on without a word
printf 'precious\n' > "$LK/pvictim"
ln -s "$LK/pvictim" "$LK/psym.flock.pid"
err="$( ( take_lock "$LK/psym.flock" ) 2>&1 )"
rc=$?
if [ "$rc" = 0 ] && [ -z "$err" ] && [ "$(cat "$LK/pvictim")" = precious ] && [ -z "$(lock_holder "$LK/psym.flock")" ]; then
  ok "selftest lock: a link to a file at the pid path is not followed: the lock is taken, the file is as it was and nobody is named"
else bad "selftest lock: a link to a file at the pid path: rc $rc, said '$err', the file now '$(cat "$LK/pvictim")', named '$(lock_holder "$LK/psym.flock")'"; fi
ln -s "$LK/pmade" "$LK/pdang.flock.pid"
err="$( ( take_lock "$LK/pdang.flock" ) 2>&1 )"
rc=$?
if [ "$rc" = 0 ] && [ -z "$err" ] && [ ! -e "$LK/pmade" ]; then ok "selftest lock: a link to nothing at the pid path makes nothing: the lock is taken"
else bad "selftest lock: a link to nothing at the pid path: rc $rc, said '$err', its target made: $([ -e "$LK/pmade" ] && echo yes || echo no)"; fi
mkfifo "$LK/ppipe.flock.pid"
( take_lock "$LK/ppipe.flock"; echo $? > "$LK/ppipe.rc" ) 2>/dev/null &
p=$!
n=0
while [ ! -s "$LK/ppipe.rc" ] && [ "$n" -lt 40 ]; do
  n=$((n + 1))
  sleep 0.05
done
got="$(cat "$LK/ppipe.rc" 2>/dev/null)"
[ -n "$got" ] || let_go "$LK/ppipe.flock.pid" "$p"
wait "$p" 2>/dev/null
if [ "$got" = 0 ]; then ok "selftest lock: a pipe at the pid path is never waited on: the lock is taken at once"
else bad "selftest lock: a pipe at the pid path: '$got' after 2 s, want 0 at once"; fi
# pipe_left: the bytes that wait in the pipe open on fd 8
pipe_left() {
  perl -MFcntl -e 'open(my $r, "<&=", 8) or exit 2; fcntl($r, F_SETFL, O_NONBLOCK); print sysread($r, my $b, 65536) + 0'
}
mkfifo "$LK/pread.flock.pid"
exec 8<> "$LK/pread.flock.pid"
err="$( ( take_lock "$LK/pread.flock" ) 2>&1 )"
rc=$?
left="$(pipe_left)"
exec 8>&-
if [ "$rc" = 0 ] && [ -z "$err" ] && [ "$left" = 0 ]; then ok "selftest lock: a pipe at the pid path that someone reads is never written: the lock is taken"
else bad "selftest lock: a pipe with a reader at the pid path: rc $rc, said '$err', $left bytes written into it"; fi
printf 'precious line 1\nline 2\n' > "$LK/pown"
ln "$LK/pown" "$LK/phard.flock.pid"
err="$( ( take_lock "$LK/phard.flock" ) 2>&1 )"
rc=$?
if [ "$rc" = 0 ] && [ -z "$err" ] && [ "$(cat "$LK/pown")" = "$(printf 'precious line 1\nline 2')" ]; then
  ok "selftest lock: a hard link to a file of this account at the pid path is never written: the lock is taken"
else bad "selftest lock: a hard link to a file at the pid path: rc $rc, said '$err', the file now '$(cat "$LK/pown")'"; fi
# what a take cannot write there stays as it is: a folder, a file this account may only read (root writes any file)
mkdir "$LK/pdir.flock.pid"
printf '1\n' > "$LK/pro.flock.pid"
chmod 444 "$LK/pro.flock.pid"
err="$( ( take_lock "$LK/pdir.flock" ) 2>&1 )"
rc=$?
err="$err$( ( take_lock "$LK/pro.flock" ) 2>&1 )"
rc="$rc $?"
if [ "$(id -u)" = 0 ]; then want="$$"; else want=1; fi
if [ "$rc" = "0 0" ] && [ -z "$err" ] && [ -d "$LK/pdir.flock.pid" ] && [ "$(cat "$LK/pro.flock.pid")" = "$want" ]; then
  ok "selftest lock: a folder at the pid path and a pid file this run cannot write stay as they are: the lock is taken, with nothing said"
else bad "selftest lock: a folder and a read-only file at the pid path: rc $rc, said '$err', the file now '$(cat "$LK/pro.flock.pid")', want 0 0, nothing and $want"; fi
# the links of other takes are names of FILE, not of FILE.pid: a take beside the link of a take that
# was stopped, and a take that runs while another take holds its link (a function named perl runs a
# whole take once, right after the first perl of the outer one), still name this run
: > "$LK/left.flock"
mkdir "$LK/left.flock.take.1.1"
ln "$LK/left.flock" "$LK/left.flock.take.1.1/l"
printf '1\n' > "$LK/left.flock.pid"
( take_lock "$LK/left.flock" )
rc=$?
if [ "$rc" = 0 ] && [ "$(lock_holder "$LK/left.flock")" = "$$" ]; then ok "selftest lock: a take beside the link a stopped take left names this run"
else bad "selftest lock: a take beside the link a stopped take left: rc $rc, named '$(lock_holder "$LK/left.flock")', want 0 and $$"; fi
rm -f "$LK/left.flock.take.1.1/l"
rmdir "$LK/left.flock.take.1.1"
(
  perl() {
    command perl "$@"
    local r=$?
    if [ ! -e "$LK/over.in" ]; then
      : > "$LK/over.in"
      (
        unset -f perl
        take_lock "$LK/over.flock"
        echo "$? $(lock_holder "$LK/over.flock")" > "$LK/over.in"
      )
    fi
    return $r
  }
  take_lock "$LK/over.flock"
) 2>/dev/null
rc=$?
if [ "$rc" = 0 ] && [ "$(cat "$LK/over.in")" = "0 $$" ]; then ok "selftest lock: a take that runs while another take holds its link names this run"
else bad "selftest lock: a take while another take holds its link: the outer rc $rc, the inner '$(cat "$LK/over.in")', want 0 and '0 $$'"; fi
# a take runs in the shell of the run, so the three names it uses stay the caller's
(
  p=mine
  r=mine
  m=mine
  take_lock "$LK/var.flock"
  echo "$p $r $m" > "$LK/var.pr"
) 2>/dev/null
if [ "$(cat "$LK/var.pr" 2>/dev/null)" = "mine mine mine" ]; then ok "selftest lock: a take leaves the p, the r and the m of the shell that calls it as they were"
else bad "selftest lock: after a take the caller's p, r and m are '$(cat "$LK/var.pr" 2>/dev/null)', want 'mine mine mine'"; fi
# a second perl that dies (a function named perl ends in its place with 3) is a take that cannot tell,
# and its folder is removed all the same
: > "$LK/dead.flock"
(
  perl() {
    case "$*" in *"<&="*) return 3 ;; esac
    command perl "$@"
  }
  take_lock "$LK/dead.flock"
) 2> "$LK/dead.err"
rc=$?
err="$(cat "$LK/dead.err")"
left="$(find "$LK" -name 'dead.flock.take.*' 2>/dev/null | tr '\n' ' ')"
if [ "$rc" = 2 ] && [ -z "$err" ] && [ -z "$left" ]; then ok "selftest lock: a take whose second perl dies gives 2, says nothing and leaves no folder"
else bad "selftest lock: a take whose second perl dies: rc $rc, said '$err', left '$left', want 2, nothing and no folder"; fi
# a flock that fails for another reason than a lock somebody holds (a module makes it fail as on a
# file system that has none) is a take that cannot tell too, never a refusal
cat > "$LK/pm/JnvNoLock.pm" <<'PM'
package JnvNoLock;
use Errno;
BEGIN { *CORE::GLOBAL::flock = sub { $! = Errno::ENOLCK(); 0 } }
1;
PM
err="$( ( PERL5LIB="$LK/pm" PERL5OPT=-MJnvNoLock take_lock "$LK/nolock.flock" ) 2>&1 )"
rc=$?
if [ "$rc" = 2 ] && [ -z "$err" ]; then ok "selftest lock: a file that cannot be locked gives 2 and says nothing, not a refusal"
else bad "selftest lock: a flock that fails with no lock held: rc $rc, said '$err', want 2 and nothing"; fi
# the folder is gone before the pid is written, so a run that is stopped once its pid shows leaves
# nothing: a module loaded into the take's perl notes at the write whether the folder is still there
cat > "$LK/pm/JnvAtWrite.pm" <<'PM'
package JnvAtWrite;
BEGIN { *CORE::GLOBAL::syswrite = sub { if (open(my $m, ">", "$ARGV[0].atwrite")) { print $m (-e $ARGV[1] ? "there" : "gone") } CORE::syswrite($_[0], $_[1]) } }
1;
PM
( PERL5LIB="$LK/pm" PERL5OPT=-MJnvAtWrite take_lock "$LK/order.flock" ) 2>/dev/null
rc=$?
if [ "$rc" = 0 ] && [ "$(cat "$LK/order.flock.atwrite" 2>/dev/null)" = gone ] && [ "$(lock_holder "$LK/order.flock")" = "$$" ]; then
  ok "selftest lock: the take's folder is gone before its pid is written"
else bad "selftest lock: at the pid write the take's folder was '$(cat "$LK/order.flock.atwrite" 2>/dev/null)' (rc $rc, named '$(lock_holder "$LK/order.flock")'), want gone, 0 and $$"; fi
printf '99999999999\n' > "$LK/long.flock.pid"
( take_lock "$LK/long.flock" )
rc=$?
if [ "$rc" = 0 ] && [ "$(lock_holder "$LK/long.flock")" = "$$" ]; then ok "selftest lock: a take over a longer pid names this run"
else bad "selftest lock: a take over a longer pid: rc $rc, named '$(lock_holder "$LK/long.flock")', want 0 and $$"; fi
left="$(find "$LK" -name '*.take.*' 2>/dev/null | tr '\n' ' ')"
if [ -z "$left" ]; then ok "selftest lock: no take leaves its folder behind"
else bad "selftest lock: takes left $left"; fi
# the name of a take's folder is not trusted either: a module loaded into the take's perl puts a
# link to a folder at the name the take is about to use (its rand gives 0, so the name is known)
mkdir "$LK/plant.flock.planted"
cat > "$LK/pm/JnvPlant.pm" <<'PM'
package JnvPlant;
BEGIN { *CORE::GLOBAL::rand = sub { symlink("$ARGV[0].planted", "$ARGV[0].take.$$.0"); 0 } }
1;
PM
( PERL5LIB="$LK/pm" PERL5OPT=-MJnvPlant take_lock "$LK/plant.flock" ) 2>/dev/null
rc=$?
if [ "$rc" = 2 ]; then ok "selftest lock: a name that is already there where a take makes its folder gives 2"
else bad "selftest lock: a link to a folder at the name of the take's folder gave rc $rc, want 2"; fi
# nor is that name used once the take removed its folder, when every account may put something there
# again: a module puts a link to a folder of this account at the name when the second perl ends, and
# the file named l in that folder stays
mkdir "$LK/after.flock.mine"
: > "$LK/after.flock.mine/l"
cat > "$LK/pm/JnvAfter.pm" <<'PM'
package JnvAfter;
END { symlink("$ARGV[0].mine", $ARGV[1]) if @ARGV == 3 }
1;
PM
err="$( ( PERL5LIB="$LK/pm" PERL5OPT=-MJnvAfter take_lock "$LK/after.flock" ) 2>&1 )"
rc=$?
put="$(find "$LK" -name 'after.flock.take.*' -type l 2>/dev/null | wc -l | tr -d ' ')"
if [ "$rc" = 0 ] && [ -z "$err" ] && [ "$put" = 1 ] && [ -e "$LK/after.flock.mine/l" ]; then
  ok "selftest lock: a link put at the name of a take's folder once the take removed it is never followed, and nothing is said"
else bad "selftest lock: a link at the name of a removed take folder: rc $rc, said '$err', $put link put there, the file behind it $([ -e "$LK/after.flock.mine/l" ] && echo kept || echo removed), want 0, nothing, 1 and kept"; fi
# the same when the second perl dies right after it removed the folder (a module puts the link there
# and kills the perl inside its rmdir): the byte it printed before is what the shell goes by
mkdir "$LK/died.flock.mine"
: > "$LK/died.flock.mine/l"
cat > "$LK/pm/JnvDied.pm" <<'PM'
package JnvDied;
BEGIN { *CORE::GLOBAL::rmdir = sub { my $r = CORE::rmdir($_[0]); if (@ARGV == 3) { symlink("$ARGV[0].mine", $ARGV[1]); kill("KILL", $$) } $r } }
1;
PM
( PERL5LIB="$LK/pm" PERL5OPT=-MJnvDied take_lock "$LK/died.flock" ) 2>/dev/null
rc=$?
put="$(find "$LK" -name 'died.flock.take.*' -type l 2>/dev/null | wc -l | tr -d ' ')"
if [ "$rc" = 2 ] && [ "$put" = 1 ] && [ -e "$LK/died.flock.mine/l" ]; then
  ok "selftest lock: a second perl that dies right after it removed the folder gives 2, and a link put at that name is never followed"
else bad "selftest lock: a second perl killed after it removed the folder: rc $rc, $put link put there, the file behind it $([ -e "$LK/died.flock.mine/l" ] && echo kept || echo removed), want 2, 1 and kept"; fi
# the holder is named only by the pid of a live process on the first line
gone="$(perl -e 'print $$')"
printf '%s\nabc\n' "$$" > "$LK/h1.pid"
printf 'abc\n%s\n' "$$" > "$LK/h2.pid"
: > "$LK/h3.pid"
printf '%sx\n' "$$" > "$LK/h4.pid"
printf '%s\n' "$gone" > "$LK/h5.pid"
if [ "$(lock_holder "$LK/h1")" = "$$" ] && [ -z "$(lock_holder "$LK/h2")" ] && [ -z "$(lock_holder "$LK/h3")" ] \
  && [ -z "$(lock_holder "$LK/h4")" ] && [ -z "$(lock_holder "$LK/h5")" ] && [ -z "$(lock_holder "$LK/not-there")" ]; then
  ok "selftest lock: the holder is the live pid on the first line, and nothing when there is none"
else bad "selftest lock: lock_holder named '$(lock_holder "$LK/h1")' '$(lock_holder "$LK/h2")' '$(lock_holder "$LK/h3")' '$(lock_holder "$LK/h4")' '$(lock_holder "$LK/h5")' '$(lock_holder "$LK/not-there")', want $$ and five empty"; fi
ln -s "$LK/h1.pid" "$LK/h6.pid"
printf '0\n' > "$LK/h7.pid"
printf '1\n' > "$LK/h8.pid"
if [ -z "$(lock_holder "$LK/h6")" ] && [ -z "$(lock_holder "$LK/h7")" ] && [ "$(lock_holder "$LK/h8")" = 1 ]; then
  ok "selftest lock: the holder is never read through a link and never pid 0, and a live pid of another account is named (1)"
else bad "selftest lock: lock_holder named '$(lock_holder "$LK/h6")' '$(lock_holder "$LK/h7")' '$(lock_holder "$LK/h8")', want two empty and 1"; fi
# nor a number past the largest pid, which kill would cut to 0 (this run's own group) or to -1 (every process)
printf '4294967296\n' > "$LK/h11.pid"
printf '4294967295\n' > "$LK/h12.pid"
printf '99999999999999999999\n' > "$LK/h13.pid"
if [ -z "$(lock_holder "$LK/h11")" ] && [ -z "$(lock_holder "$LK/h12")" ] && [ -z "$(lock_holder "$LK/h13")" ]; then
  ok "selftest lock: the holder is never a number past the largest pid"
else bad "selftest lock: lock_holder named '$(lock_holder "$LK/h11")' '$(lock_holder "$LK/h12")' '$(lock_holder "$LK/h13")' for numbers past the largest pid, want three empty"; fi
mkfifo "$LK/h9.pid"
( lock_holder "$LK/h9" > "$LK/h9.out"; : > "$LK/h9.rc" ) &
p=$!
n=0
while [ ! -e "$LK/h9.rc" ] && [ "$n" -lt 40 ]; do
  n=$((n + 1))
  sleep 0.05
done
if [ -e "$LK/h9.rc" ]; then got="named '$(cat "$LK/h9.out")'"; else got="still waiting after 2 s"; let_go "$LK/h9.pid" "$p"; fi
wait "$p" 2>/dev/null
if [ "$got" = "named ''" ]; then ok "selftest lock: the holder of a pipe is nobody, at once"
else bad "selftest lock: lock_holder on a pipe: $got"; fi
# no more than the first 32 bytes are read: of 4096 bytes with no line end that wait in a pipe, the rest stays
mkfifo "$LK/h10.pid"
exec 8<> "$LK/h10.pid"
printf '%04096d' 1 >&8
got="$(lock_holder "$LK/h10")"
left="$(pipe_left)"
exec 8>&-
if [ -z "$got" ] && [ "$left" = 4064 ]; then ok "selftest lock: the holder is read from the first 32 bytes, however long the first line"
else bad "selftest lock: lock_holder on a first line of 4096 bytes named '$got' and left $left of them, want nobody and 4064"; fi
rm -rf "$LK"

if [ -n "$SELFTEST" ]; then
  if [ "$FAILED" = 0 ]; then echo "ALL CI SHOWCASE SELFTEST CHECKS PASSED"; exit 0; fi
  echo "$FAILED CI SHOWCASE SELFTEST CHECKS FAILED"
  exit 1
fi

# --- docker is needed from here on

if ! docker info >/dev/null 2>&1; then
  bad "docker is not running: (a), (c), (d), (e) and (f) need it"
  echo "$FAILED CI SHOWCASE CHECKS FAILED"
  exit 1
fi

# one run at a time: the labels below are shared by every run of this script, in every shell
# (the lock file is in the system temp dir, asked of python3 so that no fixed dir is written here)
LOCK="$(lock_file)"
take_lock "$LOCK"
case $? in
  0) ;;
  1)
    lockpid="$(lock_holder "$LOCK")"
    bad "another showcase run${lockpid:+ (pid $lockpid)} holds the labels $ARM and $AMD"
    echo "$FAILED CI SHOWCASE CHECKS FAILED"
    exit 1
    ;;
  *)
    bad "cannot take the lock on $LOCK (it is not a plain file, it cannot be made, linked, read or locked, its folder is another account's or is not sticky while others may write it, it changed during the take, or perl does not run)"
    echo "$FAILED CI SHOWCASE CHECKS FAILED"
    exit 1
    ;;
esac

cleanup() { # LABEL...
  local l
  for l in "$@"; do
    docker rm -f "jnv-ci-$l" >/dev/null 2>&1
    docker volume rm -f "jnv-ci-$l-cache" "jnv-ci-$l-registry" "jnv-ci-$l-gitdeps" "jnv-ci-$l-target" >/dev/null 2>&1
    docker rmi -f "jnv-ci-image:$l" "jnv-ci-image:$l-after" >/dev/null 2>&1
  done
}
# a run that is stopped (a time cap, a signal to the group) leaves nothing behind
# shellcheck disable=SC2329 # the traps below call it
bye() {
  cleanup "$ARM" "$AMD"
  echo "stopped by a signal"
  exit "$1"
}
trap 'bye 129' HUP
trap 'bye 130' INT
trap 'bye 142' ALRM
trap 'bye 143' TERM

# --- (a) actionlint

out="$(docker run --rm -v "$ROOT/.github:/repo/.github:ro" -w /repo rhysd/actionlint:1.7.12 -color=false \
  .github/workflows/ci.yml .github/workflows/release.yml 2>&1)"
rc=$?
if [ "$rc" = 0 ] && [ -z "$out" ]; then ok "(a) CI-01 CI-02 actionlint 1.7.12: ci.yml and release.yml, exit 0, no output"
else bad "(a) actionlint rc=$rc: $out"; fi

# --- (b) the spec

# the spec must pass every time it runs; it is run again (up to three times) until the fastest run
# is within the limit, since a loaded machine and a cold disk only add time
now_ms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }
runs=()
spec_ok=y
n=0
while [ "$n" -lt 3 ]; do
  n=$((n + 1))
  t0="$(now_ms)"
  python3 -I tests/spec/ci/ci_spec.py > "$OUT/ci_spec-$n.log" 2>&1
  rc=$?
  t1="$(now_ms)"
  runs+=("$((t1 - t0))")
  if [ "$rc" != 0 ] || [ "$(tail -n 1 "$OUT/ci_spec-$n.log")" != "ALL CI SPEC CHECKS PASSED" ] || grep -q '^FAIL' "$OUT/ci_spec-$n.log"; then
    bad "(b) tests/spec/ci/ci_spec.py rc=$rc on run $n (see $OUT/ci_spec-$n.log)"
    spec_ok=n
    break
  fi
  case "$(spec_time_verdict "$SPEC_MAX_MS" ${runs[@]+"${runs[@]}"})" in under*) break ;; esac
done
nok="$(grep -c '^ok ' "$OUT/ci_spec-$n.log")"
verdict="$(spec_time_verdict "$SPEC_MAX_MS" ${runs[@]+"${runs[@]}"})"
if [ "$spec_ok" = y ]; then
  ok "(b) CI-01 CI-02 CI-03 tests/spec/ci/ci_spec.py: $nok checks passed in every run"
  case "$verdict" in
    under*) ok "(b) the spec took ${verdict#* } ms at best (runs: ${runs[*]+"${runs[*]}"}), under $SPEC_MAX_MS ms" ;;
    *) bad "(b) the spec took ${verdict#* } ms at best (runs: ${runs[*]+"${runs[*]}"}), over $SPEC_MAX_MS ms" ;;
  esac
fi
note "spec: $nok checks, runs in ms: ${runs[*]+"${runs[*]}"}"

# --- the container runs

# run_container LABEL DIR CAP ARGS...: container.sh under a hard time cap of CAP
# seconds (it ends the run and removes the container on the alarm); the status
# is the run's
run_container() {
  local label="$1" dir="$2" cap="$3" began=$SECONDS rc
  shift 3
  perl -e 'alarm shift; exec @ARGV' "$cap" bash tests/ci/container.sh "$label" "$@" --out "$dir" > "$dir.out" 2>&1
  rc=$?
  echo "$label $(basename "$dir"): container.sh rc=$rc after $((SECONDS - began)) s"
  return "$rc"
}

# the size of the cache volume of LABEL (platform P), read through the image its run left
cache_kb() {
  docker run --rm --pull never --network none --platform "$2" -v "jnv-ci-$1-cache:/c:ro" --entrypoint du "jnv-ci-image:$1-after" -sk /c 2>/dev/null | cut -f1
}

report_numbers() { # NAME DIR
  local s="$2/steps.log" r
  [ -f "$s" ] || { note "$1: no steps.log"; return; }
  r="$(grep -E '^part [0-9]+/[0-9]+ of the suite ran whole: ' "$s" | tail -n 1 | sed -E 's/^part [0-9]+\/[0-9]+ of the suite ran whole: //')"
  note "$1: provision $(step_seconds "$s" 0) s${r:+, suite $(step_seconds "$s" 1) s, $r}"
}
# the line check_log.py ends the check of a pass's logs as one run with
report_whole() { # NAME PASS
  note "$1: $(python3 -I tests/ci/check_log.py --system Linux --dir "$2" 2>&1 | tail -n 1)"
}

# (c) arm64, the first run of each part, the suite whole: each part's run starts cold, as every job of a run with no
# cache does, and is capped at the workflow's timeout-minutes, as each part's job is
mkdir -p "$OUT/arm-1"
c_rc=0
k=1
while [ "$k" -le "$PARTS" ]; do
  run_container "$ARM" "$OUT/arm-1/part$k" 10800 --platform linux/arm64 --part "$k/$PARTS"
  r=$?
  [ "$r" = 0 ] || c_rc="$r"
  report_numbers "arm-1 part $k" "$OUT/arm-1/part$k"
  k=$((k + 1))
done
p="$(pass_problems "$OUT/arm-1" "$ARM" first)"
if [ "$c_rc" = 0 ] && [ -z "$p" ]; then
  ok "(c) CI-01 CI-03 arm64 first runs, one for each of the $PARTS parts: kernel env and tools env made, ipywidgets 8.1.8, tqdm 4.70.0, node v26.10.0, every part green, the suite whole (every step and section exactly once), the widget, math grammar, stream and ansi sections passed, no SKIP line"
else bad "(c) arm64 first runs rc=$c_rc: $p"; fi
report_whole arm-1 "$OUT/arm-1"
kb="$(cache_kb "$ARM" linux/arm64)"
if [ -n "$kb" ] && [ "$kb" -le "$CACHE_MAX_KB" ]; then ok "(c) the cached dir is $((kb / 1024)) MB, under 3.5 GB"
else bad "(c) the cached dir is '${kb:-unknown}' KB, over 3.5 GB or unreadable"; fi
note "arm cache dir: ${kb:-unknown} KB"

# (d) the same image again, no network
if docker image inspect "jnv-ci-image:$ARM-after" >/dev/null 2>&1; then
  mkdir -p "$OUT/arm-2"
  d_rc=0
  k=1
  while [ "$k" -le "$PARTS" ]; do
    # each part capped at the workflow's timeout-minutes
    run_container "$ARM" "$OUT/arm-2/part$k" 10800 --platform linux/arm64 --second --part "$k/$PARTS"
    r=$?
    [ "$r" = 0 ] || d_rc="$r"
    report_numbers "arm-2 part $k" "$OUT/arm-2/part$k"
    k=$((k + 1))
  done
  p="$(pass_problems "$OUT/arm-2" "$ARM" second)"
  if [ "$d_rc" = 0 ] && [ -z "$p" ]; then
    ok "(d) CI-02 arm64 second runs, one for each part, no network: kernel env reused, nothing downloaded, provision under $PROVISION_MAX s, the suite whole"
  else bad "(d) arm64 second runs rc=$d_rc: $p"; fi
  report_whole arm-2 "$OUT/arm-2"
else
  bad "(d) arm64 second run: the first run left no image (see (c))"
fi

# (e) amd64, provisioning twice
run_container "$AMD" "$OUT/amd-1" 3600 --platform linux/amd64 --steps 1
e1_rc=$?
p="$(first_problems "$OUT/amd-1" "$AMD" one)"
if [ "$e1_rc" = 0 ] && [ -z "$p" ]; then ok "(e) CI-02 amd64 first run, provision only: kernel env and tools env made, ipywidgets 8.1.8, tqdm 4.70.0 and node v26.10.0"
else bad "(e) amd64 first run rc=$e1_rc: $p"; fi
report_numbers amd-1 "$OUT/amd-1"
kb="$(cache_kb "$AMD" linux/amd64)"
if [ -n "$kb" ] && [ "$kb" -le "$CACHE_MAX_KB" ]; then ok "(e) the cached dir is $((kb / 1024)) MB, under 3.5 GB"
else bad "(e) the cached dir is '${kb:-unknown}' KB, over 3.5 GB or unreadable"; fi
note "amd cache dir: ${kb:-unknown} KB"
if docker image inspect "jnv-ci-image:$AMD-after" >/dev/null 2>&1; then
  run_container "$AMD" "$OUT/amd-2" 3600 --platform linux/amd64 --steps 1 --second
  e2_rc=$?
  p="$(second_problems "$OUT/amd-2" "$AMD" one)"
  if [ "$e2_rc" = 0 ] && [ -z "$p" ]; then ok "(e) CI-02 amd64 second run, no network: kernel env reused, nothing downloaded, provision under $PROVISION_MAX s"
  else bad "(e) amd64 second run rc=$e2_rc: $p"; fi
  report_numbers amd-2 "$OUT/amd-2"
else
  bad "(e) amd64 second run: the first run left no image"
fi

# (f) nothing of these runs is left in docker
cleanup "$ARM" "$AMD"
left="$( { docker volume ls -q; docker image ls --format '{{.Repository}}:{{.Tag}}'; docker ps -a --format '{{.Names}}'; } \
  | grep -E "^jnv-ci-($ARM|$AMD)([-:]|\$)|^jnv-ci-image:($ARM|$AMD)(-after)?\$" )"
if [ -z "$left" ]; then ok "(f) the volumes, images and containers of $ARM and $AMD are removed"
else bad "(f) left in docker: $(echo "$left" | tr '\n' ' ')"; fi

if [ "$FAILED" = 0 ]; then
  echo "ALL CI SHOWCASE CHECKS PASSED"
  exit 0
fi
echo "$FAILED CI SHOWCASE CHECKS FAILED"
exit 1
