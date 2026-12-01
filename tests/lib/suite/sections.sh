# shellcheck shell=bash
# The sections of a suite, each one a run of its own (tests/lib/suite/test_env.sh),
# several at a time, each printed whole and in order. Sourced by
# tests/run_all.sh after tests/lib/suite/test_env.sh; it only defines functions.
#
#   jnv_sec_group NUM TEXT     the header line printed (after a blank line)
#                              before the first section of group NUM
#   jnv_sec_add GROUP NAME COST SHARDS CMD...
#                              a section, in print order. CMD is a command
#                              and its words, run in the section's own run.
#                              COST is its whole seconds alone (only the
#                              start order uses it: longest first). SHARDS
#                              is how many runs its cases are split into
#                              when sections run in parallel: 1, or more
#                              only for a script whose cases go through
#                              tests/lib/screen/screen_lib.sh run_cases, which takes
#                              block S of K from JNV_SHARD=S/K.
#                              COST and SHARDS are read in base 10 (08 is 8);
#                              a bad value or a missing word exits 2
#   jnv_sec_jobs               JNV_SEC_JOBS from JNV_JOBS, or the default
#                              (1 per CPU, at most 16; the CPUs are those
#                              the machine has, or fewer when a cgroup CPU
#                              quota allows fewer) when JNV_JOBS is unset or
#                              empty; exit 2 when it is not a whole number
#                              of 1 or more (and at most 6 digits)
#   jnv_sec_list               one line per section: group, name, cost,
#                              shards and command, tab separated
#   jnv_sec_run SCRIPT DONEFN  every section, JNV_SEC_JOBS at a time. Each
#                              run is `SCRIPT --section NAME`, started with
#                              the run variables dropped and TMPDIR set to
#                              the dir this run was made in, so it makes a
#                              run of its own next to this one, which copies
#                              the kernelspec, font cache and parsers from
#                              this run. DONEFN NAME RC is called after each
#                              section's output, in order. A section that
#                              cannot decide its timing while others run is
#                              run again alone (below), and so, with
#                              JNV_SUITE_RERUN=1, is a section that failed
#                              (below)
#   jnv_sec_rerun_lines        after jnv_sec_run, for each section a run of
#                              which failed beside other sections and was run
#                              again alone (JNV_SUITE_RERUN=1): "FLAKY: NAME
#                              failed beside other sections and passed
#                              alone" when every such run passed alone, else
#                              "FAIL: NAME failed beside other sections and
#                              again alone", indented for the summary (one
#                              at a time: "... failed and passed when run
#                              again" or "... failed and again when run
#                              again");
#                              nothing otherwise. Before them the lines a
#                              step that runs its own failed parts again
#                              alone wrote to $JNV_STEP_RERUNS (the web
#                              engine's cases, the cargo test's tests: FLAKY
#                              or FAIL, one per part; tests/run_all.sh names
#                              the file)
#   jnv_sec_hygiene            for each section run whose leftover check
#                              found something or never ran, its name and
#                              what the check printed; 1 when one failed (a
#                              section run again alone: the first run's check
#                              too, under "NAME (first run)")
#   jnv_sec_child NAME         in `SCRIPT --section NAME`: CMD of NAME in
#                              this run, then this run's leftover check
#                              (processes and connection files);
#                              exits with CMD's status
#
# A suite in parts (JNV_SUITE_PART=K/N, one CI job per part): every step and
# section of the whole suite is in exactly one of the N parts, or in every
# part, and a run of part K runs its own and every part's, nothing else.
#
#   jnv_sec_step NAME COST     a step the suite's own shell runs, outside the
#                              table (tests/run_all.sh's audits, its cargo
#                              test, build and web engine steps, its leftover
#                              check), in print order with the table's lines:
#                              COST is its whole seconds as the split weighs
#                              them (base 10), or `every` for a step that
#                              every part runs; a bad COST or no NAME exits 2
#   jnv_sec_part               JNV_SUITE_PART checked (unset or empty: the
#                              whole suite, nothing changes; else K/N with
#                              1 <= K <= N <= 99, at most two digits each,
#                              or exit 2 before anything runs), the split
#                              into N parts made and the table cut to the
#                              sections of part K, in print order. Sets
#                              JNV_SEC_PART (K/N, or "") and JNV_SEC_PART_WHY
#                              (what the header says of it)
#   jnv_sec_on NAME            0 when the step NAME runs in this run: always
#                              in the whole suite, else when it is in part K
#                              or in every part; a NAME no jnv_sec_step gave
#                              runs in every part (and the log check finds it
#                              in no plan)
#   jnv_sec_any NAME...        0 when one of the steps runs in this run
#   jnv_sec_parts N            the split into N parts, one line per step and
#                              section in print order: its part (1 to N, or
#                              every), name and cost (- for every), tab
#                              separated; exit 2 when N is not 1 to 99
#   jnv_sec_plan_lines         in a run in parts, the lines the summary ends
#                              with: "PART K/N ..." and, for every step and
#                              section of the whole suite, "in part J/N: NAME"
#                              or "in every part: NAME"; nothing otherwise
#
# The split (_jnv_sec_plan): the steps and sections that are not in every
# part go, the costliest first (equal costs in print order), each to the
# part whose cost so far is the smallest (the first of equal ones). It reads
# only the costs and the order of the lines, so it is the same on every run
# and every machine, and the parts' costs differ by at most the cost of one
# step or section. A section is never split across parts: its blocks
# (SHARDS) run in its part.
#
# A section whose check is a timing that other sections running at once can
# spoil (the stream-measure screen's frame gaps) cannot always decide. Each
# first run, with more than one section at a time, gets JNV_SECTION_QUIET=FILE
# (FILE is <run>.quiet in the suite's sections dir): a run that ends 0 after
# writing one line there (why it could not decide) is run once more, alone,
# when every other run has ended, without the variable, and the status of that
# second run is the section's. Its block prints the first output, "run_all:
# NAME is run again alone: <the line>", the second output, and the blocks
# after it wait for it. A first run that fails is not run again for this (a
# decided FAIL stays one), and neither is one that wrote nothing; the second
# run decides, against the same bounds. JNV_JOBS=1, `--section` by hand and the
# second run never get the variable (the runner gives it with env, and drops
# an inherited one from every other run; jnv_sec_child drops one that came
# without the runner's JNV_SECTION_REC); both runs get the leftover check, the
# first run's as "NAME (first run)". At no cost when no run asks: one file test
# per finished first run. States of a run: 0 waiting, 1 running, 2 done, 3 done
# and asks to run again alone (_JJ_TRY[j] is 1 once it has).
#
# On a CI runner a section can fail because of what ran beside it alone (a
# slow machine shared with another section's kernels and screens), and such a
# red run says nothing of the code. With JNV_SUITE_RERUN=1 in the suite's
# environment (tests/ci/run_suite.sh gives it on a GitHub runner, where
# GITHUB_ACTIONS=true; nothing else does) and more than one section at a time,
# every first run that fails (any status but 0) is run once more in the same
# way, alone, when every other run has ended, one at a time in print order
# with those that asked; its block prints the first output, "run_all: NAME is
# run again alone: it failed beside other sections (rc=N)", the second output,
# and the section's status is the second run's (a split section's: the first
# failed block's in block order, each block's last run). jnv_sec_rerun_lines
# then names each such section as FLAKY (every run that failed beside the
# others passed alone) or FAIL (one failed again alone). The leftover checks
# are not run again: a first run's check that failed fails the run hygiene as
# "NAME (first run)", and the hygiene, a step of the suite's own shell, is
# never run again. With JNV_JOBS=1 (the macOS runner, one section at a time)
# a section that fails runs once more right away, "run_all: NAME is run again:
# it failed (rc=N)" between its two outputs, and the second run's status is
# its own; the summary names it "FLAKY: NAME failed and passed when run again"
# or "FAIL: NAME failed and again when run again". A run alone that a first
# run which passed asked for (it could not decide its timing beside the others)
# has not failed before: on a runner it gets JNV_SECTION_AGAIN, and when it
# fails it runs once more right away, in itself (jnv_sec_child), "run_all: NAME
# is run again: it failed alone (rc=N)" between its outputs; the summary names
# it with the same FLAKY or FAIL line. Without the variable a failed run is
# never run again. No section's run gets JNV_SUITE_RERUN.
#
# A run counts as ended for this script only on proof, so that a status bash
# lost, or a pid that something else holds, never decides. The shell that makes
# a run writes its exit status, one line, to JNV_EXIT_STATUS (the file <run>.rc
# in the sections dir, given by _jnv_sec_env; tests/lib/suite/test_env.sh
# writes it as the last thing the shell does, after its hooks and the removal
# of its run dir). Each pass takes a run as ended when _jnv_sec_status finds
# that line whole (its status is the run's, and nothing is waited for); else
# when the pid test fails (no process started) and a second look at the file
# still finds nothing (its status is the wait's: a run killed outright writes
# none, and bash answers 127 for a status it lost); and every 5 s, while some
# run still has no status and answers the pid test, one ps (_jnv_sec_parents,
# a background job that the shell waits for, so that a signal is never held up
# by a ps a loaded machine is slow to start) says which of those pids are
# children of this script: the others are not its runs (a pid that something
# else took over), and are taken as ended with the wait's status. A listing that does not hold this script's own line decides
# nothing. _jnv_sec_again moves a first run's status file aside with its other
# records, so the run again is never taken as ended by the first run's status.
#
# JNV_JOBS=1: the sections run one after another, unsplit, in the
# foreground with this script's output, as one sequential suite did. More:
# each run starts in the background in a session of its own, so also in a
# process group of its own (as a suite started from a shell is) and with no
# controlling terminal: a Ctrl-C or hangup at a terminal reaches only this
# script, which then stops the runs, and nothing a run starts can be stopped
# by this script's terminal or write to it. Each one has stdin from
# /dev/null, INT and QUIT at their defaults and TTOU and TTIN ignored, its
# output in a file of this run, printed whole once it and every section
# before it are done. When this script exits before they are (a signal, an
# error), an exit hook stops (STOP) every run still going (each one this
# script started that is still its child, also one started an instant before,
# whose pid it had not recorded yet) and every process under it, takes that
# tree (by pid), sends all of it TERM and lets it go on (CONT), waits 3 s
# (a wall-clock deadline, 3 to 4 s) for all of it to end, sends KILL to what
# is left of that tree except the runs' shells, and waits 30 s more (the same
# deadline; 30 s held at the run's machine factor, JNV_MACHINE_FACTOR of
# tests/lib/suite/machine_factor.sh, as a slow machine stretches the exit of
# every run: 40 s on a 3 vCPU CI VM at x4.1) for those shells, which clean up
# their runs. A run whose shell has
# begun its own exit (it wrote its exit mark first, JNV_EXIT_MARK in
# tests/lib/suite/test_env.sh) is not stopped: its hooks and cleanup run to their
# end, and it is waited for with the other shells (also a run whose pid this
# script had not recorded yet, once the pid in its mark is its shell's). After the first wait, what
# the stop finds under a shell that still runs and had not stopped (a process
# that every listing of the freeze missed: one forked while its parent was
# being stopped) gets TERM and, 3 s later, KILL. What a run said of
# a run dir it could not remove ("test env: " lines in its output) is then
# passed on to this script's stderr, as the output of a run that nothing else
# prints, and so are the name of every run the stop took and the last lines
# it had printed (the suite's own output holds nothing of a section that was
# not done, so that a cancelled or timed out suite shows where it was; a second
# signal does not cut that short, it is printed with them ignored). The
# hook ignores SIGPIPE: its messages must not end it when this
# script's stderr is a pipe whose reader went with the stop (`bash
# tests/run_all.sh 2>&1 | tee log`, then Ctrl-C). Both waits end early once
# everything they wait for has ended; how long a stop takes is the runs' own
# exit (their hooks and cleanup, which a loaded machine stretches) plus, for
# a process that does not end on TERM, the 3 s. A second INT, TERM, HUP or
# QUIT while the hook waits (a second Ctrl-C, or the hangup of a terminal
# closed after the first) cuts the waits short and still sends the KILL to
# what is left of the tree.
#
# What the stop sends KILL, it sends in one step that takes in what that has
# started (_jnv_sec_kill_tree): it stops (STOP) the process, then what runs
# under it by parent, then what runs under those, until a listing finds
# nothing that is not stopped yet (at most 20 listings), and only then sends
# KILL to all of it at once, saying "with what they had started, sent KILL:"
# for the part that was under the processes it was asked to kill. A process
# that survived its TERM (a shell in its exit hook, a nested runner) has
# started processes since the snapshot, often in sessions of their own;
# killed alone it would leave them, out of reach of the late sweep (their
# parent is gone) and of the cleanup of the run (they name nothing of the
# run). Once the runs have ended, or after that wait when one has not, one last
# listing (_jnv_sec_tail) finds what a process that ended on its TERM left
# behind: its TERM handler can have started a process in its group, which has
# no parent in the run once the process is gone. The stop records each
# process group that a process it freezes or kills leads: a run leads one of
# its own (it is a session leader), and so does what a run put in a session of
# its own; a frozen process in the group of another, one that nothing stopped
# leads, records nothing, since who else is in that group is not known. A
# process of a recorded group is a leftover when it started after this suite
# (its age is at most SECONDS + 1), is not a run that still goes or under
# one, and the group is proven the suite's: its leader no longer runs (a
# process group id is not used again while any process is in the group, so
# what is in a group that has lost its leader is of the group that was
# recorded), or the leader is a process the stop froze, with the start it had.
# A group whose leader runs and is not in the snapshot, or runs with another
# start, is not touched, nor is the group of the suite itself or of anything
# it runs under. Those found, and what runs under them, get TERM
# ("still running after the section runs ended, sent TERM:"), 3 s, then the
# KILL above. Not covered: a process forked while the KILL step stops its
# targets that makes a session of its own before its parent is killed, and
# a process in a group id that has been used again for a new group whose
# leader has ended while members still run (an id wrapping round within the
# seconds of one stop).
#
# The tail of a stop, after its last wait, is one perl (_jnv_sec_tail): it takes
# that last listing itself and, when it finds nothing, prints the report (the
# name of each run the stop took and the last lines it printed) in the same
# process, so a calm stop starts two programs there (perl, ps), however many
# runs it names; what it finds goes back to the shell as "found PID START"
# lines, which sends the TERM, waits 3 s and sends the KILL as above and then
# prints the report (_jnv_sec_report).
#
# JNV_STOP_TRACE=FILE (the spec of this file sets it; every run the suite
# starts gets it dropped) makes the stop append, with builtins only, one line
# "stoptrace EVENT [ARGS] S" per step to FILE (S is $SECONDS): "me PID" (the
# pid of the stop's own shell) once it has said that it stops runs, term, late,
# leftover and roots when a wait starts, "poll W" before each sleep of wait W
# (snap, late, final, roots), "waitend W all|deadline|signal" when it ends,
# "list K" before each listing (tree, starts, groups, running, killtree,
# forest), kill before a KILL, tail and report before those, end as the stop's
# last step. tests/spec/suite/sections_spec.sh reads it to tell the seconds
# the stop owns (a wait past its deadline, a program started that no step
# announced) from the seconds a loaded machine gave to the programs it did
# announce. Unset, a step costs one test of the variable.
#
# Bash 3.2 compatible and safe under set -u.

source "$(dirname "${BASH_SOURCE[0]}")/proctree.sh"

_JS_N=0          # sections
_JE_N=0          # steps and sections, in print order (what the split of a suite in parts reads)
_JJ_N=0          # runs (a split section has one per block)
_JS_PRINTED=()   # by section: 1 once its output is being printed
_JS_DIR=""       # where the runs' output and leftover records go
_JS_LEFT=""      # what the stop's last wait found still running
_JS_MF=30        # what _jnv_sec_mf_secs gave last (the stop's wait for the runs' shells, in s)
_JS_SIG=""       # set by a signal that reaches the stop while it waits
_JS_GRP=""       # "pid pgid" lines: what the stop froze or killed
_JS_SNAP=""      # "pid start" lines: what the stop froze (its snapshot)
_JS_RERUN=""     # 1 when a failed first run is run again alone (JNV_SUITE_RERUN=1, more than one at a time)
_JS_RERUNS=()    # the lines of jnv_sec_rerun_lines, in print order

jnv_sec_group() { eval "_JS_HEAD_$1=\"\$2\""; }

jnv_sec_add() {
  local i="$_JS_N" q="" w
  # (a word left out is empty here, not unbound under set -u: it is refused
  # with status 2 like a bad one; the numbers are read in base 10, since
  # with a leading 0 $(( )) would take them for octal)
  case "${3:-}" in ''|*[!0-9]*) echo "jnv_sec_add ${2:-}: COST must be whole seconds, not '${3:-}'" >&2; exit 2 ;; esac
  case "${4:-}" in ''|*[!0-9]*) w=0 ;; *) w=$((10#$4)) ;; esac
  [ "$w" -ge 1 ] || { echo "jnv_sec_add $2: SHARDS must be 1 or more, not '${4:-}'" >&2; exit 2; }
  [ "$#" -ge 5 ] || { echo "jnv_sec_add $2: no command" >&2; exit 2; }
  _JS_GROUP[$i]="$1"
  _JS_NAME[$i]="$2"
  _JS_COST[$i]=$((10#$3))
  _JS_SHARDS[$i]="$w"
  shift 4
  for w in "$@"; do q="$q $(printf '%q' "$w")"; done
  _JS_CMD[$i]="${q# }"
  _JS_N=$((i + 1))
  _JE_NAME[$_JE_N]="${_JS_NAME[$i]}"
  _JE_COST[$_JE_N]="${_JS_COST[$i]}"
  _JE_SEC[$_JE_N]="$i"
  _JE_N=$((_JE_N + 1))
}

jnv_sec_step() {
  local e="$_JE_N"
  [ -n "${1:-}" ] || { echo "jnv_sec_step: no name" >&2; exit 2; }
  case "${2:-}" in
    every) _JE_COST[$e]=every ;;
    ''|*[!0-9]*) echo "jnv_sec_step $1: COST must be whole seconds or every, not '${2:-}'" >&2; exit 2 ;;
    *) _JE_COST[$e]=$((10#$2)) ;;
  esac
  _JE_NAME[$e]="$1"
  _JE_SEC[$e]=""
  _JE_N=$((e + 1))
}

# _jnv_sec_plan N: the split into N parts (1 to 99): _JE_PART[e] is the part
# of step or section e (0 for every part) and _JP_COST[k] the cost of part k
_jnv_sec_plan() {
  local n="$1" e k best c
  k=1
  while [ "$k" -le "$n" ]; do _JP_COST[$k]=0; k=$((k + 1)); done
  e=0
  while [ "$e" -lt "$_JE_N" ]; do
    [ "${_JE_COST[$e]}" != every ] || _JE_PART[$e]=0
    e=$((e + 1))
  done
  while read -r c e; do
    [ -n "${e:-}" ] || continue
    best=1
    k=2
    while [ "$k" -le "$n" ]; do
      if [ "${_JP_COST[$k]}" -lt "${_JP_COST[$best]}" ]; then best="$k"; fi
      k=$((k + 1))
    done
    _JE_PART[$e]="$best"
    _JP_COST[$best]=$(( ${_JP_COST[$best]} + c ))
  done <<EOF
$(e=0; while [ "$e" -lt "$_JE_N" ]; do
    [ "${_JE_COST[$e]}" = every ] || printf '%s %s\n' "${_JE_COST[$e]}" "$e"
    e=$((e + 1))
  done | LC_ALL=C sort -k1,1nr -k2,2n)
EOF
}

# _jnv_sec_count N: _JP_N, a whole number from 1 to 99 (at most two digits),
# or 0 when N is not one
_jnv_sec_count() {
  case "${1:-}" in
    [0-9]|[0-9][0-9]) _JP_N=$((10#$1)) ;;
    *) _JP_N=0 ;;
  esac
}

jnv_sec_part() {
  local v="${JNV_SUITE_PART:-}" k n e i j here=0 all=0
  JNV_SEC_PART=""
  JNV_SEC_PART_WHY=""
  _JP_K=0
  [ -n "$v" ] || return 0
  case "$v" in
    */*) _jnv_sec_count "${v%%/*}"; k="$_JP_N"; _jnv_sec_count "${v#*/}"; n="$_JP_N" ;;
    *) k=0; n=0 ;;
  esac
  if [ "$k" -lt 1 ] || [ "$k" -gt "$n" ]; then
    echo "run_all: JNV_SUITE_PART must be K/N, whole numbers with 1 <= K <= N <= 99, not '$v'" >&2
    exit 2
  fi
  _jnv_sec_plan "$n"
  _JP_K="$k"
  JNV_SEC_PART="$k/$n"
  # the table: the sections of part K, in print order (a line only ever moves down to a place before it)
  e=0
  j=0
  while [ "$e" -lt "$_JE_N" ]; do
    if [ "${_JE_PART[$e]}" = 0 ] || [ "${_JE_PART[$e]}" = "$k" ]; then here=$((here + 1)); fi
    if [ "${_JE_COST[$e]}" != every ]; then all=$((all + ${_JE_COST[$e]})); fi
    i="${_JE_SEC[$e]}"
    if [ -n "$i" ] && [ "${_JE_PART[$e]}" = "$k" ]; then
      _JS_GROUP[$j]="${_JS_GROUP[$i]}"
      _JS_NAME[$j]="${_JS_NAME[$i]}"
      _JS_COST[$j]="${_JS_COST[$i]}"
      _JS_SHARDS[$j]="${_JS_SHARDS[$i]}"
      _JS_CMD[$j]="${_JS_CMD[$i]}"
      j=$((j + 1))
    fi
    e=$((e + 1))
  done
  _JS_N="$j"
  JNV_SEC_PART_WHY="$here of the suite's $_JE_N steps and sections, cost $(( ${_JP_COST[$k]} )) of $all"
}

jnv_sec_on() {
  local e=0
  [ -n "${JNV_SEC_PART:-}" ] || return 0
  while [ "$e" -lt "$_JE_N" ]; do
    if [ -z "${_JE_SEC[$e]}" ] && [ "${_JE_NAME[$e]}" = "$1" ]; then
      [ "${_JE_PART[$e]}" = 0 ] || [ "${_JE_PART[$e]}" = "$_JP_K" ]
      return
    fi
    e=$((e + 1))
  done
  return 0
}

jnv_sec_any() {
  local s
  for s in "$@"; do
    if jnv_sec_on "$s"; then return 0; fi
  done
  return 1
}

jnv_sec_parts() {
  local e=0 p c
  _jnv_sec_count "${1:-}"
  if [ "$_JP_N" -lt 1 ]; then
    echo "run_all: --parts N takes a whole number from 1 to 99, not '${1:-}'" >&2
    exit 2
  fi
  _jnv_sec_plan "$_JP_N"
  while [ "$e" -lt "$_JE_N" ]; do
    p="${_JE_PART[$e]}"
    c="${_JE_COST[$e]}"
    if [ "$p" = 0 ]; then p=every; c=-; fi
    printf '%s\t%s\t%s\n' "$p" "${_JE_NAME[$e]}" "$c"
    e=$((e + 1))
  done
}

jnv_sec_plan_lines() {
  local e=0 n="${JNV_SEC_PART#*/}"
  [ -n "${JNV_SEC_PART:-}" ] || return 0
  echo "  PART $JNV_SEC_PART of the suite (JNV_SUITE_PART): where each of its $_JE_N steps and sections runs"
  while [ "$e" -lt "$_JE_N" ]; do
    if [ "${_JE_PART[$e]}" = 0 ]; then
      echo "    in every part: ${_JE_NAME[$e]}"
    else
      echo "    in part ${_JE_PART[$e]}/$n: ${_JE_NAME[$e]}"
    fi
    e=$((e + 1))
  done
}

jnv_sec_list() {
  local i=0
  while [ "$i" -lt "$_JS_N" ]; do
    printf '%s\t%s\t%s\t%s\t%s\n' "${_JS_GROUP[$i]}" "${_JS_NAME[$i]}" "${_JS_COST[$i]}" \
      "${_JS_SHARDS[$i]}" "${_JS_CMD[$i]}"
    i=$((i + 1))
  done
}

# _jnv_cpus: the CPUs this process may use, in _JNV_NCPU, and in
# _JNV_NCPU_NOTE " (CPU quota)" when a cgroup CPU quota allows fewer than
# the machine has, else "". Not read in a subshell: both are set here.
#
# nproc, hw.ncpu and getconf count the CPUs the machine has. They do not see
# a CFS quota (docker --cpus=2 or a Kubernetes limit on a box with 16 CPUs:
# 16 jobs on 2 CPUs of time made the screen tests miss their waits), so the
# quota is read too, in the cgroup this process is in and in every cgroup
# above it (a systemd slice or scope with CPUQuota=, a docker run without a
# cgroup namespace: the process's own cgroup is /sys/fs/cgroup/<its path>,
# not the mount root). The path comes from /proc/self/cgroup (_JS_PROC_CGROUP,
# a test hook): "0::PATH" for cgroup v2, the line whose controllers include
# cpu for v1. Under a cgroup namespace the path is "/" and the root is the
# cgroup itself; a path with a ".." in it lies outside the namespace and only
# the root is read. Each level that is not there is skipped. cgroup v2's
# cpu.max ("max PERIOD" is none, "QUOTA PERIOD" a quota) wins when any level
# has one; else v1's cpu.cfs_quota_us and cpu.cfs_period_us (-1 is none)
# under cpu/ and cpu,cpuacct/ of _JS_CGROUP (a test hook; /sys/fs/cgroup).
# The CPUs are then at most the smallest ceil(QUOTA / PERIOD) of the levels,
# and at least 1.
# GNU nproc answers OMP_NUM_THREADS (up to OMP_THREAD_LIMIT) when it is set,
# whatever the CPUs are, so it is asked without them.
_JS_CGROUP="${_JS_CGROUP:-/sys/fs/cgroup}"
_JS_PROC_CGROUP="${_JS_PROC_CGROUP:-/proc/self/cgroup}"

# _jnv_cg_ceil QUOTA PERIOD: set _JNV_CG_C to ceil(QUOTA / PERIOD), at least
# 1; "" when it is no quota ("max", -1, text, a period of 0; a number of more
# than 12 digits is not read: $(( )) would wrap)
_jnv_cg_ceil() {
  _JNV_CG_C=""
  case "${1:-}" in ''|*[!0-9]*) return 0 ;; esac
  case "${2:-}" in ''|*[!0-9]*) return 0 ;; esac
  [ "${#1}" -le 12 ] && [ "${#2}" -le 12 ] && [ "$((10#$2))" -gt 0 ] || return 0
  _JNV_CG_C=$(( (10#$1 + 10#$2 - 1) / 10#$2 ))
  [ "$_JNV_CG_C" -ge 1 ] || _JNV_CG_C=1
}

# _jnv_cg_walk KIND BASE PATH: the smallest limit in the dirs from BASE+PATH
# up to BASE (KIND v2: cpu.max; v1: the cfs files); sets _JNV_CG_MIN ("" when
# there is none) and _JNV_CG_ANY (1 when a dir had the file at all, a quota
# or not)
_jnv_cg_walk() {
  local kind="$1" base="$2" rel="${3%/}" d q p
  while :; do
    d="$base$rel"
    q=""; p=""
    if [ "$kind" = v2 ]; then
      if [ -r "$d/cpu.max" ]; then _JNV_CG_ANY=1; read -r q p < "$d/cpu.max" 2>/dev/null || :; fi
    elif [ -r "$d/cpu.cfs_quota_us" ] && [ -r "$d/cpu.cfs_period_us" ]; then
      _JNV_CG_ANY=1
      read -r q < "$d/cpu.cfs_quota_us" 2>/dev/null || :
      read -r p < "$d/cpu.cfs_period_us" 2>/dev/null || :
    fi
    _jnv_cg_ceil "$q" "$p"
    if [ -n "$_JNV_CG_C" ] && { [ -z "$_JNV_CG_MIN" ] || [ "$_JNV_CG_C" -lt "$_JNV_CG_MIN" ]; }; then
      _JNV_CG_MIN="$_JNV_CG_C"
    fi
    [ -n "$rel" ] || break
    rel="${rel%/*}"
  done
}

# _jnv_cg_limit: the CPUs a cgroup CPU quota allows, in _JNV_CG_MIN ("" when
# there is no quota)
_jnv_cg_limit() {
  local v2p=/ v1p=/ line hid rest ctrl path base
  _JNV_CG_MIN=""
  _JNV_CG_ANY=""
  if [ -r "$_JS_PROC_CGROUP" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      hid="${line%%:*}"
      rest="${line#*:}"
      ctrl="${rest%%:*}"
      path="${rest#*:}"
      case "$path" in /*) ;; *) continue ;; esac
      case "$path/" in */../*) path=/ ;; esac
      if [ "$hid" = 0 ] && [ -z "$ctrl" ]; then
        v2p="$path"
      else
        case ",$ctrl," in *,cpu,*) v1p="$path" ;; esac
      fi
    done < "$_JS_PROC_CGROUP"
  fi
  _jnv_cg_walk v2 "$_JS_CGROUP" "$v2p"
  [ -z "$_JNV_CG_ANY" ] || return 0
  for base in "$_JS_CGROUP/cpu" "$_JS_CGROUP/cpu,cpuacct"; do
    _jnv_cg_walk v1 "$base" "$v1p"
  done
}

_jnv_cpus() {
  local n
  _JNV_NCPU_NOTE=""
  n="$(env -u OMP_NUM_THREADS -u OMP_THREAD_LIMIT nproc 2>/dev/null)" || n=""
  case "$n" in ''|*[!0-9]*) n="$(sysctl -n hw.ncpu 2>/dev/null)" ;; esac
  case "$n" in ''|*[!0-9]*) n="$(getconf _NPROCESSORS_ONLN 2>/dev/null)" ;; esac
  case "$n" in ''|*[!0-9]*|0) n=2 ;; esac
  _jnv_cg_limit
  if [ -n "$_JNV_CG_MIN" ] && [ "$_JNV_CG_MIN" -lt "$n" ]; then
    n="$_JNV_CG_MIN"
    _JNV_NCPU_NOTE=" (CPU quota)"
  fi
  _JNV_NCPU="$n"
}

jnv_sec_jobs() {
  local j="${JNV_JOBS:-}" c
  if [ -z "$j" ]; then
    _jnv_cpus
    c="$_JNV_NCPU"
    # (1 per CPU: with 16 sections at once on 4 CPUs the timing checks of
    # stream_writer_spec failed in every default run; with 8 at once, in the
    # container of the CI image on a quiet host, the widget spec's render
    # timing and the stream-backlog screen's frame gaps failed in a default
    # run and passed alone twice; with 4 at once the default run held neither,
    # and the slowest section, not the count, still sets the wall)
    j="$c"
    [ "$j" -ge 1 ] || j=1
    [ "$j" -le 16 ] || j=16
    JNV_SEC_JOBS_WHY="default: 1 per CPU, $c CPUs$_JNV_NCPU_NOTE, at most 16"
  else
    case "$j" in
      *[!0-9]*) j=0 ;;
      *)
        # (leading zeros are not digits that count; more than 6 digits would
        # wrap past 64 bits in $(( )), 18446744073709551617 into 1 job)
        j="${j#"${j%%[!0]*}"}"
        if [ "${#j}" -gt 6 ]; then j=0; else j=$((10#${j:-0})); fi ;;
    esac
    if [ "$j" -lt 1 ]; then
      echo "run_all: JNV_JOBS must be a whole number of 1 or more (at most 6 digits), not '$JNV_JOBS'" >&2
      exit 2
    fi
    JNV_SEC_JOBS_WHY="JNV_JOBS=$JNV_JOBS"
  fi
  JNV_SEC_JOBS="$j"
}

# _jnv_sec_expand: one run per section, or one per block when split
_jnv_sec_expand() {
  local i=0 k s
  _JJ_N=0
  while [ "$i" -lt "$_JS_N" ]; do
    k="${_JS_SHARDS[$i]}"
    [ "$JNV_SEC_JOBS" -gt 1 ] && [ "$k" -gt 1 ] || k=1
    _JS_FIRST[$i]="$_JJ_N"
    _JS_RUNS[$i]="$k"
    s=1
    while [ "$s" -le "$k" ]; do
      _JJ_SEC[$_JJ_N]="$i"
      if [ "$k" -gt 1 ]; then _JJ_SHARD[$_JJ_N]="$s/$k"; else _JJ_SHARD[$_JJ_N]=""; fi
      _JJ_COST[$_JJ_N]=$(( (${_JS_COST[$i]} + k - 1) / k ))
      _JJ_STATE[$_JJ_N]=0   # 0 waiting, 1 running, 2 done, 3 done and asks to run again alone
      _JJ_TRY[$_JJ_N]=0     # 0 the first run, 1 the run again alone
      _JJ_PID[$_JJ_N]=""
      _JJ_RC[$_JJ_N]=""
      _JJ_RC1[$_JJ_N]=""    # the status of the first run, once it has ended
      _JJ_N=$((_JJ_N + 1))
      s=$((s + 1))
    done
    i=$((i + 1))
  done
}

# _jnv_sec_order: the start order in _JJ_ORDER: print order for one at a
# time, else longest first (equal costs in print order)
_jnv_sec_order() {
  local j=0 n=0 line
  if [ "$JNV_SEC_JOBS" -eq 1 ]; then
    while [ "$j" -lt "$_JJ_N" ]; do _JJ_ORDER[$j]="$j"; j=$((j + 1)); done
    return 0
  fi
  while IFS= read -r line; do
    _JJ_ORDER[$n]="$line"
    n=$((n + 1))
  done <<EOF
$(while [ "$j" -lt "$_JJ_N" ]; do printf '%s %s\n' "${_JJ_COST[$j]}" "$j"; j=$((j + 1)); done | sort -k1,1nr -k2,2n | awk '{ print $2 }')
EOF
}

# _jnv_sec_env: the env(1) words that start a run of its own for run $1
_jnv_sec_env() {
  local j="$1"
  # (a section's run is the same whatever part of the suite it is in: JNV_SUITE_PART is the suite's alone, and so is
  # JNV_SUITE_RERUN, which would reach the fake suites of the sections spec)
  _JS_ENV=(env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_SHARD -u JNV_SECTION_QUIET -u JNV_SECTION_AGAIN -u JNV_STOP_TRACE
           -u JNV_SUITE_PART -u JNV_SUITE_RERUN -u JNV_STEP_RERUNS "TMPDIR=${JNV_RUN_ROOT%/*}" "JNV_SECTION_REC=$_JS_DIR/$j" "JNV_EXIT_MARK=$_JS_DIR/$j.exit"
           "JNV_EXIT_STATUS=$_JS_DIR/$j.rc")
  # (the run alone that a first run which passed asked for, on a runner: it runs again once if it fails, in itself)
  if [ -n "$_JS_RERUN" ] && [ "${_JJ_TRY[$j]:-0}" = 1 ] && [ "${_JJ_RC1[$j]:-}" = 0 ]; then
    _JS_ENV[${#_JS_ENV[@]}]="JNV_SECTION_AGAIN=$_JS_DIR/$j.again"
  fi
  # (the variable only for a first run with others running; the second run and JNV_JOBS=1 decide)
  if [ "$JNV_SEC_JOBS" -gt 1 ] && [ "${_JJ_TRY[$j]:-0}" = 0 ]; then
    _JS_ENV[${#_JS_ENV[@]}]="JNV_SECTION_QUIET=$_JS_DIR/$j.quiet"
  fi
  if [ -n "${_JJ_SHARD[$j]}" ]; then _JS_ENV[${#_JS_ENV[@]}]="JNV_SHARD=${_JJ_SHARD[$j]}"; fi
}

# _jnv_sec_start_bg J [OUT]: run J in the background, in a session of its own (no
# controlling terminal; setsid fails only for a process group leader, which
# a background child of this script never is), its output in J.out (OUT when
# given: the run again alone writes J.out2). Its pid goes in _JJ_PID (the stop
# also finds it through $! until then).
_jnv_sec_start_bg() {
  local j="$1" i="${_JJ_SEC[$1]}" out="${2:-$_JS_DIR/$1.out}"
  _jnv_sec_env "$j"
  ${_JS_ENV[@]+"${_JS_ENV[@]}"} perl -MPOSIX -e 'POSIX::setsid() > 0 or exit 126;
      $SIG{$_} = "DEFAULT" for qw(INT QUIT);
      $SIG{$_} = "IGNORE" for qw(TTOU TTIN);
      exec @ARGV or exit 127' "$BASH" "$_JS_SCRIPT" --section "${_JS_NAME[$i]}" \
    < /dev/null > "$out" 2>&1 &
  _JJ_PID[$j]=$!
  _JJ_STATE[$j]=1
}

# _jnv_sec_again J: run J again, alone: the first run's leftover check, exit
# mark and exit status are kept as J.try1.*, the output of the second run goes in J.out2
_jnv_sec_again() {
  local j="$1" ext
  for ext in hrc hyg exit rc; do
    [ ! -e "$_JS_DIR/$j.$ext" ] || mv -f "$_JS_DIR/$j.$ext" "$_JS_DIR/$j.try1.$ext"
  done
  _JJ_TRY[$j]=1
  _jnv_sec_start_bg "$j" "$_JS_DIR/$j.out2"
}

# _jnv_sec_status J: 0 and _JS_RC set to the exit status in J.rc when that file
# holds a line that read takes whole (its newline is there) and that is digits
# only; else 1 (no file yet, a part of one, anything else)
_jnv_sec_status() {
  local line=""
  _JS_RC=""
  IFS= read -r line 2> /dev/null < "$_JS_DIR/$1.rc" || return 1
  case "$line" in ''|*[!0-9]*) return 1 ;; esac
  _JS_RC="$line"
  return 0
}

# _jnv_sec_parents PID...: the pids of PID... whose parent is this script
# (_JS_ME), one per line, from one ps of the whole process table (the listing
# the stop makes, with the signals ignored); 1 and nothing printed when the
# listing does not hold this script's own line: a ps that failed, came back
# empty or cut off decides nothing.
_jnv_sec_parents() {
  local ids="," p out line seen=0 kids="" nl=$'\n'
  [ -n "${_JS_ME:-}" ] || return 1
  for p in "$@"; do ids="$ids$p,"; done
  out="$(trap '' INT TERM HUP QUIT; ps -A -o ppid=,pid= 2>/dev/null)"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    set -f; set -- $line; set +f
    [ "$#" -ge 2 ] || continue
    [ "$2" != "$_JS_ME" ] || seen=1
    [ "$1" != "$_JS_ME" ] || case "$ids" in *",$2,"*) kids="$kids$2$nl" ;; esac
  done <<EOF
$out
EOF
  [ "$seen" = 1 ] || return 1
  printf '%s' "$kids"
}

# _jnv_sec_ended J WHY: run J has ended: its status is the one in J.rc when WHY
# is status, else bash's for the pid; a first run that ended 0 after writing why
# it could not decide asks to be run again alone, and so does one that failed
# when failed runs are run again (_JS_RERUN)
_jnv_sec_ended() {
  local j="$1"
  if [ "$2" = status ]; then
    _JJ_RC[$j]="$_JS_RC"
  else
    wait "${_JJ_PID[$j]}" 2>/dev/null
    _JJ_RC[$j]=$?
  fi
  _JJ_STATE[$j]=2
  if [ "${_JJ_TRY[$j]}" = 0 ]; then
    _JJ_RC1[$j]="${_JJ_RC[$j]}"
    if [ "${_JJ_RC[$j]}" = 0 ] && [ -s "$_JS_DIR/$j.quiet" ]; then
      _JJ_STATE[$j]=3
    elif [ "${_JJ_RC[$j]}" != 0 ] && [ -n "$_JS_RERUN" ]; then
      _JJ_STATE[$j]=3
    fi
  fi
}

# _jnv_sec_rc I: the status of section I, the first failed run's in block
# order, or 0
_jnv_sec_rc() {
  local j="${_JS_FIRST[$1]}" end=$(( ${_JS_FIRST[$1]} + ${_JS_RUNS[$1]} ))
  while [ "$j" -lt "$end" ]; do
    [ "${_JJ_RC[$j]}" = 0 ] || { printf '%s\n' "${_JJ_RC[$j]}"; return 0; }
    j=$((j + 1))
  done
  printf '0\n'
}

_jnv_sec_done() {
  local j="${_JS_FIRST[$1]}" end=$(( ${_JS_FIRST[$1]} + ${_JS_RUNS[$1]} ))
  while [ "$j" -lt "$end" ]; do
    [ "${_JJ_STATE[$j]}" = 2 ] || return 1
    j=$((j + 1))
  done
  return 0
}

_JS_LASTGROUP=""
_jnv_sec_header() {
  local g="${_JS_GROUP[$1]}" h
  [ "$g" != "$_JS_LASTGROUP" ] || return 0
  _JS_LASTGROUP="$g"
  eval "h=\"\${_JS_HEAD_$g:-}\""
  if [ -n "$h" ]; then echo; echo "$h"; fi
}

jnv_sec_run() {
  local donefn="$2" j i running=0 next=0 psec=0 why held pids kids pcheck line fell again
  _JS_SCRIPT="$1"
  _JS_DIR="$JNV_RUN_ROOT/sections"
  mkdir -p "$_JS_DIR" || return 1
  # (with JNV_SUITE_RERUN=1, a GitHub runner's suite, a failed first run is run again alone: beside others after
  # every other run, one at a time right after it; the second run decides)
  _JS_RERUN=""
  _JS_RERUNS=()
  [ "${JNV_SUITE_RERUN:-}" != 1 ] || _JS_RERUN=1
  _jnv_sec_expand
  _jnv_sec_order
  if [ "$JNV_SEC_JOBS" -eq 1 ]; then
    j=0
    while [ "$j" -lt "$_JJ_N" ]; do
      i="${_JJ_SEC[$j]}"
      _jnv_sec_header "$i"
      _jnv_sec_env "$j"
      ${_JS_ENV[@]+"${_JS_ENV[@]}"} "$BASH" "$_JS_SCRIPT" --section "${_JS_NAME[$i]}"
      _JJ_RC[$j]=$?
      if [ "${_JJ_RC[$j]}" != 0 ] && [ -n "$_JS_RERUN" ]; then
        # one at a time on a runner: a section that failed runs once more right away, and that run decides
        echo "run_all: ${_JS_NAME[$i]} is run again: it failed (rc=${_JJ_RC[$j]})"
        _jnv_sec_env "$j"
        ${_JS_ENV[@]+"${_JS_ENV[@]}"} "$BASH" "$_JS_SCRIPT" --section "${_JS_NAME[$i]}"
        _JJ_RC[$j]=$?
        if [ "${_JJ_RC[$j]}" = 0 ]; then
          _JS_RERUNS[${#_JS_RERUNS[@]}]="FLAKY: ${_JS_NAME[$i]} failed and passed when run again"
        else
          _JS_RERUNS[${#_JS_RERUNS[@]}]="FAIL: ${_JS_NAME[$i]} failed and again when run again"
        fi
      fi
      _JJ_STATE[$j]=2
      "$donefn" "${_JS_NAME[$i]}" "${_JJ_RC[$j]}"
      j=$((j + 1))
    done
    return 0
  fi
  jnv_on_exit _jnv_sec_stop
  _jnv_my_pid && _JS_ME="$_JNV_MY_PID" || _JS_ME=""
  pcheck=$SECONDS
  while [ "$psec" -lt "$_JS_N" ]; do
    j=0
    held=""
    while [ "$j" -lt "$_JJ_N" ]; do
      if [ "${_JJ_STATE[$j]}" = 1 ]; then
        why=""
        if _jnv_sec_status "$j"; then
          why=status
        elif ! kill -0 "${_JJ_PID[$j]}" 2>/dev/null; then
          # (the status is the last thing the run's shell writes, so it can come after the pid is gone: one more look)
          if _jnv_sec_status "$j"; then why=status; else why=gone; fi
        else
          held="$held $j"
        fi
        if [ -n "$why" ]; then
          _jnv_sec_ended "$j" "$why"
          running=$((running - 1))
        fi
      fi
      j=$((j + 1))
    done
    # every 5 s: of the runs with no status that answer the pid test, those that are not this script's children are not its
    # runs (a pid that something else holds): taken as ended, with bash's status for the pid
    if [ -z "$held" ]; then
      pcheck=$SECONDS
    elif [ $((SECONDS - pcheck)) -ge 5 ]; then
      pcheck=$SECONDS
      pids=""
      for j in $held; do pids="$pids ${_JJ_PID[$j]}"; done
      # (the listing is a background job that the shell waits for with wait, which a caught signal ends at once: a signal that
      # comes while the listing runs starts the stop now, not when a ps that a loaded machine is slow to start returns)
      # shellcheck disable=SC2086
      _jnv_sec_parents $pids > "$_JS_DIR/parents" 2>/dev/null &
      if wait "$!" 2>/dev/null; then
        kids=" "
        while IFS= read -r line; do kids="$kids$line "; done 2>/dev/null < "$_JS_DIR/parents"
        for j in $held; do
          case "$kids" in
            *" ${_JJ_PID[$j]} "*) ;;
            *) _jnv_sec_ended "$j" wait; running=$((running - 1)) ;;
          esac
        done
      fi
    fi
    while [ "$running" -lt "$JNV_SEC_JOBS" ] && [ "$next" -lt "$_JJ_N" ]; do
      _jnv_sec_start_bg "${_JJ_ORDER[$next]}"
      next=$((next + 1))
      running=$((running + 1))
    done
    # every other run has ended: the first run that asked, in print order, runs again, alone
    if [ "$next" -ge "$_JJ_N" ] && [ "$running" -eq 0 ]; then
      j=0
      while [ "$j" -lt "$_JJ_N" ]; do
        if [ "${_JJ_STATE[$j]}" = 3 ]; then
          _jnv_sec_again "$j"
          running=1
          break
        fi
        j=$((j + 1))
      done
    fi
    while [ "$psec" -lt "$_JS_N" ] && _jnv_sec_done "$psec"; do
      _jnv_sec_header "$psec"
      # (before the output, so that a signal that comes while it is printed
      # does not have the stop print its "test env: " lines a second time)
      _JS_PRINTED[$psec]=1
      j="${_JS_FIRST[$psec]}"
      # (flaky when every run of the section that failed beside the others passed alone, fail when one failed again;
      # again: the same for a run alone that the section asked for, failed and ran once more in itself)
      fell=""
      again=""
      while [ "$j" -lt "$(( ${_JS_FIRST[$psec]} + ${_JS_RUNS[$psec]} ))" ]; do
        cat "$_JS_DIR/$j.out"
        if [ "${_JJ_TRY[$j]:-0}" = 1 ]; then
          _jnv_sec_labelv "$j"
          [ -z "$(tail -c 1 "$_JS_DIR/$j.out")" ] || echo
          if [ "${_JJ_RC1[$j]:-0}" != 0 ]; then
            echo "run_all: $_JS_LABEL is run again alone: it failed beside other sections (rc=${_JJ_RC1[$j]})"
            if [ "${_JJ_RC[$j]}" = 0 ]; then fell="${fell:-flaky}"; else fell=fail; fi
          else
            IFS= read -r why < "$_JS_DIR/$j.quiet" || :
            echo "run_all: $_JS_LABEL is run again alone: $why"
          fi
          cat "$_JS_DIR/$j.out2"
          if [ -s "$_JS_DIR/$j.again" ]; then
            IFS= read -r why < "$_JS_DIR/$j.again" || :
            if [ "$why" = flaky ]; then again="${again:-flaky}"; else again=fail; fi
          fi
        fi
        j=$((j + 1))
      done
      "$donefn" "${_JS_NAME[$psec]}" "$(_jnv_sec_rc "$psec")"
      case "$fell" in
        flaky) _JS_RERUNS[${#_JS_RERUNS[@]}]="FLAKY: ${_JS_NAME[$psec]} failed beside other sections and passed alone" ;;
        fail) _JS_RERUNS[${#_JS_RERUNS[@]}]="FAIL: ${_JS_NAME[$psec]} failed beside other sections and again alone" ;;
      esac
      case "$again" in
        flaky) _JS_RERUNS[${#_JS_RERUNS[@]}]="FLAKY: ${_JS_NAME[$psec]} failed and passed when run again" ;;
        fail) _JS_RERUNS[${#_JS_RERUNS[@]}]="FAIL: ${_JS_NAME[$psec]} failed and again when run again" ;;
      esac
      psec=$((psec + 1))
    done
    [ "$psec" -lt "$_JS_N" ] && sleep 0.2
  done
  return 0
}

# jnv_sec_rerun_lines: the FLAKY and FAIL lines of the sections whose failed runs ran again alone, for the summary
jnv_sec_rerun_lines() {
  local s
  [ -z "${JNV_STEP_RERUNS:-}" ] || [ ! -s "$JNV_STEP_RERUNS" ] || sed 's/^/    /' "$JNV_STEP_RERUNS"
  for s in ${_JS_RERUNS[@]+"${_JS_RERUNS[@]}"}; do echo "    $s"; done
}

# _jnv_sec_label J: the name of run J, with its block when split
_jnv_sec_label() {
  local i="${_JJ_SEC[$1]}"
  if [ -n "${_JJ_SHARD[$1]}" ]; then
    printf '%s [%s]\n' "${_JS_NAME[$i]}" "${_JJ_SHARD[$1]}"
  else
    printf '%s\n' "${_JS_NAME[$i]}"
  fi
}

# _jnv_sec_labelv J: _JS_LABEL is what _jnv_sec_label J prints, with no process
# started (the stop's tail counts the processes it starts)
_jnv_sec_labelv() {
  local i="${_JJ_SEC[$1]}"
  if [ -n "${_JJ_SHARD[$1]}" ]; then
    _JS_LABEL="${_JS_NAME[$i]} [${_JJ_SHARD[$1]}]"
  else
    _JS_LABEL="${_JS_NAME[$i]}"
  fi
}

jnv_sec_hygiene() {
  local j=0 bad=0 hrc
  while [ "$j" -lt "$_JJ_N" ]; do
    if [ "${_JJ_STATE[$j]}" = 2 ]; then
      # a section run again alone: the first run's leftover check first (its own status is the second run's to decide:
      # it ended 0 and asked, or failed beside other sections; its leftover check is never run again)
      if [ "${_JJ_TRY[$j]:-0}" = 1 ]; then
        hrc="$(cat "$_JS_DIR/$j.try1.hrc" 2>/dev/null)"
        if [ -z "$hrc" ]; then
          echo "$(_jnv_sec_label "$j") (first run): its run ended before its leftover check (rc=${_JJ_RC1[$j]:-0})"
          bad=1
        elif [ "$hrc" != 0 ] || [ -s "$_JS_DIR/$j.try1.hyg" ]; then
          echo "$(_jnv_sec_label "$j") (first run):"
          cat "$_JS_DIR/$j.try1.hyg"
          [ "$hrc" = 0 ] || bad=1
        fi
      fi
      hrc="$(cat "$_JS_DIR/$j.hrc" 2>/dev/null)"
      if [ -z "$hrc" ]; then
        echo "$(_jnv_sec_label "$j"): its run ended before its leftover check (rc=${_JJ_RC[$j]})"
        bad=1
      elif [ "$hrc" != 0 ] || [ -s "$_JS_DIR/$j.hyg" ]; then
        echo "$(_jnv_sec_label "$j"):"
        cat "$_JS_DIR/$j.hyg"
        [ "$hrc" = 0 ] || bad=1
      fi
    fi
    j=$((j + 1))
  done
  return "$bad"
}

# _jnv_sec_check: the leftover check of this run (what run_all's last
# section does for the whole run): a stop that had to kill (the leaks file),
# a run process still running or a kernel connection file left in one of
# the run's places for them (tests/lib/suite/connfiles_left.py) fails it
_jnv_sec_check() {
  local bad=0
  if [ -s "$JNV_RUN_ROOT/leaks" ]; then
    echo "processes a test left running (its cleanup stopped them):"
    cat "$JNV_RUN_ROOT/leaks"
    bad=1
  fi
  python3 -I "$JNV_REPO/tests/lib/suite/run_procs.py" scan --grace 15 --kill </dev/null || bad=1
  python3 -I "$JNV_REPO/tests/lib/suite/connfiles_left.py" </dev/null || bad=1
  return "$bad"
}

jnv_sec_child() {
  local name="${1:-}" rec="${JNV_SECTION_REC:-}" again="${JNV_SECTION_AGAIN:-}" i=0 rc
  unset JNV_SECTION_REC JNV_SECTION_AGAIN
  # (only with the runner's JNV_SECTION_REC, as JNV_SECTION_QUIET)
  [ -n "$rec" ] || again=""
  # (a JNV_SECTION_QUIET comes only with the runner's JNV_SECTION_REC: by
  # hand, one exported in the caller's shell asks no runner for anything)
  [ -n "$rec" ] || unset JNV_SECTION_QUIET
  while [ "$i" -lt "$_JS_N" ] && [ "${_JS_NAME[$i]}" != "$name" ]; do i=$((i + 1)); done
  if [ "$i" -ge "$_JS_N" ]; then
    echo "run_all: no section named '$name' (bash tests/run_all.sh --list)" >&2
    exit 2
  fi
  eval "${_JS_CMD[$i]}"
  rc=$?
  # JNV_SECTION_AGAIN=FILE (the runner gives it on a GitHub runner to a run alone that the section asked for itself,
  # its first run having passed and asked): a run that fails is run once more right away, alone as it already is,
  # in a subshell, and that run decides; FILE gets "flaky" or "fail" for the summary's line
  if [ "$rc" != 0 ] && [ -n "$again" ]; then
    echo "run_all: $name is run again: it failed alone (rc=$rc)"
    ( eval "${_JS_CMD[$i]}" )
    rc=$?
    if [ "$rc" = 0 ]; then echo flaky > "$again"; else echo fail > "$again"; fi
  fi
  if [ -n "$rec" ]; then
    { _jnv_sec_check; echo "$?" > "$rec.hrc.part"; } > "$rec.hyg" 2>&1
    mv -f "$rec.hrc.part" "$rec.hrc"
  else
    if ! _jnv_sec_check; then
      echo "leftover check of this run: FAILED (above)"
      [ "$rc" -ne 0 ] || rc=1
    fi
  fi
  exit "$rc"
}

# _jnv_sec_tr EVENT [ARGS]: with JNV_STOP_TRACE=FILE, "stoptrace EVENT [ARGS] S"
# (S is $SECONDS) is appended to FILE; nothing otherwise, and no process in
# either case (a builtin, with the stderr of a failed write kept from the
# stop's output)
_jnv_sec_tr() {
  [ -n "${JNV_STOP_TRACE:-}" ] || return 0
  printf 'stoptrace %s %s\n' "$*" "$SECONDS" 2>/dev/null >> "$JNV_STOP_TRACE" || :
}

# the exit hook (runs in a subshell of its own; it sees the arrays as they
# were): stop every run still going, by pid, the way tests/run_concurrent.sh
# stops its copies
_jnv_sec_stop() {
  local j=0 last want me roots frozen new n snap pids p t active ending alive forest late snap2 r line endnow fl grp msg
  # This script's stderr can be a pipe whose reader ended with the stop
  # (`2>&1 | tee log`, then Ctrl-C ends both): a message to it must fail, not
  # end this hook with SIGPIPE before it stopped anything, which leaves
  # the runs to the suite's own cleanup (TERM, then KILL 3 s later, in the
  # middle of each run's own exit).
  trap '' PIPE
  # A signal to this hook is ignored from the start, not only once it has
  # stopped the runs: closing a terminal sends HUP to the suite's process
  # group (the hook is in it) and the terminal's shell sends it once more, so
  # a second signal arrives within milliseconds, while the hook lists the
  # runs. In its default action it ends the hook there, before it announced
  # or stopped anything, and every run goes on as an orphan (seen: 17 section
  # runs, with their tmux servers, nvims and kernels, ran to their end with
  # the suite gone). For the waits below they are caught, not ignored (a flag
  # ends the wait, see there), so that a second signal never skips the KILL.
  trap '' INT TERM HUP QUIT
  # The runs still going: the recorded ones, and $!, the one started last,
  # since this hook can come right after a run started and before its pid
  # was recorded ($! is unbound under set -u before the first run). Of
  # those, the ones that are still this script's children and not zombies:
  # the parent tells a run from a process that got its pid later. This
  # hook's own subshell is a child of this script too, and a pid that came
  # round again (that of a run that has ended) could name it: it is left
  # out, as a stop that took it would stop (STOP) itself and hang the suite.
  case $- in *u*) set +u; last="$!"; set -u ;; *) last="$!" ;; esac
  want=" $last "
  while [ "$j" -lt "$_JJ_N" ]; do
    [ "${_JJ_STATE[$j]}" != 1 ] || want="$want${_JJ_PID[$j]} "
    j=$((j + 1))
  done
  me=""
  if _jnv_my_pid; then me="$_JNV_MY_PID"; fi
  roots="$(ps -A -o pid=,ppid=,stat= | awk -v p="$$" -v me="$me" -v want="$want" \
    '$2 == p && $1 != me && $3 !~ /^Z/ && index(want, " " $1 " ") { printf " %s", $1 }')"
  [ -n "$roots" ] || { _jnv_sec_said; return 0; }
  echo "run_all: stopping the sections still running (each one's exit hook removes its run)" >&2
  _jnv_sec_tr me "$me"
  # The tree is taken with the runs stopped (STOP), so that none of it
  # starts a process between the listing and the TERM: a shell the TERM has
  # not reached yet goes on to its next command, which then no TERM
  # reaches, and the shell's own trap runs only once that command returns
  # (an undo screen block that started as a stop began ran on for 33 s; one
  # level down, an nvim in a command substitution would be left running).
  # The shells first, then what runs under them, until a listing finds
  # nothing new; then TERM to all of them, and they go on (CONT). A signal
  # to this hook meanwhile is ignored (above), so that none is left stopped.
  # shellcheck disable=SC2086
  kill -STOP $roots 2>/dev/null
  # A run whose shell has begun its own exit is left to finish it: its exit
  # mark (JNV_EXIT_MARK, the first thing its exit does, before a hook or its
  # cleanup forks anything) exists. A TERM to its hooks or to the cleanup of
  # its run cuts the removal of its run dir short (a Ctrl-C or a TERM lands
  # at such a moment whenever one of many runs is finishing); the cleanup
  # already stops every process of its run. The marks are read now, with the
  # runs stopped: a root counted active cannot begin its exit before its TERM,
  # and one that began it just before the STOP has forked nothing yet, so
  # what its hooks and cleanup start comes after the snapshot below. Such a
  # run goes on at once (CONT) and is waited for with the other shells, and
  # is never frozen, listed, sent TERM or sent KILL.
  active=""
  ending=""
  for p in $roots; do
    if _jnv_sec_ending "$p"; then ending="$ending $p"; else active="$active $p"; fi
  done
  # shellcheck disable=SC2086
  [ -z "$ending" ] || kill -CONT $ending 2>/dev/null
  frozen="$active "
  snap=""
  if [ -n "$active" ]; then
    n=0
    while [ "$n" -lt 20 ]; do
      new=""
      _jnv_sec_tr list tree
      # shellcheck disable=SC2086
      for p in $(jnv_proc_tree $active); do
        case "$frozen" in *" $p "*) ;; *) new="$new $p" ;; esac
      done
      [ -n "$new" ] || break
      # shellcheck disable=SC2086
      kill -STOP $new 2>/dev/null
      frozen="$frozen$new "
      n=$((n + 1))
    done
    _jnv_sec_tr list starts
    # shellcheck disable=SC2086
    snap="$(jnv_proc_starts $frozen)"
    _JS_SNAP="$snap"
    # The groups of what is frozen, taken now with all of it stopped: a process
    # that ends on its TERM can leave one its handler started in its group,
    # with no parent in the run, and the final pass (below) finds it by the
    # group. Only a group that a frozen process leads is kept: a run is the
    # leader of a session and of the group of its own (_jnv_sec_start_bg), and
    # so is what a process of the run put in a session of its own, while a
    # frozen process that is in another's group (a stop called in a shell that
    # started it as a plain child, as the spec's cases do) says nothing of who
    # else is in that group. (A calm stop takes this listing and the final
    # pass's, no more.)
    fl=""
    for p in $frozen; do fl="$fl,$p"; done
    _jnv_sec_tr list groups
    grp="$(trap '' INT TERM HUP QUIT; ps -o pid=,pgid= -p "${fl#,}" 2>/dev/null)"
    _JS_GRP=""
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      # shellcheck disable=SC2086
      set -f; set -- $line; set +f
      case "$frozen" in *" $2 "*) _JS_GRP="$_JS_GRP$1 $2"$'\n' ;; esac
    done <<EOF
$grp
EOF
    # shellcheck disable=SC2086
    kill -TERM $frozen 2>/dev/null
    # shellcheck disable=SC2086
    kill -CONT $frozen 2>/dev/null
  fi
  # A second Ctrl-C, or the HUP of a terminal that is closed after the first,
  # arrives while the hook waits. In their default action they would end the
  # hook there, before its KILL, and what ignores TERM (an nvim inside
  # vim.fn.system()) would run on with its section's shell. Caught into a
  # flag, they only end the waits: the KILL still goes to what is left.
  _JS_SIG=""
  trap '_JS_SIG=1' INT TERM HUP QUIT
  # (What the waits start is immune to these signals: a Ctrl-C or a hangup
  # reaches every process of the group, and a poll whose listing is killed
  # by it reads as "nothing is left running", which skips the KILL; a bash
  # 3.2 whose foreground child dies of SIGINT also ends itself, the flag
  # unread. So a poll starts with the signals ignored, and the sleep runs as
  # a background job, which ignores INT and QUIT too, that the shell waits
  # for with `wait`, which a caught signal ends at once. A bash 3.2 runs no
  # INT trap in a hook that was started from the INT trap of its parent shell
  # and cannot trap a signal it inherited as ignored (HUP), so there a second
  # signal is lost and the KILL goes after its 3 s as without it.)
  # Every process of the tree gets 3 s to end (a wall-clock deadline, 3 to
  # 4 s), as tests/lib/suite/run_procs.py gives a TERM; one still there then is
  # stuck, and gets KILL. An nvim
  # that a TERM reaches inside vim.fn.system() never ends: its exit path
  # waits for that call's child, which the call releases only once it gets
  # control back. Such a process holds its section's shell when it is that
  # shell's command (the shell's TERM trap runs once the command returns);
  # inside a command substitution it does not (the shell ends, its run is
  # removed and the process is left, holding no file of a run), so the wait
  # is for the whole tree, not for the shells alone. The shells themselves
  # are never sent KILL: each one's exit hook cleans up its run.
  if [ -n "$active" ]; then
    _jnv_sec_tr term
    _jnv_sec_wait_snap "$snap" 3 snap
    pids=""
    for p in $_JS_LEFT; do
      case " $roots " in *" $p "*) ;; *) pids="$pids $p" ;; esac
    done
    if [ -n "$pids" ]; then
      if [ -n "$_JS_SIG" ]; then
        msg="run_all: another signal came, sent KILL to what still ran"
      else
        msg="run_all: still running 3 s after TERM, sent KILL"
      fi
      _jnv_sec_kill_tree "$pids" "$msg"
    fi
  fi
  # The late sweep. Whatever made the freeze miss a process (a fork in progress
  # when its parent was stopped: on macOS a stopped process shows state T at
  # once while a fork it is in finishes later, and at a load of 100 a fork
  # takes seconds), it is under a shell that still runs, since that shell
  # waits for it, and after the TERM and CONT a shell waiting for its
  # foreground command forks nothing, so one listing now finds it. Of the
  # processes under the roots that still run, the ones left are those that are
  # not a root, were not frozen, and whose root has not begun its own exit
  # (asked after the listing, so that a run that began it meanwhile is seen as
  # ending: its hooks and cleanup started these). They get TERM, 3 s, then
  # KILL, as the first wave did. A calm stop, where every shell ended within
  # the first wait, takes no listing.
  alive=""
  for p in $roots; do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
  if [ -n "$alive" ]; then
    _jnv_sec_tr list forest
    # shellcheck disable=SC2086
    forest="$(trap '' INT TERM HUP QUIT; jnv_proc_forest $alive)"
    # Which of the roots are in their own exit is asked now, after the listing:
    # whatever an exit started is in the listing only if it was started before
    # it, and its mark was written before that, so a run whose exit started
    # something that the listing shows is seen as ending here, also one that
    # began its exit after the first TERM (a run that only $! names included).
    endnow=" "
    for p in $alive; do
      if _jnv_sec_ending "$p"; then endnow="$endnow$p "; fi
    done
    late=""
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      r="${line%% *}"
      p="${line##* }"
      [ "$p" != "$r" ] || continue
      case "$frozen" in *" $p "*) continue ;; esac
      case "$endnow" in *" $r "*) continue ;; esac
      late="$late $p"
    done <<EOF
$forest
EOF
    if [ -n "$late" ]; then
      _jnv_sec_tr list starts
      # shellcheck disable=SC2086
      snap2="$(trap '' INT TERM HUP QUIT; jnv_proc_starts $late)"
      # shellcheck disable=SC2086
      kill -TERM $late 2>/dev/null
      echo "run_all: found under the section runs after their TERM, sent TERM:$late" >&2
      _jnv_sec_tr late
      _jnv_sec_wait_snap "$snap2" 3 late || :
      pids=""
      for p in $_JS_LEFT; do pids="$pids $p"; done
      if [ -n "$pids" ]; then
        if [ -n "$_JS_SIG" ]; then
          msg="run_all: another signal came, sent KILL to what still ran"
        else
          msg="run_all: still running 3 s after TERM, sent KILL"
        fi
        _jnv_sec_kill_tree "$pids" "$msg"
      fi
    fi
  fi
  if [ -z "$_JS_SIG" ]; then _jnv_sec_tr roots; fi
  _jnv_sec_mf_secs 30
  if [ -z "$_JS_SIG" ] && _jnv_sec_wait_roots "$roots" "$_JS_MF"; then
    _jnv_sec_tail "$roots"
    _jnv_sec_tr end
    return 0
  fi
  t=""
  for p in $roots; do kill -0 "$p" 2>/dev/null && t="$t $p"; done
  if [ -n "$_JS_SIG" ]; then
    echo "run_all: another signal came, not waiting for the section runs any longer (each removes its run when it ends):$t" >&2
  else
    echo "run_all: section runs still going after $((_JS_MF + 3)) s (each removes its run when it ends):$t" >&2
  fi
  _jnv_sec_tail "$roots"
  _jnv_sec_tr end
  return 0
}

# The text of the perl that prints the report (_jnv_sec_report alone, or
# _jnv_sec_tail in the same process as its last listing): jnv_report(HANDLE)
# takes its arguments from @ARGV: the number of runs, each one's label, output
# file and how it ended (stopped, asked, or failed: a first run that failed
# beside other sections and waited to run again alone), then the output files
# whose "test env: " lines are passed on. The last ten lines that are not "test env: "
# lines, as bytes (a NUL byte is text to this), with the control characters,
# escape sequences included, dropped: a run's output is text to this, never a
# command for the user's terminal. Then the "test env: " lines as they are.
_JS_REPORT_PL='
sub jnv_report {
  my $o = shift;
  my $n = shift @ARGV;
  for (1 .. $n) {
    my ($label, $path, $how) = splice(@ARGV, 0, 3);
    my @last;
    if (open(my $f, "<", $path)) {
      binmode $f;
      while (my $l = <$f>) {
        next if $l =~ /^test env: /;
        push @last, $l;
        shift @last if @last > 10;
      }
      close $f;
    }
    if ($how eq "asked") {
      print $o "run_all: $label had asked to run again alone and was not run again; the last lines of its first run:\n";
    } elsif ($how eq "failed") {
      print $o "run_all: $label had failed beside other sections and was not run again alone; the last lines of its first run:\n";
    } else {
      print $o "run_all: $label was stopped; the last lines it printed:\n";
    }
    for my $l (@last) { chomp $l; $l =~ tr/\0-\10\13-\37\177//d; print $o "    $l\n"; }
  }
  for my $path (@ARGV) {
    open(my $f, "<", $path) or next;
    binmode $f;
    while (my $l = <$f>) {
      next unless $l =~ /^test env: /;
      print $o $l;
      print $o "\n" unless $l =~ /\n\z/;
    }
    close $f;
  }
}
'

# _jnv_sec_report_args: in _JS_RN, _JS_RA and _JS_RS, what _JS_REPORT_PL is
# given for every run the stop took (its output file is there and its section is
# not done): its label, the file and how it ended, and the output files whose
# "test env: " lines are passed on. A first run that had asked to run again
# alone and waited for it (state 3) had ended, so it is named as one that
# asked (or, when it had failed, as one that failed beside other sections)
# and was not run again (the lines of "test env: " are not repeated,
# _jnv_sec_said passes those on at the start of the line).
_jnv_sec_report_args() {
  local j=0 i
  _JS_RN=0
  _JS_RA=()
  _JS_RS=()
  while [ "$j" -lt "$_JJ_N" ]; do
    if [ -f "$_JS_DIR/$j.out" ]; then
      if [ "${_JJ_STATE[$j]:-}" != 2 ]; then
        _jnv_sec_labelv "$j"
        _JS_RA[${#_JS_RA[@]}]="$_JS_LABEL"
        # (a run going again alone: its own output, the second one; a first
        # run that asked to run again alone and waits for it has ended, and
        # nothing of it was stopped: it is named as one that asked)
        if [ "${_JJ_TRY[$j]:-0}" = 1 ]; then
          _JS_RA[${#_JS_RA[@]}]="$_JS_DIR/$j.out2"
          _JS_RA[${#_JS_RA[@]}]=stopped
        elif [ "${_JJ_STATE[$j]:-}" = 3 ]; then
          _JS_RA[${#_JS_RA[@]}]="$_JS_DIR/$j.out"
          if [ "${_JJ_RC1[$j]:-0}" != 0 ]; then _JS_RA[${#_JS_RA[@]}]=failed; else _JS_RA[${#_JS_RA[@]}]=asked; fi
        else
          _JS_RA[${#_JS_RA[@]}]="$_JS_DIR/$j.out"
          _JS_RA[${#_JS_RA[@]}]=stopped
        fi
        _JS_RN=$((_JS_RN + 1))
      fi
      i="${_JJ_SEC[$j]:-}"
      if [ -z "$i" ] || [ -z "${_JS_PRINTED[$i]:-}" ]; then
        _JS_RS[${#_JS_RS[@]}]="$_JS_DIR/$j.out"
        [ "${_JJ_TRY[$j]:-0}" != 1 ] || _JS_RS[${#_JS_RS[@]}]="$_JS_DIR/$j.out2"
      fi
    fi
    j=$((j + 1))
  done
}

# _jnv_sec_report: after the stop's waits, on stderr, for every run the stop
# took (its output file is there and its section is not done): its name, and
# the last lines it printed, indented (see _jnv_sec_report_args); the
# "test env: " lines of the runs, as they are. The suite's own output holds
# nothing of a run that was not done, and its run dir goes with the hooks, so a
# cancelled or timed out suite would show nothing of where it was. The stop
# itself prints it in the process of its last listing (_jnv_sec_tail), unless
# that found something to stop; this is the report alone.
_jnv_sec_report() {
  # A second Ctrl-C, or the hangup of a terminal that is closed after the
  # first, arrives while this prints (they reach the whole group). The hook
  # catches them (a flag, for the waits above); a child does not inherit a
  # caught signal, so the perl below would start with INT, TERM, HUP and QUIT at
  # their defaults and die with the first run's lines printed and the others
  # not. Nothing after this reads the flag, so they are ignored from here on,
  # and the perl inherits that, as the polls' programs do.
  trap '' INT TERM HUP QUIT
  _jnv_sec_tr report
  _jnv_sec_report_args
  # One perl for every run, the "test env: " lines too (the tail of a stop is
  # the processes it starts, and a loaded machine makes each one take seconds: a
  # pipeline of four per run kept a stop of four runs 10 s and more past its
  # last wait at a load of 100, of sixteen runs far longer).
  if [ "${#_JS_RA[@]}" -gt 0 ] || [ "${#_JS_RS[@]}" -gt 0 ]; then
    perl -e "${_JS_REPORT_PL}jnv_report(\\*STDERR);" "$_JS_RN" ${_JS_RA[@]+"${_JS_RA[@]}"} ${_JS_RS[@]+"${_JS_RS[@]}"} >&2 || :
  fi
}

# _jnv_sec_said: the lines that start with "test env: " (a run says so when
# it could not remove its run dir) in the output of every run whose section
# the suite has not printed (both outputs of a run started again alone), on
# stderr. The output of a stopped run is
# printed by nothing, and the suite's own run, with the files it is in, goes
# when the hooks are done, so this is the only way they reach the user.
_jnv_sec_said() {
  local j=0 i files=()
  while [ "$j" -lt "$_JJ_N" ]; do
    i="${_JJ_SEC[$j]:-}"
    if [ -f "$_JS_DIR/$j.out" ] && { [ -z "$i" ] || [ -z "${_JS_PRINTED[$i]:-}" ]; }; then
      files[${#files[@]}]="$_JS_DIR/$j.out"
      # (a run started again alone said it in its own output, the second one)
      if [ "${_JJ_TRY[$j]:-0}" = 1 ] && [ -f "$_JS_DIR/$j.out2" ]; then
        files[${#files[@]}]="$_JS_DIR/$j.out2"
      fi
    fi
    j=$((j + 1))
  done
  # (one grep for every run; -a: a run whose output holds a NUL byte is still
  # text to this; -h: no file names, as with one file)
  if [ "${#files[@]}" -gt 0 ]; then grep -a -h '^test env: ' ${files[@]+"${files[@]}"} >&2 || :; fi
  return 0
}

# _jnv_sec_ending PID: PID is the pid of a run that is still going and has
# begun its own exit: its exit mark, $_JS_DIR/<run>.exit (JNV_EXIT_MARK, which
# _jnv_sec_env gives the run; tests/lib/suite/test_env.sh writes the shell's pid
# there as the first thing its exit does), exists. A run is found by its
# recorded pid (state 1) or, when a signal came in the instant between the "&"
# that started it and the recording of its pid (only $! names it, in the
# stop's copy of the state: the run is still waiting there and stays so for the
# whole stop), by the pid in the mark of a run that is still waiting, or of one
# whose second run, alone, was being started (state 3 with _JJ_TRY 1: the
# mark of its first run is J.try1.exit by then, so J.exit is the second's). That run
# is not in its exit when the stop begins (it has only just been started), but
# it is after the stop's TERM like every other, and what its exit starts must
# be left to finish as much as any other run's. Builtins only: the stop asks
# it of every root while they are stopped, and of every root that still runs
# after its first wait. 1 for any other pid, and 1 when _JS_DIR is empty, as
# in a stop called outside a suite.
_jnv_sec_ending() {
  local j=0 got
  [ -n "$_JS_DIR" ] || return 1
  while [ "$j" -lt "$_JJ_N" ]; do
    if [ "${_JJ_STATE[$j]:-}" = 1 ] && [ "${_JJ_PID[$j]:-}" = "$1" ]; then
      [ -e "$_JS_DIR/$j.exit" ]
      return $?
    fi
    j=$((j + 1))
  done
  j=0
  while [ "$j" -lt "$_JJ_N" ]; do
    if { [ "${_JJ_STATE[$j]:-0}" = 0 ] || { [ "${_JJ_STATE[$j]}" = 3 ] && [ "${_JJ_TRY[$j]:-0}" = 1 ]; }; } \
        && [ -s "$_JS_DIR/$j.exit" ]; then
      got=""
      IFS= read -r got 2> /dev/null < "$_JS_DIR/$j.exit" || :
      [ "$got" != "$1" ] || return 0
    fi
    j=$((j + 1))
  done
  return 1
}

# _jnv_sec_running "SNAP": the pids of SNAP ("pid start" lines) that still
# run as they did then (same pid, same start)
_jnv_sec_running() {
  local snap="$1" line pids="" now hay nl=$'\n'
  while IFS= read -r line; do
    [ -z "$line" ] || pids="$pids,${line%% *}"
  done <<EOF
$snap
EOF
  [ -n "$pids" ] || return 0
  # (one ps; the rest is bash: the tail of a stop and its polls count the
  # processes they start, and a loaded machine makes each one take seconds)
  _jnv_sec_tr list running
  now="$(trap '' INT TERM HUP QUIT; LC_ALL=C TZ=UTC0 ps -o pid=,lstart= -p "${pids#,}" 2>/dev/null)"
  hay="$nl"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    # shellcheck disable=SC2086
    set -f; set -- $line; set +f
    hay="$hay$*$nl"
  done <<EOF
$now
EOF
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$hay" in *"$nl$line$nl"*) printf '%s\n' "${line%% *}" ;; esac
  done <<EOF
$snap
EOF
}

# _jnv_sec_wait_snap "SNAP" N: until no process of SNAP runs as it did, or N
# seconds are up: a wall-clock deadline, never a count of polls (a poll is
# about ten forks and a sleep, so a count lasts as long as the machine makes
# those forks take: 3.4 s for 15 polls at a load of 13, 5.5 s with slow
# forks). SECONDS counts whole seconds, so the deadline is the second after
# N more have passed: N to N+1 s, never less than N. Returns 1 at the
# deadline, or at once when _JS_SIG is set (a second signal came). The pids
# are asked for with kill -0 (no process started); _JS_LEFT is what the one
# listing at the end finds still running as it did (the pids the caller sends
# KILL). A pid that another process has taken over still answers kill -0, so
# such a wait lasts to its deadline (N to N+1 s) where a listing at every poll
# would have ended it; the listing at the end leaves that pid out, so the
# answer and the KILL are the same, and only that rare stop is slower. WAIT
# (snap, late or final; snap when not given) names the wait in the stop's
# trace (JNV_STOP_TRACE): "poll WAIT" before each sleep, "waitend WAIT all" when
# nothing is left, "waitend WAIT deadline" or "waitend WAIT signal" (_JS_SIG is
# set) when it ends with something left.
_jnv_sec_wait_snap() {
  local end=$((SECONDS + $2 + 1)) line p pids="" alive w="${3:-snap}"
  while IFS= read -r line; do
    [ -z "$line" ] || pids="$pids ${line%% *}"
  done <<EOF
$1
EOF
  # (kill -0 is a builtin: a poll that listed the processes was about fourteen
  # forks, and at a load of 100 the 3 s came 11 to 14 s after the TERM. The
  # listing is taken once, at the end, to tell the processes from pids used
  # again.)
  while :; do
    alive=""
    for p in $pids; do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
    [ -n "$alive" ] || { _JS_LEFT=""; _jnv_sec_tr waitend "$w" all; return 0; }
    [ "$SECONDS" -lt "$end" ] && [ -z "${_JS_SIG:-}" ] || break
    pids="$alive"
    _jnv_sec_tr poll "$w"
    sleep 0.2 & wait $!
  done
  if [ -n "${_JS_SIG:-}" ]; then _jnv_sec_tr waitend "$w" signal; else _jnv_sec_tr waitend "$w" deadline; fi
  # (in a substitution that ignores the signals: a second Ctrl-C or the hangup of
  # a closing terminal reaches every process of the group, and a listing that
  # is killed reads as "nothing is left running", which skips the KILL)
  _JS_LEFT="$(trap '' INT TERM HUP QUIT; _jnv_sec_running "$1")"
  [ -z "$_JS_LEFT" ]
}

# _jnv_sec_mf_secs N: N s held at the run's machine factor (JNV_MACHINE_FACTOR,
# which tests/run_all.sh exports; at least 1, two decimals read, anything that
# is not a number reads as 1), rounded to whole seconds as jnv_mf_scale rounds
# them, in _JS_MF. Builtins only: the stop calls it, and it starts no program
# that the stop does not announce.
_jnv_sec_mf_secs() {
  local f="${JNV_MACHINE_FACTOR:-1}" i d h
  case "$f" in ''|*[!0-9.]*|.*|*.*.*) f=1 ;; esac
  i="${f%%.*}"
  d=""
  case "$f" in *.*) d="${f#*.}" ;; esac
  d="${d}00"
  d="${d:0:2}"
  [ "${#i}" -le 4 ] || i=9999
  h=$((10#$i * 100 + 10#$d))
  [ "$h" -ge 100 ] || h=100
  _JS_MF=$((($1 * h + 50) / 100))
}

# _jnv_sec_wait_roots "PIDS" N: until none of PIDS runs, or N seconds are up
# (the same deadline). Returns 1 at the deadline (or when _JS_SIG is set). Its
# trace name is roots.
_jnv_sec_wait_roots() {
  local end=$((SECONDS + $2 + 1)) p alive
  while :; do
    alive=""
    for p in $1; do kill -0 "$p" 2>/dev/null && alive=1; done
    if [ -z "$alive" ]; then _jnv_sec_tr waitend roots all; return 0; fi
    if [ "$SECONDS" -ge "$end" ] || [ -n "${_JS_SIG:-}" ]; then
      if [ -n "${_JS_SIG:-}" ]; then _jnv_sec_tr waitend roots signal; else _jnv_sec_tr waitend roots deadline; fi
      return 1
    fi
    _jnv_sec_tr poll roots
    sleep 0.2 & wait $!
  done
}

# _jnv_sec_kill_tree "PIDS" "MSG": KILL for PIDS and for what runs under them
# (D19 a). PIDS are stopped (STOP) first, then the processes under them by
# parent, then those under those, until a listing finds no process that is
# not stopped yet (at most 20 listings); only then does the KILL go, to all of
# it at once. A process that survived its TERM (a shell in its exit hook, a
# nested runner) has started processes since the snapshot, often in sessions
# of their own: killed alone, it leaves them, out of reach of the late sweep
# (their parent is gone) and of the run's cleanup (they name nothing of the
# run). Stopped, the tree cannot start another between the listing and the
# KILL. Says "MSG:<PIDS>" and, when there were any, "run_all: with what they
# had started, sent KILL:<those>". The groups of them that one of them leads
# (the targets too) go in _JS_GRP, where _jnv_sec_tail finds them, as the
# stop's first wave records the groups of what it freezes. The listing is one ps
# (`-A -o pid=,ppid=,pgid=`, not the one jnv_proc_tree takes) with the signals
# ignored, as every listing of the stop.
_jnv_sec_kill_tree() {
  local pids="" p g f stopped=" " descs="" new rec listing n=0
  for p in $1; do
    pids="$pids $p"
    stopped="$stopped$p "
  done
  [ -n "$pids" ] || return 0
  # shellcheck disable=SC2086
  kill -STOP $pids 2>/dev/null
  while [ "$n" -lt 20 ]; do
    _jnv_sec_tr list killtree
    listing="$(trap '' INT TERM HUP QUIT; ps -A -o pid=,ppid=,pgid= 2>/dev/null | awk -v stopped="$stopped" '
      BEGIN { c = split(stopped, s, " "); for (i = 1; i <= c; i++) want[s[i]] = 1 }
      { pg[$1] = $3; kids[$2] = kids[$2] " " $1; seen[$1] = 1 }
      END {
        m = 0
        for (p in want) if (p in seen) { q[++m] = p; got[p] = 1; print p, pg[p], 0 }
        for (a = 1; a <= m; a++) {
          c = split(kids[q[a]], k, " ")
          for (j = 1; j <= c; j++) if (!(k[j] in got)) { got[k[j]] = 1; q[++m] = k[j]; print k[j], pg[k[j]], 1 }
        }
      }')"
    new=""
    rec=""
    while read -r p g f; do
      [ -n "$p" ] && [ -n "$g" ] || continue
      if [ "$f" = 1 ]; then
        new="$new $p"
        stopped="$stopped$p "
      fi
      # (the targets are recorded in the first round, what is under them as it is found)
      if [ "$f" = 1 ] || [ "$n" -eq 0 ]; then rec="$rec$p $g"$'\n'; fi
    done <<EOF
$listing
EOF
    # (only a group that something stopped here leads, as in the stop's first wave)
    while read -r p g; do
      [ -n "$p" ] && [ -n "$g" ] || continue
      case "$stopped" in *" $g "*) _JS_GRP="$_JS_GRP$p $g"$'\n' ;; esac
    done <<EOF
$rec
EOF
    [ -n "$new" ] || break
    # shellcheck disable=SC2086
    kill -STOP $new 2>/dev/null
    descs="$descs$new"
    n=$((n + 1))
  done
  echo "$2:$pids" >&2
  [ -z "$descs" ] || echo "run_all: with what they had started, sent KILL:$descs" >&2
  _jnv_sec_tr kill
  # shellcheck disable=SC2086
  kill -KILL $pids $descs 2>/dev/null
  return 0
}

# The text of the perl of _jnv_sec_tail after _JS_REPORT_PL: the arguments are
# FINAL (1 when the stop froze something that leads a group: otherwise there is
# no final pass), ROOTS, LIM (SECONDS + 1), ME (the suite's shell), GRP (the
# recorded "pid pgid" words), SNAP (the snapshot, "pid start" lines joined
# with |), then the report's. It runs the listing itself (_jnv_sec_tail starts
# it with INT, TERM, HUP and QUIT ignored, and its listing inherits that),
# takes the rule of the final pass (see _jnv_sec_tail) and
# prints "found PID START" for each leftover (START as jnv_proc_starts gives
# it), or, when there are none, the report on stderr.
_JS_TAIL_PL='
no warnings;
$ENV{LC_ALL} = "C";
$ENV{TZ} = "UTC0";
my ($fin, $roots, $lim, $me, $grp, $snap) = splice(@ARGV, 0, 6);
sub secs {
  my ($t) = @_;
  my $d = 0;
  $t = "" unless defined $t;
  if (index($t, "-") >= 0) { my ($dd, $rest) = split(/-/, $t, 2); $d = $dd + 0; $t = defined $rest ? $rest : ""; }
  my @a = split(/:/, $t, -1);
  return $d * 86400 + $a[0] * 3600 + $a[1] * 60 + $a[2] if @a == 3;
  return $d * 86400 + $a[0] * 60 + $a[1] if @a == 2;
  return $d * 86400 + $a[0];
}
my (%ppid, %pgid, %zomb, %age, %st, %kids, %start, @order, %rt, %rec, %st0, @found);
sub under {
  my ($p) = @_;
  my $c = 0;
  while (exists $ppid{$p} && $c < 100000) {
    return 1 if exists $rt{$p};
    $p = $ppid{$p};
    $c++;
  }
  return 0;
}
if ($fin) {
  my @gl = split(" ", $grp);
  for (my $i = 1; $i < @gl; $i += 2) { $rec{$gl[$i]} = 1 }
  for my $e (split(/\|/, $snap, -1)) {
    my $x = index($e, " ");
    $st0{substr($e, 0, $x)} = substr($e, $x + 1) if $x >= 0;
  }
  $rt{$_} = 1 for split(" ", $roots);
  open(my $saved, ">&", \*STDERR);
  open(STDERR, ">", "/dev/null");
  my $ok = open(my $ps, "-|", "ps", "-A", "-o", "pid=,ppid=,pgid=,stat=,etime=,lstart=");
  open(STDERR, ">&", $saved);
  if ($ok) {
    while (my $l = <$ps>) {
      my @f = split(" ", $l);
      next unless @f;
      my $p = $f[0];
      $ppid{$p} = $f[1];
      $pgid{$p} = $f[2];
      $zomb{$p} = 1 if defined $f[3] && $f[3] =~ /^Z/;
      $age{$p} = secs($f[4]);
      $st{$p} = join(" ", map { defined $_ ? $_ : "" } @f[5 .. 9]);
      $start{$p} = join(" ", grep { defined $_ } @f[5 .. 9]);
      $kids{$f[1]} .= " $p";
      push @order, $p;
    }
    close $ps;
  }
  my (%mine, %cand, @list);
  my $c = 0;
  for (my $x = $me; exists $ppid{$x} && $c < 100000; $x = $ppid{$x}) { $mine{$pgid{$x}} = 1; $c++ }
  for my $p (@order) {
    next if $p + 0 <= 1 || $p == $me || exists $zomb{$p} || $age{$p} > $lim;
    my $g = $pgid{$p};
    next if !exists $rec{$g} || exists $mine{$g} || under($p);
    next if exists $ppid{$g} && !(exists $st0{$g} && $st0{$g} eq $st{$g});
    $cand{$p} = 1;
    push @list, $p;
  }
  for (my $ix = 0; $ix < @list; $ix++) {
    for my $q (split(" ", defined $kids{$list[$ix]} ? $kids{$list[$ix]} : "")) {
      next if exists $cand{$q} || exists $zomb{$q} || exists $rt{$q} || $age{$q} > $lim;
      $cand{$q} = 1;
      push @list, $q;
    }
  }
  @found = @list;
}
if (@found) {
  print "found $_ $start{$_}\n" for @found;
} else {
  jnv_report(\*STDERR);
}
'

# _jnv_sec_tail "ROOTS": the stop's last step, once the runs have ended (D19
# b): the last pass over what ended on its TERM, then the report. A frozen
# process that ended on its TERM can leave a process its handler
# started, with no parent in the run, in a group of the run (often a nested
# one; the run's cleanup names only what refers to the run, and this refers to
# nothing): no listing of the tree finds it. So one listing is taken now, and
# a process is a leftover when all of these hold: it is in a group the stop
# recorded (_JS_GRP: the groups that what it froze and what it killed lead); it
# started after this suite (its age, ps etime, is at most SECONDS + 1); it is
# not zombie, not a run still going (ROOTS that run) and not under one (what
# a run that has not ended is doing is its own); and the group is proven this
# suite's: its leader no longer runs (a process group id is not used again
# while any process is in the group, so what is in a group whose leader has
# ended is of that group) or it is the process the stop froze (in _JS_SNAP,
# with the start it had). A group whose leader runs and is not in the
# snapshot, or runs with another start, is not touched: its id may be used
# again. What runs under a leftover (age as above) is one too. They get TERM,
# 3 s (the same deadline as every wait), and what is left of them the KILL of
# _jnv_sec_kill_tree. Says "run_all: still running after the section runs
# ended, sent TERM:<pids>" when there are any. Nothing is taken in a stop that
# froze nothing. The listing and its rule are one perl (_JS_TAIL_PL, with the
# signals ignored: its ps inherits that), which also prints the report when it
# finds nothing, from the same text as _jnv_sec_report: a calm stop starts
# those two programs (perl, ps) after its last wait and no more, where the
# listing, awk, the subshell and the report took four processes, each of which
# takes seconds at a load of 100. With leftovers it prints "found PID START"
# lines, one per process, and no report; this sends the TERM and the KILL and
# then prints the report with _jnv_sec_report.
_jnv_sec_tail() {
  local nl=$'\n' fin=0 found line p pids="" snapf="" msg
  _jnv_sec_tr tail
  [ -z "$_JS_GRP" ] || fin=1
  _jnv_sec_report_args
  if [ "$fin" = 0 ] && [ "${#_JS_RA[@]}" -eq 0 ] && [ "${#_JS_RS[@]}" -eq 0 ]; then return 0; fi
  # (in a substitution that ignores the signals: a second Ctrl-C or the hangup of
  # a closing terminal reaches every process of the group, and a perl that is
  # killed by it prints no report; the perl inherits that)
  found="$(trap '' INT TERM HUP QUIT; perl -e "$_JS_REPORT_PL$_JS_TAIL_PL" "$fin" "$1" "$((SECONDS + 1))" "$$" \
      "${_JS_GRP//$nl/ }" "${_JS_SNAP//$nl/|}" "$_JS_RN" ${_JS_RA[@]+"${_JS_RA[@]}"} ${_JS_RS[@]+"${_JS_RS[@]}"} || :)"
  [ -n "$found" ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    p="${line#found }"
    snapf="$snapf$p$nl"
    pids="$pids ${p%% *}"
  done <<EOF
$found
EOF
  # shellcheck disable=SC2086
  kill -TERM $pids 2>/dev/null
  # shellcheck disable=SC2086
  kill -CONT $pids 2>/dev/null
  echo "run_all: still running after the section runs ended, sent TERM:$pids" >&2
  _jnv_sec_tr leftover
  _jnv_sec_wait_snap "$snapf" 3 final || :
  pids=""
  for p in $_JS_LEFT; do pids="$pids $p"; done
  if [ -n "$pids" ]; then
    if [ -n "$_JS_SIG" ]; then
      msg="run_all: another signal came, sent KILL to what still ran"
    else
      msg="run_all: still running 3 s after TERM, sent KILL"
    fi
    _jnv_sec_kill_tree "$pids" "$msg"
  fi
  _jnv_sec_report
  return 0
}
