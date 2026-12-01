#!/usr/bin/env bash
# The section runner of tests/run_all.sh (tests/lib/suite/sections.sh) and the
# case blocks of a split screen test (tests/lib/suite/shard.sh), checked with a
# small fake suite whose sections sleep, print, fail, leave a process behind
# or kill themselves:
#
#   bash tests/spec/suite/sections_spec.sh
#
# B1 the blocks: K blocks take every case once, in order, sizes within one.
# B2 the output: each section whole (what it wrote to stderr too, in its
#    place), in print order, under its group header, its command's words as
#    they were given, the same summary and exit status, also under bash 3.2.
# B3 several at a time: never more than JNV_JOBS at once, all of them when
#    there is room, the longest first (equal costs in print order), each
#    printed as soon as it and those before it are done;
#    JNV_JOBS=1 one after another in print order, each in the foreground (the
#    suite's process group, straight onto the suite's output) and still a
#    run of its own next to the suite's, with the same output, summary and
#    status as several at a time; the default is 1 per CPU (1 for one CPU),
#    at most 16, of the CPUs the machine has or fewer when a cgroup CPU quota
#    allows fewer (v2 cpu.max, v1 cfs files; "max" and -1 are none; read in
#    the cgroup the process is in and in every one above it, by the path in
#    /proc/self/cgroup, the smallest limit winning) and never of
#    OMP_NUM_THREADS; a JNV_JOBS that is not a whole number of 1 or more
#    (of at most 6 digits) stops the suite before any section runs; the
#    counts "N at once" are read from start marks that every section writes
#    before the first of them ends, never from how fast the runner started
#    them; --section with a name the suite does
#    not have runs nothing and exits 2; a section with a COST that is not
#    whole seconds, SHARDS below 1 (also 00), a missing word or no command
#    stops the suite (exit 2); an empty JNV_JOBS is the default; COST and
#    SHARDS are read in base 10. Its fake suites run at once, in eleven groups
#    (B3A to B3K), each a case in a dir of its own, printed in that order. A run
#    counts as ended only on proof: the status its shell wrote (a status bash
#    lost, the wait answering 127, does not fail it: LOSTRC; nor does a status
#    file that is not there at the first look but is at the look after the pid
#    test fails: LOSTLATE; nor a run again alone: LOSTAGAIN, whose second run
#    that ends 3 fails with 3); its pid gone; or its pid proven not to be the
#    runner's child, which ends a run whose pid answers the pid test after it
#    ended and wrote no status (HELDPID) and ends no live run on a listing with
#    no line of the runner (PSFAIL); a signal that comes while the runner waits
#    for that listing starts the stop at once (PSSLOW).
# B4 every section a run of its own, next to the suite's run (not inside
#    it), its kernelspec copied from the suite's run, its treesitter parsers
#    and queries hard linked to the suite's copy on Linux (a copy of the
#    user's site, never a link to it; a copy where a link cannot be made, also
#    when the link pass failed part way; the suite's copy whatever
#    JUPYNVIM_TEST_TS_SITE says, and a data dir counts as another run's only
#    when its run dir is called jnv.<id> and its owner file is a pid and a
#    start), every run dir gone at the end; each in a process group of its
#    own, not the suite's; on a terminal, nothing a section runs is stopped
#    by it. The ts cases start at once, each fake suite in a dir of its own.
# B5 a split section: one run per block with JNV_SHARD=S/K, printed in block
#    order as one section, failing when one block fails, the leftover
#    check of each block's run reaching the verdict; not split when one
#    runs at a time; a JNV_SHARD in the suite's environment reaches no
#    section.
# B6 the leftover check of every run: a process a section left is named,
#    stopped and fails "no leftover processes"; so does a leak recorded in a
#    section's run (its leaks file, as a tmux session stop writes it), shown
#    under the section's name; a section whose run never got to its check
#    fails it too, by itself, also when the section passed; the same one at
#    a time (JNV_JOBS=1); run by hand (--section NAME), a section's run
#    prints its check, which fails the section.
# B7 a TERM, INT, HUP (a closed terminal, a dropped connection) or QUIT
#    (Ctrl-\, also under a bash 3.2) to the
#    suite stops every section run at once, also one whose shell waits on a
#    child that writes only into its own run (as a real section's nvim or
#    kernel does), waits for each one's own exit, and each one removes its
#    run dir; a child that does not end on TERM (as an nvim a TERM reaches
#    inside vim.fn.system() never does) gets KILL 3 s after the TERM (read
#    from two marks of that child, never from a time budget on the whole
#    stop, which a loaded machine stretches: 2 to 15 s, also when every poll
#    of the stop is slow), also when its shell has already ended; a second
#    INT while it waits for that child cuts the wait short and the KILL still
#    goes (and so does the hangup of a terminal closed after a Ctrl-C, on a
#    pseudo terminal: nothing is left); the stop
#    waits for no run the 30 s (held at the machine factor) it gives a stuck one
#    (also when the exit of every run takes 40 s, at a factor twice the run's:
#    SLOWEXIT), and ends within a few
#    seconds of the last process it waited for; its TERM comes before a
#    reference doing three times the stop's own listings has finished (a race,
#    not a budget of seconds, so a stop that sleeps or waits before it
#    freezes the runs, or holds the TERM after, fails it at any load); it
#    names each run it took and passes on the last lines that run printed,
#    also when a second signal reaches the process that prints them;
#    a shell that goes on to its
#    next command while the stop takes the tree starts none (the stop stops
#    the runs first). An INT that comes while the suite is starting a run,
#    before it has recorded that run, stops that run too, and the stop never
#    takes its own process for a run's, and a signal that reaches the stop
#    while it lists the runs (a closing terminal sends HUP twice) does not
#    end it. Three more: a run already in its own exit when the stop comes is
#    left to finish it (EXIT), so is a run whose start the signal interrupted
#    (only $! names it) and that begins its exit after the stop's TERM
#    (HOLDEXIT), and a process the stop's listings did not see is found under
#    its run after the TERM and stopped (HIDE). Two more: a process that
#    ignores TERM has started a process of its own in a session of its own,
#    which a listing did not see before the snapshot: its KILL takes that
#    process too (TERMKID); and a process that ends on TERM after its TERM
#    handler started a process in its group, which then has no parent in
#    the run: it is found by its group once the runs have ended and stopped,
#    while a process of the same case that is in no group of the run's is
#    left alone (ORPHAN), and that last pass never takes the group of the
#    shell that called the stop, though a run was its plain child and the
#    group's leader has ended (OWNGRP). What a stopped
#    run says of a run dir it could not remove reaches the suite's stderr, also after a line with a NUL byte. A suite whose output goes to a pipe that has no reader any
#    more (`2>&1 | tee log` and a Ctrl-C that ends tee too) still stops its
#    runs in full, and one that writes to such a pipe on its own ends with
#    141 through its exit hooks. Its cases that start a fake suite run
#    at once, each in a dir of its own, beside B5 and B6: they are started
#    before B5, and their output is printed after B6, under B7's header.
#    What the stop prints after its waits (the name of each run it took and
#    the last lines it printed) starts the same few processes however many
#    runs it names, and its wait for what it signalled asks whether it runs
#    without starting a program and lists it once, at the end, naming a
#    process that runs as it did and no other: a loaded machine makes the
#    tail of a stop and its polls their processes. The tail of a calm stop,
#    after its last wait, is two programs, one perl (the last listing and the
#    report) and the ps it runs. The seconds a stop is judged by (STOP_GAP_MAX
#    after its last wait, KILL_GAP_MAX from a TERM to its KILL, the KILL no
#    earlier than 2 s) are read against the stop's own trace
#    (JNV_STOP_TRACE): a bound that is missed passes when stop_proof shows
#    every program the stop started in its window announced by a step of its
#    own and no wait past its deadline (the seconds are the host's, and the
#    check says so: TAILSLOW, KILLSLOW), and a stop that sleeps, polls past its
#    deadline or starts what nothing announced fails it at any load. The second
#    signal of SECOND and TWICE comes from a perl that waits for the stop's
#    first poll and signals the group with one kill; a run whose signal came
#    after the stop's wait is not a run of the case and is run again, three
#    times at most (SECONDLATE).
#    The python that a run starts to sweep, to clean up and to check for
#    leftovers gets /dev/null for stdin, not the suite's (the terminal it was
#    started on, which a closed one makes unusable to python on macOS).
#    A process that the stop of a section's own tmux server orphans, in a
#    session of its own, that a TERM does not end (as an nvim --embed in
#    vim.fn.system() does not) and that names nothing of the run is gone when
#    the suite returns, though its reap was cut short with the shell that ran
#    it: the run's cleanup stops it from the listing its snapshot kept, or,
#    when that cleanup is what stops the server first, as a process under
#    the server (HUNG).
#    The same holds for the process a pane's program leaves when it is
#    killed (nvim's server once its TUI is gone), which has lost its parent
#    and leads a session of its own: it still holds the pane's terminal, which
#    ties it to the pane, so the stop of the session and the stop of the
#    server (also with JNV_KEEP_RUN=1) list it, stop it and report it, and
#    the section's leftover check fails (PANEORPH, PANEORPHKEEP).
# B8 tests/run_all.sh: its sections have unique names, and every split one
#    runs a screen test whose cases go through screen_lib.sh run_cases; it
#    checks JNV_JOBS before its first section, and its last section reports
#    the leftover check of every section run before its verdict. Above its
#    `case "${1:-}" in` line, which every section's run reads it up to, it
#    runs no test: only settings, variables, sources of tests/lib/, functions
#    and the table (a test call, a section line or a loop of tests there is
#    named, and made-up copies with each prove the check is not blind).
# B9 tests/lib/screen/screen_lib.sh: with JNV_SHARD=S/K a screen test runs block S of K
#    of its cases (of the ones named, when it is given some), once each and
#    in order, and says so in its title; a JNV_SHARD that is not S/K fails
#    it, and a screen test that SKIPs fails this check.
# B10 COPY, tests/lib/suite/copy_tree.py (the copy tests/run_concurrent.sh makes of
#    the tree for each suite), on a fixture checkout under a git config of the
#    case's own (never the person's): the tracked files, the files git does
#    not ignore and those a .gitignore file ignores are copied and a symlink
#    stays one, wherever they are: also in a dir that holds files only the
#    exclude files name, where those stay out one by one (ignored files of
#    both kinds at one level, below one, beside a name the excludes file
#    gives, with an ignored dir or an exclude-only dir in it, in a dir whose
#    name has glob characters or starts with a colon, in a dir a tracked file
#    is in, with nothing in it copied but an empty ignored dir, and with a git
#    that prints such a dir as one entry and none of those under it: the dirs
#    above it and that empty dir come over); a path git ignores only through
#    .git/info/exclude or the excludes file (a file, a dir with its contents,
#    one in a dir) is not copied, nor are .git (also the file of a work tree
#    made by git worktree or with a separate git dir), core/target,
#    __pycache__, node_modules, the top-level examples and hidden dirs (at the
#    top only: pkg/examples, a hidden dir in pkg and pkg/target come over) and
#    a tracked file gone from the disk; a tree with no .git is copied as the
#    walk always did, without starting git; so is a dir inside a work tree
#    that is not its top (also one whose .git is no repository), and the copy
#    is made all the same with no git program, with a git that hangs
#    (JNV_COPY_GIT_SECONDS, also when its value is junk), that fails for the
#    top or for any of its three listings or after it printed part of one,
#    that writes a warning or waits for input, with a repository git cannot
#    read, with one that prints no top, and with git's location variables in
#    the environment (a hook sets them: GIT_INDEX_FILE too, also naming
#    another repository's index, and GIT_CEILING_DIRECTORIES); a .gitignore
#    file in a sub dir, git's default global ignore file (with a git that does
#    not know GIT_CONFIG_GLOBAL as well) and a repository with no commit are
#    taken as git takes them, as are a tracked file the excludes also name and
#    names with a space, a quote, an accent, CJK or a newline; the source may
#    be spelled with a trailing slash, with .. or through a symlink; on macOS
#    a name the file system holds decomposed is matched whether git lists it
#    composed or (with core.precomposeunicode off) decomposed;
#    run_concurrent.sh's copy_tree makes the same copy; a copy that fails
#    returns 1 with a message naming what failed (five of them at most), a
#    wrong call 2; a tree with no dir of ignored files of both kinds costs the
#    three calls of git it always cost, and one more for each such dir; the
#    helper's own functions give what they promise (a unit check); no program
#    of the block writes a bytecode file under tests/lib/suite, also where the
#    module has none to read; the source is left as it was.
# B11 QUIET, a section that cannot decide its timing with other sections running (the
#    runner's JNV_SECTION_QUIET): the first run of a section, started with
#    JNV_SECTION_QUIET=FILE, may write one line (why) there and end 0; it is then run
#    once more, alone, when every other run has ended, without the variable, its block
#    printing the first output, "run_all: NAME is run again alone: <the line>", the
#    second output, and the blocks after it waiting; its status is the second run's. A
#    first run that fails is not run again; JNV_JOBS=1 gives the variable to no run and
#    prints no such line; the leftover check of the first run is named "NAME (first
#    run)"; a split section's blocks that ask run again one at a time, in print order;
#    an INT during the second run stops it, names it with the last lines of that run
#    and leaves no run dir; an INT while it waits for its run alone names it as one
#    that asked and was not run again, and starts no second run; run_all.sh drops an
#    inherited variable before it starts its sections, and --section by hand drops one
#    the caller exported.
#
# B12 RCONC, tests/run_concurrent.sh on a fake tree: a copy's suite is taken as ended when its shell wrote its status (so a status
#    bash lost, the wait answering 127, does not fail a copy that passed), else when its pid is gone, else when its pid is proven not
#    to be the runner's child (a pid that something else holds, with no status written: the copy fails with the status bash kept
#    for it, within seconds); a copy that exits 3 fails with 3.
# B13 LIFE, every helper this spec starts that lives 10 s or more (a perl or sleep of a fake suite's section or pane, a
#    nested run's, a loop with an exit of its own) ends by itself within 2 s after this spec's shell is gone, however it
#    went (the stop of the suite after a Ctrl-C, a KILL): it sleeps through jnv_life (exported at the top, with the pid
#    of this shell), which polls that pid every 0.5 s. The unit of jnv_life (a helper runs while its owner runs and ends
#    within 2 s after the owner is stopped by pid, also one that caught a TERM and got one; with its owner alive it
#    ends at its own length), this spec's own text (no sleep of 10 s or more outside a call of jnv_life, no sleep
#    that never ends; an allowlist names what only looks like one), and the watcher of what cannot sleep through
#    jnv_life (a nested run's tmux server, JNV_WATCH): no stop of the run finds it, it stops its target once its owner
#    is gone or on a TERM, it ends with its target, and it never signals a process with another start. The cases that
#    start a nested run's tmux server (HUNG, PANEORPH) check that its watcher ends with it.
# B14 PARTS, a suite in parts (JNV_SUITE_PART=K/N): tests/run_all.sh --parts 2 and 3 put every step and section of the
#    whole suite (its --list and its jnv_sec_step lines) in exactly one part or in every part (the build and the
#    leftover check, nothing else), the parts' costs within one step's or section's (the split's own bound) and the
#    workflow's parts (as many as its matrix lists) within 2% of the suite, the same split on every run and under
#    macOS's bash 3.2, a part's --list its sections of the table in print order, an empty JNV_SUITE_PART the whole
#    suite and one that is not K/N
#    (or a --parts with no 1 to 99) refused with exit 2 and nothing listed; the split itself on made-up tables (the
#    costliest first to the part that costs least, ties in print order, an empty part when there is too little, the
#    bound on 60 made-up costs in 2, 3, 4 and 7 parts, a bad COST refused); every step run_all.sh reports from its own
#    shell declared and, but for every part's, inside its own `if jnv_sec_on` block (made-up copies prove the check
#    names each fault); JNV_SUITE_PART checked before the first step, the plan lines at the end of the summary, no
#    section's run given the variable. Last, a made-up suite built as run_all.sh is, run in its two parts and whole on
#    the real runner: each part runs its own and every part's steps and sections once (a split section's blocks in
#    its part), its summary ends with its PART line and the one plan, the whole run says nothing of parts, a part of 3
#    of 2 stops before anything runs, and the real tests/ci/check_log.py finds the two parts' logs one whole run, one
#    part's log that part, the whole log as before, and names a section that fell out of its part's run.
# B15 RERUN, on a runner (JNV_SUITE_RERUN=1, which tests/ci/run_suite.sh gives a GitHub runner's suite): a section
#    whose first run fails beside other sections runs once more alone when every other run has ended (none beside it),
#    its block printing the first output, "run_all: NAME is run again alone: it failed beside other sections (rc=N)",
#    the second output; its verdict is the second run's (RESULTS counts it), and the summary names it after the
#    sections, "FLAKY: NAME failed beside other sections and passed alone" or "FAIL: NAME failed beside other sections
#    and again alone", once a section (a split one's blocks each run again, one at a time); without the variable, or
#    with JNV_JOBS=1, nothing is run again; the leftover check of the first run is never run again (it fails the run
#    hygiene as "NAME (first run)", which is never run again either); no section's run gets the variable; an INT while
#    a failed run waits for its run alone names it as one that failed beside others and starts no second run; and the
#    real tests/ci/check_log.py lists the FLAKY line of a part's log and passes the run (PARTS (15)).
#
# Every program this spec starts from the code it checks (a fake suite, the
# fake screen test, run_all.sh --list) has a deadline, as run_all.sh gives
# each headless nvim one: one that runs past it is stopped and fails this
# spec, instead of hanging it and with it the whole suite. A case with a
# failed check prints what its fake suites wrote (their output, log and marks,
# the last lines of each), since its dir goes with this spec's run and a
# failure at a load nobody can set up again has nothing else to be explained
# from. When HUP was ignored at the start (nohup) the spec says that three
# checks prove nothing in that run. Last, the spec prints the time it took
# ("sections spec: N s").
set -u
# Every helper of 10 s or more that this spec starts (a fake suite's section or pane and a nested run included) sleeps
# through jnv_life: it polls this shell every 0.5 s and ends within a poll of this shell's end, however that end came
# (a stop of the suite, a KILL), or at its own length. What a stop of the runner cannot prove to be the run's (a process
# that names nothing of it, its parent gone, in a group and session of its own) then still ends by itself. A helper
# calls `eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])` and ends its arguments with the words `sleep N`, so that its command
# line keeps the text its checks look for; a perl that keeps its own arguments calls jnv_life(N).
export JNV_SPEC_OWNER=$$
export JNV_LIFE='sub jnv_life { my $o = $ENV{JNV_SPEC_OWNER} || 0; my $end = time + $_[0]; while (time < $end) { select undef, undef, undef, 0.5; exit 0 if $o > 1 && !kill("ZERO", $o) } exit 0 }'
# What cannot sleep through jnv_life (a nested run's tmux server, a tail -F) gets a watcher:
#   W="$(perl -e 'eval $ENV{JNV_WATCH}; die $@' PID START CAP)"
# START is PID's start as jnv_proc_ident prints it (or - to read it now). The watcher prints its own pid and is a process
# no stop can find or reach, since a stop of a nested run can cut short the exit hook that would stop the server, and a
# helper a stop reaches dies of its signal with nothing run: born orphaned (a double fork), in a session of its own, its
# working dir /, 0 to 2 on /dev/null and every other descriptor closed, and nothing of a run in its words. It ends as
# soon as PID is gone (its case stopped it). When this shell is gone, or at CAP s, or on a TERM, INT or HUP, it stops PID
# first, and only while PID is still the process that started at START: TERM, then KILL 1.5 s later if it still runs.
export JNV_WATCH='use POSIX ();
my ($p, $id, $cap) = @ARGV; $id = "-" unless defined $id; $cap ||= 300; my $o = $ENV{JNV_SPEC_OWNER} || 0;
sub jnv_ident { my $q = shift; if (open(my $f, "<", "/proc/$q/stat")) { my $s = <$f>; return "" unless defined $s; $s =~ s/^.*\) //s;
    my @w = split " ", $s; return defined $w[19] ? $w[19] : "" }
  local $ENV{LC_ALL} = "C"; local $ENV{TZ} = "UTC0"; open(my $h, "-|", "ps", "-o", "lstart=", "-p", $q) or return "";
  my $s = join "", <$h>; close $h; return join " ", split " ", $s }
exit 0 unless defined $p && $p =~ /^[0-9]+$/ && $p > 1;
$id = jnv_ident($p) if $id eq "-"; exit 0 if $id eq "";
chdir "/"; open STDIN, "<", "/dev/null"; open STDERR, ">", "/dev/null";
defined(my $k1 = fork()) or exit 1; if ($k1) { waitpid($k1, 0); exit 0 }
POSIX::setsid(); defined(my $k2 = fork()) or exit 1; if ($k2) { print "$k2\n"; exit 0 }
open STDOUT, ">", "/dev/null";
if (opendir(my $dh, -d "/proc/self/fd" ? "/proc/self/fd" : "/dev/fd")) { my @fd = grep { /^[0-9]+$/ && $_ > 2 } readdir $dh; closedir $dh; POSIX::close($_) for @fd }
my $same = sub { kill("ZERO", $p) && jnv_ident($p) eq $id };
my $stop = sub { $SIG{$_} = "IGNORE" for qw(TERM INT HUP);
  if ($same->()) { kill "TERM", $p; for (1 .. 15) { select undef, undef, undef, 0.1; last unless kill("ZERO", $p) } kill "KILL", $p if $same->() }
  exit 0 };
$SIG{$_} = $stop for qw(TERM INT HUP);
my $end = time + $cap;
while (time < $end) { select undef, undef, undef, 0.5; exit 0 unless kill("ZERO", $p); $stop->() if $o > 1 && !kill("ZERO", $o) }
$stop->()'
source "$(dirname "$0")/../../lib/suite/test_env.sh"
# Without the runner's libraries there is nothing to check: say so and stop.
missing=0
for f in suite/shard.sh suite/sections.sh suite/proctree.sh suite/machine_factor.sh; do
  [ -f "$JNV_REPO/tests/lib/$f" ] || { echo "FAIL tests/lib/$f is missing"; missing=$((missing + 1)); }
done
if [ "$missing" -gt 0 ]; then
  echo
  echo "$missing SECTIONS SPEC CHECKS FAILED"
  exit 1
fi
source "$JNV_REPO/tests/lib/suite/shard.sh"
source "$JNV_REPO/tests/lib/suite/proctree.sh"
source "$JNV_REPO/tests/lib/suite/machine_factor.sh"
# The machine factor of this run (the suite's, which every section inherits; run by hand, the run's kept reading or one
# measured now). The deadlines below are held at it, and so is the wait the stop of every fake suite (which inherits it
# too) gives the runs' shells: roots_wait.
jnv_machine_factor

FAILS=0
# chk NAME CMD...: run CMD, print "  ok NAME" or "FAIL NAME", count failures
chk() {
  local name="$1"; shift
  if "$@"; then echo "  ok $name"; return 0; fi
  echo "FAIL $name"; FAILS=$((FAILS + 1)); return 1
}
REPO="$JNV_REPO"
W="$(mktemp -d "$JNV_RUN_ROOT/secspec.XXXXXX")"

# A HUP that was ignored when this spec started (nohup, or a parent that
# ignores it) stays ignored for everything it starts, and no bash can reset an
# ignored signal. Three checks send a HUP to what they test (the wait's
# listing under the "poll:" checks, "immune:", and the terminal closing in the
# pane cases), and pass without testing anything then: they are proven only
# when this spec starts with HUP at its default (a command that is not nohup
# and not a background job of a shell that ignores it), so the spec says so.
HUP_NOTE=""
if perl -e 'exit(defined $SIG{HUP} && $SIG{HUP} eq "IGNORE" ? 0 : 1)' 2> /dev/null; then
  HUP_NOTE="note: HUP was ignored when this spec started (nohup, or a parent that ignores it), so three checks prove nothing in this run: the HUP half of 'poll: a signal that reaches everything under the stop while its wait lists what is left ...', 'immune: a HUP that reaches the stop while it lists the runs ...' and 'pane: a Ctrl-C and then the terminal closing ...' (also the bash 3.2 one). Start this spec from a command that leaves HUP at its default to prove them."
  echo "$HUP_NOTE"
fi

# ── deadlines ───────────────────────────────────────────
# A fake suite takes seconds. DEADLINE s after one starts, a watchdog sends
# it TERM (its exit hook stops its section runs); when it still runs 15 s
# later (one at a time, a TERM waits for the section in the foreground), TERM
# to it and every process under it, and 15 s after that KILL to what is left
# of those (same pid and start). Until it fires the watchdog is one sleeping
# perl, stopped at once when the program ends in time. The deadline is a hang
# guard, not a budget: a fake suite's time is the host's cost of its process
# starts, and this spec starts dozens of fake suites at once (B3, B5 to B7,
# B11), so a 3-vCPU CI VM beside two other sections took 40 s for a wait of
# 100 polls meant to take 10 s and ran the 'again2' suite past 120 s while
# every step of it still came (its log has a line every 5 to 40 s). So a
# program whose files (bounded's: its output and the case's log) still grow
# goes on past DEADLINE: the watchdog fires once nothing of them changed for
# DEADLINE_QUIET s, or at 3 x DEADLINE whatever they do. A hung program
# changes nothing and is stopped DEADLINE_QUIET s after the deadline.
# Both are held at the machine factor (jnv_mf_scale): the clamped 3 vCPU macOS
# VM of CI (x4.1) ran the fake suites 'shard' and 'slow' past a deadline of a
# fixed 120 s while each of their steps still came, and a hung program is
# still stopped and failed, DEADLINE_QUIET s after the held deadline.
DEADLINE="$(jnv_mf_scale 120)"
DEADLINE_QUIET="$(jnv_mf_scale 60)"
cat > "$W/watchdog.sh" <<'WATCHDOG'
#!/usr/bin/env bash
# watchdog.sh REPO PID START MARK: PID (START is "pid start", as
# jnv_proc_starts gives it) ran past its deadline: say so in MARK, then stop
# it and what runs under it
set -u
source "$1/tests/lib/suite/proctree.sh"
pid="$2" self="$3" mark="$4"
# left LINES: the pids of LINES ("pid start") still running as they were
left() {
  local pids
  pids="$(printf '%s\n' "$1" | awk '{ print $1 }' | tr '\n' ' ')"
  # shellcheck disable=SC2086
  printf '%s\n%s\n' "$1" "$(jnv_proc_starts $pids)" | sort | uniq -d | awk 'NF { print $1 }'
}
# ended LINES: none of LINES runs any more, within 15 s
ended() {
  local t0=$SECONDS
  while [ -n "$(left "$1")" ]; do
    [ $((SECONDS - t0)) -lt 15 ] || return 1
    sleep 0.2
  done
}
[ -n "$self" ] && [ -n "$(left "$self")" ] || exit 0
echo "$pid" > "$mark"
kill -TERM "$pid" 2>/dev/null
ended "$self" && exit 0
# shellcheck disable=SC2046
snap="$(jnv_proc_starts $(jnv_proc_tree "$pid"))"
pids="$(left "$snap" | tr '\n' ' ')"
# shellcheck disable=SC2086
kill -TERM $pids 2>/dev/null
ended "$snap" && exit 0
pids="$(left "$snap" | tr '\n' ' ')"
# shellcheck disable=SC2086
kill -KILL $pids 2>/dev/null
WATCHDOG
WATCHDOG_SH="$W/watchdog.sh"
# deadline_start PID [FILE...]: the watchdog for PID (a child of this shell).
# It takes PID's start in the background, then becomes the sleeping perl,
# which becomes watchdog.sh when the deadline comes: DEADLINE s, then as long
# as the size or the time of a FILE changed in the last DEADLINE_QUIET s, at
# most 3 x DEADLINE s (no FILE: at DEADLINE s). INT and QUIT at their
# defaults, as in bounded: a Ctrl-C that ends this spec ends it too.
deadline_start() {
  : > "$W/deadline"
  ( start="$(jnv_proc_starts "$1")"
    pid="$1"
    shift
    exec perl -e '$SIG{$_} = "DEFAULT" for qw(INT QUIT); $SIG{TERM} = sub { exit 0 };
        my $o = $ENV{JNV_SPEC_OWNER} || 0;
        my ($dl, $quiet, $nf) = splice @ARGV, 0, 3;
        my @f = splice @ARGV, 0, $nf;
        my $t0 = time; my ($seen, $grew) = ("", $t0);
        while (1) {
          select undef, undef, undef, 0.5;
          exit 0 if $o > 1 && !kill("ZERO", $o);
          my $now = time;
          my $s = join ",", map { my @st = stat $_; @st ? "$st[7]:$st[9]" : "-" } @f;
          ($seen, $grew) = ($s, $now) if $s ne $seen;
          last if $now - $t0 >= 3 * $dl;
          last if $now - $t0 >= $dl && (!@f || $now - $grew >= $quiet);
        }
        exec @ARGV or exit 127' \
      "$DEADLINE" "$DEADLINE_QUIET" "$#" "$@" "$BASH" "$WATCHDOG_SH" "$REPO" "$pid" "$start" "$W/deadline"
  ) < /dev/null >> "$W/watchdog.out" 2>&1 &
  DL_PID=$!
}
# deadline_end LABEL: once the program has ended, stop its watchdog; when
# the deadline fired, let the watchdog finish and fail, naming LABEL (only a
# failure prints a line)
deadline_end() {
  if [ -s "$W/deadline" ]; then
    wait "$DL_PID" 2>/dev/null
    echo "FAIL $1 ran past its $DEADLINE s deadline$(jnv_mf_note) (then nothing it writes changed for $DEADLINE_QUIET s, or it ran $((3 * DEADLINE)) s) and was stopped"
    FAILS=$((FAILS + 1))
  else
    kill -TERM "$DL_PID" 2>/dev/null
    wait "$DL_PID" 2>/dev/null
  fi
}
# bounded OUT LABEL CMD...: CMD under a deadline, its output in OUT, stdin
# from /dev/null; returns its status. INT and QUIT go back to their
# defaults, which a background job of this script starts without, so CMD
# starts as it would in the foreground.
bounded() {
  local out="$1" label="$2" sp rc
  shift 2
  perl -e '$SIG{$_} = "DEFAULT" for qw(INT QUIT); exec @ARGV or exit 127' "$@" \
    > "$out" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp" "$out" "$W/log"
  wait "$sp" 2>/dev/null
  rc=$?
  deadline_end "$label"
  return "$rc"
}

# ── the fake suite ──────────────────────────────────────
# FAKE_SET picks its sections; each section appends "start|end NAME TIME
# RUNROOT KERNELSPEC-SOURCE" to FAKE_LOG, which is outside every run (and
# the fake ones "pgid NAME PGID" and in the seq set "out NAME DEVICE INODE",
# the quiet ones "shell|child NAME PID" too; the suite "printed NAME TIME"
# once it has printed a section's verdict; the TERMKID and ORPHAN cases add
# "termkid NAME PID" and "orphan NAME PID" (the process the child started);
# the EXIT and HIDE cases add "armed
# exit NAME", "exittermseen NAME TIME" and "exitdone NAME" from the exit hook
# of a run that holds its own exit, "pslist" from this spec's ps once a
# listing of every process has been taken after the stop's snapshot and
# "stopsleep" from its sleep for the first sleep started after that).
cat > "$W/suite.sh" <<'SUITE'
#!/usr/bin/env bash
set -u
source "$FAKE_REPO/tests/lib/suite/test_env.sh"
source "$FAKE_REPO/tests/lib/suite/sections.sh"
PASS=0
FAIL=0
SECTIONS=()
section() {
  if [ "$2" -eq 0 ]; then
    PASS=$((PASS + 1)); SECTIONS+=("PASS: $1"); echo; echo "✓ $1"
  else
    FAIL=$((FAIL + 1)); SECTIONS+=("FAIL: $1 (rc=$2)"); echo; echo "✗ $1 (rc=$2)"
  fi
  mark printed "$1"
}
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
# (a mark with the time from bash 5's EPOCHREALTIME starts no process; one with
# a perl took seconds at a load of 100, and what the cases measure between two
# marks, the gap of the stop's end, counted it. Where there is no EPOCHREALTIME
# (bash 3.2) the cases that measure that gap give FAKE_STAMPS=1: the mark writes
# "-" for its time and starts nothing, and watch.pl, which reads the log every
# 20 ms, writes "stamp WORD1 WORD2 TIME" for the line when it first sees it;
# stop_gap reads the stamp. Every other case keeps the time of a perl, since
# what reads those marks (overlap, sequential, printed_early) has no watcher)
mark() {
  local t
  if [ -n "${EPOCHREALTIME:-}" ]; then t="${EPOCHREALTIME/,/.}"
  elif [ -n "${FAKE_STAMPS:-}" ]; then t=-
  else t="$(now)"; fi
  printf '%s %s %s %s %s\n' "$1" "$2" "$t" "$JNV_RUN_ROOT" "${JNV_KERNEL_SPEC_SRC:-}" >> "$FAKE_LOG"
}
# nap SECS: sleep SECS; from 10 s on through jnv_life, so that the sleeper ends with this spec (a number like 12 or 60.5)
nap() {
  case "$1" in
    [1-9][0-9]*) perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep "$1" ;;
    *) sleep "$1" ;;
  esac
}
# owner_alive: this spec's shell still runs; the waits of a section that last long end with it
owner_alive() { [ "${JNV_SPEC_OWNER:-0}" -le 1 ] || kill -0 "$JNV_SPEC_OWNER" 2> /dev/null; }
# fake NAME SECS LINES RC [SAID]: LINES lines of output, then SAID as it was
# given, SECS of sleep, then (with SAID) a line on stderr and one more on
# stdout, so the stderr line has its place between them; status RC. The
# process group of its shell goes in FAKE_LOG, and in the seq set also the
# file its output goes to ("out NAME DEVICE INODE"). With FAKE_TOP=N it
# waits, after its start mark, until FAKE_LOG holds N start marks (at most
# 60 s, a guard against a hang), and only then sleeps: the sections that start together all mark
# their start before the first of them ends, however long the runner takes
# to start them, so what overlap() reads is how many the runner started at
# once, never how fast it started them (a fixed sleep stood for that, and a
# runner that needed longer than the sleep to start the last one read as one
# that started fewer)
fake() {
  local i=0 n=0
  mark start "$1"
  printf 'pgid %s %s\n' "$1" "$(ps -o pgid= -p "$$" | tr -d ' ')" >> "$FAKE_LOG"
  if [ -n "${FAKE_TOP:-}" ]; then
    while [ "$(grep -c '^start ' "$FAKE_LOG")" -lt "$FAKE_TOP" ] && [ "$n" -lt 600 ] && owner_alive; do
      sleep 0.1
      n=$((n + 1))
    done
  fi
  if [ "$FAKE_SET" = seq ]; then
    python3 -I -c 'import os, sys; s = os.fstat(0); print("out", sys.argv[1], s.st_dev, s.st_ino)' "$1" \
      <&1 >> "$FAKE_LOG"
  fi
  while [ "$i" -lt "$3" ]; do echo "$1 line $i${JNV_SHARD:+ block $JNV_SHARD}"; i=$((i + 1)); done
  [ "$#" -lt 5 ] || printf '%s\n' "$5"
  nap "$2"
  if [ "$#" -ge 5 ]; then
    echo "$1 said this on stderr" >&2
    echo "$1 then this on stdout"
  fi
  mark end "$1"
  return "$4"
}
# block NAME: fails in block 2 only; as block 2 (JNV_SHARD=2/K) it also
# records a leak in its run's leaks file (as leakrec does, with pid 4252),
# which only that block's own run can report; the other blocks and every
# other run of its suite stay clean, so that one check alone must fail the
# verdict
block() {
  mark start "$1"
  echo "$1 block ${JNV_SHARD:-none}"
  case "${JNV_SHARD:-}" in
    2/*) printf '%s\t%s\t%s\n' "fake.sh session s" 4252 "sleep 99" >> "$JNV_RUN_ROOT/leaks" ;;
  esac
  mark end "$1"
  [ "${JNV_SHARD:-}" != 2/3 ] || return 4
}
# traceenv NAME: says what JNV_STOP_TRACE is in this section's run ("NAME trace
# unset": the runner gives none of its runs the stop's trace file)
traceenv() {
  mark start "$1"
  echo "$1 trace ${JNV_STOP_TRACE-unset}"
  mark end "$1"
}
# leaker NAME: leaves an orphan whose working dir is in the run dir
leaker() {
  mark start "$1"
  ( cd "$JNV_RUN_ROOT" && { perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 120 & echo "$!" > "$FAKE_LOG.orphan"; } )
  mark end "$1"
}
# suicide NAME: KILLs the shell of its own run, so the run never gets to its
# leftover check (and its dir stays for the next run's sweep)
suicide() { mark start "$1"; kill -KILL "$$"; }
# holder NAME: keeps the other runs busy: it is `fake NAME 2 1 0`, and with FAKE_HOLD_OTHERS set it also stays until B's
# first run has ended and then until B's second run has started or 10 s have passed (at most 40 s in all), so that a runner
# that starts a second run while another run still goes (instead of after every other run has ended) is seen by this run,
# whatever the load does to how fast it reaps B's first run. With FAKE_HOLD_FILE=FILE it stays instead until FILE
# exists (at most 90 s, under the fake suite's deadline), so that a case can stop the suite while B waits for its run
# alone, at any load
holder() {
  local n=0
  [ -n "${FAKE_HOLD_OTHERS:-}" ] || [ -n "${FAKE_HOLD_FILE:-}" ] || { fake "$1" 2 1 0; return $?; }
  mark start "$1"
  echo "$1 line 0"
  sleep 2
  if [ -n "${FAKE_HOLD_FILE:-}" ]; then
    while [ ! -e "$FAKE_HOLD_FILE" ] && [ "$n" -lt 900 ] && owner_alive; do sleep 0.1; n=$((n + 1)); done
    mark end "$1"
    return 0
  fi
  while ! grep -q '^end B#1 ' "$FAKE_LOG" && [ "$n" -lt 400 ] && owner_alive; do sleep 0.1; n=$((n + 1)); done
  n=0
  while ! grep -q '^start B#2 ' "$FAKE_LOG" && [ "$n" -lt 100 ] && owner_alive; do sleep 0.1; n=$((n + 1)); done
  mark end "$1"
}
# qfake NAME: a section that cannot decide its timing with the others running (B11). Its first execution
# ("NAME#1", found by a marker file of its own) writes why into $JNV_SECTION_QUIET when the runner gave it one,
# and ends with FAKE_B1_RC (0), leaving an orphan first when FAKE_B1_LEAK is set, or ending its run's shell
# before the run's leftover check (exec true) when FAKE_B1_GONE is set; a later execution ("NAME#2",
# what the runner starts for a run again alone) decides: FAKE_B2_SLEEP (0.5) s, then FAKE_B2_RC (0); a third
# ("NAME#3", that run once more in itself with JNV_SECTION_AGAIN) ends with FAKE_B3_RC (0). Every
# execution marks its start and end under its name (NAME[S/K] for a block) and says in FAKE_LOG whether it had
# JNV_SECTION_QUIET; a runner that gives none (JNV_JOBS=1, or one that has no such rule) runs it once, as NAME#1,
# with the status of a first run.
qfake() {
  local n=1 id ran
  ran="$FAKE_LOG.ran.$FAKE_SUITE_PID.$1${JNV_SHARD:+.${JNV_SHARD%/*}-${JNV_SHARD#*/}}"
  if [ -e "$ran.2" ]; then n=3; elif [ -e "$ran" ]; then n=2; : > "$ran.2"; fi
  : > "$ran"
  id="$1${JNV_SHARD:+[$JNV_SHARD]}#$n"
  mark start "$id"
  printf 'env %s quiet=%s\n' "$id" "$([ -n "${JNV_SECTION_QUIET:-}" ] && echo set || echo unset)" >> "$FAKE_LOG"
  printf 'rerunenv %s %s\n' "$id" "${JNV_SUITE_RERUN-unset}" >> "$FAKE_LOG"
  if [ "$n" = 1 ]; then
    if [ -n "${FAKE_B1_NONL:-}" ]; then printf '%s' "$1 first run, no newline at its end"; else echo "$1 first run${JNV_SHARD:+ block $JNV_SHARD}"; fi
    [ -z "${FAKE_B1_LEAK:-}" ] || ( cd "$JNV_RUN_ROOT" && { perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 120 & echo "$!" > "$FAKE_LOG.orphan"; } )
    if [ -z "${JNV_SECTION_QUIET:-}" ]; then :
    elif [ -n "${FAKE_B1_EMPTY:-}" ]; then : > "$JNV_SECTION_QUIET"
    else echo "$1 could not decide with the others running" > "$JNV_SECTION_QUIET"; fi
    mark end "$id"
    [ -z "${FAKE_B1_GONE:-}" ] || exec true
    return "${FAKE_B1_RC:-0}"
  fi
  if [ "$n" = 3 ]; then
    # a third execution: the run alone run once more in itself (JNV_SECTION_AGAIN), FAKE_B3_RC (0)
    echo "$1 third run"
    mark end "$id"
    return "${FAKE_B3_RC:-0}"
  fi
  printf 'againenv %s %s\n' "$id" "$([ -n "${JNV_SECTION_AGAIN:-}" ] && echo set || echo unset)" >> "$FAKE_LOG"
  echo "$1 alone run${JNV_SHARD:+ block $JNV_SHARD}"
  [ -z "${FAKE_B2_TESTENV:-}" ] || echo "test env: $1 alone run could not remove its run dir"
  nap "${FAKE_B2_SLEEP:-0.5}"
  mark end "$id"
  return "${FAKE_B2_RC:-0}"
}
# leakrec NAME: records a leak in its run's leaks file the way the session
# and server stops of tests/lib/screen/tmux.sh do (LABEL, PID, COMMAND, tab
# separated), and passes; that file goes when its run is removed, so only
# the run's own leftover check can report it
leakrec() {
  mark start "$1"
  printf '%s\t%s\t%s\n' "fake.sh session s" 4242 "sleep 99" >> "$JNV_RUN_ROOT/leaks"
  mark end "$1"
}
# quiet NAME: waits on a 60 s child in the foreground that writes only into
# this section's own run, as a real section's nvim, python or kernel does,
# never onto the output file in the suite's run; a shell waiting on it runs
# its TERM trap only when it returns. Its shell's pid and the child's go in
# FAKE_LOG (the child keeps its pid through exec). With FAKE_SLOW_EXIT=N an
# exit hook makes the run's exit take N s more, then says "exited NAME" (in
# FAKE_LOG) and, on the run's stderr, a line with a NUL byte in it and then
# what test_env.sh says of a run dir it cannot remove ("test env: could not
# remove the run dir ..."): the stop passes the second on, NUL byte or not.
# With FAKE_STUCK=NAME, NAME's child does not end on TERM, as an nvim that a
# TERM reaches inside vim.fn.system() never ends (its exit path waits for
# that call's child, which the call releases only once it gets control
# back), and it runs as marker_spec and exit_spec in tests/run_all.sh run
# nvim: in a subshell of a command substitution, its output into that only.
# It writes "termseen NAME TIME" when the TERM reaches it (the case reads the
# time of its KILL from outside, see watch.pl) and "armed NAME" once it can write that (the cases signal after it: a TERM
# that comes while that perl still loads, seconds on a loaded machine, kills it before). A TERM ends that subshell (it resets the trap), and the shell runs its
# TERM trap while it reads the substitution, so the shell ends and its run
# is removed at once; the child, reparented and holding no file of a run,
# is left to the stop alone.
# With FAKE_LATE=NAME, NAME's shell runs a first child that waits for the
# file FAKE_RELEASE (at most 60 s; "childdone NAME" once it has ended) and
# the 60 s one after it ("late NAME PID"), as a section's shell goes from
# one command to the next; a shell that has a TERM to act on starts no next
# command. Nothing in it is a time: sig_case writes the file once the stop
# has begun to list the processes, which a stop does after it stopped the
# shells (STOP), so the first child ends in the listing, never before.
# With FAKE_KICK=NAME, NAME's child sends INT to the suite once it runs
# ("kick NAME" goes in FAKE_LOG just before). Every one of them prints a line
# of its own first ("NAME waits for its child"): what the stop passes on of
# a run it took.
# With FAKE_EXITHOLD=NAME, NAME's command ends at once and its exit hook holds
# the run's exit until the file FAKE_EXITGO exists (exithold.pl, given as
# FAKE_EXITHOLD_PL; no child). FAKE_EXITWORK=NAME gives NAME the same exit hook
# and leaves the rest of NAME as it is (its child, which sends the INT with
# FAKE_KICK). With FAKE_HIDE=NAME, NAME's child is one that
# this spec's ps leaves out of every listing of the processes until the stop's
# snapshot (FAKE_HIDE_FILE names the file its pid goes in), and ignores TERM.
# With FAKE_TERMKID=NAME, NAME's child ignores TERM and has started, before it
# writes "armed NAME", a process of its own in a session of its own that names
# nothing of the run (its working dir is /, no file of the run is open, its
# command line is a bare sleep): its pid goes in FAKE_HIDE_FILE, so that this
# spec's ps leaves it out of the stop's listings until the snapshot, and in
# FAKE_LOG as "termkid NAME PID". With FAKE_TERMORPHAN=NAME the TERM handler of
# NAME's child starts such a process in the child's own group (no session of
# its own), writes "orphan NAME PID" and ends the child at once: that process
# has no parent in the run any more and names nothing of the run either. It runs
# FAKE_ORPHAN_CODE (perl code that ends in the call of jnv_life; a bare jnv_life when unset), which can ignore TERM.
quiet() {
  local out
  mark start "$1"
  printf 'shell %s %s\n' "$1" "$$" >> "$FAKE_LOG"
  echo "$1 waits for its child"
  if [ -n "${FAKE_SLOW_EXIT:-}" ]; then
    jnv_on_exit "sleep $FAKE_SLOW_EXIT; echo 'exited $1' >> \"\$FAKE_LOG\"; printf 'before\\0after\\n' >&2; echo \"test env: could not remove the run dir \$JNV_RUN_ROOT (the next run made in \${JNV_RUN_ROOT%/*} removes it)\" >&2"
  fi
  if [ "${FAKE_EXITWORK:-}" = "$1" ]; then
    jnv_on_exit "perl \"\$FAKE_EXITHOLD_PL\" $1 < /dev/null"
  fi
  if [ "${FAKE_STUCK:-}" = "$1" ]; then
    # (the ':' keeps the subshell from exec'ing sh in its place)
    out="$(sh -c 'printf "child %s %s\n" "$1" "$$" >> "$FAKE_LOG"
      exec perl -MTime::HiRes=time -e '\''$SIG{TERM} = sub { open my $f, ">>", $ENV{FAKE_LOG}; printf $f "termseen %s %.3f\n", $ARGV[0], time; close $f }; open my $a, ">>", $ENV{FAKE_LOG}; print $a "armed $ARGV[0]\n"; close $a; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'\'' "$1" sleep 300' quiet "$1" 2>&1 < /dev/null; :)"
  elif [ "${FAKE_LATE:-}" = "$1" ]; then
    sh -c 'printf "child %s %s\n" "$1" "$$" >> "$FAKE_LOG"
      perl -e '\''my $o = $ENV{JNV_SPEC_OWNER} || 0; for (1 .. 600) { last if -e $ARGV[0]; exit 0 if $o > 1 && !kill("ZERO", $o); select undef, undef, undef, 0.1 }'\'' "$FAKE_RELEASE"
      printf "childdone %s\n" "$1" >> "$FAKE_LOG"' quiet "$1" \
      > "$JNV_RUN_ROOT/quiet.out" 2>&1 < /dev/null
    sh -c 'printf "late %s %s\n" "$1" "$$" >> "$FAKE_LOG"; exec perl -e '\''eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'\'' sleep 300' quiet "$1" \
      >> "$JNV_RUN_ROOT/quiet.out" 2>&1 < /dev/null
  elif [ "${FAKE_EXITHOLD:-}" = "$1" ]; then
    # (its command ends at once and its exit holds: the hook works until
    # FAKE_EXITGO exists, so a stop comes while this run is in its own exit)
    jnv_on_exit "perl \"\$FAKE_EXITHOLD_PL\" $1 < /dev/null"
  elif [ "${FAKE_HIDE:-}" = "$1" ]; then
    # (its child is left out of every listing of every process until the
    # stop's snapshot, by this spec's stopps/ps, as a child forked while a stop
    # freezes the tree can be; it ignores TERM, so only a KILL ends it)
    sh -c 'printf "%s\n" "$$" >> "$FAKE_HIDE_FILE"; printf "child %s %s\n" "$1" "$$" >> "$FAKE_LOG"
      exec perl -MTime::HiRes=time -e '\''$SIG{TERM} = sub { open my $f, ">>", $ENV{FAKE_LOG}; printf $f "termseen %s %.3f\n", $ARGV[0], time; close $f }; open my $a, ">>", $ENV{FAKE_LOG}; print $a "armed $ARGV[0]\n"; close $a; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'\'' "$1" sleep 300' quiet "$1" \
      > "$JNV_RUN_ROOT/quiet.out" 2>&1 < /dev/null
  elif [ "${FAKE_HUNG:-}" = "$1" ]; then
    # (as a screen that runs in lanes: a bash of its own with a tmux server of
    # its own and its output in a file of the run, so that the run's cleanup
    # reaches its exit hook)
    bash "$FAKE_HUNG_LANE" "$1" > "$JNV_RUN_ROOT/lane.out" 2>&1 < /dev/null &
    wait "$!"
  elif [ "${FAKE_TERMKID:-}" = "$1" ]; then
    # (its child ignores TERM, so only a KILL ends it; the process it started
    # before it was armed is in a session of its own, under the child by
    # parent only, and left out of every listing until the snapshot)
    sh -c 'printf "child %s %s\n" "$1" "$$" >> "$FAKE_LOG"
      exec perl -MTime::HiRes=time -MPOSIX=setsid -e '\''$SIG{TERM} = sub { open my $f, ">>", $ENV{FAKE_LOG}; printf $f "termseen %s %.3f\n", $ARGV[0], time; close $f };
        defined(my $k = fork) or exit 1;
        if (!$k) { setsid(); chdir "/"; open STDIN, "<", "/dev/null"; open STDOUT, ">", "/dev/null"; open STDERR, ">", "/dev/null"; exec "perl", "-e", q(eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])), "sleep", "300" or exit 127 }
        open my $h, ">>", $ENV{FAKE_HIDE_FILE}; print $h "$k\n"; close $h;
        open my $a, ">>", $ENV{FAKE_LOG}; print $a "termkid $ARGV[0] $k\narmed $ARGV[0]\n"; close $a; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'\'' "$1" sleep 300' quiet "$1" \
      > "$JNV_RUN_ROOT/quiet.out" 2>&1 < /dev/null
  elif [ "${FAKE_TERMORPHAN:-}" = "$1" ]; then
    # (its child ends on TERM, and the process its handler started stays in
    # the child's group with no parent: the run's shell waits for the child
    # alone)
    sh -c 'printf "child %s %s\n" "$1" "$$" >> "$FAKE_LOG"
      exec perl -e '\''$SIG{TERM} = sub { defined(my $k = fork) or exit 1;
          if (!$k) { chdir "/"; open STDIN, "<", "/dev/null"; open STDOUT, ">", "/dev/null"; open STDERR, ">", "/dev/null"; exec "perl", "-e", (defined $ENV{FAKE_ORPHAN_CODE} ? $ENV{FAKE_ORPHAN_CODE} : q(eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1]))), "sleep", "300" or exit 127 }
          open my $f, ">>", $ENV{FAKE_LOG}; print $f "orphan $ARGV[0] $k\n"; close $f; exit 0 };
        open my $a, ">>", $ENV{FAKE_LOG}; print $a "armed $ARGV[0]\n"; close $a; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'\'' "$1" sleep 300' quiet "$1" \
      > "$JNV_RUN_ROOT/quiet.out" 2>&1 < /dev/null
  else
    sh -c 'printf "child %s %s\n" "$1" "$$" >> "$FAKE_LOG"
      [ -z "$2" ] || { printf "kick %s\n" "$1" >> "$FAKE_LOG"; kill -INT "$2"; }; exec perl -e '\''eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'\'' sleep 300' quiet "$1" \
      "$([ "${FAKE_KICK:-}" != "$1" ] || printf %s "$FAKE_SUITE_PID")" \
      > "$JNV_RUN_ROOT/quiet.out" 2>&1 < /dev/null
  fi
  mark end "$1"
}
# paneorph NAME MODE: a pane whose program (FAKE_PANEORPH_PL, a child of the
# pane's shell as nvim is) forks a child that leads a session of its own,
# keeps the pane's terminal and names the run dir, and is KILLed at once, as
# an nvim's TUI that crashes is: the child ("orphan NAME PID" in FAKE_LOG) has
# no parent and nothing but the pane's terminal ties it to its pane. In a
# subshell of its own, as a screen test is a script of its own: it starts its
# tmux server (tests/lib/screen/tmux.sh), and the exit of the subshell stops it
# (jnv_tmux_stop), before this section's leftover check; a watcher (JNV_WATCH,
# "srvwatch NAME PID SERVER" in FAKE_LOG) stops it when this spec is gone
# first. From the start of the server to the start of its watcher the
# subshell takes no INT, TERM, HUP or QUIT (a stop's TERM there would end it
# with the server and nothing to stop it; the stop's KILL, which comes later,
# still ends it). MODE session stops the session first (jnv_stop_session),
# MODE server leaves the session up for that exit.
paneorph() {
  local pre="$JNV_RUN_ROOT/paneorph-$1"
  mark start "$1"
  (
    source "$FAKE_REPO/tests/lib/suite/test_env.sh"
    q_traps="$(trap -p INT TERM HUP QUIT)"
    trap '' INT TERM HUP QUIT
    source "$FAKE_REPO/tests/lib/screen/tmux.sh"
    q_srv="$(_jnv_server_pid)"
    q_w="$(perl -e 'eval $ENV{JNV_WATCH}; die $@' "$q_srv" "$(jnv_proc_ident "$q_srv")" 300)"
    trap - INT TERM HUP QUIT; eval "$q_traps"
    printf 'srvwatch %s %s %s\n' "$1" "${q_w:-none}" "$q_srv" >> "$FAKE_LOG"
    tmux new-session -d -s q -x 80 -y 20 "perl $FAKE_PANEORPH_PL $pre $pre.orph $pre.parent; exec perl -e 'eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])' sleep 300"
    n=0
    until [ -s "$pre.orph" ] && [ -s "$pre.parent" ]; do n=$((n + 1)); [ "$n" -ge 100 ] && break; sleep 0.1; done
    tp="$(cat "$pre.parent")"
    kill -KILL "$tp"
    n=0
    until [ "$(ps -o ppid= -p "$(cat "$pre.orph")" | tr -d ' ')" != "$tp" ]; do n=$((n + 1)); [ "$n" -ge 100 ] && break; sleep 0.1; done
    printf 'orphan %s %s\n' "$1" "$(cat "$pre.orph")" >> "$FAKE_LOG"
    [ "$2" != session ] || jnv_stop_session q
  )
  mark end "$1"
}
# A terminal stops a process of a background process group that writes to
# it (with tostop set) or sets one of its modes (tostop or not), unless that
# process ignores TTOU. Each of these passes whether or not its run has a
# terminal; only such a stop holds it up.
# ttyw NAME: writes a line to the terminal from the section's shell
ttyw() {
  mark start "$1"
  if printf '%s on the terminal\r\n' "$1" 2>/dev/null > /dev/tty; then echo "$1 wrote to the terminal"; else echo "$1 has no terminal"; fi
  mark end "$1"
}
# ttyset NAME: sets a mode of the terminal and sets it back (stty)
ttyset() {
  mark start "$1"
  if { stty -echo && stty echo; } 2>/dev/null < /dev/tty; then echo "$1 set a terminal mode"; else echo "$1 has no terminal"; fi
  mark end "$1"
}
# ttyprog NAME: writes a line to the terminal from a program that puts TTOU
# and TTIN back to their defaults first, as a program libuv starts has them
# (nvim starts the backend that way, and the backend writes to /dev/tty)
ttyprog() {
  mark start "$1"
  perl -e '$SIG{$_} = "DEFAULT" for qw(TTOU TTIN);
    if (open my $t, ">", "/dev/tty") { print $t "$ARGV[0] on the terminal\r\n"; close $t; print "$ARGV[0] wrote to the terminal\n" }
    else { print "$ARGV[0] has no terminal\n" }' "$1"
  mark end "$1"
}
# ino FILE: the inode of FILE, or - when there is none
ino() {
  local n
  n="$(ls -i "$1" 2>/dev/null | awk '{ print $1 }')"
  printf '%s' "${n:--}"
}
# tsprobe NAME: "parser NAME INODE-OF-PARSER INODE-OF-SECOND-PARSER INODE-OF-QUERY CONTENT" of the
# parser and query files this run's own xdg data dir has (the set ts)
tsprobe() {
  local d="$XDG_DATA_HOME/nvim/site"
  mark start "$1"
  printf 'parser %s %s %s %s %s\n' "$1" "$(ino "$d/parser/jnvspec.so")" "$(ino "$d/parser/jnvspec2.so")" \
    "$(ino "$d/queries/jnvspec/q.scm")" "$(cat "$d/parser/jnvspec.so" 2>/dev/null)" >> "$FAKE_LOG"
  mark end "$1"
}
case "$FAKE_SET" in
  order)
    jnv_sec_group 1 "── 1/2 first ─"
    jnv_sec_add 1 A 9 1 fake A 1.5 50 0
    # B's last word has two spaces and a *, which reach B as they are (no
    # splitting, no globbing); B also writes a line to stderr
    jnv_sec_add 1 B 1 1 fake B 1 5 0 'B said:  two spaces and a *'
    jnv_sec_group 2 "── 2/2 second ─"
    jnv_sec_add 2 C 3 1 fake C 1 3 3
    jnv_sec_add 2 D 1 1 fake D 1 1 0 ;;
  conc)
    # S6 costs the most, so it starts first when they cannot all start
    jnv_sec_group 1 "── conc ─"
    # With FAKE_S6SLEEP=N S6 sleeps N s instead of 1.5 (the closed-pipe case
    # keeps it running when the suite's first write fails, see pipe_case).
    # With FAKE_GONE=N also G, right after SN in print order (it costs the
    # least, so it starts last), whose command ends its run's shell with
    # status 0 before that run's leftover check, as a command that ends in
    # an exec would; it marks nothing
    for n in 1 2 3 4 5 6; do
      c=2; s=1.5
      [ "$n" != 6 ] || { c=9; s="${FAKE_S6SLEEP:-1.5}"; }
      jnv_sec_add 1 "S$n" "$c" 1 fake "S$n" "$s" 1 0
      [ "${FAKE_GONE:-}" != "$n" ] || jnv_sec_add 1 G 1 1 exec true
    done ;;
  seq)
    jnv_sec_group 1 "── seq ─"
    # Q2 fails: one at a time must report it as several at a time do
    jnv_sec_add 1 Q1 1 1 fake Q1 0.5 1 0
    # (Q2 writes to stderr too: one at a time, that reaches the suite's
    # output in its place, as several at a time it reaches Q2's block)
    jnv_sec_add 1 Q2 1 1 fake Q2 0.5 1 5 'Q2 said:  two spaces and a *'
    jnv_sec_add 1 Q3 1 1 fake Q3 0.5 1 0 ;;
  shard)
    jnv_sec_group 1 "── shard ─"
    jnv_sec_add 1 P 1 1 fake P 0.3 1 0
    jnv_sec_add 1 S 6 3 fake S 0.3 1 0
    jnv_sec_add 1 T 3 3 block T ;;
  leak)
    jnv_sec_group 1 "── leak ─"
    jnv_sec_add 1 L 1 1 leaker L
    jnv_sec_add 1 N 1 1 fake N 0.1 1 0
    jnv_sec_add 1 K 1 1 suicide K
    jnv_sec_add 1 R 1 1 leakrec R ;;
  tty)
    jnv_sec_group 1 "── tty ─"
    jnv_sec_add 1 TW 1 1 ttyw TW
    jnv_sec_add 1 TX 1 1 ttyset TX
    jnv_sec_add 1 TY 1 1 ttyprog TY ;;
  slow)
    jnv_sec_group 1 "── slow ─"
    for n in 1 2 3 4; do jnv_sec_add 1 "W$n" 60 1 quiet "W$n"; done ;;
  ts)
    jnv_sec_group 1 "── ts ─"
    jnv_sec_add 1 T1 1 1 tsprobe T1
    jnv_sec_add 1 T2 1 1 tsprobe T2 ;;
  one)
    # one run, whose child may ignore TERM
    jnv_sec_group 1 "── one ─"
    jnv_sec_add 1 W2 60 1 quiet W2 ;;
  startwin)
    # A costs more, so it starts first
    jnv_sec_group 1 "── startwin ─"
    jnv_sec_add 1 A 2 1 quiet A
    jnv_sec_add 1 B 1 1 quiet B ;;
  exitwin)
    # O's child ends on TERM; X ends at once and holds its own exit
    # (FAKE_EXITHOLD=X)
    jnv_sec_group 1 "── exitwin ─"
    jnv_sec_add 1 O 2 1 quiet O
    jnv_sec_add 1 X 1 1 quiet X ;;
  hide)
    # H's child is hidden from the freeze (FAKE_HIDE=H)
    jnv_sec_group 1 "── hide ─"
    jnv_sec_add 1 H 1 1 quiet H ;;
  termkid)
    # K's child ignores TERM and has a process of its own in a session of its
    # own (FAKE_TERMKID=K)
    jnv_sec_group 1 "── termkid ─"
    jnv_sec_add 1 K 1 1 quiet K ;;
  hung)
    # U's lane has a process that its tmux server's stop orphans (FAKE_HUNG=U)
    jnv_sec_group 1 "── hung ─"
    jnv_sec_add 1 U 1 1 quiet U ;;
  orphan)
    # O's child ends on TERM and leaves a process in its group (FAKE_TERMORPHAN=O)
    jnv_sec_group 1 "── orphan ─"
    jnv_sec_add 1 O 1 1 quiet O ;;
  paneorph)
    # Q1 stops its session, Q2 its server, with the orphan of a killed pane
    # program in the pane (FAKE_PANEORPH_PL is the program)
    jnv_sec_group 1 "── paneorph ─"
    jnv_sec_add 1 Q1 1 1 paneorph Q1 session
    jnv_sec_add 1 Q2 1 1 paneorph Q2 server ;;
  tracechild)
    jnv_sec_group 1 "── tracechild ─"
    jnv_sec_add 1 T 1 1 traceenv T ;;
  psfail)
    # A long section and a short one (FAKE_PARENT_PSFAIL=1: the runner's check of who is its child gets no listing, and
    # FAKE_WAIT_SPY=1 notes a wait for a run that still runs)
    jnv_sec_group 1 "── psfail ─"
    jnv_sec_add 1 LONG 9 1 fake LONG 12 1 0
    jnv_sec_add 1 SHORT 1 1 fake SHORT 0.5 1 0 ;;
  again)
    # B11: B cannot decide with the others running (qfake); A and C keep them busy for 2 s; D is short and
    # follows B in print order
    jnv_sec_group 1 "── again ─"
    jnv_sec_add 1 A 3 1 holder A
    jnv_sec_add 1 B 2 1 qfake B
    jnv_sec_add 1 C 3 1 holder C
    jnv_sec_add 1 D 1 1 fake D 0 1 0 ;;
  again2)
    # B11: B asks, and so does each of the two blocks of E (a split section): they run again one at a time
    jnv_sec_group 1 "── again2 ─"
    jnv_sec_add 1 A 3 1 holder A
    jnv_sec_add 1 B 2 1 qfake B
    jnv_sec_add 1 E 2 2 qfake E
    jnv_sec_add 1 D 1 1 fake D 0 1 0 ;;
esac
[ "${1:-}" = --section ] && jnv_sec_child "${2:-}"
FAKE_SUITE_PID=$$
export FAKE_SUITE_PID
jnv_sec_jobs
# With FAKE_STOPMARK=1 "stopdone suite TIME" goes in FAKE_LOG when the stop is
# over: this hook was added before jnv_sec_run added the stop, so it runs
# right after it (the last added first). The cases read from it how long the
# stop kept the suite after the last process it waited for had ended.
[ -z "${FAKE_STOPMARK:-}" ] || jnv_on_exit 'mark stopdone suite'
printf 'suiteroot %s\n' "$JNV_RUN_ROOT" >> "$FAKE_LOG"
[ "$FAKE_SET" != ts ] || printf 'suiteparser %s %s %s\n' "$(ino "$XDG_DATA_HOME/nvim/site/parser/jnvspec.so")" \
  "$(ino "$XDG_DATA_HOME/nvim/site/parser/jnvspec2.so")" "$(ino "$XDG_DATA_HOME/nvim/site/queries/jnvspec/q.scm")" >> "$FAKE_LOG"
echo "suite run: $JNV_RUN_ROOT"
echo "suite pgid: $(ps -o pgid= -p "$$" | tr -d ' ')"
echo "jobs: $JNV_SEC_JOBS"
[ -z "${FAKE_SLOWSTART:-}" ] || : > "$FAKE_SLOWSTART"
# With FAKE_HOLD=1 the suite holds open the instant between the "&" that
# starts run 0 (A in the startwin set) and the recording of its pid, on any
# runner: the runner's own _jnv_sec_start_bg, renamed, starts it, then run 0
# is put back as it is in that instant (no pid recorded, still waiting; $!
# names it), "held PID" goes in FAKE_LOG, and the suite waits there, as a
# slow command between the two would, for an INT to end it (at most 60 s, a
# guard against a hang: A's own run has to be made first, which a loaded
# machine stretches; then "released" goes in FAKE_LOG, run 0 is recorded
# again and the suite goes on).
if [ -n "${FAKE_HOLD:-}" ]; then
  eval "$(declare -f _jnv_sec_start_bg | sed '1s/^_jnv_sec_start_bg/_fake_start_bg/')"
  _jnv_sec_start_bg() {
    local n=0 pid state
    _fake_start_bg "$@"
    [ "$1" = 0 ] || return 0
    pid="${_JJ_PID[0]}"
    state="${_JJ_STATE[0]}"
    _JJ_PID[0]=""
    _JJ_STATE[0]=0
    printf 'held %s\n' "$pid" >> "$FAKE_LOG"
    while [ "$n" -lt 600 ] && owner_alive; do sleep 0.1; n=$((n + 1)); done
    printf 'released\n' >> "$FAKE_LOG"
    _JJ_PID[0]="$pid"
    _JJ_STATE[0]="$state"
  }
fi
# (as tests/run_all.sh does: an inherited JNV_SECTION_QUIET is no run's own; with FAKE_KEEP_QUIET=1 it stays, to
# check that the runner itself keeps it from every run that is not a first one with others running)
[ -n "${FAKE_KEEP_QUIET:-}" ] || unset JNV_SECTION_QUIET
# With FAKE_PROGSHIM=DIR the stop (it runs in a subshell of its own) has DIR first
# on its PATH and FAKE_IN_STOP=1: the progshims there write "prog NAME" to
# FAKE_LOG for every program the stop starts of their set (and wait first, with
# FAKE_STOP_DELAY), and nothing else sees them. The stop's own body is copied under
# _jnv_sec_stop_real; the hook the runner adds calls this wrapper by name.
if [ -n "${FAKE_PROGSHIM:-}" ]; then
  eval "$(declare -f _jnv_sec_stop | sed '1s/^_jnv_sec_stop/_jnv_sec_stop_real/')"
  _jnv_sec_stop() {
    export FAKE_IN_STOP=1
    PATH="$FAKE_PROGSHIM:$PATH"
    _jnv_sec_stop_real "$@"
  }
fi
# What a lost status, a late status file, a held pid and a bad listing do to the runner (functions named for the builtin or
# the program, defined here, so in the runner only: a section's run is started above; bash 3.2 safe):
#   FAKE_WAIT_LOST=NAME[#2]: the wait for the run of section NAME (its second run with #2) reaps it and answers 127, as bash
#     does for a child whose status it no longer holds; "waitlost NAME#N" goes in FAKE_LOG
#   FAKE_STATUS_LATE=NAME: the first look at the status file of NAME's run answers "not yet" once the run has ended, though the
#     file is there, as a status that is written after the pid is gone; "statuslate NAME" goes in FAKE_LOG
#   FAKE_KILL0_HELD=NAME: the pid test of NAME's run keeps answering "there" after the run has ended, as a pid held by
#     something that is not the run
#   FAKE_PARENT_PSFAIL=1: the listing of the pids and parents of the runner and its runs comes back empty, with status 0
#   FAKE_WAIT_SPY=1: a wait for a run that still runs (it blocks the runner until that run ends) puts "waitlive NAME" in FAKE_LOG
#   FAKE_PARENT_PSSLOW=N: the same listing puts "psparents S" (S is $SECONDS) in FAKE_LOG, sends TERM to the runner (by pid) and
#     takes N s more before it answers, as a ps that a loaded machine is slow to start
# _fake_run_of PID: _FAKE_NAME and _FAKE_TRY of the run the runner started as PID, or 1
_fake_run_of() {
  local j=0
  _FAKE_NAME=""; _FAKE_TRY=""
  while [ "$j" -lt "$_JJ_N" ]; do
    if [ "${_JJ_PID[$j]:-}" = "$1" ]; then
      _FAKE_NAME="${_JS_NAME[${_JJ_SEC[$j]}]}"; _FAKE_TRY="${_JJ_TRY[$j]:-0}"
      return 0
    fi
    j=$((j + 1))
  done
  return 1
}
if [ -n "${FAKE_WAIT_LOST:-}" ] || [ -n "${FAKE_WAIT_SPY:-}" ]; then
  wait() {
    local rc lost="${FAKE_WAIT_LOST:-}" second=0
    lost="${lost%#2}"
    [ "${FAKE_WAIT_LOST:-}" = "$lost" ] || second=1
    if [ -n "${FAKE_WAIT_SPY:-}" ] && [ "$#" = 1 ] && builtin kill -0 "$1" 2> /dev/null && _fake_run_of "$1"; then
      printf 'waitlive %s\n' "$_FAKE_NAME" >> "$FAKE_LOG"
    fi
    builtin wait "$@"
    rc=$?
    if [ -n "$lost" ] && [ "$#" = 1 ] && _fake_run_of "$1" && [ "$_FAKE_NAME" = "$lost" ] && [ "$_FAKE_TRY" = "$second" ]; then
      printf 'waitlost %s#%s\n' "$lost" "$((second + 1))" >> "$FAKE_LOG"
      return 127
    fi
    return "$rc"
  }
fi
if [ -n "${FAKE_STATUS_LATE:-}" ] && type _jnv_sec_status > /dev/null 2>&1; then
  eval "$(declare -f _jnv_sec_status | sed '1s/^_jnv_sec_status/_fake_status_real/')"
  _jnv_sec_status() {
    local i="${_JJ_SEC[$1]}" n=0
    if [ "${_JS_NAME[$i]}" = "$FAKE_STATUS_LATE" ] && [ ! -e "$FAKE_LOG.statuslate" ] && _fake_status_real "$1"; then
      : > "$FAKE_LOG.statuslate"
      while kill -0 "${_JJ_PID[$1]}" 2> /dev/null && [ "$n" -lt 100 ]; do sleep 0.05; n=$((n + 1)); done
      printf 'statuslate %s\n' "$FAKE_STATUS_LATE" >> "$FAKE_LOG"
      return 1
    fi
    _fake_status_real "$1"
  }
fi
if [ -n "${FAKE_KILL0_HELD:-}" ]; then
  kill() {
    if [ "$#" = 2 ] && [ "$1" = -0 ] && _fake_run_of "$2" && [ "$_FAKE_NAME" = "$FAKE_KILL0_HELD" ]; then
      return 0
    fi
    builtin kill "$@"
  }
fi
if [ -n "${FAKE_PARENT_PSFAIL:-}" ] || [ -n "${FAKE_PARENT_PSSLOW:-}" ]; then
  ps() {
    case " $* " in
      *" -A -o ppid=,pid= "*)
        if [ -n "${FAKE_PARENT_PSSLOW:-}" ]; then
          printf 'psparents %s\n' "$SECONDS" >> "$FAKE_LOG"
          builtin kill -TERM "$$"
          nap "$FAKE_PARENT_PSSLOW"
          command ps "$@"
          return
        fi
        printf 'psfail\n' >> "$FAKE_LOG"; return 0 ;;
    esac
    command ps "$@"
  }
fi
jnv_sec_run "$FAKE_SELF" section
echo
echo "── hygiene ─"
leak=0
jnv_sec_hygiene || leak=1
python3 -I "$JNV_REPO/tests/lib/suite/run_procs.py" scan --grace 15 --kill || leak=1
section "no leftover processes" "$leak"
echo "RESULTS: $PASS passed, $FAIL failed"
for s in ${SECTIONS[@]+"${SECTIONS[@]}"}; do echo "    $s"; done
jnv_sec_rerun_lines
exit $FAIL
SUITE
SUITE_PATH="$W/suite.sh"

# on_tty.py TERM-OUT LIMIT CMD...: CMD as the foreground job of a new pseudo
# terminal (its controlling terminal) with tostop set, stdin from /dev/null,
# stdout and stderr this program's; what reaches the terminal goes to
# TERM-OUT. From LIMIT s after its start on, while CMD still runs, it looks
# once a second for processes under CMD that the terminal stopped; once one
# is, they are named on stderr, tostop is cleared, those that are not a shell
# are KILLed and the rest continued, so that CMD ends and every run removes
# its dir; the status is then 124, else CMD's. Only a stop makes 124: a CMD
# that is slow on a loaded host and has nothing stopped runs to its end
# (bounded gives it the spec's DEADLINE).
cat > "$W/on_tty.py" <<'ONTTY'
import os, pty, select, signal, subprocess, sys, termios, time
term_out, limit, cmd = sys.argv[1], float(sys.argv[2]), sys.argv[3:]
out = os.dup(1)
pid, fd = pty.fork()
if pid == 0:
    a = termios.tcgetattr(0)
    a[3] |= termios.TOSTOP
    termios.tcsetattr(0, termios.TCSANOW, a)
    # the terminal stays open here and in every child (macOS: once its last
    # descriptor is closed, /dev/tty fails with ENXIO)
    keep = os.dup(0)
    os.set_inheritable(keep, True)
    n = os.open(os.devnull, os.O_RDONLY)
    os.dup2(n, 0); os.dup2(out, 1); os.dup2(out, 2)
    os.execvp(cmd[0], cmd)
os.close(out)
def under(root):
    rows = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,stat=,comm="],
                          capture_output=True, text=True).stdout.splitlines()
    kids, info = {}, {}
    for r in rows:
        f = r.split(None, 3)
        if len(f) == 4:
            kids.setdefault(int(f[1]), []).append(int(f[0])); info[int(f[0])] = (f[2], f[3])
    got, q = [], [root]
    while q:
        for k in kids.get(q.pop(), []):
            got.append(k); q.append(k)
    return [(p,) + info[p] for p in got if p in info]
t0, seen, fired, code = time.time(), b"", False, None
look = t0 + limit
owner = int(os.environ.get("JNV_SPEC_OWNER") or 0)
while code is None:
    if owner > 1:
        try:
            os.kill(owner, 0)
        except ProcessLookupError:
            sys.exit(0)
    if select.select([fd], [], [], 0.2)[0]:
        try:
            seen += os.read(fd, 4096)
        except OSError:
            pass
    done, st = os.waitpid(pid, os.WNOHANG)
    if done:
        code = os.waitstatus_to_exitcode(st)
    elif not fired and time.time() >= look:
        look = time.time() + 1
        stopped = [x for x in under(pid) if "T" in x[1]]
        if not stopped:
            continue
        fired = True
        print("stopped by the terminal: %s" % " ".join(
            "%d(%s)" % (p, os.path.basename(c)) for p, _, c in stopped), file=sys.stderr)
        a = termios.tcgetattr(fd)
        a[3] &= ~termios.TOSTOP
        termios.tcsetattr(fd, termios.TCSANOW, a)
        for p, _, c in stopped:
            try:
                os.kill(p, signal.SIGKILL if "bash" not in os.path.basename(c) else signal.SIGCONT)
            except ProcessLookupError:
                pass
try:
    while select.select([fd], [], [], 0)[0]:
        b = os.read(fd, 4096)
        if not b:
            break
        seen += b
except OSError:
    pass
open(term_out, "wb").write(seen)
sys.exit(124 if fired else (code if code >= 0 else 128 - code))
ONTTY
ON_TTY_PY="$W/on_tty.py"

# suite SET OUT [ENV=VAL...]: the fake suite as a suite of its own (the run
# variables dropped), its output in OUT; returns its status. FAKE_LOG is
# emptied first. JNV_KEEP_RUN is dropped too: a rerun of a red suite with
# JNV_KEEP_RUN=1 keeps this spec's run, never the fake suites' (a kept run
# says so in the output and stays on disk, which B2, B4 and B7 check). With
# SUITE_SECTION=NAME it runs as `suite.sh --section NAME`, by hand: without
# the JNV_SECTION_REC the runner gives a section's run.
# JUPYNVIM_TEST_TS_SITE and JNV_SEED_LINK are dropped too (the ts cases of B4
# give their own): a caller's setting of either must not change what the fake
# suites seed. JUPYNVIM_TEST_KERNEL_PYTHON is dropped as well: with it every run writes a
# kernelspec of its own (JNV_KERNEL_SPEC_SRC=synthesized) and none copies
# one, so B4 could not tell a seeded run from one that read the user's dirs.
# This spec's run has already written that interpreter into its kernelspec,
# which the fake suite's run copies, as its sections copy the suite's.
# With SUITE_TTY=1 it runs on a terminal of its own (on_tty.py, tostop set,
# a stop looked for from 20 s on); with SUITE_STDIN=FILE its stdin is FILE, not /dev/null. It
# runs under a deadline (bounded).
suite() {
  local set="$1" out="$2"; shift 2
  : > "$W/log"
  bounded "$out" "the fake suite '$set' (${out##*/})" \
    env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_JOBS -u JNV_KEEP_RUN \
    -u JNV_SECTION_REC -u JNV_SECTION_QUIET -u JUPYNVIM_TEST_KERNEL_PYTHON -u JNV_SEED_LINK -u JUPYNVIM_TEST_TS_SITE \
    -u JNV_SUITE_RERUN FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET="$set" FAKE_LOG="$W/log" "$@" \
    ${SUITE_TTY:+python3 -I "$W/on_tty.py" "$W/tty.term" 20} \
    ${SUITE_STDIN:+sh -c 'exec "$@" < "$0"' "$SUITE_STDIN"} \
    "${SUITE_BASH:-$BASH}" "$SUITE_PATH" ${SUITE_SECTION:+--section "$SUITE_SECTION"}
}

# overlap LOG: the most sections running at once, from the start and end marks
overlap() {
  python3 -I -c '
import sys
ev = []
for line in open(sys.argv[1]):
    f = line.split()
    if len(f) >= 3 and f[0] in ("start", "end"):
        ev.append((float(f[2]), 1 if f[0] == "start" else -1))
ev.sort(key=lambda e: (e[0], e[1]))
cur = top = 0
for _, d in ev:
    cur += d
    top = max(top, cur)
print(top)' "$1"
}
# starts LOG: the names in the order they started
starts() { awk '$1 == "start" { printf "%s ", $2 }' "$1"; }
# sequential LOG: every start comes after the end before it
sequential() {
  python3 -I -c '
import sys
ev = [l.split() for l in open(sys.argv[1]) if l.split()[:1] in (["start"], ["end"])]
last_end = 0.0
for f in ev:
    t = float(f[2])
    if f[0] == "start" and t < last_end:
        sys.exit(1)
    if f[0] == "end":
        last_end = t
' "$1"
}
has() { grep -qF -- "$2" "$1"; }
lacks() { ! grep -qF -- "$2" "$1"; }
# leak_under NAME [OUT [BLOCK [PID]]]: right under the line "NAME:" (for a
# block of a split section also "NAME [BLOCK]:") in OUT (default the B6
# run's) come the heading of a leaks record and the line leakrec writes
# (block writes it with the PID of its block)
leak_under() {
  awk -v name="$1:" -v alt="$1 [${3:-}]:" -v want="$(printf 'fake.sh session s\t%s\tsleep 99' "${4:-4242}")" '
    $0 == name || $0 == alt { getline a; getline b
                 if (index(a, "processes a test left running") == 1 && b == want) ok = 1 }
    END { exit !ok }' "${2:-$W/leak}"
}
# block_leak NAME K OUT: in OUT the leaks record of NAME's block 2 (pid
# 4252) comes right under that block's label ("NAME [2/K]:", or "NAME:" when
# the label leaves the block out), and it is the only record under NAME's
# labels (its other blocks recorded none)
block_leak() {
  leak_under "$1" "$3" "2/$2" 4252 || return 1
  [ "$(awk -v name="$1" -v k="$2" -v pre="$(printf 'fake.sh session s\t')" '
    function label(l,  s) {
      if (l == name ":") return 1
      for (s = 1; s <= k; s++) if (l == name " [" s "/" k "]:") return 1
      return 0
    }
    label($0) { getline a; getline b
                if (index(a, "processes a test left running") == 1 && index(b, pre) == 1) n++ }
    END { print n + 0 }' "$3")" = 1 ]
}

# ── B1 the blocks ───────────────────────────────────────
echo "B1 the blocks of a split screen test"
blocks_cover() {
  local n k s want lo hi size min max
  for n in 0 1 2 3 4 5 7 11 15 22 23; do
    for k in 1 2 3 4 5 6 7 8 11 12; do
      want=1; min=999; max=0; s=1
      while [ "$s" -le "$k" ]; do
        JNV_SHARD="$s/$k" jnv_shard_range "$n" || return 1
        lo="$JNV_SHARD_LO"; hi="$JNV_SHARD_HI"
        [ "$lo" -eq "$want" ] || return 1
        size=$((hi - lo + 1))
        [ "$size" -ge 0 ] || return 1
        [ "$size" -lt "$min" ] && min="$size"
        [ "$size" -gt "$max" ] && max="$size"
        want=$((hi + 1)); s=$((s + 1))
      done
      [ "$want" -eq $((n + 1)) ] && [ $((max - min)) -le 1 ] || return 1
    done
  done
}
chk "K blocks take every one of N cases once, in order, sizes within one" blocks_cover
unset_all() { ( unset JNV_SHARD; jnv_shard_range 22 && [ "$JNV_SHARD_LO" = 1 ] && [ "$JNV_SHARD_HI" = 22 ] && [ -z "$JNV_SHARD_DESC" ] ); }
chk "without JNV_SHARD every case runs" unset_all
desc_ok() { ( JNV_SHARD=2/11; jnv_shard_range 22 && [ "$JNV_SHARD_DESC" = "part 2 of 11: cases 3 to 4 of 22" ] ); }
chk "a block names its cases (part 2 of 11: cases 3 to 4 of 22)" desc_ok
bad_shards() {
  local v
  for v in 3 0/2 3/2 a/b 1/0 1/2/3 /2 2/ " 1/2" "1 /2"; do
    ( JNV_SHARD="$v"; jnv_shard_range 5 ) 2>/dev/null && return 1
  done
  return 0
}
chk "a JNV_SHARD that is not S/K with 1 <= S <= K is refused" bad_shards

# ── B2 the output ───────────────────────────────────────
echo "B2 each section whole, in order, the same summary and status"
expect_order() {
  local i
  echo
  echo "── 1/2 first ─"
  i=0; while [ "$i" -lt 50 ]; do echo "A line $i"; i=$((i + 1)); done
  echo; echo "✓ A"
  i=0; while [ "$i" -lt 5 ]; do echo "B line $i"; i=$((i + 1)); done
  # its last word as given, then its stderr, in its own block
  echo "B said:  two spaces and a *"
  echo "B said this on stderr"
  echo "B then this on stdout"
  echo; echo "✓ B"
  echo
  echo "── 2/2 second ─"
  i=0; while [ "$i" -lt 3 ]; do echo "C line $i"; i=$((i + 1)); done
  echo; echo "✗ C (rc=3)"
  echo "D line 0"
  echo; echo "✓ D"
  echo
  echo "── hygiene ─"
  echo; echo "✓ no leftover processes"
  echo "RESULTS: 4 passed, 1 failed"
  printf '    %s\n' "PASS: A" "PASS: B" "FAIL: C (rc=3)" "PASS: D" "PASS: no leftover processes"
}
expect_order > "$W/order.want"
# the suite's output from its first group header on
from_groups() { echo; sed -n '/^── /,$p' "$1"; }
order_case() {
  local label="$1" b="$2" rc
  # (FAKE_TOP=4: the four all mark their start before any of them ends, see fake())
  SUITE_BASH="$b" suite order "$W/order.$label" JNV_JOBS=4 FAKE_TOP=4
  rc=$?
  chk "$label: exit status is the number of failed sections (rc $rc)" test "$rc" = 1
  from_groups "$W/order.$label" > "$W/order.$label.got"
  if ! chk "$label: every section printed whole, in print order, under its header, then the summary" \
    cmp -s "$W/order.want" "$W/order.$label.got"; then
    diff "$W/order.want" "$W/order.$label.got" | head -20
  fi
  chk "$label: the four ran at the same time ($(overlap "$W/log"))" test "$(overlap "$W/log")" = 4
}
order_case "bash $BASH_VERSION" "$BASH"
if [ -x /bin/bash ] && [ "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"')" = 3 ]; then
  order_case "bash 3.2" /bin/bash
else
  echo "  -- no bash 3.2 here (/bin/bash is not version 3)"
fi

CASE_RUNS=""
# case_bg TAG CMD...: a case (a function that starts a fake suite and makes
# its checks) in the background, in a subshell whose W is a dir of its own
# (its fake suite's log, output, flag files and deadline are its own; what
# the cases share is named outside W), and a TMPDIR of its own, $W/t, in which
# its fake suites make their runs (a run left behind by one case, as the G of
# B3 is by design, is swept by the next run made next to it, which would then
# say so in the output of a case that compares it: so the runs of one case
# are next to no other case's), its output in $W/case.TAG; the
# subshell's status is the number of its checks that failed. Fake suites take
# seconds of waiting each, which one after another set the time of this spec:
# B3's five groups and B4's ten ts suites run at once through it, and B7's
# cases run through it beside B5 and B6. The count is also written to
# $W/case.TAG.fails, as the case's last act, and case_wait reads it there
case_bg() {
  local tag="$1"
  shift
  mkdir -p "$W/case.$tag.d"
  ( case_run "$tag" "$@" ) > "$W/case.$tag" 2>&1 < /dev/null &
  CASE_RUNS="$CASE_RUNS $tag:$!"
}
# case_run TAG CMD...: what case_bg runs in the subshell of case TAG (W is the
# case's own dir from here on); the status is the number of failed checks,
# and so is $W/case.TAG.fails (of the W before), written last. A case with a
# failed check prints what its fake suites wrote, see case_evidence.
case_run() {
  local tag="$1" cf
  shift
  cf="$W/case.$tag.fails"
  W="$W/case.$tag.d"
  CASE_TAG="$tag"
  FAILS=0
  mkdir -p "$W/t"
  export TMPDIR="$W/t"
  "$@"
  [ "$FAILS" -eq 0 ] || case_evidence
  echo "$FAILS" > "$cf"
  exit "$FAILS"
}
# case_evidence: the files of the case's dir that a fake suite wrote, the
# output of the suite with the stop's messages (sig.*), its log and the marks
# of the watcher (gone), the last EVIDENCE_LINES lines of each, indented. The
# case's dir goes with this spec's run, and a stop that failed a check at a
# load nobody can set up again (a TERM that came a minute late, a TERM to a
# run's exit) can be explained from nothing else. Control characters are
# dropped (a stopped run says a line with a NUL byte).
EVIDENCE_LINES=80
case_evidence() {
  local f n
  for f in "$W"/sig.* "$W/log" "$W/gone" "$W"/try*/sig.* "$W"/try*/log "$W"/try*/gone; do
    [ -f "$f" ] || continue
    n="$(wc -l < "$f" | tr -d ' ')"
    echo "    evidence: ${f#"$W"/} ($n lines, the last $EVIDENCE_LINES):"
    tail -n "$EVIDENCE_LINES" "$f" | LC_ALL=C tr -d '\000-\010\013-\037\177' | sed 's/^/      | /'
  done
}
# keep_case: with SECSPEC_KEEP_DIR=DIR, the log and the watcher's marks of the
# stop case that ends here (its W) are copied to DIR/TAG.log and DIR/TAG.gone
# (TAG is the case's, CASE_TAG), for tools that read them (the breakdown of
# where the time of a stop goes)
keep_case() {
  [ -n "${SECSPEC_KEEP_DIR:-}" ] || return 0
  mkdir -p "$SECSPEC_KEEP_DIR" 2>/dev/null || return 0
  cp "$W/log" "$SECSPEC_KEEP_DIR/${CASE_TAG:-case}.log" 2>/dev/null || :
  cp "$W/gone" "$SECSPEC_KEEP_DIR/${CASE_TAG:-case}.gone" 2>/dev/null || :
}
# with VAR=VAL... -- CMD...: CMD with those variables set in the environment of
# the shell it runs in (a case, which case_bg runs in a subshell of its own)
with() {
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do export "$1"; shift; done
  shift
  "$@"
}
# case_wait: each case's output in the order they were started, once it has
# ended, and its failures counted here, from the count its case_run wrote
# last; a case that never got to write it (killed, or its shell ended early)
# fails. wait only reaps: the status it gives can be lost. A case that ended
# long before this (most of them) is a background child whose status bash
# keeps until it is waited for, and drops when a new child of this shell gets
# the same pid (pids come round again within minutes on a machine running
# several suites): wait then answers 127, "not a child of this shell", for a
# case whose checks all passed.
case_wait() {
  local r rc tag n
  for r in $CASE_RUNS; do
    tag="${r%%:*}"
    wait "${r#*:}" 2> /dev/null
    rc=$?
    cat "$W/case.$tag"
    n=""
    [ ! -f "$W/case.$tag.fails" ] || IFS= read -r n < "$W/case.$tag.fails" || :
    case "$n" in
      ''|*[!0-9]*)
        echo "FAIL case $tag ended without its count of failed checks (status $rc)"
        n=1 ;;
    esac
    FAILS=$((FAILS + n))
  done
  CASE_RUNS=""
}

# ── B3 several at a time ────────────────────────────────
echo "B3 JNV_JOBS"
# B3's fake suites run at once: five groups, each a case (case_bg) in a dir of its own, started
# together and printed whole in this order by case_wait (B3A to B3E: the lines are those of the
# fake suites one after another, cut between two suites). What more than one group, or a later block,
# uses is made and named before the launches (cpus, want_jobs, want_top, B3_NOCG); what B4 and B6 read
# from the default runs is read from the dir of its group once case_wait is through (B3_CONCD,
# B3_CONCD_LOG, B3_CONCD1 and the two statuses, which those groups write to rc in their dir). Inside
# a group W is the group's own dir.
b3_conc3() {
# (FAKE_TOP=3: the three that start first all mark their start before any of
# them ends, see fake())
suite conc "$W/conc3" JNV_JOBS=3 FAKE_TOP=3
chk "JNV_JOBS=3: three at a time, never more ($(overlap "$W/log"))" test "$(overlap "$W/log")" = 3
# Costs 2, 2, 2, 2, 2, 9 in print order, three at a time: S6, S1 and S2
# start together (which of them marks first is a race), the others only as
# those end. Print order would hold S6 back to the second three; equal
# costs out of print order would start S4 or S5 before S1 or S2.
longest_first() {
  # shellcheck disable=SC2046
  set -- $(starts "$W/log")
  [ "$#" = 6 ] && [ "$(printf '%s\n' "$1" "$2" "$3" | sort | tr '\n' ' ')" = "S1 S2 S6 " ]
}
chk "JNV_JOBS=3: the longest first, then equal costs in print order ($(starts "$W/log"))" longest_first
# Each section is printed as soon as it and every section before it are
# done, not once all have ended: S1 is in the first three, so it is printed
# while the last of S3, S4 and S5, which start only as the first three end,
# still runs.
printed_early() {
  python3 -I -c '
import sys
t = {}
for line in open(sys.argv[1]):
    f = line.split()
    if len(f) >= 3 and f[0] in ("end", "printed") and f[1] in ("S1", "S3", "S4", "S5"):
        t[(f[0], f[1])] = float(f[2])
try:
    p = t[("printed", "S1")]
    last = max(t[("end", n)] for n in ("S3", "S4", "S5"))
except KeyError:
    sys.exit(1)
sys.exit(0 if p < last else 1)' "$1"
}
chk "JNV_JOBS=3: each printed as soon as it and those before it are done (S1 before the last of S3 to S5 ends)" \
  printed_early "$W/log"
}
b3_seq1() {
suite seq "$W/seq1" JNV_JOBS=1
rc3s=$?
chk "JNV_JOBS=1: one after another" sequential "$W/log"
chk "JNV_JOBS=1: in print order ($(starts "$W/log"))" test "$(starts "$W/log")" = "Q1 Q2 Q3 "
# One at a time, the output, the summary and the status are those of
# several at a time (and of the sequential runner before them): the group
# header, each section whole, the failed one counted.
expect_seq() {
  echo
  echo "── seq ─"
  echo "Q1 line 0"; echo; echo "✓ Q1"
  echo "Q2 line 0"; echo "Q2 said:  two spaces and a *"; echo "Q2 said this on stderr"
  echo "Q2 then this on stdout"; echo; echo "✗ Q2 (rc=5)"
  echo "Q3 line 0"; echo; echo "✓ Q3"
  echo
  echo "── hygiene ─"
  echo; echo "✓ no leftover processes"
  echo "RESULTS: 3 passed, 1 failed"
  printf '    %s\n' "PASS: Q1" "FAIL: Q2 (rc=5)" "PASS: Q3" "PASS: no leftover processes"
}
expect_seq > "$W/seq.want"
from_groups "$W/seq1" > "$W/seq1.got"
chk "JNV_JOBS=1: exit status is the number of failed sections (rc $rc3s)" test "$rc3s" = 1
if ! chk "JNV_JOBS=1: every section printed under its header, the failed one counted, then the summary" \
  cmp -s "$W/seq.want" "$W/seq1.got"; then
  diff "$W/seq.want" "$W/seq1.got" | head -20
fi
# One at a time, each section runs in the foreground (D7): in the suite's
# own process group, so a Ctrl-C reaches it directly, and with the suite's
# output, so what it prints shows as it prints it, not when it ends.
j1_pgid="$(sed -n 's/^suite pgid: //p' "$W/seq1")"
j1_pgids() { awk '$1 == "pgid" && NF >= 3 { print $3 }' "$W/log"; }
fg_group() {
  [ -n "$j1_pgid" ] && [ "$(j1_pgids | grep -c .)" = 3 ] && [ "$(j1_pgids | sort -u)" = "$j1_pgid" ]
}
chk "JNV_JOBS=1: each in the suite's process group (suite $j1_pgid; sections $(j1_pgids | paste -sd ' ' -))" \
  fg_group
seq_out="$(python3 -I -c 'import os, sys; s = os.stat(sys.argv[1]); print(s.st_dev, s.st_ino)' "$W/seq1")"
fg_output() { [ "$(awk '$1 == "out" { print $3, $4 }' "$W/log" | grep -cxF "$seq_out")" = 3 ]; }
chk "JNV_JOBS=1: each prints straight onto the suite's output" fg_output
# and each is still a run of its own, made next to the suite's run (D7)
j1_root="$(sed -n 's/^suite run: //p' "$W/seq1")"
j1_roots() { awk '$1 == "start" { print $4 }' "$W/log"; }
j1_own_runs() {
  local r
  [ -n "$j1_root" ] && [ "$(j1_roots | sort -u | grep -c .)" = 3 ] && ! j1_roots | grep -qxF "$j1_root" || return 1
  for r in $(j1_roots); do [ "${r%/*}" = "${j1_root%/*}" ] || return 1; done
}
chk "JNV_JOBS=1: each a run of its own, next to the suite's run (three run dirs, none the suite's)" j1_own_runs
}
# (GNU nproc answers OMP_NUM_THREADS when it is set, not the CPU count: the
# runner asks without it, and so does this expectation. The default runs
# below see no cgroup quota, whatever this machine has: the quota has its
# own checks, further down.)
cpus="$(env -u OMP_NUM_THREADS -u OMP_THREAD_LIMIT nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN)"
want_jobs="$cpus"; [ "$want_jobs" -le 16 ] || want_jobs=16
want_top="$want_jobs"; [ "$want_top" -le 6 ] || want_top=6
mkdir -p "$W/nocgroup"
B3_NOCG="$W/nocgroup"
b3_concd() {
# (This run also has G, last in print order, which B6 checks; G marks
# nothing, so the six sections' marks are as they would be without it.)
suite conc "$W/concd" FAKE_GONE=6 FAKE_TOP="$want_top" _JS_CGROUP="$B3_NOCG"
rc3d=$?
chk "default: 1 per CPU, at most 16 ($cpus CPUs: $want_jobs)" grep -qx "jobs: $want_jobs" "$W/concd"
chk "default: $want_top of the six at once ($(overlap "$W/log"))" test "$(overlap "$W/log")" = "$want_top"
cp "$W/log" "$W/concd.log"
echo "$rc3d" > "$W/rc"
}
b3_concd1() {
# With 8 CPUs or more the cap of 16 hides the factor, so once more with one
# CPU: a fake nproc first on PATH (the runner asks nproc first) says 1.
# (This run also has G, between S3 and S4 in print order, which B6 checks.)
mkdir -p "$W/bin"
printf '#!/bin/sh\necho 1\n' > "$W/bin/nproc"
chmod 755 "$W/bin/nproc"
suite conc "$W/concd1" PATH="$W/bin:$PATH" FAKE_GONE=3 FAKE_TOP=1 _JS_CGROUP="$B3_NOCG"
rc3d1=$?
chk "default with one CPU (nproc says 1): 1 at a time ($(grep '^jobs: ' "$W/concd1"); $(overlap "$W/log") of the six at once)" \
  eval 'grep -qx "jobs: 1" "$W/concd1" && [ "$(overlap "$W/log")" = 1 ]'
echo "$rc3d1" > "$W/rc"
}
b3_rest() {
bad_jobs() {
  local v rc
  for v in 0 abc 2x; do
    suite conc "$W/bad" JNV_JOBS="$v"
    rc=$?
    [ "$rc" = 2 ] && has "$W/bad" "JNV_JOBS must be a whole number of 1 or more" && [ ! -s "$W/log" ] || return 1
  done
}
chk "a JNV_JOBS that is not a whole number of 1 or more stops the suite (rc 2) before any section" bad_jobs
# A value of more than six digits would wrap past 64 bits in the runner's
# arithmetic and run with 1 job, silently (18446744073709551617 is 2^64 + 1,
# 99999999999999999999 wrapped to 7766279631452241919); leading zeros are no
# digits that count.
jobs_of() {
  ( source "$REPO/tests/lib/suite/sections.sh"; JNV_JOBS="$1"; jnv_sec_jobs; echo "jobs=$JNV_SEC_JOBS" ) 2>&1
  return "$?"
}
long_jobs() {
  local v out
  for v in 1000000 99999999999999999999 18446744073709551617; do
    out="$(jobs_of "$v")"
    case "$out" in "run_all: JNV_JOBS must be a whole number of 1 or more"*) ;; *) echo "    JNV_JOBS=$v: $out"; return 1 ;; esac
    case "$out" in *jobs=*) echo "    JNV_JOBS=$v went on: $out"; return 1 ;; esac
  done
  [ "$(jobs_of 00000000000000000008)" = "jobs=8" ] && [ "$(jobs_of 999999)" = "jobs=999999" ] || { echo "    8 with leading zeros / 999999 refused"; return 1; }
}
chk "a JNV_JOBS of more than six digits stops the suite too (it would wrap past 64 bits), leading zeros do not count" long_jobs
# An empty JNV_JOBS (a setting left empty) is the default, as an unset one
# is: the same jobs and the same reason, a default one.
empty_jobs() {
  local a b
  a="$( ( source "$REPO/tests/lib/suite/sections.sh"; unset JNV_JOBS; jnv_sec_jobs; printf '%s|%s' "$JNV_SEC_JOBS" "$JNV_SEC_JOBS_WHY" ) 2>&1 )"
  b="$( ( source "$REPO/tests/lib/suite/sections.sh"; JNV_JOBS=; jnv_sec_jobs; printf '%s|%s' "$JNV_SEC_JOBS" "$JNV_SEC_JOBS_WHY" ) 2>&1 )"
  [ -n "$a" ] && [ "$a" = "$b" ] && case "$a" in [1-9]*"|default: "*) return 0 ;; esac
  echo "    unset: $a; empty: $b"
  return 1
}
chk "an empty JNV_JOBS is the default, as unset" empty_jobs
# The default and the machine. nproc, hw.ncpu and getconf do not see a CPU
# quota (docker --cpus=2 with 16 CPUs visible, a Kubernetes limit), so the
# default of 16 jobs went red on a box that could run 8; and GNU nproc
# answers OMP_NUM_THREADS when it is set, which says nothing of the CPUs.
# cg_jobs BINDIR ROOT [VAR=VAL...]: "jobs|reason" of the default, with the
# nproc in BINDIR first on PATH ("-": the machine's own) and ROOT as the
# cgroup root (a dir of this spec's making: the machine's has no say here,
# nor has the /proc/self/cgroup of the machine, a file that is not there,
# unless a VAR=VAL sets _JS_PROC_CGROUP)
mkdir -p "$W/bin16"
# (a fake GNU nproc: OMP_NUM_THREADS when set, else FAKE_NCPU, else 16, and
# at most OMP_THREAD_LIMIT when that is set)
printf '%s\n' '#!/bin/sh' 'n="${OMP_NUM_THREADS:-${FAKE_NCPU:-16}}"' \
  '[ -z "${OMP_THREAD_LIMIT:-}" ] || [ "$n" -le "$OMP_THREAD_LIMIT" ] || n="$OMP_THREAD_LIMIT"' \
  'echo "$n"' > "$W/bin16/nproc"
chmod 755 "$W/bin16/nproc"
cg_jobs() {
  local bin="$1" root="$2"
  shift 2
  ( [ "$bin" = - ] || export PATH="$bin:$PATH"
    export _JS_CGROUP="$root" _JS_PROC_CGROUP="$W/no.proc.cgroup"
    [ "$#" -eq 0 ] || export "$@"
    source "$REPO/tests/lib/suite/sections.sh"; unset JNV_JOBS; jnv_sec_jobs
    printf '%s|%s' "$JNV_SEC_JOBS" "$JNV_SEC_JOBS_WHY" ) 2>&1
}
# cg_case WHAT WANT [V2 | V1QUOTA V1PERIOD]: a cgroup root with a v2 cpu.max
# (one argument) or the v1 files (two), 16 CPUs
cg_case() {
  local what="$1" want="$2" d got
  d="$(mktemp -d "$JNV_RUN_ROOT/cg.XXXXXX")"
  case "$#" in
    3) printf '%s\n' "$3" > "$d/cpu.max" ;;
    4) mkdir -p "$d/cpu"; printf '%s\n' "$3" > "$d/cpu/cpu.cfs_quota_us"; printf '%s\n' "$4" > "$d/cpu/cpu.cfs_period_us" ;;
  esac
  got="$(cg_jobs "$W/bin16" "$d")"
  chk "a CPU quota: $what: $want" test "$got" = "$want"
  [ "$got" = "$want" ] || echo "    got: $got"
}
cg_case "16 CPUs, cpu.max 200000 100000 (2 CPUs)" "2|default: 1 per CPU, 2 CPUs (CPU quota), at most 16" "200000 100000"
cg_case "150000 100000 is 2 CPUs (rounded up)" "2|default: 1 per CPU, 2 CPUs (CPU quota), at most 16" "150000 100000"
cg_case "50000 100000 is 1 CPU, never 0" "1|default: 1 per CPU, 1 CPUs (CPU quota), at most 16" "50000 100000"
cg_case "max 100000 is no quota" "16|default: 1 per CPU, 16 CPUs, at most 16" "max 100000"
cg_case "a quota above the CPUs lowers nothing" "16|default: 1 per CPU, 16 CPUs, at most 16" "3200000 100000"
cg_case "exactly the CPUs lowers nothing" "16|default: 1 per CPU, 16 CPUs, at most 16" "1600000 100000"
cg_case "a period of 0 is no quota" "16|default: 1 per CPU, 16 CPUs, at most 16" "100000 0"
cg_case "text is no quota" "16|default: 1 per CPU, 16 CPUs, at most 16" "x y"
cg_case "v1: cfs_quota_us 200000, cfs_period_us 100000" "2|default: 1 per CPU, 2 CPUs (CPU quota), at most 16" 200000 100000
cg_case "v1: cfs_quota_us -1 is no quota" "16|default: 1 per CPU, 16 CPUs, at most 16" -1 100000
# cg_tree WHAT WANT PROC [FILE=TEXT...]: a cgroup root with the files given
# (FILE is a path under the root, TEXT what is in it), and a /proc/self/cgroup
# made of PROC (\n is a line end); 16 CPUs. The process is in a cgroup of its
# own, below the root, as with systemd-run --scope -p CPUQuota=200% or a
# container without a cgroup namespace: the quota is in the files of that
# cgroup and its parents, not at the root.
cg_tree() {
  local what="$1" want="$2" proc="$3" d got kv f
  shift 3
  d="$(mktemp -d "$JNV_RUN_ROOT/cg.XXXXXX")"
  for kv in "$@"; do
    f="${kv%%=*}"
    case "$f" in */*) mkdir -p "$d/${f%/*}" ;; esac
    printf '%s\n' "${kv#*=}" > "$d/$f"
  done
  printf '%b' "$proc" > "$d.proc"
  got="$(cg_jobs "$W/bin16" "$d" "_JS_PROC_CGROUP=$d.proc")"
  chk "a CPU quota in the process's own cgroup: $what: $want" test "$got" = "$want"
  [ "$got" = "$want" ] || echo "    got: $got"
}
Q2="2|default: 1 per CPU, 2 CPUs (CPU quota), at most 16"
Q16="16|default: 1 per CPU, 16 CPUs, at most 16"
cg_tree "v2, cpu.max only in the cgroup the process is in (the root has none)" "$Q2" \
  '0::/user.slice/app.scope\n' user.slice/app.scope/cpu.max='200000 100000'
cg_tree "v2, a tighter parent wins over a looser cgroup (1 CPU over 4)" \
  "1|default: 1 per CPU, 1 CPUs (CPU quota), at most 16" \
  '0::/user.slice/app.scope\n' user.slice/cpu.max='100000 100000' user.slice/app.scope/cpu.max='400000 100000'
cg_tree "v2, a tighter cgroup wins over a looser parent (2 CPUs over 8)" "$Q2" \
  '0::/user.slice/app.scope\n' user.slice/cpu.max='800000 100000' user.slice/app.scope/cpu.max='200000 100000'
cg_tree "v2, a level without the file is skipped (3 CPUs, two levels up)" \
  "3|default: 1 per CPU, 3 CPUs (CPU quota), at most 16" \
  '0::/a/b/c\n' a/cpu.max='300000 100000' a/b/c/cpu.max='max 100000'
cg_tree "v2, a cgroup namespace (the path is /): the root is the cgroup" "$Q2" \
  '0::/\n' cpu.max='200000 100000'
cg_tree "v2, a path outside the namespace root (..): only the root is read" "$Q2" \
  '0::/../../x\n' cpu.max='200000 100000' x/cpu.max='100000 100000'
cg_tree "v2, no quota anywhere on the path" "$Q16" \
  '0::/a/b\n' a/cpu.max='max 100000' a/b/cpu.max='max 100000'
cg_tree "v1, the files in the cpu,cpuacct line's cgroup" "$Q2" \
  '13:name=systemd:/x\n12:cpu,cpuacct:/docker/abc\n11:memory:/docker/abc\n' \
  cpu/docker/abc/cpu.cfs_quota_us=200000 cpu/docker/abc/cpu.cfs_period_us=100000
cg_tree "v1, a tighter parent (cpu,cpuacct/) wins over a looser cgroup" \
  "1|default: 1 per CPU, 1 CPUs (CPU quota), at most 16" \
  '12:cpu,cpuacct:/docker/abc\n' cpu,cpuacct/docker/cpu.cfs_quota_us=100000 cpu,cpuacct/docker/cpu.cfs_period_us=100000 \
  cpu,cpuacct/docker/abc/cpu.cfs_quota_us=400000 cpu,cpuacct/docker/abc/cpu.cfs_period_us=100000
cg_tree "v1, the root's files (a container whose cpu cgroup is its mount)" "$Q2" \
  '12:cpu,cpuacct:/docker/abc\n' cpu/cpu.cfs_quota_us=200000 cpu/cpu.cfs_period_us=100000
cg_tree "hybrid: v2's cpu.max wins over v1's files" "$Q16" \
  '4:cpu,cpuacct:/a\n0::/a\n' a/cpu.max='max 100000' cpu/a/cpu.cfs_quota_us=100000 cpu/a/cpu.cfs_period_us=100000
# v2 wins when both are there
both_cg() {
  local d got
  d="$(mktemp -d "$JNV_RUN_ROOT/cg.XXXXXX")"
  printf 'max 100000\n' > "$d/cpu.max"
  mkdir -p "$d/cpu"; printf '100000\n' > "$d/cpu/cpu.cfs_quota_us"; printf '100000\n' > "$d/cpu/cpu.cfs_period_us"
  got="$(cg_jobs "$W/bin16" "$d")"
  [ "$got" = "16|default: 1 per CPU, 16 CPUs, at most 16" ] || { echo "    got: $got"; return 1; }
}
chk "a CPU quota: cgroup v2's cpu.max is read, and v1's files only when it is not there" both_cg
# OMP_NUM_THREADS and OMP_THREAD_LIMIT are not the CPU count (3 CPUs here)
omp_jobs() {
  local want="3|default: 1 per CPU, 3 CPUs, at most 16" v got
  for v in OMP_NUM_THREADS=1 OMP_NUM_THREADS=64 "OMP_THREAD_LIMIT=1"; do
    got="$(cg_jobs "$W/bin16" "$B3_NOCG" FAKE_NCPU=3 "$v")"
    [ "$got" = "$want" ] || { echo "    $v: $got (want $want)"; return 1; }
  done
}
chk "OMP_NUM_THREADS and OMP_THREAD_LIMIT do not change the default (3 CPUs: 3 jobs)" omp_jobs
# The factor is the one measured on 4 CPUs (the CI image, a 4-CPU container on a
# quiet host): at 2 jobs per CPU (8 at a time) timing checks of the widget spec
# and the stream-backlog screen failed in a default run there (green alone), and
# at 1 per CPU (4 at a time) the default run held neither, so a 4-CPU runner gets
# 4 and the cap of 16 is reached from 16 CPUs.
four_cpus() {
  local cw c w got
  for cw in 1:1 2:2 3:3 4:4 8:8 16:16 32:16; do
    c="${cw%%:*}"; w="${cw##*:}"
    got="$(cg_jobs "$W/bin16" "$B3_NOCG" FAKE_NCPU="$c")"
    [ "$got" = "$w|default: 1 per CPU, $c CPUs, at most 16" ] || { echo "    $c CPUs: $got (want $w jobs)"; return 1; }
  done
}
chk "the default is 1 job per CPU, at most 16: a 4-CPU machine runs 4 at a time, 16 CPUs and more 16" four_cpus
# and with this machine's own nproc, when it is the GNU one
if [ "$(OMP_NUM_THREADS=3 nproc 2>/dev/null)" = 3 ]; then
  real_omp() {
    local a b
    a="$(cg_jobs - "$B3_NOCG")"
    b="$(cg_jobs - "$B3_NOCG" OMP_NUM_THREADS=1)"
    [ -n "$a" ] && [ "$a" = "$b" ] || { echo "    without: $a; OMP_NUM_THREADS=1: $b"; return 1; }
  }
  chk "OMP_NUM_THREADS=1 gives this machine's nproc the same default as without ($(cg_jobs - "$B3_NOCG"))" real_omp
else
  echo "  -- no GNU nproc here (it does not read OMP_NUM_THREADS)"
fi
# --section with a name the suite does not have: nothing runs, status 2
no_such() {
  local rc
  SUITE_SECTION=nosuch suite order "$W/nosuch"
  rc=$?
  [ "$rc" = 2 ] && has "$W/nosuch" "no section named 'nosuch'" && [ ! -s "$W/log" ]
}
chk "--section with a name it does not have runs nothing and exits 2" no_such
# A section line with a bad COST or SHARDS, a word left out, or no command
# (which would run nothing and pass), stops the suite: jnv_sec_add exits 2
# (under set -u, as run_all.sh runs, not 1 for an unbound word). Each line is
# added to a table of its own whose group is declared, as in a real table,
# and a good line must be taken, so a refusal is for the bad value, not for
# the table around it.
# add_rc WORDS: the status of `jnv_sec_add 1 WORDS` there (0 when it returns)
add_rc() {
  ( source "$REPO/tests/lib/suite/sections.sh"; jnv_sec_group 1 "── x ─"; eval "jnv_sec_add 1 $1"; exit 0 ) 2>/dev/null
}
bad_add() {
  local a
  add_rc "X 1 1 true" || { echo "    jnv_sec_add 1 X 1 1 true: refused"; return 1; }
  for a in "X 1x 1 true" "X '' 1 true" "X 1 0 true" "X 1 00 true" "X 1 y true" "X 1 1" "X 1"; do
    add_rc "$a"
    [ "$?" = 2 ] || { echo "    jnv_sec_add 1 $a: not refused"; return 1; }
  done
}
chk "a section with a COST that is not whole seconds, SHARDS below 1 (also 00), a missing word or no command stops the suite (exit 2)" bad_add
# COST and SHARDS are read in base 10: taken as written, 08 would be octal
# to $(( )), which then stops the suite as it splits the sections into runs.
leading_zeros() {
  ( source "$REPO/tests/lib/suite/sections.sh"; jnv_sec_group 1 "── x ─"
    jnv_sec_add 1 X 08 09 true || exit 3
    JNV_SEC_JOBS=4
    _jnv_sec_expand || exit 4
    [ "${_JS_COST[0]}" = 8 ] && [ "${_JS_SHARDS[0]}" = 9 ] && [ "$_JJ_N" = 9 ] \
      && [ "${_JJ_COST[0]}" = 1 ] && [ "${_JJ_SHARD[8]}" = 9/9 ] ) 2>/dev/null
}
chk "COST and SHARDS with a leading 0 are read in base 10 (08 09: cost 8, nine blocks)" leading_zeros
}
# The runner takes a run as ended on proof (the status the run's shell writes as its last act, or its process gone, or its pid
# proven not to be its child), and a status that bash lost, or a pid that something else holds, no longer decides. The knobs are the
# fake suite's (FAKE_WAIT_LOST and the others, above), each in the runner only.
# b3_lostrc: bash lost Q1's status (the wait answers 127): Q1 passes with the status it wrote, Q2 fails with its 5
b3_lostrc() {
  local rc
  suite seq "$W/out" JNV_JOBS=3 FAKE_WAIT_LOST=Q1
  rc=$?
  chk "LOSTRC: a run whose status bash lost passes with the status it wrote, the failed one keeps its 5 and RESULTS names only that one (rc $rc)" \
    eval 'has "$W/out" "✓ Q1" && has "$W/out" "✗ Q2 (rc=5)" && has "$W/out" "✓ Q3" && lacks "$W/out" "(rc=127)" \
      && has "$W/out" "RESULTS: 3 passed, 1 failed" && [ "$rc" = 1 ]'
}
# b3_lostlate: the run has ended when the runner looks, and its first look at the status file does not see it yet: the second look
# after the pid test finds it (bash lost the status too)
b3_lostlate() {
  local rc
  suite seq "$W/out" JNV_JOBS=3 FAKE_WAIT_LOST=Q1 FAKE_STATUS_LATE=Q1
  rc=$?
  chk "LOSTLATE: a status file that is not there at the first look but is at the second, after the pid test fails, decides, not the lost wait (rc $rc)" \
    eval 'grep -qx "statuslate Q1" "$W/log" && has "$W/out" "✓ Q1" && has "$W/out" "✗ Q2 (rc=5)" && lacks "$W/out" "(rc=127)" \
      && has "$W/out" "RESULTS: 3 passed, 1 failed" && [ "$rc" = 1 ]'
}
# b3_lostagain: B asks to run again alone and bash loses the status of its second run: B passes with what the second run wrote, and
# with a second run that ends 3 B fails with 3 (not with the first run's status, which stays with the first run)
b3_lostagain() {
  local rc
  suite again "$W/out1" JNV_JOBS=4 FAKE_HOLD_OTHERS=1 'FAKE_WAIT_LOST=B#2'
  rc=$?
  chk "LOSTAGAIN: the second run's status is read from the file that run wrote when bash lost it, and B passes (rc $rc)" \
    eval 'grep -q "^end B#2 " "$W/log" && has "$W/out1" "✓ B" && has "$W/out1" "RESULTS: 5 passed, 0 failed" && [ "$rc" = 0 ]'
  suite again "$W/out2" JNV_JOBS=4 FAKE_HOLD_OTHERS=1 'FAKE_WAIT_LOST=B#2' FAKE_B2_RC=3
  rc=$?
  chk "LOSTAGAIN: a second run that ends 3 fails B with 3, whatever the first run's status file held (rc $rc)" \
    eval 'grep -q "^end B#2 " "$W/log" && has "$W/out2" "✗ B (rc=3)" && has "$W/out2" "RESULTS: 4 passed, 1 failed" && [ "$rc" = 1 ]'
}
# b3_heldpid: K's shell KILLs itself (it writes no status) and its pid test keeps answering "there" (a pid held by something that is
# not K's run): the runner ends K by the check of who its children are, within seconds, with the status bash kept for it
b3_heldpid() {
  local rc el
  DEADLINE="$(jnv_mf_scale 40)"
  suite leak "$W/out" FAKE_KILL0_HELD=K
  rc=$?
  # (from K's start to its verdict: the host's share of the suite's own start is not in it)
  el="$(awk '$1 == "start" && $2 == "K" { s = $3 } $1 == "printed" && $2 == "K" { p = $3 } END { if (s != "" && p != "") printf "%d", p - s; else print 999 }' "$W/log")"
  chk "HELDPID: a run whose pid answers the pid test after it has ended, and wrote no status, is ended by the parent check, with its own status: K fails with 137 and its verdict is printed within 20 s of its start ($el s, rc $rc)" \
    eval 'has "$W/out" "✗ K (rc=137)" && [ "$el" -le 20 ] && [ "$rc" = 2 ]'
}
# b3_psfail: the listing that tells the runner who its children are comes back empty (status 0): that decides nothing, so a live run is
# not ended on it. The 12 s section LONG is alive when the runner asks (5 s after it started): a runner that took it for a run that is
# not its child would end it and wait for it, which blocks until it ends (FAKE_WAIT_SPY notes such a wait), so the case holds no
# such wait, and both sections pass with their own statuses
b3_psfail() {
  local rc
  suite psfail "$W/out" JNV_JOBS=2 FAKE_PARENT_PSFAIL=1 FAKE_WAIT_SPY=1
  rc=$?
  chk "PSFAIL: a listing with no line of the runner ends no live run: the runner waits for none that still runs, both sections pass (rc $rc)" \
    eval 'grep -qx psfail "$W/log" && ! grep -q "^waitlive " "$W/log" && has "$W/out" "✓ LONG" && has "$W/out" "✓ SHORT" \
      && has "$W/out" "RESULTS: 3 passed, 0 failed" && [ "$rc" = 0 ]'
}
# b3_psslow: a TERM comes to the runner while it waits for the listing of the parent check, which takes 20 s more to answer: the
# wait is ended by the signal, so the stop starts at once (its first trace line comes within 10 s of the listing's start, not after
# the listing's 20 s, which a runner that waits for the listing in the foreground would make it)
b3_psslow() {
  local rc s0 s1
  suite psfail "$W/out" JNV_JOBS=2 FAKE_PARENT_PSSLOW=20 "JNV_STOP_TRACE=$W/log"
  rc=$?
  s0="$(awk '$1 == "psparents" { print $2; exit }' "$W/log")"
  s1="$(awk '$1 == "stoptrace" && $2 == "me" { print $4; exit }' "$W/log")"
  chk "PSSLOW: a TERM that comes while the runner waits for the parent check's listing starts the stop at once: the suite exits 143 and its stop's first line comes ${s0:+$((s1 - s0))} s after the listing began (rc $rc)" \
    eval '[ "$rc" = 143 ] && [ -n "$s0" ] && [ -n "$s1" ] && [ $((s1 - s0)) -le 10 ]'
}
case_bg B3A b3_conc3
case_bg B3B b3_seq1
case_bg B3C b3_concd
case_bg B3D b3_concd1
case_bg B3E b3_rest
case_bg B3F b3_lostrc
case_bg B3G b3_lostlate
case_bg B3H b3_lostagain
case_bg B3I b3_heldpid
case_bg B3J b3_psfail
case_bg B3K b3_psslow
case_wait
rc3d="$(cat "$W/case.B3C.d/rc" 2>/dev/null)"
rc3d1="$(cat "$W/case.B3D.d/rc" 2>/dev/null)"
B3_CONCD="$W/case.B3C.d/concd"
B3_CONCD_LOG="$W/case.B3C.d/concd.log"
B3_CONCD1="$W/case.B3D.d/concd1"
# cw_lost COUNT: case_wait in a subshell over one case, LOST, whose pid this
# shell cannot wait for (a process that is no child of it, as a case is once
# bash has dropped its status: wait answers 127), with its output file and,
# unless COUNT is -, its count file holding COUNT; prints the FAILS it left
# and then what it printed
cw_lost() {
  local d pid
  d="$(mktemp -d "$TMPDIR/cw.XXXXXX")"
  pid="$(sh -c 'echo $$')"
  ( W="$d"; FAILS=0; CASE_RUNS=" LOST:$pid"
    echo "  ok the case's own check" > "$W/case.LOST"
    [ "$1" = - ] || echo "$1" > "$W/case.LOST.fails"
    case_wait > "$d/out" 2>&1
    echo "$FAILS" )
  cat "$d/out"
}
# lost_counted COUNT WANT LINE: cw_lost COUNT left FAILS WANT and printed the
# case's output, then LINE (none: nothing more; no word of the lost status)
lost_counted() {
  local got ok=1 want
  got="$(cw_lost "$1")"
  [ "$(printf '%s\n' "$got" | head -n 1)" = "$2" ] || ok=0
  want="  ok the case's own check"
  [ "$3" = none ] || want="$want
$3"
  [ "$(printf '%s\n' "$got" | sed 1d)" = "$want" ] || ok=0
  [ "$ok" = 0 ] || return 0
  printf '%s\n' "$got" | sed 's/^/    | /'
  return 1
}
chk "case_wait: a case whose status this shell lost (wait answers 127) and whose count file says 0 passes" lost_counted 0 0 none
chk "case_wait: such a case whose count file says 2 counts 2" lost_counted 2 2 none
chk "case_wait: such a case with no count file (it never got to its end) fails, saying so" \
  lost_counted - 1 "FAIL case LOST ended without its count of failed checks (status 127)"

# ── B4 runs of their own ────────────────────────────────
echo "B4 every section a run of its own"
suite_root="$(sed -n 's/^suite run: //p' "$B3_CONCD")"
roots="$(awk '$1 == "start" { print $4 }' "$B3_CONCD_LOG" | sort -u)"
distinct() { [ "$(printf '%s\n' "$roots" | grep -c .)" = 6 ]; }
chk "six sections, six run dirs" distinct
not_suite() { ! printf '%s\n' "$roots" | grep -qxF "$suite_root"; }
chk "none is the suite's run dir" not_suite
siblings() {
  local r
  [ -n "$suite_root" ] || return 1
  for r in $roots; do [ "${r%/*}" = "${suite_root%/*}" ] || return 1; done
}
chk "each is made next to the suite's run dir, not inside it" siblings
seeded() {
  local s n=0
  for s in $(awk '$1 == "start" { print $5 }' "$B3_CONCD_LOG"); do
    case "$s" in "$suite_root"/*) n=$((n + 1)) ;; *) return 1 ;; esac
  done
  [ "$n" = 6 ]
}
chk "each copied its kernelspec from the suite's run, not from the user's dirs" seeded
# The treesitter parsers and queries: the suite's run copies the user's site
# (never links it: a link shares the file's mode, and a run's cleanup makes
# what it removes writable), and on Linux each section's run hard links the
# suite's copy, so that 16 runs at once cost one set on a file system that
# cannot clone, not 16. On macOS they are cloned: a hard link there makes
# lsof name a parser file that one run's nvim maps in every other run's dir,
# and every section's leftover check then lists the others' nvims as
# "referring to the run" (seen on the real suite). JNV_SEED_LINK=1 links on
# macOS too, for these checks of the link branch; 0 never links. A link that
# cannot be made falls back to the copy. A section's run takes the suite's
# copy whatever JUPYNVIM_TEST_TS_SITE says (the suite's run has applied it
# already), and only a data dir that is another run's counts as one: the
# run dir is called jnv.<id> and its owner file holds a pid and a start. The
# runs of the ts set below all start at once, each fake suite in a dir of
# its own.
ts_user="$W/xdgdata"
mkdir -p "$ts_user/nvim/site/parser" "$ts_user/nvim/site/queries/jnvspec"
echo "a parser of this spec" > "$ts_user/nvim/site/parser/jnvspec.so"
echo "(a query)" > "$ts_user/nvim/site/queries/jnvspec/q.scm"
user_so="$(ls -i "$ts_user/nvim/site/parser/jnvspec.so" | awk '{ print $1 }')"
user_q="$(ls -i "$ts_user/nvim/site/queries/jnvspec/q.scm" | awk '{ print $1 }')"
# a site with a second parser file (jnvspec2.so, after jnvspec.so)
ts_user2="$W/xdgdata2"
mkdir -p "$ts_user2/nvim/site/parser" "$ts_user2/nvim/site/queries/jnvspec"
echo "a parser of this spec" > "$ts_user2/nvim/site/parser/jnvspec.so"
echo "a second parser" > "$ts_user2/nvim/site/parser/jnvspec2.so"
echo "(a query)" > "$ts_user2/nvim/site/queries/jnvspec/q.scm"
user2_so="$(ls -i "$ts_user2/nvim/site/parser/jnvspec.so" | awk '{ print $1 }')"
user2_q="$(ls -i "$ts_user2/nvim/site/queries/jnvspec/q.scm" | awk '{ print $1 }')"
# data dirs that end in /xdg/data next to an owner file and are not a run's:
# the dir around is not called jnv.<id>, or its owner file is not a pid and a
# start
ts_nr1="$W/notarun"
ts_nr2="$W/jnv.notarun"
for nr in "$ts_nr1" "$ts_nr2"; do
  mkdir -p "$nr/xdg/data/nvim/site/parser" "$nr/xdg/data/nvim/site/queries/jnvspec"
  echo "a parser of this spec" > "$nr/xdg/data/nvim/site/parser/jnvspec.so"
  echo "(a query)" > "$nr/xdg/data/nvim/site/queries/jnvspec/q.scm"
done
printf '1234\tMon Jan  1 00:00:00 2024\n' > "$ts_nr1/owner"
echo "not an owner file" > "$ts_nr2/owner"
nr1_so="$(ls -i "$ts_nr1/xdg/data/nvim/site/parser/jnvspec.so" | awk '{ print $1 }')"
nr1_q="$(ls -i "$ts_nr1/xdg/data/nvim/site/queries/jnvspec/q.scm" | awk '{ print $1 }')"
nr2_so="$(ls -i "$ts_nr2/xdg/data/nvim/site/parser/jnvspec.so" | awk '{ print $1 }')"
nr2_q="$(ls -i "$ts_nr2/xdg/data/nvim/site/queries/jnvspec/q.scm" | awk '{ print $1 }')"
mkdir -p "$W/nolink" "$W/halflink"
printf '%s\n' '#!/bin/sh' 'case "$1" in -RLl) exit 1 ;; esac' "exec $(command -v cp) \"\$@\"" > "$W/nolink/cp"
# (a link pass that fails part way: it links the first file it is given, then fails)
printf '%s\n' '#!/bin/sh' 'case "$1" in -RLl) shift; first="$1"; for last; do :; done; '"$(command -v cp)"' -RLl "$first" "$last"; exit 1 ;; esac' "exec $(command -v cp) \"\$@\"" > "$W/halflink/cp"
chmod 755 "$W/nolink/cp" "$W/halflink/cp"
TS_NOLINK="$W/nolink"
TS_HALFLINK="$W/halflink"
TS_ELSEWHERE="$W/elsewhere"
# parsers_ok MODE [USER-PARSER-INODE USER-QUERY-INODE]: the runs of the ts
# set (MODE link: sections link the suite's copy; copy: they hold a copy of
# their own with the same content); the suite's own copy is never the user's
# file (the user's inodes: those of $ts_user's files unless given)
parsers_ok() {
  local mode="$1" uso="${2:-$user_so}" uq="${3:-$user_q}" so so2 q n=0 kind name iso iso2 iq content
  read -r kind so so2 q < <(awk '$1 == "suiteparser" { print; exit }' "$W/log")
  [ "$kind" = suiteparser ] && [ "${so:--}" != - ] && [ "${q:--}" != - ] || { echo "    no suiteparser mark"; return 1; }
  # the suite's own copy is not the user's file
  [ "$so" != "$uso" ] && [ "$q" != "$uq" ] || { echo "    the suite's run linked the user's site"; return 1; }
  while read -r kind name iso iso2 iq content; do
    [ "$kind" = parser ] || continue
    n=$((n + 1))
    [ "$content" = "a parser of this spec" ] || { echo "    $name: content '$content'"; return 1; }
    if [ "$mode" = link ]; then
      { [ "$iso" = "$so" ] && [ "$iq" = "$q" ] && [ "$iso2" = "$so2" ]; } || { echo "    $name: parser $iso $iso2 query $iq, the suite's are $so $so2 $q"; return 1; }
    else
      { [ "$iso" != "$so" ] && [ "$iq" != "$q" ] && [ "$iso" != "$uso" ] && { [ "$iso2" = - ] || [ "$iso2" != "$so2" ]; }; } || { echo "    $name: parser $iso $iso2 query $iq (the suite's $so $so2 $q, the user's $uso $uq)"; return 1; }
    fi
  done < <(grep '^parser ' "$W/log")
  [ "$n" = 2 ] || { echo "    $n section runs seen"; return 1; }
}
# parsers_none: neither the suite's run nor any section's has parsers or queries
parsers_none() {
  local so so2 q n=0 kind name iso iso2 iq content
  read -r kind so so2 q < <(awk '$1 == "suiteparser" { print; exit }' "$W/log")
  [ "$kind" = suiteparser ] && [ "$so" = - ] && [ "$q" = - ] || { echo "    the suite's run has parsers: '$so' '$q'"; return 1; }
  while read -r kind name iso iso2 iq content; do
    [ "$kind" = parser ] || continue
    n=$((n + 1))
    { [ "$iso" = - ] && [ "$iq" = - ]; } || { echo "    $name has parsers: $iso $iq"; return 1; }
  done < <(grep '^parser ' "$W/log")
  [ "$n" = 2 ] || { echo "    $n section runs seen"; return 1; }
}
if _jnv_darwin; then default_mode=copy; else default_mode=link; fi
ts_default() {
  suite ts "$W/ts" XDG_DATA_HOME="$ts_user"
  chk "by default (here: $default_mode, as on this platform) each section's run gets the parsers and queries as the platform does" parsers_ok "$default_mode"
}
ts_link() {
  suite ts "$W/ts" XDG_DATA_HOME="$ts_user" JNV_SEED_LINK=1
  chk "with JNV_SEED_LINK=1 each section's run hard links the suite's copy of the parsers and queries, which is a copy of the user's site, not a link to it" parsers_ok link
}
ts_nolink() {
  suite ts "$W/ts" XDG_DATA_HOME="$ts_user" JNV_SEED_LINK=1 PATH="$TS_NOLINK:$PATH"
  chk "where a link cannot be made, each section's run copies them instead" parsers_ok copy
}
ts_off() {
  suite ts "$W/ts" XDG_DATA_HOME="$ts_user" JNV_SEED_LINK=0
  chk "with JNV_SEED_LINK=0 no section's run links them" parsers_ok copy
}
# JUPYNVIM_TEST_TS_SITE: the suite's run copies that site (the data dir
# around is not looked at), and each section's run takes the suite's copy as
# it would without the knob: linked where it links, not a copy of the knob's
# site per run (and the suite does not fail for want of the data dir's site)
ts_knob() {
  suite ts "$W/ts" XDG_DATA_HOME="$TS_ELSEWHERE" JUPYNVIM_TEST_TS_SITE="$ts_user/nvim/site" JNV_SEED_LINK=1
  chk "with JUPYNVIM_TEST_TS_SITE set each section's run hard links the suite's copy of that site (JNV_SEED_LINK=1), not a copy of its own" parsers_ok link
}
ts_knob_default() {
  suite ts "$W/ts" XDG_DATA_HOME="$TS_ELSEWHERE" JUPYNVIM_TEST_TS_SITE="$ts_user/nvim/site"
  chk "and by default (here: $default_mode) as the platform does, which is what a CI job that sets it gets" parsers_ok "$default_mode"
}
ts_knob_none() {
  suite ts "$W/ts" XDG_DATA_HOME="$ts_user" JUPYNVIM_TEST_TS_SITE=none
  chk "with JUPYNVIM_TEST_TS_SITE=none neither the suite's run nor any section's run has parsers" parsers_none
}
# a link pass that fails after it linked one file: the copy that follows must
# not rewrite that linked file in place (it is the suite's copy, and that of
# every other run that linked it), so each section's files are copies of their own
ts_half() {
  suite ts "$W/ts" XDG_DATA_HOME="$ts_user2" JNV_SEED_LINK=1 PATH="$TS_HALFLINK:$PATH"
  chk "a link pass that failed part way is followed by copies of their own: no file of a section's run is the suite's" parsers_ok copy "$user2_so" "$user2_q"
}
ts_notrun1() {
  suite ts "$W/ts" XDG_DATA_HOME="$ts_nr1/xdg/data" JNV_SEED_LINK=1
  chk "a data dir that ends in /xdg/data next to an owner file, in a dir not called jnv.<id>, is a user's: the suite copies it" parsers_ok link "$nr1_so" "$nr1_q"
}
ts_notrun2() {
  suite ts "$W/ts" XDG_DATA_HOME="$ts_nr2/xdg/data" JNV_SEED_LINK=1
  chk "and so is one in a dir called jnv.<id> whose owner file is not a pid and a start" parsers_ok link "$nr2_so" "$nr2_q"
}
CASE_RUNS=""
case_bg TSDEF ts_default
case_bg TSLINK ts_link
case_bg TSNOLINK ts_nolink
case_bg TSOFF ts_off
case_bg TSKNOB ts_knob
case_bg TSKNOBD ts_knob_default
case_bg TSNONE ts_knob_none
case_bg TSHALF ts_half
case_bg TSNR1 ts_notrun1
case_bg TSNR2 ts_notrun2
case_wait
all_gone() {
  local r
  for r in $suite_root $roots; do [ ! -e "$r" ] || return 1; done
}
chk "every one of those run dirs is gone once the suite ended" all_gone
# Each section's shell in a process group of its own (D8): six groups, none
# the suite's, so a terminal's Ctrl-C or hangup reaches only the suite,
# which then stops the sections itself.
suite_pgid="$(sed -n 's/^suite pgid: //p' "$B3_CONCD")"
sec_pgids() { awk '$1 == "pgid" && NF >= 3 { print $3 }' "$B3_CONCD_LOG" | sort -u; }
own_groups() {
  [ -n "$suite_pgid" ] && [ "$(sec_pgids | grep -c .)" = 6 ] && ! sec_pgids | grep -qxF "$suite_pgid"
}
chk "each runs in a process group of its own, not the suite's (suite $suite_pgid; sections $(sec_pgids | paste -sd ' ' -))" \
  own_groups
# Started from a terminal, nothing a section runs may be stopped by it: a
# stopped process never ends, and the suite waits for it (a real section's
# backend writes Kitty escapes to /dev/tty). The suite runs on a terminal of
# its own with tostop set; a write from a section's shell, a mode set, and a
# write from a program with TTOU at its default must all end.
# on_tty.py itself, a case (case_bg) that runs beside the fake suite on a terminal below and is printed after its
# check: a command still running at the limit with nothing stopped (a loaded host) ends with its own status; a process
# the terminal stopped (a background process group that writes to it, TTOU at its default) is named and makes 124.
# on_tty_try LIMIT CMD...: its status, then its stderr
on_tty_try() {
  local d rc
  d="$(mktemp -d "$TMPDIR/ontty.XXXXXX")"
  perl -e 'alarm 60; exec @ARGV or exit 127' python3 -I "$ON_TTY_PY" "$d/term" "$@" > "$d/err" 2>&1 < /dev/null
  rc=$?
  echo "$rc"
  cat "$d/err"
}
slow_no_stop() {
  local got
  got="$(on_tty_try 1 sh -c 'sleep 3; exit 3')"
  [ "$(printf '%s\n' "$got" | head -n 1)" = 3 ] && ! printf '%s\n' "$got" | grep -q '^stopped by the terminal' && return 0
  printf '%s\n' "$got" | sed 's/^/    | /'
  return 1
}
held_stop() {
  local got
  got="$(on_tty_try 1 sh -c 'perl -e '"'"'setpgrp(0, 0); $SIG{TTOU} = "DEFAULT"; open(my $t, ">", "/dev/tty") or exit 9; print $t "x\n"; close $t'"'"' & wait')"
  [ "$(printf '%s\n' "$got" | head -n 1)" = 124 ] && printf '%s\n' "$got" | grep -q '^stopped by the terminal: [0-9]*(perl)' && return 0
  printf '%s\n' "$got" | sed 's/^/    | /'
  return 1
}
on_tty_case() {
  chk "on a terminal: a run slower than the limit with nothing stopped is no stop (its own status, 3)" slow_no_stop
  chk "on a terminal: a process the terminal stopped is named, and the status is 124" held_stop
}
case_bg ONTTY on_tty_case
SUITE_TTY=1 suite tty "$W/tty" JNV_JOBS=3
rc4t=$?
on_tty_ok() { [ "$rc4t" = 0 ] && has "$W/tty" "✓ TW" && has "$W/tty" "✓ TX" && has "$W/tty" "✓ TY"; }
if ! chk "on a terminal (tostop set), nothing a section runs is stopped by it (rc $rc4t)" on_tty_ok; then
  grep -E '^(stopped by|✓|✗)' "$W/tty" | sed 's/^/    /'
fi
case_wait

# ── B7's cases, started here ────────────────────────────
# B7's helpers and its fake-suite cases come before B5 and B6, which run in this spec's own shell
# while the cases go; B7's header, its self and immune cases and the cases' output follow B6, in
# the order they have always been printed. Nothing here prints or checks anything.
# gone_pid PID: no such process, or only its exit status is left (a zombie
# its new parent has not reaped yet)
gone_pid() {
  local st
  [ -n "$1" ] || return 1
  st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"
  [ -z "$st" ] || [ "${st#Z}" != "$st" ]
}
# gone_as PID WORD: PID is gone, a zombie, or its pid now runs a command
# line without WORD (used again by another process)
gone_as() {
  local cmd
  gone_pid "$1" && return 0
  cmd="$(ps -ww -o command= -p "$1" 2>/dev/null)"
  case "$cmd" in *"$2"*) return 1 ;; esac
  return 0
}
# srvwatch_gone NAME: section NAME of a fake suite started the watcher of its tmux server ("srvwatch NAME PID SERVER" in
# the log; JNV_WATCH at the top), and in a run that is not stopped the case ends it: once the server has been stopped,
# the watcher and the server (the command line a server keeps, with exit-empty in it) are gone, within 5 s. SW_OK
# is 1 when that held, SW_PID and SW_SRV the pids. A watcher still running is sent TERM here (by pid, while its
# command still holds JNV_WATCH), which also stops its server.
srvwatch_gone() {
  local n=0
  SW_PID="$(awk -v n="$1" '$1 == "srvwatch" && $2 == n { p = $3 } END { print p }' "$W/log")"
  SW_SRV="$(awk -v n="$1" '$1 == "srvwatch" && $2 == n { p = $4 } END { print p }' "$W/log")"
  SW_OK=0
  case "$SW_PID" in ''|*[!0-9]*) return 0 ;; esac
  case "$SW_SRV" in ''|*[!0-9]*) return 0 ;; esac
  until { gone_pid "$SW_PID" && gone_as "$SW_SRV" exit-empty; } || [ "$n" -ge 50 ]; do sleep 0.1; n=$((n + 1)); done
  if gone_pid "$SW_PID" && gone_as "$SW_SRV" exit-empty; then SW_OK=1; fi
  gone_as "$SW_PID" JNV_WATCH || kill -TERM "$SW_PID" 2> /dev/null
  return 0
}
# ── how a stop is judged ────────────────────────────────
# Never by a time budget on the whole stop: that is the work of the runs
# (their exit hooks, the python cleanup of each run, the process tree it
# takes), which a loaded machine stretches without limit (13 to 16 s of a
# 15 s budget at a load of 70 to 120 on 16 CPUs, with the stop doing exactly
# what it should). What the stop itself owns is read from marks instead:
#   - no run was waited for the 30 s a stuck one is given ("section runs
#     still going after 33 s" is absent from its output);
#   - once the last process it waited for was gone, the stop ended within a
#     few seconds (it only polls: 0.2 s, a listing, the output lines). A stop
#     that waits for the whole 30 s, or sleeps, however fast the machine,
#     misses this by about 25 s. "Gone" is read by watch.pl, a program of
#     this spec outside the tree the stop stops, and the end of the stop is
#     the "stopdone" mark of a hook the fake suite adds before the stop's
#     own (FAKE_STOPMARK=1);
#   - a process that ignores TERM got its KILL 2 to 15 s after the TERM it
#     ignored (the designed 3 to 4 s, and a poll), never at once and never
#     after the 30 s the first design waited. The TERM's time is the
#     process's own "termseen" mark, the KILL's is when watch.pl saw it end.
# Each of these is a time between two marks of the same run of the case, not
# a time from its start: the case's DEADLINE (120 s at x1) is the guard against a
# stop that hangs. The times are worked out in the C locale: in one with a
# decimal comma awk reads a mark as whole seconds and writes a gap num_in
# compares as text, so a stop that was right fails.
cat > "$W/watch.pl" <<'WATCH'
# watch.pl LOG OUT: follows LOG, a fake suite's marks, for the lines
# "shell|child|late NAME PID" and writes to OUT "seen KIND NAME PID TIME" when
# it first finds such a pid running, and "gone KIND NAME PID TIME" when it no
# longer does (TIME is seconds to the millisecond, the clock of the fake
# suite's marks). A mark whose time is "-" (a bash without EPOCHREALTIME, see
# mark) gets "stamp WORD1 WORD2 TIME" when it is first read. A pid already gone when its line was first read says "late"
# after the time (the time is then when it was found, never earlier than the
# end). A pid is gone when signal 0 to it fails, or (Linux) its state is Z. It ends
# when OUT.end exists, or at its own alarm (CAP s, the case's ceiling: 3 x DEADLINE).
use strict;
use warnings;
use Time::HiRes qw(time sleep);
$SIG{ALRM} = sub { exit 0 };
my ($log, $out, $cap) = @ARGV;
alarm($cap && $cap =~ /^[0-9]+$/ ? $cap : 200);
my $owner = $ENV{JNV_SPEC_OWNER} || 0;
open my $o, ">>", $out or die "$out: $!";
select((select($o), $| = 1)[0]);
my (%pid, $pos);
$pos = 0;
sub running {
  my $p = shift;
  return 0 unless kill 0, $p;
  if (open my $s, "<", "/proc/$p/stat") {
    my $l = <$s>;
    return 0 if defined $l && $l =~ /\) Z/;
  }
  return 1;
}
while (1) {
  exit 0 if $owner > 1 && !kill("ZERO", $owner);
  if (open my $l, "<", $log) {
    seek $l, $pos, 0;
    while (defined(my $line = <$l>)) {
      last unless $line =~ /\n\z/;
      $pos += length $line;
      if ($line =~ /^(\S+) (\S+) - /) { printf $o "stamp %s %s %.3f\n", $1, $2, time; next }
      next unless $line =~ /^(shell|child|late) (\S+) (\d+)\n\z/;
      my ($k, $n, $p) = ($1, $2, $3);
      if (running($p)) {
        $pid{$p} = "$k $n";
        printf $o "seen %s %s %s %.3f\n", $k, $n, $p, time;
      } else {
        printf $o "gone %s %s %s %.3f late\n", $k, $n, $p, time;
      }
    }
    close $l;
  }
  for my $p (keys %pid) {
    next if running($p);
    printf $o "gone %s %s %.3f\n", $pid{$p}, $p, time;
    delete $pid{$p};
  }
  last if -e "$out.end";
  sleep 0.02;
}
WATCH
WATCH_PL="$W/watch.pl"
cat > "$W/exithold.pl" <<'EXITHOLD'
# exithold.pl NAME: the work of an exit hook, which lasts until FAKE_EXITGO
# exists (at most 30 s): "armed exit NAME" in FAKE_LOG when it starts,
# "exittermseen NAME TIME" and exit 143 on a TERM, "exitdone NAME" at its end
use strict;
use warnings;
use Time::HiRes qw(time sleep);
my $n = shift;
sub note { open my $f, ">>", $ENV{FAKE_LOG} or return; print $f @_; close $f }
$SIG{TERM} = sub { note(sprintf "exittermseen %s %.3f\n", $n, time); exit 143 };
note("armed exit $n\n");
my $owner = $ENV{JNV_SPEC_OWNER} || 0;
for (1 .. 300) { last if -e $ENV{FAKE_EXITGO}; exit 0 if $owner > 1 && !kill("ZERO", $owner); sleep 0.1 }
note("exitdone $n\n");
EXITHOLD
EXITHOLD_PL="$W/exithold.pl"
# watch_start: watch.pl on this case's log (made before), its marks in
# $W/gone; watch_end: it has seen the end of the case, stop it
watch_start() {
  : > "$W/gone"
  perl "$WATCH_PL" "$W/log" "$W/gone" "$((3 * DEADLINE))" > /dev/null 2>&1 < /dev/null &
  WATCH_PID=$!
}
watch_end() {
  : > "$W/gone.end"
  wait "$WATCH_PID" 2>/dev/null
}
# The time from the signal to the stop's TERM has no budget of seconds (a
# loaded machine stretches every fork: a stop that takes 3 s on an idle one
# takes 30 s at a load of 100). It is a race against a reference doing the
# stop's own kind of work, which load slows alike: right after the signal
# (for start and hold, once A's child has sent it: "kick" in the log) race.sh
# lists the process table 69 times, three times the most listings the stop
# makes before its TERM (the runs' shells, at most 20 rounds of the tree under
# them, the snapshot of what is stopped, the groups of it), then takes three process starts
# (what the snapshot is, as slow as the case makes it) and writes "racedone
# TIME" in the log. The stop's TERM must come before that: the first
# "termseen" mark (a child that saw the TERM) or the first end of a section's
# child (watch.pl), whichever is earlier, or the racer is still going. A
# stop that waits for the runs 30 s before it freezes them, sleeps 25 s
# before it, or holds the TERM 25 s after the freeze, as three known-bad
# versions did, is far behind the racer, which takes a few seconds even at a
# load of 100. The racer is capped by an alarm of the case's deadline, and
# stopped by pid at the case's end.
cat > "$W/race.sh" <<'RACE'
#!/usr/bin/env bash
# race.sh REPO LOG KICK PID: with KICK 1 wait for the line "kick" in LOG,
# then "racestart TIME", 69 listings of the tree under PID, three starts,
# "racedone TIME"
set -u
source "$1/tests/lib/suite/proctree.sh"
log="$2"
# (it ends with the spec: the spec's shell is looked at in every loop)
owner_gone() { [ "${JNV_SPEC_OWNER:-0}" -gt 1 ] && ! kill -0 "$JNV_SPEC_OWNER" 2> /dev/null; }
if [ "$3" = 1 ]; then
  until grep -q '^kick ' "$log" 2>/dev/null; do owner_gone && exit 0; sleep 0.02; done
fi
printf 'racestart %s\n' "$(perl -MTime::HiRes=time -e 'printf "%.3f", time')" >> "$log"
n=0
while [ "$n" -lt 69 ]; do owner_gone && exit 0; jnv_proc_tree "$4" > /dev/null; n=$((n + 1)); done
n=0
while [ "$n" -lt 3 ]; do owner_gone && exit 0; jnv_proc_starts "$4" > /dev/null; n=$((n + 1)); done
printf 'racedone %s\n' "$(perl -MTime::HiRes=time -e 'printf "%.3f", time')" >> "$log"
RACE
RACE_SH="$W/race.sh"
# race_start PID KICK [SHIM [DELAY]]: the racer for the suite PID, after the
# case's signal; with SHIM (a dir on PATH first) and DELAY the process starts
# take DELAY s more, as the case's own shim makes them for the stop
race_start() {
  env ${3:+"PATH=$3:$PATH"} ${4:+"FAKE_PS_DELAY=$4"} \
    perl -e '$SIG{ALRM} = sub { exit 0 }; alarm shift @ARGV; exec @ARGV or exit 127' \
    "$DEADLINE" "$BASH" "$RACE_SH" "$REPO" "$W/log" "$2" "$1" > /dev/null 2>&1 < /dev/null &
  RACE_PID=$!
}
# race_end: the case is over; stop the racer (and what it runs) by pid
race_end() {
  local kids
  [ -n "${RACE_PID:-}" ] || return 0
  kids="$(jnv_proc_tree "$RACE_PID")"
  # shellcheck disable=SC2086
  kill -TERM $kids 2>/dev/null
  wait "$RACE_PID" 2>/dev/null
  RACE_PID=""
}
# term_first: the stop's TERM came before the racer finished (or it did not
# finish, but it had started). The TERM is seen as the earlier of the first
# "termseen" mark and the first end of a section's child.
term_first() {
  local term done
  grep -q '^racestart ' "$W/log" 2>/dev/null || { echo "    the racer never started"; return 1; }
  done="$(awk '$1 == "racedone" { print $2; exit }' "$W/log" 2>/dev/null)"
  [ -n "$done" ] || return 0
  term="$( { awk '$1 == "termseen" { print $3 }' "$W/log" 2>/dev/null
             awk '$1 == "gone" && $2 == "child" && NF == 5 { print $5 }' "$W/gone" 2>/dev/null; } | sort -n | head -1)"
  if [ -z "$term" ]; then echo "    no TERM was seen (no child ended), the racer finished at $done"; return 1; fi
  awk -v t="$term" -v d="$done" 'BEGIN { exit !(t < d) }' || { echo "    the first TERM was seen at $term, the racer finished at $done"; return 1; }
}
# stop_gap: seconds, to a tenth, from the last "gone" in $W/gone to the
# "stopdone" mark in $W/log (0 when watch.pl saw the end a moment after the
# mark: it polls every 20 ms); "none" when either is missing. A mark with "-"
# for its time (see mark) has the time watch.pl stamped on it in $W/gone.
stop_gap() {
  local fin last
  fin="$(awk '$1 == "stopdone" { t = $3 } END { if (t) print t }' "$W/log" 2>/dev/null)"
  if [ "$fin" = - ]; then
    fin="$(awk '$1 == "stamp" && $2 == "stopdone" { t = $4 } END { if (t) print t }' "$W/gone" 2>/dev/null)"
  fi

  last="$(LC_ALL=C awk '$1 == "gone" { t = (NF >= 6 && $NF == "late") ? $(NF - 1) : $NF; if (t > m) m = t } END { if (m) printf "%.3f", m }' "$W/gone" 2>/dev/null)"
  if [ -z "$fin" ] || [ -z "$last" ]; then echo none; return 0; fi
  LC_ALL=C awk -v a="$fin" -v b="$last" 'BEGIN { d = a - b; printf "%.1f", (d < 0 ? 0 : d) }'
}
# kill_gap NAME: seconds, to a tenth, from the TERM that child NAME ignored
# (its "termseen" mark in $W/log) to its end (watch.pl); "none" when either
# is missing
kill_gap() {
  local t k
  t="$(awk -v n="$1" '$1 == "termseen" && $2 == n { print $3; exit }' "$W/log" 2>/dev/null)"
  k="$(awk -v n="$1" '$1 == "gone" && $2 == "child" && $3 == n { print $5; exit }' "$W/gone" 2>/dev/null)"
  if [ -z "$t" ] || [ -z "$k" ]; then echo none; return 0; fi
  LC_ALL=C awk -v a="$k" -v b="$t" 'BEGIN { d = a - b; printf "%.1f", (d < 0 ? 0 : d) }'
}
# num_in VALUE MIN MAX: VALUE (not "none") is from MIN to MAX
num_in() {
  case "$1" in none|'') return 1 ;; esac
  awk -v g="$1" -v lo="$2" -v hi="$3" 'BEGIN { exit !(g >= lo && g <= hi) }'
}
# no_line TEXT FILE: no line of FILE contains TEXT
no_line() { ! grep -qF -- "$1" "$2"; }
# roots_wait: the s a fake suite's stop gives the runs' shells, 30 s held at the
# machine factor this shell has (JNV_MACHINE_FACTOR, which the fake suites
# inherit), read by the stop's own _jnv_sec_mf_secs; stuck_line: what the stop
# says when that wait ran out with a run still going (whatever its seconds: a
# stop that gave up before roots_wait is caught too)
roots_wait() { ( source "$REPO/tests/lib/suite/sections.sh"; _jnv_sec_mf_secs 30; echo "$_JS_MF" ); }
stuck_line() { echo "section runs still going after "; }
# STOP_GAP_MAX: the most a stop may take after its last wait, in seconds
STOP_GAP_MAX=10
# KILL_GAP_MAX: the most a stuck process may be given before its KILL
KILL_GAP_MAX=15
# comma_locale: a locale in which this machine's awk writes a decimal comma, or
# nothing where it has none (gawk writes a point in every locale)
comma_locale() {
  local l
  for l in $(locale -a 2>/dev/null | grep -E '^(de_DE|fr_FR)\.(UTF-8|utf8)$'); do
    case "$(LC_ALL="$l" awk 'BEGIN { printf "%.1f", 1.5 }')" in
      *,*) echo "$l"; return 0 ;;
    esac
  done
  return 0
}
# gaps_keep_their_point: stop_gap and kill_gap on marks of a known stop, in a
# locale that writes a decimal comma where this machine has one: the seconds
# with a point, as num_in reads them, and the fractions of the marks counted.
gaps_keep_their_point() {
  local l got want="1.2 4.3"
  l="$(comma_locale)"
  got="$( [ -z "$l" ] || export LC_ALL="$l"
          W="$W/gaps"
          mkdir "$W"
          printf '%s\n' 'termseen H 1730000000.400' 'stopdone suite 1730000005.900' > "$W/log"
          printf '%s\n' 'gone child G 101 1730000001.100' 'gone child H 102 1730000004.700' > "$W/gone"
          echo "$(stop_gap) $(kill_gap H)" )"
  [ "$got" = "$want" ] || { echo "    stop_gap and kill_gap gave $got, not $want (comma locale: ${l:-none here})"; return 1; }
}

# ── how the host's share of a stop is told from the stop's own ──
# A bound on seconds of the stop (STOP_GAP_MAX after its last wait, KILL_GAP_MAX
# from a TERM to a KILL) is a bound on work the stop does with programs a loaded
# machine starts seconds late (at loads of 22 to 117 each start took seconds).
# So a bound that is missed is read against the stop's own trace
# (JNV_STOP_TRACE, which the cases below give the fake suite: its log holds the
# "stoptrace EVENT [ARGS] S" lines, S being $SECONDS, and "prog NAME" for every
# program of the progshim set (perl, ps, awk, tr, sleep, grep) that the stop
# starts, written by the shims of PROGSHIM_DIR, which only the stop sees). The
# stop has what it announces: "poll W" announces one sleep, "list tree",
# "list forest" and "list killtree" one ps and one awk, "list starts" one ps, one
# tr and one awk, "list running" and "list groups" one ps, "tail" one perl and
# one ps, "report" one perl. stop_proof LOG FROM TO [WAIT] holds when, from the
# first line of the event FROM (FROM "tail": the last "poll roots" before the
# first "waitend roots all", else the "roots" line) to the next line of the event
# TO, every program start in LOG uses up one announcement of an earlier event of
# the window (its own event included), every "poll W S" has S at most the S of
# the start of wait W (snap: term, late: late, final: leftover, roots: roots)
# plus its seconds (3, 3, 3 and roots_wait's) plus 1 (the wait reads SECONDS
# for its deadline after the step's line did, and a tick can come between: a
# poll of the 3 s wait 4 s after its step was seen on this Mac), and, with WAIT, a "waitend WAIT deadline" or
# "waitend WAIT signal" is in the window. It prints one line of what it saw and
# returns 0, or prints the first fault and returns 1. A stop that polls past its
# deadline, sleeps, or starts a program nothing announced fails it at any load,
# and the seconds the host gave to the work it announced do not.
stop_proof() {
  SC_ROOTS_WAIT="$(roots_wait)" python3 -I -c '
import os, sys
log, frm, to, wait = sys.argv[1:5]
try:
    lines = open(log, errors="replace").read().split("\n")
except OSError:
    print("no log"); sys.exit(1)
rows = []
for no, line in enumerate(lines, 1):
    w = line.split()
    if line.startswith("stoptrace ") and len(w) >= 3 and w[-1].isdigit():
        rows.append((no, "e", w[1:-1], int(w[-1])))
    elif line.startswith("prog ") and len(w) == 2:
        rows.append((no, "p", w[1], None))
def isev(r, pat):
    return r[1] == "e" and r[2][:len(pat)] == pat
def fault(msg):
    print(msg); sys.exit(1)
if frm == "tail":
    wend = next((i for i, r in enumerate(rows) if isev(r, ["waitend", "roots", "all"])), None)
    if wend is None:
        fault("no waitend roots all line: the wait for the runs did not end with all of them gone")
    s = next((i for i in range(wend - 1, -1, -1) if isev(rows[i], ["poll", "roots"])), None)
    if s is None:
        s = next((i for i in range(wend - 1, -1, -1) if isev(rows[i], ["roots"])), None)
    if s is None:
        fault("no roots line before waitend roots all")
else:
    s = next((i for i, r in enumerate(rows) if isev(r, frm.split())), None)
    if s is None:
        fault("no %s line" % frm)
e = next((i for i in range(s + 1, len(rows)) if isev(rows[i], to.split())), None)
if e is None:
    fault("no %s line after the %s line (line %d)" % (to, frm, rows[s][0]))
START = {"snap": "term", "late": "late", "final": "leftover", "roots": "roots"}
SECS = {"snap": 3, "late": 3, "final": 3, "roots": int(os.environ.get("SC_ROOTS_WAIT") or 30)}
UNIT = {"tree": ["ps", "awk"], "forest": ["ps", "awk"], "killtree": ["ps", "awk"],
        "starts": ["ps", "tr", "awk"], "running": ["ps"], "groups": ["ps"]}
ann = {}
started = {}
polls = 0
ended = False
def add(name):
    ann[name] = ann.get(name, 0) + 1
last = ""
for i in range(s, e + 1):
    no, kind, w, v = rows[i]
    if kind == "e":
        last = " ".join(w)
        if w[0] == "poll":
            add("sleep"); polls += 1
            wn = w[1] if len(w) > 1 else ""
            if wn not in START:
                fault("line %d: poll of an unknown wait %s" % (no, wn))
            st = next((rows[j][3] for j in range(i - 1, -1, -1) if isev(rows[j], [START[wn]])), None)
            if st is None:
                fault("line %d: poll %s with no %s line before it" % (no, wn, START[wn]))
            if v > st + SECS[wn] + 1:
                fault("line %d: poll %s at %d s, %d s after %s (its wait ends at %d s, %d with the tick of SECONDS)" % (no, wn, v, v - st, START[wn], SECS[wn], SECS[wn] + 1))
        elif w[0] == "list" and len(w) > 1 and w[1] in UNIT:
            for n in UNIT[w[1]]:
                add(n)
        elif w[0] == "tail":
            add("perl"); add("ps")
        elif w[0] == "report":
            add("perl")
        elif wait and w[:2] == ["waitend", wait] and len(w) > 2 and w[2] in ("deadline", "signal"):
            ended = True
    else:
        if ann.get(w, 0) <= 0:
            fault("line %d: a %s was started after %s that nothing announced" % (no, w, last or "the start of the window"))
        ann[w] -= 1
        started[w] = started.get(w, 0) + 1
if wait and not ended:
    fault("no waitend %s deadline or signal in the window" % wait)
what = ", ".join("%s %d" % (k, started[k]) for k in sorted(started)) or "none"
print("%d program starts, each announced (%s), no wait past its deadline (%d polls)" % (sum(started.values()), what, polls))
' "$1" "$2" "$3" "${4:-}"
}
# tail_calm LOG: what the programs that the stop started after its last wait
# were, sorted, "perl ps" for a calm tail; "notcalm" when the stop found a
# leftover there (the "leftover" step) or sent a KILL, or there was no last wait
# that ended with all of the runs gone
tail_calm() {
  awk '
    $1 == "stoptrace" && $2 == "waitend" && $3 == "roots" && $4 == "all" { on = 1; seen = 1; next }
    on && $1 == "stoptrace" && $2 == "end" { on = 0; next }
    on && $1 == "stoptrace" && ($2 == "leftover" || $2 == "kill") { odd = 1 }
    on && $1 == "prog" { p[++n] = $2 }
    END {
      if (!seen || odd) { print "notcalm"; exit }
      for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (p[j] < p[i]) { t = p[i]; p[i] = p[j]; p[j] = t }
      for (i = 1; i <= n; i++) printf "%s%s", (i > 1 ? " " : ""), p[i]
      if (!n) printf "none"
      printf "\n"
    }' "$1" 2>/dev/null
}
# trace_order LOG STEP...: the steps (an event and as many of its arguments as
# STEP has words: "waitend snap", "list tree") are in the stop's trace in LOG in
# this order, other steps between them allowed; says the first one that is not
trace_order() {
  local log="$1" pats
  shift
  pats="$(IFS='|'; echo "$*")"
  awk -v pats="$pats" '
    BEGIN { n = split(pats, p, "|"); i = 1 }
    $1 == "stoptrace" && i <= n {
      line = ""
      for (k = 2; k < NF; k++) line = line (k > 2 ? " " : "") $k
      if (index(line " ", p[i] " ") == 1) i++
    }
    END { if (i <= n) { print "    the trace has no step \"" p[i] "\" after the ones before it"; exit 1 } }' "$log"
}
# proof_ok LOG FROM TO [WAIT]: stop_proof holds, saying nothing; its fault otherwise
proof_ok() {
  local out
  out="$(stop_proof "$@")" || { echo "    stop_proof: $out"; return 1; }
}
# tail_count_check TAG: the calm tail of the stop of this case (its log in $W/log)
# started perl and ps once each and no other program: the listing and the
# report are one perl. A tail that is not calm is judged by the proof alone.
tail_count_check() {
  local got
  got="$(tail_calm "$W/log")"
  [ "$got" != notcalm ] || return 0
  chk "$1: the calm tail of the stop started perl and ps once each and no other program ($got)" test "$got" = "perl ps"
}
# stop_gap_verdict: the verdict of a case on the seconds from the last process the
# stop waited for to its end: JG_OK 0 and JG_TXT the seconds when they are within
# STOP_GAP_MAX, or, when more, when stop_proof holds for the tail of the stop
# (the seconds are then the host's, and the text says so); else JG_OK 1. No
# marks to read ("none") fails.
stop_gap_verdict() {
  local gap proof
  gap="$(stop_gap)"
  JG_OK=1
  if num_in "$gap" 0 "$STOP_GAP_MAX"; then JG_OK=0; JG_TXT="${gap} s"; return 0; fi
  case "$gap" in none|'') JG_TXT="${gap:-none} s"; return 0 ;; esac
  if proof="$(stop_proof "$W/log" tail end)"; then
    JG_OK=0; JG_TXT="${gap} s, the host's: $proof"
  else
    JG_TXT="${gap} s, not proven the host's: $proof"
  fi
  return 0
}
# kill_gap_verdict NAME FROM WAIT MIN: the same for the seconds from the TERM
# child NAME ignored to its end: from MIN to KILL_GAP_MAX within the bound; more
# than KILL_GAP_MAX with at least MIN (the floor stays strict: a KILL that came
# early is a bug at any load) when stop_proof holds from the event FROM to
# "kill" and a wait WAIT ended at its deadline or by a signal.
kill_gap_verdict() {
  local kg proof
  kg="$(kill_gap "$1")"
  JG_OK=1
  if num_in "$kg" "$4" "$KILL_GAP_MAX"; then JG_OK=0; JG_TXT="${kg} s"; return 0; fi
  if ! num_in "$kg" "$4" 100000; then JG_TXT="${kg} s, under the $4 s floor or no marks"; return 0; fi
  if proof="$(stop_proof "$W/log" "$2" kill "$3")"; then
    JG_OK=0; JG_TXT="${kg} s, the host's: $proof"
  else
    JG_TXT="${kg} s, not proven the host's: $proof"
  fi
  return 0
}

# sig_case SIG STATUS [SLOW] [STUCK] [LATE] [PIPE] [PSDELAY] [BASH] [SECOND]: SIG to the
# suite while its four sections wait; with SLOW each section's exit takes
# SLOW s more, with STUCK the child of that section does not end on TERM,
# with LATE that section's shell goes on to a 60 s child after a first child
# that ends while the stop lists the processes (a ps of its own first on
# PATH, once: it takes its listing, writes ".used" where this case waits for
# it, which releases the first child, and returns the listing once that
# child has ended and the shell is stopped, or has gone on to its 60 s child,
# which a stop that did not stop it lets it do before the TERM). With PIPE the
# suite's stdout and stderr are a pipe whose reader has ended before SIG
# (`bash run_all.sh 2>&1 | tee log`, then Ctrl-C ends both). With PSDELAY
# every `ps -o pid=,lstart= -p` (what the stop polls with) takes PSDELAY s
# more, as the forks of a machine at a load of 100 do: the 3 s before a KILL
# is a time, not a count of polls. With BASH the suite runs under that bash
# (/bin/bash is 3.2 on macOS). With SECOND (a signal name) that signal goes
# to the suite's shell and to its stop, by pid, while the stop waits for the
# stuck child, as a second Ctrl-C reaches them, or the HUP of a terminal
# closed after it: the KILL still goes to that child, and a different signal
# than the first cuts the wait short (a bash 3.2 loses a second signal of the
# kind that started the stop, see the stop's own comment). The suite starts as in suite() (the run
# variables, JNV_KEEP_RUN and JUPYNVIM_TEST_KERNEL_PYTHON dropped, under a
# deadline), in a process group of its own with the default signals, as from
# a shell. SC_STOP_DELAY=EVENTS:SECS (FAKE_STOP_DELAY of the progshims: each
# program the stop starts right after one of those events of its trace takes
# SECS more) and SC_SENDER_SLEEP=N:SECS[,N:SECS...] (the sender of attempt N is
# held: it waits for the end of the stop's snap wait and SECS more before it
# signals, so that its attempt is invalid at any load) are read from the case's
# environment (see with);
# SC_LABEL adds to the checks' tag; SC_EXPECT_HOST=stop or KILL adds a check that
# the seconds of the stop's end or of the KILL were over their bound and were
# judged the host's by the proof (a case whose delays do not take effect would
# pass the bound alone and test nothing). The suite runs with its stop traced (JNV_STOP_TRACE
# is this case's log) and the progshims on the stop's PATH: the checks on the
# seconds of the stop pass within their bound or on stop_proof. The second
# signal comes from a perl started before the first one: it waits for the first
# "stoptrace poll snap" line of the log (the stop has set its flag trap by
# then), appends "sending SIG PIDS" to the log, sends SIG with one kill to two
# pids it knows without a listing, the suite's shell and the stop's own shell
# (the "stoptrace me PID" line), and appends "sent SIG N" (N processes took
# it). Those two are the processes of the suite's group that act on a signal;
# no test signals a process group (the isolation audit, R2), and what a
# terminal's signal does to the programs the stop runs is checked where they
# are named (poll:, report:) and on a real terminal (PANE). An attempt is
# valid when the stop's first "waitend snap" line says signal (the stop's own
# word that the signal came while it waited), or when the "sent" line stands
# before that line (the signal was delivered before the wait ended, so a stop
# that did not hear it fails the checks); otherwise the host held the sender or
# the stop's polls past the wait: that is said, and the case runs again in a
# dir of its own, three times at most.
REAL_PS="$(command -v ps)"
mkdir -p "$W/slowps"
{
  echo '#!/bin/sh'
  echo '# once FAKE_SLOWPS names a file that is there: the listing of every'
  echo '# process and its parent (jnv_proc_tree) is taken (the file is renamed'
  echo '# to FAKE_SLOWPS.used: the case waits for that), and returned once the'
  echo '# first child of the late section has ended (at most 30 s) and then the'
  echo '# late section'"'"'s shell is stopped (a stop that froze the runs) or has gone'
  echo '# on to its next command (it writes "late": one that did not; at most'
  echo '# 10 s). With FAKE_PS_DELAY set, the start of a process list'
  echo '# (jnv_proc_starts) takes that many seconds more.'
  echo 'if [ "$*" = "-A -o pid=,ppid=" ] && [ -n "${FAKE_SLOWPS:-}" ] && mv "$FAKE_SLOWPS" "$FAKE_SLOWPS.used" 2>/dev/null; then'
  printf '  out="$(%s "$@")"\n' "$REAL_PS"
  echo '  n=0'
  echo '  while ! grep -q "^childdone " "$FAKE_LOG" 2>/dev/null && [ "$n" -lt 300 ] && { [ "${JNV_SPEC_OWNER:-0}" -le 1 ] || kill -0 "$JNV_SPEC_OWNER" 2>/dev/null; }; do sleep 0.1; n=$((n + 1)); done'
  echo '  pid="$(awk -v s="$FAKE_LATE" '"'"'$1 == "shell" && $2 == s { print $3 }'"'"' "$FAKE_LOG")"'
  echo '  n=0'
  echo '  while [ "$n" -lt 100 ] && ! grep -q "^late " "$FAKE_LOG" 2>/dev/null && { [ "${JNV_SPEC_OWNER:-0}" -le 1 ] || kill -0 "$JNV_SPEC_OWNER" 2>/dev/null; }; do'
  printf '    st="$(%s -o stat= -p "${pid:-0}" 2>/dev/null)"\n' "$REAL_PS"
  echo '    case "$st" in T*) break ;; esac'
  echo '    sleep 0.1; n=$((n + 1))'
  echo '  done'
  printf '  printf '"'"'%%s\\n'"'"' "$out"; exit 0\n'
  echo 'fi'
  echo 'if [ "$#" = 4 ] && [ "$1 $2 $3" = "-o pid=,lstart= -p" ] && [ -n "${FAKE_PS_DELAY:-}" ]; then sleep "$FAKE_PS_DELAY"; fi'
  printf 'exec %s "$@"\n' "$REAL_PS"
} > "$W/slowps/ps"
chmod 755 "$W/slowps/ps"
SLOWPS_DIR="$W/slowps"
# A ps of this spec first on the fake suite's PATH, for the EXIT and HIDE
# cases: while FAKE_HIDE_FILE names a file that is there, the listing of every
# process and its parent (`ps -A -o pid=,ppid=`, what jnv_proc_tree and
# jnv_proc_forest take) leaves out the pids in that file, as a listing taken
# while those processes were being made can (a process whose parent was
# stopped in the middle of a fork shows up in none of the freeze's listings:
# a state a loaded machine reaches and this one does not on demand); the first
# listing of starts (`ps -o pid=,lstart= -p ...`, the stop's snapshot) ends
# that (the file is renamed to FILE.done) and, with FAKE_SNAPPED set, makes
# that file; from then on each listing of every process writes "pslist" to
# FAKE_LOG once it is taken. No other caller passes these exact arguments:
# test_env.sh asks for `-o pgid=,lstart=`, run_procs.py for other columns, and
# the racer is started without this shim.
mkdir -p "$W/stopps"
IFS= read -r -d '' STOPPS_BODY <<'STOPPS' || :
#!/bin/sh
if [ "$*" = "-A -o pid=,ppid=" ]; then
  out="$(REAL_PS "$@")" || exit
  if [ -n "${FAKE_HIDE_FILE:-}" ] && [ -f "$FAKE_HIDE_FILE" ]; then
    out="$(printf '%s\n' "$out" | awk 'NR == FNR { h[$1] = 1; next } !($1 in h)' "$FAKE_HIDE_FILE" -)"
  fi
  if [ -n "${FAKE_SNAPPED:-}" ] && [ -e "$FAKE_SNAPPED" ]; then printf 'pslist\n' >> "$FAKE_LOG"; fi
  printf '%s\n' "$out"; exit 0
fi
if [ "$#" = 4 ] && [ "$1 $2 $3" = "-o pid=,lstart= -p" ]; then
  if [ -n "${FAKE_HIDE_FILE:-}" ] && [ -f "$FAKE_HIDE_FILE" ]; then mv -f "$FAKE_HIDE_FILE" "$FAKE_HIDE_FILE.done"; fi
  if [ -n "${FAKE_SNAPPED:-}" ]; then : > "$FAKE_SNAPPED"; fi
fi
exec REAL_PS "$@"
STOPPS
printf '%s\n' "${STOPPS_BODY//REAL_PS/$REAL_PS}" > "$W/stopps/ps"
chmod 755 "$W/stopps/ps"
# And a sleep of this spec next to it, for the EXIT case: once a listing of
# every process has been taken after the stop's snapshot ("pslist" in
# FAKE_LOG) the first sleep any process of the fake suite starts writes
# "stopsleep" there. The stop starts one for every poll of its wait for the
# runs, and none between that listing and a TERM it sends to what the listing
# found, so the case that lets an exit hook go on this mark has given such a
# TERM time to arrive: a release on the listing itself, a tenth of a second
# before the TERM, could let the hook end first, and a stop that sends the
# TERM then would pass.
REAL_SLEEP="$(command -v sleep)"
IFS= read -r -d '' STOPSLEEP_BODY <<'STOPSLEEP' || :
#!/bin/sh
if [ -n "${FAKE_SNAPPED:-}" ] && grep -q '^pslist$' "$FAKE_LOG" 2>/dev/null; then printf 'stopsleep\n' >> "$FAKE_LOG"; fi
exec REAL_SLEEP "$@"
STOPSLEEP
printf '%s\n' "${STOPSLEEP_BODY//REAL_SLEEP/$REAL_SLEEP}" > "$W/stopps/sleep"
chmod 755 "$W/stopps/sleep"
STOPPS_DIR="$W/stopps"
# The progshims: a program of the set the stop's timed windows are judged by
# (perl, ps, awk, tr, sleep, grep: what sections.sh and tests/lib/suite/proctree.sh
# start). Each is a sh wrapper that, when FAKE_IN_STOP=1, appends "prog NAME" to
# FAKE_LOG, sleeps first when FAKE_STOP_DELAY=EVENTS:SECS names the event of the
# last "stoptrace" line of FAKE_LOG (EVENTS are comma separated, each an event
# and its first argument as the trace writes them: "tail", "poll snap",
# "waitend snap"; read with the shell's own read loop, the sleep is the real one
# by its absolute path), and then runs the next program of that name on PATH: a
# case's own shim (slowps, stopps, slowstart) or the real one. Only the stop sees
# the dir: the fake suite puts it first on PATH inside the stop alone (see the
# wrapper of _jnv_sec_stop in the fake suite). A program the next one starts
# keeps the dir on its PATH when it is the perl (the tail's perl runs ps itself,
# and that start is the stop's too); the others run with it taken off, so that
# what a case's own shim starts (the slow ps's own sleep) is part of that program.
mkdir -p "$W/progshim"
PROGSHIM_DIR="$W/progshim"
IFS= read -r -d '' PROGSHIM_BODY <<'PROGSHIM' || :
#!/bin/sh
if [ "${FAKE_IN_STOP:-}" = 1 ] && [ -n "${FAKE_LOG:-}" ]; then
  printf 'prog @NAME@\n' >> "$FAKE_LOG"
  if [ -n "${FAKE_STOP_DELAY:-}" ]; then
    last=
    while IFS= read -r l; do case "$l" in "stoptrace "*) last=${l#stoptrace } ;; esac; done < "$FAKE_LOG"
    last=${last% *}
    names=${FAKE_STOP_DELAY%:*}
    secs=${FAKE_STOP_DELAY##*:}
    set -f
    IFS=,
    for n in $names; do
      case "$last " in "$n "*) @SLEEP@ "$secs"; break ;; esac
    done
    unset IFS
    set +f
  fi
fi
rest=${PATH#"@DIR@:"}
next=$(PATH=$rest command -v @NAME@) || exit 127
@EXEC@
PROGSHIM
for prog in perl ps awk tr sleep grep; do
  case "$prog" in
    perl) pexec='exec "$next" "$@"' ;;
    *) pexec='PATH=$rest exec "$next" "$@"' ;;
  esac
  body="${PROGSHIM_BODY//@NAME@/$prog}"
  body="${body//@SLEEP@/$REAL_SLEEP}"
  body="${body//@DIR@/$PROGSHIM_DIR}"
  printf '%s\n' "${body//@EXEC@/$pexec}" > "$PROGSHIM_DIR/$prog"
  chmod 755 "$PROGSHIM_DIR/$prog"
done
# second_late LOG: why an attempt of a second-signal case is not valid, or
# nothing when it is: the stop's snap wait ended by the signal (its own
# "waitend snap signal" line), or the sender's "sent" line stands before the
# line of that wait's end
second_late() {
  local sent ended why
  sent="$(grep -n '^sent ' "$1" 2>/dev/null | head -n 1 | cut -d: -f1)"
  ended="$(grep -n '^stoptrace waitend snap ' "$1" 2>/dev/null | head -n 1)"
  if [ -z "$sent" ]; then echo "the second signal was never sent"; return 0; fi
  [ -n "$ended" ] || return 0
  why="${ended#*:stoptrace waitend snap }"
  case "$why" in signal\ *) return 0 ;; esac
  if [ "$sent" -gt "${ended%%:*}" ]; then echo "the second signal came after the stop's wait ended"; fi
  return 0
}
# sig_case: sig_case_try, again in a dir of its own (try2, try3) while the
# attempt was not valid (the second signal did not come while the stop waited,
# which the host decides); three invalid attempts fail the case
sig_case() {
  local W0="$W" try=1 second="${9:-}" tag="$1"
  [ -z "$second" ] || tag="$1 then $second"
  [ "${8:-$BASH}" = "$BASH" ] || tag="$tag, bash 3.2"
  [ -z "${SC_LABEL:-}" ] || tag="$tag, ${SC_LABEL}"
  while :; do
    SC_TRY="$try"
    SC_INVALID=""
    [ "$try" = 1 ] || { W="$W0/try$try"; mkdir -p "$W"; }
    sig_case_try "$@"
    W="$W0"
    [ -n "$SC_INVALID" ] || return 0
    if [ "$try" -ge 3 ]; then
      echo "  -- attempt $try: $SC_INVALID (host)"
      chk "$tag: the second signal never came while the stop waited (3 attempts)" false
      return 0
    fi
    echo "  -- attempt $try: $SC_INVALID (host), run again"
    try=$((try + 1))
  done
}
sig_case_try() {
  local sig="$1" want="$2" slow="${3:-}" stuck="${4:-}" late="${5:-}" pipe="${6:-}" psdelay="${7:-}" bashbin="${8:-$BASH}" second="${9:-}"
  local sp rp n rc t0 dt roots r left kind name pid alive spid out tag="$1" gap kg shim kmin=2 kline members sender="" nap=0 nap_list
  : > "$W/log"
  out="$W/sig.$sig"
  if [ -n "$pipe" ]; then
    # the suite's stdout and stderr: a fifo whose reader (it reads nothing)
    # ends once the sections run; the suite then has no reader
    tag="$sig, output to a closed pipe"
    out="$W/sig.fifo"
    mkfifo "$out"
    ( until [ -e "$W/pipe.go" ]; do sleep 0.1; done ) < "$out" &
    rp=$!
  fi
  [ -z "$psdelay" ] || tag="$sig, every poll $psdelay s slower"
  [ -z "$second" ] || tag="$sig then $second"
  [ "$bashbin" = "$BASH" ] || tag="$tag, bash 3.2"
  [ -z "${SC_LABEL:-}" ] || tag="$tag, ${SC_LABEL}"
  nap_list="${SC_SENDER_SLEEP:-}"
  for r in ${nap_list//,/ }; do
    case "$r" in "$SC_TRY":*) nap="${r#*:}" ;; esac
  done
  shim=""
  [ -z "$late$psdelay" ] || shim=1
  watch_start
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=slow FAKE_LOG="$W/log" JNV_JOBS=4 FAKE_STOPMARK=1 \
    FAKE_STAMPS=1 JNV_STOP_TRACE="$W/log" FAKE_PROGSHIM="$PROGSHIM_DIR" FAKE_STOP_DELAY="${SC_STOP_DELAY:-}" \
    FAKE_SLOW_EXIT="$slow" FAKE_STUCK="$stuck" FAKE_LATE="$late" FAKE_RELEASE="$W/late.release" \
    ${late:+"FAKE_SLOWPS=$W/slowps.flag"} FAKE_PS_DELAY="$psdelay" \
    ${shim:+"PATH=$SLOWPS_DIR:$PATH"} \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP QUIT); exec @ARGV or exit 127' \
    "$bashbin" "$SUITE_PATH" > "$out" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  # every section's child running (each writes its line after its start; at
  # most 60 s: four runs are made first), and seen by watch.pl
  n=0
  until [ "$(grep -c '^child ' "$W/log")" -ge 4 ] || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  n=0
  until [ "$(grep -c '^seen ' "$W/gone")" -ge 8 ] || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
  # (and the one that does not end on TERM has its handler in place)
  if [ -n "$stuck" ]; then
    n=0
    until grep -qx "armed $stuck" "$W/log" || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  fi
  if [ -n "$pipe" ]; then
    : > "$W/pipe.go"
    wait "$rp"
  fi
  t0=$SECONDS
  [ -z "$late" ] || : > "$W/slowps.flag"
  if [ -n "$second" ]; then
    # (to the suite's shell and to the stop's subshell, by pid: the two
    # processes of the suite's group that act on a signal; the section runs
    # are sessions of their own. From one perl, started before the first
    # signal, that lists nothing and starts nothing: it waits for the stop's
    # first poll of its wait for the stuck child, having read the stop's pid
    # from its "me" line, writes "sending", sends the signal with one kill to
    # the two pids and writes "sent" with the number that took it. Every
    # program this spec started for it after the first signal, a listing, a
    # sleep, took seconds at a load of 100, so that the second signal came
    # after the 3 s the stop waits for the child and cut nothing short)
    perl -e '
      my ($log, $suite, $sig, $nap) = @ARGV;
      my $me = 0;
      my $o = $ENV{JNV_SPEC_OWNER} || 0;
      for (1 .. 1200) {
        exit 0 if $o > 1 && !kill("ZERO", $o);
        my $seen = 0;
        if (open(my $f, "<", $log)) { while (<$f>) { $me = $1 if /^stoptrace me (\d+) /; if (/^stoptrace poll snap /) { $seen = 1; last } } close $f }
        last if $seen;
        select(undef, undef, undef, 0.05);
      }
      if ($nap > 0) {
        for (1 .. 1200) {
          exit 0 if $o > 1 && !kill("ZERO", $o);
          my $ended = 0;
          if (open(my $f, "<", $log)) { while (<$f>) { if (/^stoptrace waitend snap /) { $ended = 1; last } } close $f }
          last if $ended;
          select(undef, undef, undef, 0.05);
        }
        select(undef, undef, undef, $nap);
      }
      my @to = grep { $_ > 1 } $suite, $me;
      if (open(my $f, ">>", $log)) { print $f "sending $sig @to\n"; close $f }
      my $n = kill $sig, @to;
      if (open(my $f, ">>", $log)) { print $f "sent $sig $n\n"; close $f }' "$W/log" "$sp" "$second" "$nap" &
    sender=$!
  fi
  kill -"$sig" "$sp"
  if [ -n "$psdelay" ]; then race_start "$sp" 0 "$SLOWPS_DIR" "$psdelay"; else race_start "$sp" 0; fi
  if [ -n "$second" ]; then
    # (the perl started before the first signal has sent the second one)
    wait "$sender"
  fi
  if [ -n "$late" ]; then
    # the stop has stopped the shells and begun to list the processes (the
    # fake ps renamed the flag): now the first child of the late section may
    # end. Not before: its shell must be frozen when it does.
    n=0
    until [ -e "$W/slowps.flag.used" ] || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
    : > "$W/late.release"
  fi
  wait "$sp"
  rc=$?
  dt=$((SECONDS - t0))
  deadline_end "the fake suite 'slow' ($sig)"
  watch_end
  roots="$(awk '$1 == "start" { print $4 }' "$W/log")"
  if [ -n "$second" ]; then
    SC_INVALID="$(second_late "$W/log")"
    if [ -n "$SC_INVALID" ]; then
      # (no check of an attempt that did not test what the case is for; what
      # is still running is stopped by pid, as at the end of a case)
      race_end
      alive=""
      while read -r kind name pid _; do
        case "$kind" in
          shell) gone_as "$pid" "$SUITE_PATH" || alive="$alive $pid" ;;
          child|late) gone_as "$pid" "sleep 300" || alive="$alive $pid" ;;
        esac
      done < "$W/log"
      # shellcheck disable=SC2086
      [ -z "$alive" ] || kill -KILL $alive 2>/dev/null
      return 0
    fi
    chk "$tag: the second signal went to the suite's shell and to its stop, by pid, and both took it" grep -qx "sent $second 2" "$W/log"
  fi
  chk "$tag: the suite exits $want (rc $rc, ${dt}s)" test "$rc" = "$want"
  chk "$tag: the TERM came before a reference doing three times the stop's listings finished" term_first
  race_end
  # (the output of a closed pipe is a pipe with no writer: it is not read)
  if [ -z "$pipe" ]; then
    chk "$tag: the stop waited for no run the $(roots_wait) s it gives a stuck one" no_line "$(stuck_line)" "$out"
  fi
  stop_gap_verdict
  chk "$tag: the stop ended within $STOP_GAP_MAX s of the last process it waited for ($JG_TXT)" test "$JG_OK" = 0
  [ "${SC_EXPECT_HOST:-}" != stop ] || chk "$tag: the seconds after the last wait were over the bound and the proof decided" eval 'case "$JG_TXT" in *"the host"*) true ;; *) false ;; esac'
  tail_count_check "$tag"
  if [ -z "$second" ] && [ -n "$stuck" ]; then
    chk "$tag: the stop's trace holds its steps, from its listings to the KILL of the child that ignored TERM and its tail, in order" \
      trace_order "$W/log" me "list tree" "list starts" "list groups" term "poll snap" "waitend snap" "list running" "list killtree" kill roots "waitend roots all" tail end
  elif [ -z "$second" ]; then
    chk "$tag: the stop's trace holds its steps, from its listings to its tail, in order" \
      trace_order "$W/log" me "list tree" "list starts" "list groups" term "waitend snap" roots "waitend roots all" tail end
  fi
  left=""
  for r in $roots; do [ -e "$r" ] && left="$left $r"; done
  if [ -z "$second" ]; then
    chk "$tag: every section run removed its run dir${left:+ (left:$left)}" test -z "$left"
  fi
  # The suite waits for each section's own exit. Without that wait,
  # test_env.sh's cleanup of the suite's run stops whatever still holds a
  # file in it (TERM, then KILL 3 s later), which cuts a section's exit
  # hooks or its own cleanup short.
  if [ -n "$slow" ]; then
    chk "$tag: the suite waited for each section's own exit ($slow s more) to end" \
      test "$(grep -c '^exited ' "$W/log")" = 4
  fi
  # What a run says when it cannot remove its dir goes to the run's output
  # file, which nothing prints once the suite stops: the stop passes those
  # lines on, so the suite tells the user what the sequential one did.
  # (Each run's exit hook says it, as test_env.sh does, after a line with a
  # NUL byte in it, which must not hide it. Not with a closed pipe: there is
  # no stderr to read.)
  if [ -n "$slow" ] && [ -z "$pipe" ]; then
    chk "$tag: each stopped run's 'test env: could not remove the run dir' line reaches the suite's stderr ($(grep -c '^test env: could not remove the run dir ' "$out") of 4), also after a NUL byte in its output" \
      eval '[ "$(grep -c "^test env: could not remove the run dir " "$out")" = 4 ] && ! grep -q "^Binary file " "$out"'
  fi
  # What the suite's own output holds of a run that was not done is nothing,
  # and its run dir goes with the hooks: the stop names each run it took and
  # passes on the last lines it printed, so that a cancelled or timed out
  # suite shows where it was.
  if [ -z "$pipe" ]; then
    chk "$tag: the stop names each run it took and passes on the last lines it printed ($(grep -c '^run_all: W[1-4] was stopped; the last lines it printed:$' "$out") names, $(grep -c '^    W[1-4] waits for its child$' "$out") lines, of 4)" \
      eval '[ "$(grep -c "^run_all: W[1-4] was stopped; the last lines it printed:$" "$out")" = 4 ] && [ "$(grep -c "^    W[1-4] waits for its child$" "$out")" = 4 ]'
  fi
  chk "$tag: four section shells each waited on a child of their own" \
    eval '[ "$(grep -c "^shell " "$W/log")" = 4 ] && [ "$(grep -c "^child " "$W/log")" = 4 ]'
  alive=""
  while read -r kind name pid _; do
    case "$kind" in
      shell) gone_as "$pid" "$SUITE_PATH" || alive="$alive $pid" ;;
      child|late) gone_as "$pid" "sleep 300" || alive="$alive $pid" ;;
    esac
  done < "$W/log"
  chk "$tag: those shells and children are gone${alive:+ (still running:$alive)}" test -z "$alive"
  # A child that does not end on TERM is ended only by a KILL, which the
  # stop sends 3 s after the TERM to what is left of every process it sent
  # TERM to, here that child alone (the shells are left to their own exit).
  # A stop that waits only for the section shells, which have long ended
  # here, leaves that child running after the suite (as D10 first did, and
  # did with a real nvim of cell-ops); one that waits longer holds the
  # whole suite for that time (D10 first waited 30 s): read from the two
  # marks of that child, its TERM and its end.
  if [ -n "$stuck" ]; then
    spid="$(awk -v s="$stuck" '$1 == "child" && $2 == s { print $3 }' "$W/log")"
    if [ -n "$second" ]; then
      # the second signal cut the wait short: the KILL came at once (not 3 s
      # after the TERM, a time a loaded machine stretches), and says why. It
      # goes to everything of the tree that still ran then, which may include
      # a run's own cleanup, so the line names the stuck child among others
      kmin=0
      # (a bash 3.2 loses a second signal of the kind that started the stop and
      # cannot trap one it inherited as ignored: there the KILL goes after its
      # 3 s, as without the second signal)
      if [ "$second" = "$sig" ] || [ "$("$bashbin" -c 'echo "${BASH_VERSINFO[0]}"')" -lt 4 ]; then
        kline="(another signal came, sent KILL to what still ran|still running 3 s after TERM, sent KILL)"
        chk "$tag: the child that did not end on TERM still got KILL" \
          grep -Eq "^run_all: $kline:( [0-9]+)* ${spid:-none}( [0-9]+)*\$" "$out"
      else
        chk "$tag: the second signal cut the wait short and the child that did not end on TERM still got KILL" \
          grep -Eq "^run_all: another signal came, sent KILL to what still ran:( [0-9]+)* ${spid:-none}( [0-9]+)*\$" "$out"
      fi
    elif [ -z "$pipe" ]; then
      # (not with a closed pipe: there is no output to read; the KILL is read
      # from the child's own marks below)
      chk "$tag: the child that did not end on TERM got KILL 3 s after it, and nothing else did" \
        grep -qx "run_all: still running 3 s after TERM, sent KILL: ${spid:-none}" "$out"
    fi
    kill_gap_verdict "$stuck" term snap "$kmin"
    chk "$tag: that KILL came $kmin to $KILL_GAP_MAX s after the TERM the child ignored ($JG_TXT)" test "$JG_OK" = 0
    [ "${SC_EXPECT_HOST:-}" != KILL ] || chk "$tag: the seconds to the KILL were over the bound and the proof decided" eval 'case "$JG_TXT" in *"the host"*) true ;; *) false ;; esac'
  fi
  # A shell with a TERM to act on starts no next command, but one that the
  # TERM has not reached yet does, and that command's process is not in the
  # tree the stop took. So the stop stops the runs (STOP) before it takes
  # the tree, sends TERM to all of it, and lets them go on (CONT); one that
  # took the tree first and sent TERM after it let this shell start its 60 s
  # child, which no TERM then reached, and held the suite for as long (seen
  # on the real suite: an undo screen block that started as the stop began
  # ran on for 33 s).
  if [ -n "$late" ]; then
    chk "$tag: the stop took its tree with the runs stopped: the shell between two commands started no next one ($(grep -c '^late ' "$W/log") started)" \
      eval '[ -e "$W/slowps.flag.used" ] && ! grep -q "^late " "$W/log"'
  fi
  # a failed stop leaves them for up to 60 s: stop them here, by pid (the
  # stuck child ignores TERM)
  # shellcheck disable=SC2086
  [ -z "$alive" ] || kill -TERM $alive 2>/dev/null
  if [ -n "$stuck" ] && [ -n "${spid:-}" ] && ! gone_as "$spid" "sleep 300"; then kill -KILL "$spid" 2>/dev/null; fi
  keep_case
}

# start_case: an INT that reaches the suite while it starts a run, before
# it has recorded that run, still stops that run. A's child sends the INT
# as soon as it runs; a runner that records a start for each run it starts
# (a ps of the run's pid) gets that record 5 s late, once (a ps of this
# spec's own first on PATH), so A's INT comes while it waits for it. A
# runner that takes only the runs it has recorded leaves A out of its stop:
# A's shell, holding its output file in the suite's run, is then ended by
# the suite's own cleanup (KILL, 3 s after its TERM), before A's exit hook
# removes A's run, and A's child, holding no file of the suite's run, is
# left running. A runner that takes no such record records A at once, so on
# it this INT comes after that; hold_case holds that instant open instead.
mkdir -p "$W/slowstart"
{
  echo '#!/bin/sh'
  echo '# once FAKE_SLOWSTART names a file that is there: the start of one'
  echo '# process (jnv_proc_starts PID) comes back 5 s late'
  echo 'if [ "$#" = 4 ] && [ "$1 $2 $3" = "-o pid=,lstart= -p" ] && [ -n "${FAKE_SLOWSTART:-}" ]; then'
  echo '  case "$4" in *,*) ;; *) mv "$FAKE_SLOWSTART" "$FAKE_SLOWSTART.used" 2>/dev/null && sleep 5 ;; esac'
  echo 'fi'
  printf 'exec %s "$@"\n' "$REAL_PS"
} > "$W/slowstart/ps"
chmod 755 "$W/slowstart/ps"
SLOWSTART_DIR="$W/slowstart"
# start_left: in left, the run dirs of the start marks in FAKE_LOG that are
# still there; in alive, the shells and children it names still running
start_left() {
  local r kind name pid
  left=""
  for r in $(awk '$1 == "start" { print $4 }' "$W/log"); do [ -e "$r" ] && left="$left $r"; done
  alive=""
  while read -r kind name pid _; do
    case "$kind" in
      shell) gone_as "$pid" "$SUITE_PATH" || alive="$alive $pid" ;;
      child) gone_as "$pid" "sleep 300" || alive="$alive $pid" ;;
    esac
  done < "$W/log"
}
start_case() {
  local sp rc t0 dt left alive gap
  : > "$W/log"
  watch_start
  t0=$SECONDS
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=startwin FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_STOPMARK=1 \
    FAKE_STAMPS=1 JNV_STOP_TRACE="$W/log" FAKE_PROGSHIM="$PROGSHIM_DIR" \
    FAKE_KICK=A "PATH=$SLOWSTART_DIR:$PATH" "FAKE_SLOWSTART=$W/slowstart.flag" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.start" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  race_start "$sp" 1
  wait "$sp"
  rc=$?
  dt=$((SECONDS - t0))
  deadline_end "the fake suite 'startwin'"
  watch_end
  chk "start: an INT while a run starts: the suite exits 130 and stops its runs (rc $rc, ${dt}s)" \
    eval '[ "$rc" = 130 ] && grep -qxF "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/sig.start"'
  chk "start: the TERM came before a reference doing three times the stop's listings finished" term_first
  race_end
  chk "start: the stop waited for no run the $(roots_wait) s it gives a stuck one" no_line "$(stuck_line)" "$W/sig.start"
  stop_gap_verdict
  chk "start: the stop ended within $STOP_GAP_MAX s of the last process it waited for ($JG_TXT)" test "$JG_OK" = 0
  tail_count_check start
  chk "start: the stop's trace holds its steps, from its listings to its tail, in order" \
    trace_order "$W/log" me "list tree" "list starts" "list groups" term "waitend snap" roots "waitend roots all" tail end
  start_left
  chk "start: the run that was starting removed its run dir, and its shell and child are gone${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^child A " "$W/log"'
  # shellcheck disable=SC2086
  [ -z "$alive" ] || kill -TERM $alive 2>/dev/null
  keep_case
}
# hold_case: the same INT, landing in the instant between the "&" that
# starts A and the recording of its pid, which the fake suite holds open
# (FAKE_HOLD=1) on any runner, so that the INT goes the real way: the INT
# trap of test_env.sh, the exit hooks, and the stop in its subshell, where
# only $! names A. A runner whose stop takes only the runs it has recorded
# announces no stop and leaves A to the suite's own cleanup, as above. That
# the INT came inside the held instant is read from the suite's own mark,
# not from how long the case took: the hold writes "released" when it runs
# out without an INT.
hold_case() {
  local sp rc t0 dt left alive gap
  : > "$W/log"
  watch_start
  t0=$SECONDS
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=startwin FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_STOPMARK=1 \
    FAKE_STAMPS=1 JNV_STOP_TRACE="$W/log" FAKE_PROGSHIM="$PROGSHIM_DIR" \
    FAKE_KICK=A FAKE_HOLD=1 \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.hold" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  race_start "$sp" 1
  wait "$sp"
  rc=$?
  dt=$((SECONDS - t0))
  deadline_end "the fake suite 'startwin' (held)"
  watch_end
  chk "hold: an INT while the start of a run is held, between its \"&\" and the recording of its pid: the suite exits 130 and stops its runs (rc $rc, ${dt}s)" \
    eval '[ "$rc" = 130 ] && grep -q "^held " "$W/log" && ! grep -q "^released" "$W/log" && grep -qxF "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/sig.hold"'
  chk "hold: the TERM came before a reference doing three times the stop's listings finished" term_first
  race_end
  chk "hold: the stop waited for no run the $(roots_wait) s it gives a stuck one" no_line "$(stuck_line)" "$W/sig.hold"
  stop_gap_verdict
  chk "hold: the stop ended within $STOP_GAP_MAX s of the last process it waited for ($JG_TXT)" test "$JG_OK" = 0
  tail_count_check hold
  chk "hold: the stop's trace holds its steps, from its listings to its tail, in order" \
    trace_order "$W/log" me "list tree" "list starts" "list groups" term "waitend snap" roots "waitend roots all" tail end
  start_left
  chk "hold: the run that was starting removed its run dir, and its shell and child are gone${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^child A " "$W/log"'
  # shellcheck disable=SC2086
  [ -z "$alive" ] || kill -TERM $alive 2>/dev/null
  keep_case
}
# holdexit_case: hold_case again, with A's exit made a piece of work that
# lasts (FAKE_EXITWORK=A: the exit hook of exit_case, exithold.pl, which holds
# until $W/exitgo exists). The INT comes in the instant between the "&" that
# starts A and the recording of its pid, so only $! names A for the whole
# stop. A begins its own exit when the stop's TERM reaches its shell, and 3 to
# 4 s later the stop looks once more for what its freeze missed: A's hook is
# under A's shell and was not frozen, and the stop must see that A is in its
# exit (its exit mark holds A's pid) and leave it alone. A sweep that asks
# only about the runs it has recorded sends the hook TERM (and KILL 3 s
# after), which cuts the work of A's exit and of its cleanup short and leaves
# its run dir to a later sweep. The hook ends once the stop has gone on to wait
# for the runs (the "stopsleep" mark, as in exit_case), so the sweep has looked
# and decided by then, and the hook says "exittermseen A" when a TERM reaches
# it and "exitdone A" when it has worked to its end.
holdexit_case() {
  local sp rc t0 dt left alive n
  : > "$W/log"
  watch_start
  t0=$SECONDS
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=startwin FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_STOPMARK=1 \
    FAKE_KICK=A FAKE_HOLD=1 FAKE_EXITWORK=A FAKE_EXITHOLD_PL="$EXITHOLD_PL" FAKE_EXITGO="$W/exitgo" FAKE_SNAPPED="$W/snapped" \
    "PATH=$STOPPS_DIR:$PATH" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.holdexit" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  # (A's hook is armed once A's run has ended its command, which the INT of
  # A's child comes before: the hook is released by the stop's own progress)
  n=0
  until grep -q '^stopsleep$' "$W/log" || [ "$n" -ge 400 ] || ! kill -0 "$sp" 2>/dev/null; do sleep 0.1; n=$((n + 1)); done
  : > "$W/exitgo"
  wait "$sp"
  rc=$?
  dt=$((SECONDS - t0))
  deadline_end "the fake suite 'startwin' (held, A's exit works)"
  watch_end
  chk "holdexit: an INT while the start of a run is held, between its \"&\" and the recording of its pid: the suite exits 130 and stops its runs (rc $rc, ${dt}s)" \
    eval '[ "$rc" = 130 ] && grep -q "^held " "$W/log" && ! grep -q "^released" "$W/log" && grep -qxF "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/sig.holdexit"'
  chk "holdexit: the exit hook of the run that was starting, which began its exit after the stop's TERM, got no TERM from the stop and did its work" \
    eval 'grep -qx "armed exit A" "$W/log" && ! grep -q "^exittermseen A " "$W/log" && grep -qx "exitdone A" "$W/log"'
  chk "holdexit: the stop sent no late TERM to anything under the run that began its exit" no_line "found under the section runs after their TERM" "$W/sig.holdexit"
  start_left
  chk "holdexit: the run that was starting removed its run dir, and its shell and child are gone${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^child A " "$W/log"'
  # shellcheck disable=SC2086
  [ -z "$alive" ] || kill -TERM $alive 2>/dev/null
}
# pane_case: a Ctrl-C at a terminal and then the terminal closing while the
# stop waits, as when a terminal window is closed a moment after Ctrl-C. The
# fake suite is the foreground job of a pseudo terminal (hup_tty.py) whose
# session leader, a shell in a real window, is a parent that exits when the
# terminal hangs up. The Ctrl-C is the character ^C written to the terminal,
# the closing is the close of its master side, once only the child that does
# not end on TERM is left (every other run has removed its dir): the
# terminal's HUP reaches the suite and the stop, and the leader's exit takes
# the terminal from the processes still on it. The stop must still KILL that
# child, and the suite's own cleanup must run, which on macOS needs a stdin
# that is not that terminal: a python started on it dies at start (bad file
# descriptor), and its status 1 read as "nothing is left", so the child, its
# section's shell where it had one, and the dirs, were left.
cat > "$W/hup_tty.py" <<'HUPTTY'
# hup_tty.py PIDFILE CMDDIR OUT CMD...: CMD as the job of a new pseudo
# terminal: its stdin is the terminal, its output goes to OUT, its pid in
# PIDFILE, and the terminal's session leader (this program's child, which
# ignores INT) waits for it. The files CMDDIR/ctrlc and CMDDIR/close make this
# program write ^C to the terminal and close its master side. It ends when CMD
# has ended (300 s at most).
import os, pty, select, signal, sys, time
pidf, cdir, out = sys.argv[1], sys.argv[2], sys.argv[3]
cmd = sys.argv[4:]
leader, fd = pty.fork()
if leader == 0:
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    job = os.fork()
    if job == 0:
        signal.signal(signal.SIGINT, signal.SIG_DFL)
        with open(pidf + ".part", "w") as f:
            f.write("%d\n" % os.getpid())
        os.rename(pidf + ".part", pidf)
        o = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
        os.dup2(o, 1)
        os.dup2(o, 2)
        os.execvp(cmd[0], cmd)
    # (the leader waits for the job, and no longer than this script's shell lives)
    lead_owner = int(os.environ.get("JNV_SPEC_OWNER") or 0)
    while True:
        done, _st = os.waitpid(job, os.WNOHANG)
        if done:
            break
        if lead_owner > 1:
            try:
                os.kill(lead_owner, 0)
            except ProcessLookupError:
                break
        time.sleep(0.1)
    os._exit(0)
t0 = time.time()
sent = closed = False
job_pid = None
owner = int(os.environ.get("JNV_SPEC_OWNER") or 0)
while time.time() - t0 < 300:
    if owner > 1:
        try:
            os.kill(owner, 0)
        except ProcessLookupError:
            sys.exit(0)
    if not closed:
        if select.select([fd], [], [], 0.02)[0]:
            try:
                os.read(fd, 4096)
            except OSError:
                pass
        if not sent and os.path.exists(cdir + "/ctrlc"):
            os.write(fd, b"\x03")
            sent = True
        if os.path.exists(cdir + "/close"):
            os.close(fd)
            closed = True
    else:
        time.sleep(0.02)
    if job_pid is None and os.path.exists(pidf):
        job_pid = int(open(pidf).read())
    if job_pid is not None:
        try:
            os.kill(job_pid, 0)
        except ProcessLookupError:
            break
        # (the job is a zombie of the leader until the leader is gone)
        if closed:
            try:
                os.waitpid(leader, os.WNOHANG)
            except ChildProcessError:
                pass
sys.exit(0)
HUPTTY
HUPTTY_PY="$W/hup_tty.py"
pane_case() {
  local sp n rc r left alive kind name pid bashbin="${1:-$BASH}" tag="pane"
  [ "$bashbin" = "$BASH" ] || tag="pane, bash 3.2"
  : > "$W/log"
  rm -rf "$W/pane.d" "$W/pane.pid"
  mkdir -p "$W/pane.d"
  watch_start
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=one FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_STOPMARK=1 \
    FAKE_STUCK=W2 \
    python3 -I "$HUPTTY_PY" "$W/pane.pid" "$W/pane.d" "$W/sig.pane" "$bashbin" "$SUITE_PATH" > "$W/pane.py.out" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  n=0
  until [ "$(grep -c '^child ' "$W/log")" -ge 1 ] || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  # (its child that does not end on TERM has its handler in place)
  n=0
  until grep -qx 'armed W2' "$W/log" || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  : > "$W/pane.d/ctrlc"
  # the stuck child saw the TERM, and its run (the only one) is gone with its
  # dir (at most 40 s: a loaded machine stretches the run's exit, and the stop
  # gives the child 3 s, after which the window for the close is gone and this
  # case passes with either stop)
  n=0
  until grep -q '^termseen ' "$W/log" || [ "$n" -ge 400 ]; do sleep 0.1; n=$((n + 1)); done
  n=0
  while [ "$n" -lt 400 ]; do
    left=""
    while read -r kind name pid _; do
      case "$kind" in shell) gone_as "$pid" "$SUITE_PATH" || left=1 ;; esac
    done < "$W/log"
    for r in $(awk '$1 == "start" { print $4 }' "$W/log"); do [ -e "$r" ] && left=1; done
    [ -n "$left" ] || break
    sleep 0.1; n=$((n + 1))
  done
  : > "$W/pane.d/close"
  wait "$sp"
  rc=$?
  deadline_end "the fake suite 'one' (terminal closed)"
  watch_end
  # (the suite's stop and cleanup run on after the terminal is gone; the
  # python above ends with the suite itself)
  left=""
  for r in $(awk '$1 == "start" { print $4 }' "$W/log"); do [ -e "$r" ] && left="$left $r"; done
  alive=""
  while read -r kind name pid _; do
    case "$kind" in
      shell) gone_as "$pid" "$SUITE_PATH" || alive="$alive $pid" ;;
      child|late) gone_as "$pid" "sleep 300" || alive="$alive $pid" ;;
    esac
  done < "$W/log"
  chk "$tag: a Ctrl-C and then the terminal closing leave no run dir${left:+ (left:$left)}, and the shells and the child that ignored TERM are gone${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^termseen " "$W/log"'
  # a failed stop leaves them: stop them here, by pid
  # shellcheck disable=SC2086
  [ -z "$alive" ] || kill -KILL $alive 2>/dev/null
}
# pipe_case: the suite's own output goes to a pipe whose reader has ended
# (`bash tests/run_all.sh | head`, or quitting the `less` it goes through).
# Its next write ends it with SIGPIPE, which bash does not run an EXIT trap
# for, so no exit hook ran: the sections not started yet never started, the
# ones running went on as orphans until they ended, and the suite's own run
# dir was left to the next sweep. With the PIPE trap of test_env.sh the
# suite exits 141 through its hooks: the stop ends the runs, each removes
# its dir, and the suite removes its own. The two sections that start first
# are S6 (60 s held at the machine factor: the clamped macOS runner took
# 106 to 136 s to reach the first failed write, and a S6 of a fixed 60 s ended
# first; blocked in its sleep when the first write fails, the stop ends it)
# and S1 (1.5 s, whose output is the first write). Were S6 to
# end with S1, as it did with its own 1.5 s, the stop would take it in the
# middle of its exit, and TERM to the processes of its own cleanup (the
# python that stops its leftovers, the find and rm that remove its dir) cut
# the removal short at the owner files, which the next run's sweep removes:
# the stop does take every process under a run, and that is by design.
pipe_case() {
  local sp rp n rc dt t0 left="" r root
  : > "$W/log"
  mkfifo "$W/pipe.fifo"
  # (the reader reads nothing and ends once two sections run, 1.5 s before
  # the first of them can be printed)
  ( n=0
    until [ "$(grep -c '^start ' "$W/log")" -ge 2 ] || [ "$n" -ge 200 ]; do sleep 0.1; n=$((n + 1)); done
  ) < "$W/pipe.fifo" &
  rp=$!
  t0=$SECONDS
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=conc FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_TOP=2 FAKE_S6SLEEP="$(jnv_mf_scale 60)" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP PIPE); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/pipe.fifo" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  wait "$sp"
  rc=$?
  dt=$((SECONDS - t0))
  deadline_end "the fake suite 'conc' (closed pipe)"
  wait "$rp" 2>/dev/null
  root="$(awk '$1 == "suiteroot" { print $2 }' "$W/log")"
  for r in $root $(awk '$1 == "start" { print $4 }' "$W/log"); do [ -e "$r" ] && left="$left $r"; done
  chk "SIGPIPE: a write of the suite's own to a closed pipe ends it with status 141 (rc $rc, ${dt}s)" test "$rc" = 141
  chk "SIGPIPE: its exit hooks ran: the suite's run dir and those of the sections it had started are gone${left:+ (left:$left)}" \
    eval '[ -n "$root" ] && [ -z "$left" ]'
  # (the premise of the case: S6 was blocked in its sleep when the first write
  # failed and the stop ended it, so that no section was in its own exit then;
  # a S6 that ends with S1 marks its end, and the case is a race again)
  chk "SIGPIPE: the section that started with the first was still running when the first write failed, and the stop ended it (no end mark)" \
    no_line "end S6 " "$W/log"
}
# report_case: what the stop prints after its waits, the name of every run it
# took with the last lines it printed and the "test env: " lines, starts a
# fixed number of processes however many runs there are. The tail of a stop
# is the processes it starts, and a loaded machine makes each one take
# seconds (a pipeline of four per run and one more for each name kept a stop
# of four runs 10 s and more past its last wait at a load of 100, so that the
# check of its gap failed, and a stop of sixteen would have taken far longer).
# Counted from shims first on PATH for the programs a pipeline of that kind
# runs (grep, tail, tr, sed, awk, perl, ps, sort, uniq), over a table of 2 runs and
# of 6. So is one poll of the stop's wait for the processes it signalled (14
# forks once, 4 s at a load of 100, so that the 3 s a stuck child is given
# came 11 to 14 s after the TERM): it runs one ps, whatever the number.
report_case() {
  local prog real
  mkdir -p "$W/cnt"
  for prog in grep tail tr sed awk perl ps sort uniq; do
    real="$(command -v "$prog")"
    printf '#!/bin/sh\necho %s >> "$CNT_FILE"\nexec %s "$@"\n' "$prog" "$real" > "$W/cnt/$prog"
    chmod 755 "$W/cnt/$prog"
  done
  # started_by_report N: how many of those programs the report and the "test
  # env: " pass start for N runs the stop took (each has an output file, with
  # a line to pass on and one to show)
  started_by_report() {
    local k="$1" t j
    t="$(mktemp -d "$TMPDIR/rep.XXXXXX")"
    : > "$t/calls"
    j=0
    while [ "$j" -lt "$k" ]; do
      printf 'a line\ntest env: could not remove the run dir X\nlast line\n' > "$t/$j.out"
      j=$((j + 1))
    done
    ( export PATH="$W/cnt:$PATH" CNT_FILE="$t/calls"
      source "$REPO/tests/lib/suite/sections.sh"
      _JS_DIR="$t"; _JJ_N="$k"; _JS_NAME[0]=run
      j=0
      while [ "$j" -lt "$k" ]; do _JJ_SEC[$j]=0; _JJ_SHARD[$j]=""; _JJ_STATE[$j]=1; j=$((j + 1)); done
      _jnv_sec_report > "$t/out" 2>&1 )
    wc -l < "$t/calls" | tr -d ' '
    [ "$(grep -c '^run_all: run was stopped; the last lines it printed:$' "$t/out")" = "$k" ] || echo "bad-output"
  }
  few_processes() {
    local a b
    a="$(started_by_report 2)"
    b="$(started_by_report 6)"
    [ "$a" = "$b" ] && [ "$a" -le 2 ] 2>/dev/null && return 0
    echo "    programs started for 2 runs: $a; for 6 runs: $b (the same two at most wanted)"
    return 1
  }
  chk "report: the name and last lines of every run the stop took, and the lines to pass on, start the same few processes for 2 runs and for 6" few_processes
  # started_by_poll N: how many of those programs one poll of the stop's wait
  # (which of N processes it signalled still run as they did) starts
  started_by_poll() {
    local k="$1" t j snap=""
    t="$(mktemp -d "$TMPDIR/poll.XXXXXX")"
    : > "$t/calls"
    j=0
    while [ "$j" -lt "$k" ]; do
      snap="$snap$((900000 + j)) Mon Jan  1 00:00:00 2001"$'\n'
      j=$((j + 1))
    done
    ( export PATH="$W/cnt:$PATH" CNT_FILE="$t/calls"
      source "$REPO/tests/lib/suite/sections.sh"
      _jnv_sec_running "$snap" > "$t/out" 2>&1 )
    wc -l < "$t/calls" | tr -d ' '
  }
  poll_few() {
    local a b
    a="$(started_by_poll 2)"
    b="$(started_by_poll 6)"
    [ "$a" = "$b" ] && [ "$a" -le 1 ] 2>/dev/null && return 0
    echo "    programs started by a poll of 2 processes: $a; of 6: $b (one, whatever the number)"
    return 1
  }
  chk "poll: one poll of the stop's wait for what it signalled starts one program, however many processes it waits for" poll_few
  # poll_right: what that poll answers, from a shell that has nothing but the
  # snapshot it is given (the stop's own variables are not there): a process
  # that runs as it did is named, one whose pid is used again (another start)
  # and one that has ended are not
  poll_right() {
    local p wanted got other gone
    perl -e 'alarm 30; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 25 < /dev/null > /dev/null 2>&1 &
    p=$!
    wanted="$(jnv_proc_starts "$p")"
    got="$( source "$REPO/tests/lib/suite/sections.sh"; _jnv_sec_running "$wanted" 2>&1 )"
    other="$( source "$REPO/tests/lib/suite/sections.sh"; _jnv_sec_running "$p Mon Jan  1 00:00:00 2001" 2>&1 )"
    kill "$p" 2>/dev/null
    wait "$p" 2>/dev/null
    gone="$( source "$REPO/tests/lib/suite/sections.sh"; _jnv_sec_running "$wanted" 2>&1 )"
    [ "$got" = "$p" ] && [ -z "$other" ] && [ -z "$gone" ] && return 0
    echo "    running: '$got' (want $p); another start: '$other' (want nothing); ended: '$gone' (want nothing)"
    return 1
  }
  chk "poll: it names a process that runs as it did, and not one that has ended or whose pid is used again" poll_right
  # wait_lists_once: the wait of the stop for the processes it sent TERM asks
  # whether they run without starting a program, and lists them once, at its
  # end: ps is started once for a process that keeps running for the whole wait.
  # A wait that polled (a listing at every poll) starts ps once more for every
  # sleep between two polls, so the answer needs at least one sleep: a wait on a
  # machine so slow that its first listing took the whole time (one ps, no
  # sleep) says nothing, and is not taken for a wait that lists once.
  wait_lists_once() {
    local p wanted t n s rc left real
    t="$(mktemp -d "$TMPDIR/wait.XXXXXX")"
    : > "$t/calls"
    : > "$t/sleeps"
    mkdir -p "$t/bin"
    real="$(command -v sleep)"
    printf '#!/bin/sh\necho x >> "$SLEEP_FILE"\nexec %s "$@"\n' "$real" > "$t/bin/sleep"
    chmod 755 "$t/bin/sleep"
    perl -e 'alarm 30; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 25 < /dev/null > /dev/null 2>&1 &
    p=$!
    wanted="$(jnv_proc_starts "$p")"
    ( export PATH="$t/bin:$W/cnt:$PATH" CNT_FILE="$t/calls" SLEEP_FILE="$t/sleeps"
      source "$REPO/tests/lib/suite/sections.sh"
      _jnv_sec_wait_snap "$wanted" 1
      echo "$? $_JS_LEFT" > "$t/res" ) > /dev/null 2>&1
    kill "$p" 2>/dev/null
    wait "$p" 2>/dev/null
    n="$(grep -c '^ps$' "$t/calls")"
    s="$(wc -l < "$t/sleeps" | tr -d ' ')"
    rc=""; left=""
    read -r rc left < "$t/res" 2>/dev/null
    [ "$n" = 1 ] && [ "${s:-0}" -ge 1 ] && [ "$rc" = 1 ] && [ "$left" = "$p" ] && return 0
    echo "    ps started $n times (once wanted) over $s sleeps (at least one wanted); the wait returned '$rc' and left '$left' (1 and $p wanted)"
    return 1
  }
  chk "poll: a wait for a process that keeps running lists it once, at its end, and not at every poll" wait_lists_once
  # wait_survives_signal: a signal that reaches the processes around the stop's
  # listing of what is left (a second Ctrl-C, the hangup of a closing terminal:
  # they reach the whole group) ends none of the substitutions that listing runs
  # in, as a killed listing reads as "nothing is left" and skips the KILL (seen:
  # a child that did not end on TERM left running, the stop waiting 30 s for its
  # shell). Here the listing is held in a ps shim, which sends HUP to each
  # process above it up to the subshell that holds the wait (by pid, and only
  # those; none when the listing does not run under that subshell, as with a
  # library that lists elsewhere), then lets the listing go on. The wait runs
  # in a shell of its own (see below).
  wait_survives_signal() {
    local p wanted t rc left
    t="$(mktemp -d "$TMPDIR/sig.XXXXXX")"
    mkdir -p "$t/bin"
    {
      echo '#!/bin/sh'
      echo 'if [ "$1 $2 $3" = "-o pid=,lstart= -p" ]; then'
      echo '  trap "" HUP'
      echo '  sub="$(cat "$SHIM_SUB" 2>/dev/null)"; q=$PPID; chain=""; found=""'
      echo '  while [ -n "$q" ] && [ "$q" -gt 1 ]; do'
      echo '    if [ "$q" = "$sub" ]; then found=1; break; fi'
      echo '    chain="$chain $q"'
      echo '    q="$('"$REAL_PS"' -o ppid= -p "$q" | tr -d " ")"'
      echo '  done'
      echo '  # only when the subshell was reached: a listing that does not run under it is left alone'
      echo '  [ -n "$found" ] && [ -n "$chain" ] && kill -HUP $chain 2>/dev/null'
      echo 'fi'
      printf 'exec %s "$@"
' "$REAL_PS"
    } > "$t/bin/ps"
    chmod 755 "$t/bin/ps"
    perl -e 'alarm 40; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 30 < /dev/null > /dev/null 2>&1 &
    p=$!
    wanted="$(jnv_proc_starts "$p")"
    # a shell of its own, not a subshell of this one: it has none of this
    # spec's traps, so a signal that ends a substitution of the library under
    # test cannot run this spec's exit hooks (which stop the whole run)
    PATH="$t/bin:$PATH" SHIM_SUB="$t/sub" "$BASH" -c '
      echo $$ > "$SHIM_SUB"
      source "$1/tests/lib/suite/sections.sh"
      trap "_JS_SIG=1" INT TERM HUP QUIT
      _JS_SIG=1
      _jnv_sec_wait_snap "$2" 5
      echo "$? $_JS_LEFT" > "$3"' bash "$REPO" "$wanted" "$t/res" > /dev/null 2>&1
    kill "$p" 2>/dev/null
    wait "$p" 2>/dev/null
    rc=""; left=""
    read -r rc left < "$t/res" 2>/dev/null
    [ "$rc" = 1 ] && [ "$left" = "$p" ] && return 0
    echo "    the wait returned '$rc' and named '$left' (1 and $p wanted)"
    return 1
  }
  chk "poll: a signal that reaches everything under the stop while its wait lists what is left ends no part of the listing: the process is still named" wait_survives_signal
  # report_survives_signal: a signal that reaches the process that prints the
  # report (a second Ctrl-C a few seconds after the first, the hangup of a
  # closing terminal: they reach the whole group, the report's perl too) ends
  # none of it: the hook catches them (a flag), which a child does not inherit,
  # so the perl must be started with them ignored, as the polls are. Here a
  # perl first on PATH sends INT, TERM, HUP and QUIT to itself when it is the
  # report's (it says so in a file, so that a report whose text changed does not
  # pass without the signals), then runs the real one. The report runs in a
  # shell of its own with INT, TERM and QUIT at their defaults, as a stop in the
  # foreground has them.
  report_survives_signal() {
    local t j k=3 heads lines realperl
    t="$W/rsig"
    rm -rf "$t"
    mkdir -p "$t/bin"
    realperl="$(command -v perl)"
    j=0
    while [ "$j" -lt "$k" ]; do
      printf 'first line\nlast line of %s\n' "$j" > "$t/$j.out"
      j=$((j + 1))
    done
    {
      echo '#!/bin/sh'
      echo 'case "$*" in'
      echo '  *"was stopped; the last lines it printed"*) echo signalled >> "$RSIG_MARK"; for s in INT TERM HUP QUIT; do kill -"$s" $$; done ;;'
      echo 'esac'
      printf 'exec %s "$@"\n' "$realperl"
    } > "$t/bin/perl"
    chmod 755 "$t/bin/perl"
    PATH="$t/bin:$PATH" RSIG_MARK="$t/signalled" "$realperl" -e '$SIG{$_} = "DEFAULT" for qw(INT TERM QUIT); exec @ARGV or exit 127' \
      "$BASH" -c '
      source "$1/tests/lib/suite/sections.sh"
      trap "_JS_SIG=1" INT TERM HUP QUIT
      _JS_DIR="$2"; _JJ_N="$3"; _JS_NAME[0]=run
      j=0
      while [ "$j" -lt "$3" ]; do _JJ_SEC[$j]=0; _JJ_SHARD[$j]=""; _JJ_STATE[$j]=1; j=$((j + 1)); done
      _jnv_sec_report' bash "$REPO" "$t" "$k" > "$t/out" 2>&1 < /dev/null
    heads="$(grep -c '^run_all: run was stopped; the last lines it printed:$' "$t/out")"
    lines="$(grep -c '^    last line of ' "$t/out")"
    [ -e "$t/signalled" ] && [ "$heads" = "$k" ] && [ "$lines" = "$k" ] && return 0
    echo "    the report's perl signalled: $([ -e "$t/signalled" ] && echo yes || echo no); it named $heads runs of $k and passed on $lines last lines of $k"
    return 1
  }
  chk "report: a signal that reaches the process that prints the report (a second Ctrl-C, a closing terminal) cuts none of it: every run is named with its last line" report_survives_signal
  # tail_survives_signal: the same for the report a calm stop prints from the
  # process of its last listing (_jnv_sec_tail): a perl first on PATH sends
  # the four signals to itself when it is the tail's (its text holds the
  # listing's columns), then runs the real one; once for a stop that froze
  # nothing and once for one that did (the listing is taken then; the group it
  # "recorded" is no group: the pid of a child of this spec that runs and leads
  # none, so the listing finds nothing)
  tail_survives_signal() {
    local t j k=3 heads lines realperl fin p
    realperl="$(command -v perl)"
    "$realperl" -e 'alarm 60; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 50 < /dev/null > /dev/null 2>&1 &
    p=$!
    for fin in 0 1; do
      t="$W/tsig$fin"
      rm -rf "$t"
      mkdir -p "$t/bin"
      j=0
      while [ "$j" -lt "$k" ]; do
        printf 'first line\nlast line of %s\n' "$j" > "$t/$j.out"
        j=$((j + 1))
      done
      {
        echo '#!/bin/sh'
        echo 'case "$*" in'
        echo '  *"pid=,ppid=,pgid=,stat=,etime=,lstart="*) echo signalled >> "$RSIG_MARK"; for s in INT TERM HUP QUIT; do kill -"$s" $$; done ;;'
        echo 'esac'
        printf 'exec %s "$@"\n' "$realperl"
      } > "$t/bin/perl"
      chmod 755 "$t/bin/perl"
      PATH="$t/bin:$PATH" RSIG_MARK="$t/signalled" "$realperl" -e '$SIG{$_} = "DEFAULT" for qw(INT TERM QUIT); exec @ARGV or exit 127' \
        "$BASH" -c '
        source "$1/tests/lib/suite/sections.sh"
        trap "_JS_SIG=1" INT TERM HUP QUIT
        _JS_DIR="$2"; _JJ_N="$3"; _JS_NAME[0]=run
        j=0
        while [ "$j" -lt "$3" ]; do _JJ_SEC[$j]=0; _JJ_SHARD[$j]=""; _JJ_STATE[$j]=1; j=$((j + 1)); done
        _JS_GRP=""; _JS_SNAP=""
        [ "$4" = 0 ] || _JS_GRP="$5 $5"
        _jnv_sec_tail 99999' bash "$REPO" "$t" "$k" "$fin" "$p" > "$t/out" 2>&1 < /dev/null
      heads="$(grep -c '^run_all: run was stopped; the last lines it printed:$' "$t/out")"
      lines="$(grep -c '^    last line of ' "$t/out")"
      if [ ! -e "$t/signalled" ] || [ "$heads" != "$k" ] || [ "$lines" != "$k" ]; then
        echo "    a stop that froze $fin: the tail's perl signalled: $([ -e "$t/signalled" ] && echo yes || echo no); it named $heads runs of $k and passed on $lines last lines of $k"
        kill "$p" 2>/dev/null
        wait "$p" 2>/dev/null
        return 1
      fi
    done
    kill "$p" 2>/dev/null
    wait "$p" 2>/dev/null
    return 0
  }
  chk "report: a signal that reaches the process of the stop's last listing, which prints the report of a calm stop, cuts none of it either" tail_survives_signal
  # ending_states: what _jnv_sec_ending says of the pid in run 0's exit mark in each state of the run (waiting;
  # asked to run again alone and its second run being started, only $! naming it; asked and waiting; done)
  ending_states() {
    local t
    t="$(mktemp -d "$TMPDIR/end.XXXXXX")"
    echo 4242 > "$t/0.exit"
    ( source "$REPO/tests/lib/suite/sections.sh"
      _JS_DIR="$t"; _JJ_N=1; r=""
      for st in "0 0" "3 1" "3 0" "2 1"; do
        _JJ_STATE[0]="${st% *}"; _JJ_TRY[0]="${st#* }"
        if _jnv_sec_ending 4242; then r="$r y"; else r="$r n"; fi
      done
      echo "$r" )
  }
  ends="$(ending_states)"
  chk "stop: a run whose second run, alone, began an instant before the stop (state 3, tried, only \$! names it) is found in its exit by its mark, as a waiting run is; one that asked and waits or one done is not ($ends)" \
    test "$ends" = " y y n n"
  # said_second: _jnv_sec_said for a run started again alone (state 1, tried) and a first run, neither printed
  said_second() {
    local t
    t="$(mktemp -d "$TMPDIR/said.XXXXXX")"
    printf 'B first run\n' > "$t/0.out"
    printf 'B alone run\ntest env: B alone run could not remove its run dir\n' > "$t/0.out2"
    printf 'C line\ntest env: C could not remove its run dir\n' > "$t/1.out"
    ( source "$REPO/tests/lib/suite/sections.sh"
      _JS_DIR="$t"; _JJ_N=2; _JJ_SEC[0]=0; _JJ_SEC[1]=1
      _JJ_STATE[0]=1; _JJ_TRY[0]=1; _JJ_STATE[1]=2; _JJ_TRY[1]=0
      _jnv_sec_said ) 2>&1
  }
  said2="$(said_second)"
  chk "stop with no run to stop: a test env: line of a second run's output reaches stderr, as one of a first run does" \
    eval 'printf "%s\n" "$said2" | grep -qx "test env: B alone run could not remove its run dir" && printf "%s\n" "$said2" | grep -qx "test env: C could not remove its run dir"'
  # evidence_prints: a case with a failed check prints what its fake suite
  # wrote (case_run, the status and the evidence), the last lines of each file
  evidence_fail() {
    printf 'shell A 100\nbefore\0after\n' > "$W/log"
    printf 'run_all: found under the section runs after their TERM, sent TERM: 4242\n' > "$W/sig.demo"
    printf 'gone child A 100 12.5\n' > "$W/gone"
    chk "demo" false
  }
  evidence_prints() {
    local rc
    ( case_run EVD evidence_fail ) > "$W/evd.out" 2>&1
    rc=$?
    [ "$rc" = 1 ] && grep -qx 'FAIL demo' "$W/evd.out" \
      && grep -qF 'evidence: sig.demo (1 lines, the last 80):' "$W/evd.out" \
      && grep -qxF '      | run_all: found under the section runs after their TERM, sent TERM: 4242' "$W/evd.out" \
      && grep -qF 'evidence: log (2 lines, the last 80):' "$W/evd.out" && grep -qxF '      | beforeafter' "$W/evd.out" \
      && grep -qF 'evidence: gone (1 lines, the last 80):' "$W/evd.out" && return 0
    echo "    status $rc; the case printed: $(tr '\n' '|' < "$W/evd.out")"
    return 1
  }
  chk "evidence: a case with a failed check prints what its fake suite wrote (sig.*, log and gone), the last lines of each, control characters dropped" evidence_prints
}

# exit_case: a signal that reaches the suite while one of its runs is in its
# own exit leaves that run to finish it. O waits on a child; X has ended and
# its exit hook (exithold.pl) holds until $W/exitgo exists. The INT comes once
# both are there, so X's shell has written its exit mark and its hook runs.
# The stop must send nothing of X's exit a TERM or a KILL, since that cuts the
# cleanup of its run short (the removal of its run dir): the hook ends on its
# own once released, which the case does when the stop has taken its listing
# of the processes after the snapshot (the "pslist" mark of stopps/ps) and
# gone on to wait for the runs (the "stopsleep" mark of stopps/sleep): a stop
# that takes no notice of the marks has sent X's hook a TERM by then, from
# that listing (at most 20 s, a release and not a check). X's hook says
# "exittermseen" when a TERM reaches it and "exitdone" when it has worked to
# its end.
exit_case() {
  local sp rc t0 dt left alive gap n
  : > "$W/log"
  watch_start
  t0=$SECONDS
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=exitwin FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_STOPMARK=1 \
    FAKE_EXITHOLD=X FAKE_EXITHOLD_PL="$EXITHOLD_PL" FAKE_EXITGO="$W/exitgo" FAKE_SNAPPED="$W/snapped" \
    "PATH=$STOPPS_DIR:$PATH" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.exit" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  # X is in its exit (its hook is armed) and O waits on its child (at most
  # 60 s: two runs are made first)
  n=0
  until { grep -q '^armed exit X$' "$W/log" && grep -q '^child O ' "$W/log"; } || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  kill -INT "$sp"
  race_start "$sp" 0
  n=0
  until grep -q '^stopsleep$' "$W/log" || [ "$n" -ge 200 ]; do sleep 0.1; n=$((n + 1)); done
  : > "$W/exitgo"
  wait "$sp"
  rc=$?
  dt=$((SECONDS - t0))
  deadline_end "the fake suite 'exitwin'"
  watch_end
  chk "exit: an INT while a run is in its own exit: the suite exits 130 and stops its runs (rc $rc, ${dt}s)" \
    eval '[ "$rc" = 130 ] && grep -qxF "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/sig.exit"'
  chk "exit: the TERM came before a reference doing three times the stop's listings finished" term_first
  race_end
  chk "exit: the exit hook of the run that was ending got no TERM from the stop and did its work" \
    eval '! grep -q "^exittermseen X " "$W/log" && grep -qx "exitdone X" "$W/log"'
  chk "exit: the stop waited for no run the $(roots_wait) s it gives a stuck one" no_line "$(stuck_line)" "$W/sig.exit"
  start_left
  chk "exit: every run removed its run dir, and every shell and child is gone${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^start O " "$W/log" && grep -q "^start X " "$W/log"'
  # shellcheck disable=SC2086
  [ -z "$alive" ] || kill -KILL $alive 2>/dev/null
}
# hide_case: a process of a run that every listing of the stop's freeze missed
# (here one that this spec's ps leaves out of the listing of every process
# until the stop's snapshot, as a child forked while the stop freezes its
# parent is on a loaded machine) is found under its run's shell after the TERM
# and stopped. H's child ignores TERM, so only a KILL ends it, and H's shell
# waits for it: a stop that never sees the child gives up on the shell after
# 33 s and leaves both. The child's pid is a word of the stop's TERM message,
# its "termseen" mark says the TERM reached it, and the KILL comes 3 to 4 s
# later (read from two marks, as the other cases do).
hide_case() {
  local sp rc t0 dt left alive gap n cpid kg
  : > "$W/log"
  watch_start
  t0=$SECONDS
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=hide FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_STOPMARK=1 \
    FAKE_STAMPS=1 JNV_STOP_TRACE="$W/log" FAKE_PROGSHIM="$PROGSHIM_DIR" \
    FAKE_HIDE=H FAKE_HIDE_FILE="$W/hide.pids" "PATH=$STOPPS_DIR:$PATH" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.hide" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  # (the child is there and its TERM handler is in place: a TERM that comes
  # while its perl still loads, seconds on a loaded machine, kills it)
  n=0
  until grep -qx 'armed H' "$W/log" || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  kill -INT "$sp"
  wait "$sp"
  rc=$?
  dt=$((SECONDS - t0))
  deadline_end "the fake suite 'hide'"
  watch_end
  cpid="$(awk '$1 == "child" && $2 == "H" { print $3 }' "$W/log")"
  chk "hide: an INT while a section's child is missing from the stop's listings: the suite exits 130 and stops its runs (rc $rc, ${dt}s)" \
    eval '[ "$rc" = 130 ] && grep -qxF "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/sig.hide"'
  kill_gap_verdict H late late 2
  chk "hide: that child got TERM after the snapshot and KILL 2 to $KILL_GAP_MAX s later ($JG_TXT)" \
    eval '[ -e "$W/hide.pids.done" ] && grep -Eq "^run_all: found under the section runs after their TERM, sent TERM:( [0-9]+)* ${cpid:-none}( [0-9]+)*\$" "$W/sig.hide" && grep -q "^termseen H " "$W/log" && [ "$JG_OK" = 0 ]'
  chk "hide: the stop waited for no run the $(roots_wait) s it gives a stuck one" no_line "$(stuck_line)" "$W/sig.hide"
  stop_gap_verdict
  chk "hide: the stop ended within $STOP_GAP_MAX s of the last process it waited for ($JG_TXT)" test "$JG_OK" = 0
  tail_count_check hide
  chk "hide: the stop's trace holds the late sweep (its listings, its TERM, its wait and its KILL) and the tail, in order" \
    trace_order "$W/log" term "list forest" "list starts" late "poll late" "waitend late" "list running" "list killtree" kill roots "waitend roots all" tail end
  start_left
  chk "hide: the run removed its run dir, and its shell and child are gone${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^child H " "$W/log"'
  # (the child ignores TERM)
  # shellcheck disable=SC2086
  [ -z "$alive" ] || kill -KILL $alive 2>/dev/null
  keep_case
}
# nevercame_case: a second signal that never comes while the stop waits (the
# sender is held 5 s in each of the three attempts) fails the case once, saying
# so, after two attempts that were said and run again; the run is judged in a
# subshell, whose own failure is the case's result
nevercame_case() {
  local out
  out="$( FAILS=0; with SC_LABEL='sender always late' SC_SENDER_SLEEP=1:5,2:5,3:5 -- sig_case INT 130 "" W2 "" "" "" "" HUP 2>&1 )"
  nevercame_ok() {
    printf '%s\n' "$out" | grep -qxF "FAIL INT then HUP, sender always late: the second signal never came while the stop waited (3 attempts)" \
      && [ "$(printf '%s\n' "$out" | grep -c '^  -- attempt [12]: .*, run again$')" = 2 ] \
      && [ "$(printf '%s\n' "$out" | grep -c '^  -- attempt ')" = 3 ] && return 0
    printf '%s\n' "$out" | grep -v '^  ok ' | sed 's/^/    | /'
    return 1
  }
  chk "attempts: a second signal that came after the stop's wait in all three attempts fails the case with that said, after two runs again" nevercame_ok
}
# wait_trace_case: the waits of the stop write their trace the way stop_proof reads it: a wait for
# processes that end within it says "poll" and "waitend W all", one that does not "waitend W
# deadline", one that a signal ends "waitend W signal" (the three of _jnv_sec_wait_snap under the
# names the stop gives it, and the roots wait). Each on a process of its own, with JNV_STOP_TRACE
# naming a file of this check
wait_trace_case() {
  local t="$W/waittrace" ENDS_ON_POLL
  mkdir -p "$t"
  # wt NAME CODE...: CODE in a shell that has sections.sh, the trace in $t/NAME
  wt() {
    local n="$1"
    shift
    ( export JNV_STOP_TRACE="$t/$n"
      source "$REPO/tests/lib/suite/sections.sh"
      eval "$@" ) > "$t/$n.out" 2>&1 < /dev/null
  }
  # (a process of its own that ends within the wait, and one that outlives each
  # wait. The first ends once the trace holds the wait's first poll, never
  # after a time of its own: a sleeper of 1 s had ended before the wait began
  # when the listing before it took longer, on a loaded machine, and the wait
  # polled nothing. An alarm caps it.)
  ENDS_ON_POLL='alarm 60; my ($f, $w) = @ARGV; my $o = $ENV{JNV_SPEC_OWNER} || 0; for (;;) { exit 0 if $o > 1 && !kill("ZERO", $o); if (open(my $h, "<", $f)) { while (<$h>) { exit 0 if /^stoptrace poll \Q$w\E / } close $h } select(undef, undef, undef, 0.05) }'
  wt snapall 'perl -e "$ENDS_ON_POLL" "$JNV_STOP_TRACE" late & p=$!; _jnv_sec_wait_snap "$(jnv_proc_starts "$p")" 8 late; wait "$p"'
  wt snapdl 'perl -e "alarm 20; eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" sleep 30 & p=$!; _jnv_sec_wait_snap "$(jnv_proc_starts "$p")" 1 final || :; kill "$p"; wait "$p"'
  wt snapsig '_JS_SIG=1; perl -e "alarm 20; eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" sleep 30 & p=$!; _jnv_sec_wait_snap "$(jnv_proc_starts "$p")" 8 || :; kill "$p"; wait "$p"'
  wt rootsall 'perl -e "$ENDS_ON_POLL" "$JNV_STOP_TRACE" roots & p=$!; _jnv_sec_wait_roots "$p" 8; wait "$p"'
  wt rootsdl 'perl -e "alarm 20; eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" sleep 30 & p=$!; _jnv_sec_wait_roots "$p" 1 || :; kill "$p"; wait "$p"'
  wt rootssig '_JS_SIG=1; perl -e "alarm 20; eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" sleep 30 & p=$!; _jnv_sec_wait_roots "$p" 8 || :; kill "$p"; wait "$p"'
  # wt_has NAME PATTERN: a line of that trace is "stoptrace PATTERN S"
  wt_has() { grep -q "^stoptrace $2 [0-9][0-9]*$" "$t/$1"; }
  chk "wait trace: a wait for what ends within it says poll and waitend all, under the name it was given (late)" \
    eval 'wt_has snapall "poll late" && wt_has snapall "waitend late all"'
  chk "wait trace: a wait that reaches its deadline says poll and waitend deadline (final)" \
    eval 'wt_has snapdl "poll final" && wt_has snapdl "waitend final deadline"'
  chk "wait trace: a wait that a signal ends says waitend signal, and polls under the name snap when it has none (snap)" \
    eval 'wt_has snapsig "waitend snap signal"'
  chk "wait trace: the roots wait says poll roots and waitend roots all, deadline or signal as it ends" \
    eval 'wt_has rootsall "poll roots" && wt_has rootsall "waitend roots all" && wt_has rootsdl "poll roots" && wt_has rootsdl "waitend roots deadline" && wt_has rootssig "waitend roots signal"'
}
# traceenv_case: no section's run sees JNV_STOP_TRACE, which the stop's trace is
# written to (a run that did would write its own lines in it), several at a
# time and one at a time
traceenv_case() {
  local j rc
  for j in 2 1; do
    suite tracechild "$W/trace.$j" JNV_JOBS="$j" JNV_STOP_TRACE="$W/trace.file"
    rc=$?
    chk "trace: with JNV_JOBS=$j a section's run does not see JNV_STOP_TRACE (rc $rc)" \
      eval '[ "$rc" = 0 ] && grep -qx "T trace unset" "$W/trace.'"$j"'" && [ ! -s "$W/trace.file" ]'
  done
}
# termkid_case: the KILL of a process that ignored TERM takes what that process
# has started since the snapshot. K's child ignores TERM and has started a
# process in a session of its own (a bare sleep, naming nothing of the run),
# which this spec's ps leaves out of every listing until the stop's snapshot
# (as a fork the freeze missed can be): the TERM does not reach it, and the run's
# own cleanup cannot name it. The KILL of the child, 3 s after its TERM, must
# stop the child and take that process with it, and say so on its own line.
# hung_case: the stop of a tmux server orphans what ran in its panes. An nvim
# --embed leads a session of its own, and one inside vim.fn.system() does not
# end on a TERM, so only the snapshot of the server's stop still ties it to the
# run; the reap that holds that snapshot in memory has a 10 s wait, and the run's
# cleanup and the stop's last pass both reach it first. The stand-in here has
# the same place in the process tree, ignores TERM and HUP, and names nothing of
# the run, so nothing but the kept listing can find it. Its alarm is the guard:
# a stop that misses it must not leave it for good. On Linux only the listing
# ties it to the run as well (rule 3c only decides who started a process that
# refers to the run, and this one names nothing of it), so there too this case
# fails without it. The run's cleanup can also run beside the lane's tmux stop
# and be the stop that orphans it, before that stop's listing is written: the
# cleanup then stops it as a process under the server it stops. The lane's
# server has a watcher (JNV_WATCH), started before the session, and from the
# start of the server to the start of the watcher the lane takes no INT, TERM,
# HUP or QUIT: a stop of the suite (a Ctrl-C) can end the lane with its exit
# hook cut short, and then the watcher stops the server once this spec is gone.
hung_case() {
  local sp rc n hpid gone
  : > "$W/log"
  cat > "$W/hung.pl" <<'PL'
use POSIX;
my $kid = fork();
exit 1 unless defined $kid;
if (!$kid) {
  POSIX::setsid();
  $SIG{$_} = "IGNORE" for qw(TERM HUP INT);
  alarm 60;
  open(my $l, ">>", $ENV{FAKE_LOG}) or exit 1;
  print $l "hung $ARGV[0] $$\narmed $ARGV[0]\n";
  close $l;
  eval $ENV{JNV_LIFE}; jnv_life(300);
}
eval $ENV{JNV_LIFE}; jnv_life(300);
PL
  cat > "$W/hung_lane.sh" <<'SH'
source "$FAKE_REPO/tests/lib/suite/test_env.sh"
lane_traps="$(trap -p INT TERM HUP QUIT)"
trap '' INT TERM HUP QUIT
source "$FAKE_REPO/tests/lib/screen/tmux.sh"
lane_srv="$(_jnv_server_pid)"
lane_w="$(perl -e 'eval $ENV{JNV_WATCH}; die $@' "$lane_srv" "$(jnv_proc_ident "$lane_srv")" 300)"
trap - INT TERM HUP QUIT; eval "$lane_traps"
printf 'srvwatch %s %s %s\n' "$1" "${lane_w:-none}" "$lane_srv" >> "$FAKE_LOG"
tmux new-session -d -s lane -x 80 -y 24 "exec perl $FAKE_HUNG_PL $1"
perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 300 &
wait "$!"
SH
  watch_start
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=hung FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_STOPMARK=1 \
    FAKE_HUNG=U FAKE_HUNG_PL="$W/hung.pl" FAKE_HUNG_LANE="$W/hung_lane.sh" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.hung" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  n=0
  until grep -qx 'armed U' "$W/log" || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  kill -INT "$sp"
  wait "$sp"
  rc=$?
  # (right after the suite returned: what it had to stop is stopped by now)
  hpid="$(awk '$1 == "hung" && $2 == "U" { print $3 }' "$W/log")"
  gone_as "${hpid:-}" hung.pl && gone=1 || gone=0
  deadline_end "the fake suite 'hung'"
  watch_end
  srvwatch_gone U
  chk "hung: the lane's tmux server had a watcher no stop can find, and it ends once the lane's stop has ended that server (watcher ${SW_PID:-none}, server ${SW_SRV:-none})" \
    eval '[ "$SW_OK" = 1 ]'
  chk "hung: an INT while a tmux server's pane has a process in a session of its own: the suite exits 130 and stops its runs (rc $rc)" \
    eval '[ "$rc" = 130 ] && grep -qxF "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/sig.hung"'
  chk "hung: that process, orphaned by the server's stop, which ignores TERM and names nothing of the run, does not run when the suite returns (process ${hpid:-none})" \
    eval '[ -n "${hpid:-}" ] && [ "$gone" = 1 ]'
  start_left
  chk "hung: the run removed its run dir, and its shell is gone${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ]'
  if [ -n "${hpid:-}" ] && ! gone_as "$hpid" hung.pl; then kill -KILL "$hpid" 2>/dev/null; fi
}
termkid_case() {
  local sp rc t0 dt left alive n cpid gpid gone
  : > "$W/log"
  watch_start
  t0=$SECONDS
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=termkid FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_STOPMARK=1 \
    FAKE_TERMKID=K FAKE_HIDE_FILE="$W/hide.pids" "PATH=$STOPPS_DIR:$PATH" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.termkid" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  n=0
  until grep -qx 'armed K' "$W/log" || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  kill -INT "$sp"
  wait "$sp"
  rc=$?
  dt=$((SECONDS - t0))
  # (right after the suite returned: what it had to stop is stopped by now)
  gpid="$(awk '$1 == "termkid" && $2 == "K" { print $3 }' "$W/log")"
  gone_as "${gpid:-}" "sleep 300" && gone=1 || gone=0
  deadline_end "the fake suite 'termkid'"
  watch_end
  cpid="$(awk '$1 == "child" && $2 == "K" { print $3 }' "$W/log")"
  chk "termkid: an INT while a child that ignores TERM has a process of its own in a session of its own: the suite exits 130 and stops its runs (rc $rc, ${dt}s)" \
    eval '[ "$rc" = 130 ] && grep -qxF "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/sig.termkid"'
  chk "termkid: the child got KILL 3 s after its TERM, and the process it had started got KILL on a line of its own (child ${cpid:-none}, process ${gpid:-none})" \
    eval 'grep -qx "run_all: still running 3 s after TERM, sent KILL: ${cpid:-none}" "$W/sig.termkid" && grep -qx "run_all: with what they had started, sent KILL: ${gpid:-none}" "$W/sig.termkid"'
  chk "termkid: that process does not run when the suite returns" \
    eval '[ -n "${gpid:-}" ] && [ "$gone" = 1 ]'
  start_left
  chk "termkid: the run removed its run dir, and its shell and child are gone${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^child K " "$W/log"'
  # (the child ignores TERM, and so did the process if it is still there)
  # shellcheck disable=SC2086
  [ -z "$alive" ] || kill -KILL $alive 2>/dev/null
  if [ -n "${gpid:-}" ] && ! gone_as "$gpid" "sleep 300"; then kill -KILL "$gpid" 2>/dev/null; fi
}
# orphan_case: a process left in a group of the stop by a process that ended on
# its TERM is found by its group once the runs have ended and stopped. O's child
# ends on TERM, and its TERM handler starts a process in the child's group
# first (a bare sleep, naming nothing of the run, with no parent in the run
# once the child ended): the run's own cleanup cannot name it and no listing
# of the tree finds it. A process of this case that started after the suite
# and names the case's tmp dir, which the suite's run was made in, but is in
# no group the stop froze, is left alone: that is what tells a group from
# a name or a start.
orphan_case() {
  local sp rc t0 dt left alive n gpid decoy gone dgone
  : > "$W/log"
  watch_start
  t0=$SECONDS
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=orphan FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_STOPMARK=1 \
    FAKE_STAMPS=1 JNV_STOP_TRACE="$W/log" FAKE_PROGSHIM="$PROGSHIM_DIR" \
    FAKE_TERMORPHAN=O \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.orphan" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  n=0
  until grep -qx 'armed O' "$W/log" || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  # (a decoy: this case's group, started after the suite, naming the dir the
  # suite's run was made in. Like every helper process of these cases it lives
  # 300 s, longer than a case can last, so that its own end never decides a
  # check: a stop that a loaded machine stretched past 60 s once outlived a
  # decoy of 60 s, and the check that wants it running failed. The case ends
  # it by pid.)
  perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' "$W/t" sleep 300 < /dev/null > /dev/null 2>&1 &
  decoy=$!
  kill -INT "$sp"
  wait "$sp"
  rc=$?
  dt=$((SECONDS - t0))
  gpid="$(awk '$1 == "orphan" && $2 == "O" { print $3 }' "$W/log")"
  gone_as "${gpid:-}" "sleep 300" && gone=1 || gone=0
  gone_as "$decoy" "sleep 300" && dgone=1 || dgone=0
  deadline_end "the fake suite 'orphan'"
  watch_end
  chk "orphan: an INT while a child ends on TERM and leaves a process in its group: the suite exits 130 and stops its runs (rc $rc, ${dt}s)" \
    eval '[ "$rc" = 130 ] && grep -qxF "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/sig.orphan"'
  chk "orphan: the stop found that process by its group once the runs had ended and sent it TERM (process ${gpid:-none})" \
    grep -Eq "^run_all: still running after the section runs ended, sent TERM:( [0-9]+)* ${gpid:-none}( [0-9]+)*\$" "$W/sig.orphan"
  chk "orphan: the stop's trace holds its tail with a leftover, in order (tail, the TERM's wait, the report, end), and every program it started there was announced" \
    eval 'trace_order "$W/log" tail leftover "waitend final" report end && proof_ok "$W/log" tail end && grep -q "was stopped; the last lines it printed:$" "$W/sig.orphan"'
  chk "orphan: that process does not run when the suite returns" \
    eval '[ -n "${gpid:-}" ] && [ "$gone" = 1 ]'
  chk "orphan: the process of this case that is in no group of the stop's runs, though it names their dir and started after the suite, still runs" \
    eval '[ "$dgone" = 0 ]'
  start_left
  chk "orphan: the run removed its run dir, and its shell and child are gone${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^child O " "$W/log"'
  # shellcheck disable=SC2086
  [ -z "$alive" ] || kill -KILL $alive 2>/dev/null
  kill -KILL "$decoy" 2>/dev/null
  wait "$decoy" 2>/dev/null
  if [ -n "${gpid:-}" ] && ! gone_as "$gpid" "sleep 300"; then kill -KILL "$gpid" 2>/dev/null; fi
}
# orphankill_case [term]: orphan_case with a leftover that ignores TERM (the process the
# handler started runs $SIG{TERM} = "IGNORE"; the process an orphan_case handler starts has
# TERM blocked already, the mask of the handler going through fork and exec, so it does the
# same): the stop's last pass finds it by its group, sends it TERM, waits its 3 s and sends
# it KILL, so that the wait for what the last pass found names it by its start, and the
# stop's trace and its proof hold for the whole tail. With term the leftover has TERM
# unblocked and ends on it: the wait for it ends with it gone (waitend final all), nothing
# is sent KILL, and the report follows
orphankill_case() {
  local mode="${1:-kill}" sp rc n gpid gone tag="orphankill" code
  code='$SIG{TERM} = "IGNORE"; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'
  if [ "$mode" = term ]; then
    tag="orphanterm"
    code='use POSIX; sigprocmask(SIG_UNBLOCK, POSIX::SigSet->new(SIGTERM)); eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'
  fi
  : > "$W/log"
  watch_start
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=orphan FAKE_LOG="$W/log" JNV_JOBS=2 FAKE_STOPMARK=1 \
    FAKE_STAMPS=1 JNV_STOP_TRACE="$W/log" FAKE_PROGSHIM="$PROGSHIM_DIR" \
    FAKE_TERMORPHAN=O FAKE_ORPHAN_CODE="$code" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.$tag" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  n=0
  until grep -qx 'armed O' "$W/log" || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  kill -INT "$sp"
  wait "$sp"
  rc=$?
  gpid="$(awk '$1 == "orphan" && $2 == "O" { print $3 }' "$W/log")"
  gone_as "${gpid:-}" "sleep 300" && gone=1 || gone=0
  deadline_end "the fake suite 'orphan' ($tag)"
  watch_end
  chk "$tag: an INT while a child ends on TERM and leaves a process in its group: the suite exits 130 (rc $rc)" \
    eval '[ "$rc" = 130 ] && grep -qxF "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/sig.'"$tag"'"'
  if [ "$mode" = term ]; then
    chk "$tag: the stop found that process by its group, sent it TERM, and it ended on it: no KILL (process ${gpid:-none})" \
      eval 'grep -Eq "^run_all: still running after the section runs ended, sent TERM:( [0-9]+)* ${gpid:-none}( [0-9]+)*\$" "$W/sig.orphanterm" && ! grep -q "sent KILL:" "$W/sig.orphanterm"'
    chk "$tag: the stop's trace holds its tail with the wait that ended with it gone, and the report, in order, and every program it started there was announced" \
      eval 'trace_order "$W/log" tail leftover "waitend final all" report end && proof_ok "$W/log" tail end && ! grep -q "^stoptrace kill " "$W/log"'
  else
    chk "$tag: the stop found that process by its group, sent it TERM, and 3 s later KILL (process ${gpid:-none})" \
      eval 'grep -Eq "^run_all: still running after the section runs ended, sent TERM:( [0-9]+)* ${gpid:-none}( [0-9]+)*\$" "$W/sig.orphankill" && grep -Eq "^run_all: still running 3 s after TERM, sent KILL:( [0-9]+)* ${gpid:-none}( [0-9]+)*\$" "$W/sig.orphankill"'
    chk "$tag: the stop's trace holds its tail with the wait and the KILL of what it found, in order, and every program it started there was announced" \
      eval 'trace_order "$W/log" tail leftover "poll final" "waitend final deadline" "list running" "list killtree" kill report end && proof_ok "$W/log" tail end'
  fi
  chk "$tag: that process does not run when the suite returns" eval '[ -n "${gpid:-}" ] && [ "$gone" = 1 ]'
  start_left
  chk "$tag: the run removed its run dir, and its shell and child are gone${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^child O " "$W/log"'
  # shellcheck disable=SC2086
  [ -z "$alive" ] || kill -KILL $alive 2>/dev/null
  if [ -n "${gpid:-}" ] && ! gone_as "$gpid" "sleep 300"; then kill -KILL "$gpid" 2>/dev/null; fi
  keep_case
}
# paneorph_case [keep]: what a pane's program leaves when it is killed is under
# its pane, and a stop of the pane says so (D39). The program (paneorph.pl)
# forks; the child leads a session of its own, keeps the pane's terminal and
# names the run dir; the parent is KILLed, as nvim's TUI is, so the child has
# no parent, no session of the pane's and nothing in its command line that
# only the run's tmux would give. Q1's section stops its session, Q2's its
# server (its subshell's exit): the stop must tie the child to the pane by
# the pane's terminal, so that its reap, which waits 10 s for it, stops it and
# prints a LEAK line, records the leak in the run, and the section's leftover
# check fails (before D39 the child was left alone as not provably the run's
# and both sections passed). With keep the suite runs with JNV_KEEP_RUN=1: the
# runs and their dirs are kept, and the stops and the checks are the same.
paneorph_case() {
  local sp rc keep="${1:-}" tag="paneorph" out q1 q2 g1 g2 r left dirs="" pe_ok1 pe_ok2 pe_w1 pe_w2
  [ -z "$keep" ] || tag="paneorph, kept runs"
  out="$W/sig.paneorph"
  : > "$W/log"
  cat > "$W/paneorph.pl" <<'PL'
use POSIX;
my ($mark, $cpf, $ppf) = @ARGV;
defined(my $k = fork()) or exit 1;
if (!$k) {
  POSIX::setsid() or exit 1;
  (my $d = $mark) =~ s{/[^/]*$}{}; chdir $d or exit 1;
  open(my $f, ">", "$cpf.part") or exit 1; print $f "$$\n"; close $f; rename("$cpf.part", $cpf);
  alarm 120; eval $ENV{JNV_LIFE}; jnv_life(300); exit 0;
}
open(my $g, ">", "$ppf.part") or exit 1; print $g "$$\n"; close $g; rename("$ppf.part", $ppf);
eval $ENV{JNV_LIFE}; jnv_life(300);
PL
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    ${keep:+JNV_KEEP_RUN=1} \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=paneorph FAKE_LOG="$W/log" JNV_JOBS=2 \
    FAKE_PANEORPH_PL="$W/paneorph.pl" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$out" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  wait "$sp"
  rc=$?
  deadline_end "the fake suite 'paneorph'"
  # (right after the suite returned: what it had to stop is stopped by now)
  q1="$(awk '$1 == "orphan" && $2 == "Q1" { print $3 }' "$W/log")"
  q2="$(awk '$1 == "orphan" && $2 == "Q2" { print $3 }' "$W/log")"
  gone_as "${q1:-}" paneorph.pl && g1=1 || g1=0
  gone_as "${q2:-}" paneorph.pl && g2=1 || g2=0
  # pe_leak NAME PID: right under "NAME:" come the heading of a leaks record
  # and the record of that pid
  pe_leak() {
    awk -v name="$1:" -v p="$2" '
      $0 == name { getline a; getline b; split(b, f, "\t")
                   if (index(a, "processes a test left running") == 1 && f[2] == p) ok = 1 }
      END { exit !ok }' "$out"
  }
  chk "$tag: the suite exits 1 and both sections fail by their leftover check (rc $rc)" \
    eval '[ "$rc" = 1 ] && grep -qxF "✗ no leftover processes (rc=1)" "$out" && grep -qx "Q1:" "$out" && grep -qx "Q2:" "$out"'
  chk "$tag: the leftover check of Q1 says LEAK for the orphan of its pane (${q1:-none})" \
    eval '[ -n "${q1:-}" ] && grep -Eq "^LEAK .* $q1 " "$out" && pe_leak Q1 "$q1"'
  chk "$tag: the leftover check of Q2 says LEAK for the orphan of its pane (${q2:-none})" \
    eval '[ -n "${q2:-}" ] && grep -Eq "^LEAK .* $q2 " "$out" && pe_leak Q2 "$q2"'
  chk "$tag: neither orphan runs when the suite returns" \
    eval '[ -n "${q1:-}" ] && [ -n "${q2:-}" ] && [ "$g1" = 1 ] && [ "$g2" = 1 ]'
  srvwatch_gone Q1; pe_w1="$SW_OK ($SW_PID, server $SW_SRV)"
  srvwatch_gone Q2; pe_w2="$SW_OK ($SW_PID, server $SW_SRV)"
  chk "$tag: each section's tmux server had a watcher no stop can find, and it ends once the section has stopped that server (Q1: $pe_w1, Q2: $pe_w2)" \
    eval '[ "${pe_w1%% *}" = 1 ] && [ "${pe_w2%% *}" = 1 ]'
  left=""
  for r in $(awk '$1 == "suiteroot" || $1 == "start" { print ($1 == "start" ? $4 : $2) }' "$W/log"); do
    [ -e "$r" ] && left="$left $r"
    dirs="$dirs $r"
  done
  if [ -z "$keep" ]; then
    chk "$tag: the runs' dirs are removed${left:+ (left:$left)}" eval '[ -z "$left" ] && [ -n "$dirs" ]'
  else
    # (the three runs, the suite's and each section's, are kept)
    chk "$tag: the runs' dirs are kept, as asked (JNV_KEEP_RUN=1), and removed here after the checks" \
      eval '[ -n "$dirs" ] && [ "$(printf "%s\n" $dirs | wc -l | tr -d " ")" = 3 ] && [ "$(printf "%s\n" $left | wc -l | tr -d " ")" = 3 ]'
    for r in $left; do rm -rf "$r"; done
  fi
  # a stop that missed them leaves them: stop them here, by pid and marker
  if [ -n "${q1:-}" ] && ! gone_as "$q1" paneorph.pl; then kill -KILL "$q1" 2>/dev/null; fi
  if [ -n "${q2:-}" ] && ! gone_as "$q2" paneorph.pl; then kill -KILL "$q2" 2>/dev/null; fi
}
# owngrp_case: the stop's last pass never touches the group of the process that
# called the stop. Here that process is a plain child of a shell that started
# it, as the cases above start a run, so it is in that shell's group and not
# the leader of one of its own; the group's leader has ended, as the leader of a
# process group started in the background of a script's shell can have. A
# group id is not used again while a process is in the group, so the group is
# the shell's own, and a decoy (D) in it, started before the stop and left
# running, is neither a run nor under one: it must still run when the stop
# returns, and the stop must have said nothing of a process it sent TERM after
# the runs ended. It all happens in a session of this case's own (its leader
# L starts the shell S and ends), so that a stop that does take the group
# touches nothing outside it. S runs the stop as self_case does, with one run
# (X, the last background job of S).
owngrp_case() {
  local n
  : > "$W/own.out"
  perl -e 'use POSIX; my $k = fork; defined $k or exit 126; exit 0 if $k; setsid() > 0 or exit 126;
      my $s = fork; defined $s or exit 126; exit 0 if $s;
      open STDIN, "<", "/dev/null"; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP QUIT); exec @ARGV or exit 127' \
    "$BASH" -c '
      set +u
      source "$1/tests/lib/suite/sections.sh"
      _jnv_my_pid() { _JNV_MY_PID=$$; return 0; }
      perl -e "eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" decoy sleep 300 &
      D=$!
      perl -e "eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" run sleep 300 &
      X=$!
      printf "decoy %s\n" "$D"
      _JJ_N=1
      _JJ_STATE[0]=1
      _JJ_PID[0]="$X"
      _jnv_sec_stop
      printf "returned\n"
      if kill -0 "$D" 2>/dev/null; then printf "decoy runs\n"; else printf "decoy gone\n"; fi
      if kill -0 "$X" 2>/dev/null; then printf "run runs\n"; else printf "run gone\n"; fi
      kill -KILL "$D" "$X" 2>/dev/null
      printf "done\n"' owngrp "$REPO" > "$W/own.out" 2>&1 < /dev/null &
  # (at most 120 s: the stop takes seconds, a loaded machine stretches every step of it)
  n=0
  until grep -qx done "$W/own.out" || [ "$n" -ge 1200 ]; do sleep 0.1; n=$((n + 1)); done
  chk "own group: a stop called by a shell whose group has lost its leader, with a run that is a plain child of it, returns and announces no process it sent TERM after the runs ended$(grep -qx done "$W/own.out" || echo ' (the shell was not done after 120 s)')" \
    eval 'grep -qx returned "$W/own.out" && grep -qx "run gone" "$W/own.out" && ! grep -q "^run_all: still running after the section runs ended" "$W/own.out"'
  chk "own group: a process in that group that is no run, started before the stop, still runs when the stop returns" \
    eval 'grep -qx "decoy runs" "$W/own.out"'
  # (a stop that took the group has killed the decoy, and the shell may not have got to its end)
  kill -KILL "$(awk '$1 == "decoy" { print $2 }' "$W/own.out")" 2>/dev/null
  return 0
}
# stdin_case: the python a run starts to sweep the runs that ended without
# cleaning up, to stop and remove what its own run left, and to check for
# leftovers reads nothing, and must not hold the terminal the suite was
# started on: a closed terminal makes a python that inherits it die at start
# on macOS (bad file descriptor), and its status 1 reads as "nothing is
# left". So each gets /dev/null, whatever the suite's stdin is. Here the
# suite's stdin is a regular file (one at a time, its sections get that stdin
# too), a python3 first on PATH writes "pystdin COMMAND null|other RUNROOT"
# to FAKE_LOG before it runs the real one, and a run dir whose owner is not
# running is planted next to the suite's run, for its setup to sweep. The
# suite's own leftover check is a line of the fake suite, not of the library,
# and is left out (by its run).
stdin_case() {
  local real
  real="$(command -v python3)"
  mkdir -p "$W/pyshim" "$W/t/jnv.stale00001"
  : > "$W/stdin.file"
  printf '999999\tMon Jan  1 00:00:00 2001\n' > "$W/t/jnv.stale00001/owner"
  {
    echo '#!/bin/sh'
    echo 'if [ "$1" = -I ] && [ "${2##*/}" = run_procs.py ] && [ -n "${FAKE_LOG:-}" ]; then'
    echo '  s="$(perl -e '"'"'my @a = stat(STDIN); my @b = stat("/dev/null"); print(($a[0] == $b[0] && $a[1] == $b[1]) ? "null" : "other")'"'"')"'
    echo '  printf '"'"'pystdin %s %s %s\n'"'"' "$3" "$s" "${JNV_RUN_ROOT:-}" >> "$FAKE_LOG"'
    echo 'fi'
    printf 'exec %s "$@"\n' "$real"
  } > "$W/pyshim/python3"
  chmod 755 "$W/pyshim/python3"
  SUITE_STDIN="$W/stdin.file" suite seq "$W/stdin.out" JNV_JOBS=1 PATH="$W/pyshim:$PATH"
  py_seen() {
    awk -v c="$1" -v root="$(awk '$1 == "suiteroot" { print $2 }' "$W/log")" -v skip="${2:-}" '
      $1 == "pystdin" && $2 == c && !(skip == "suite" && $4 == root) { if ($3 == "null") n++; else o++ }
      END { print n + 0, o + 0 }' "$W/log"
  }
  stdin_ok() {
    local got
    got="$(py_seen "$1" "${3:-}")"
    [ "${got#* }" = 0 ] && [ "${got% *}" -ge "$2" ] && return 0
    echo "    $1: $got (calls with /dev/null, calls with the suite's stdin; at least $2 with /dev/null wanted)"
    grep '^pystdin ' "$W/log" | sed 's/^/      /'
    return 1
  }
  chk "stdin: the sweep of dead runs a run's setup starts gets /dev/null, not the suite's stdin" stdin_ok sweep 1
  chk "stdin: the cleanup of every run (the suite's and each section's) gets /dev/null, not the suite's stdin" stdin_ok cleanup 4
  chk "stdin: the leftover check of each section's run gets /dev/null, not the suite's stdin" stdin_ok scan 3 suite
}
# self_case: the stop never takes its own process for a run's. The hook
# runs in a subshell of the suite's shell, a child of that shell as each run
# is, and a pid the stop takes for a run's (a recorded one, or $! of a run
# that has ended) can have come round again to that subshell: a stop that
# took it would stop (STOP) itself and hang the suite. Here the runner's
# stop runs in a subshell of this spec's own shell, which $$ names there as
# the suite's shell is named in the hook, with one run recorded at that
# subshell's own pid ($! names a child of the subshell that has ended); it
# must return at once and announce nothing. So it never runs in a subshell
# of this spec, where $$ is not the parent and any stop would pass
# ("parent" checks it). set -u is off there, so that records it does not
# set read as empty.
self_case() {
  local sp n why
  : > "$W/self.out"
  ( set +u
    source "$REPO/tests/lib/suite/sections.sh"
    : &
    wait
    _jnv_my_pid || exit 1
    echo "parent $(ps -o ppid= -p "$_JNV_MY_PID" | tr -d ' ')"
    _JJ_N=1
    _JJ_STATE[0]=1
    _JJ_PID[0]="$_JNV_MY_PID"
    _jnv_sec_stop
    echo "returned"
  ) > "$W/self.out" 2>&1 < /dev/null &
  sp=$!
  n=0
  until grep -qx returned "$W/self.out" || [ "$n" -ge 50 ]; do sleep 0.1; n=$((n + 1)); done
  why=""
  grep -qx returned "$W/self.out" || why="not returned after 5 s, state $(ps -o stat= -p "$sp" | tr -d ' ')"
  chk "self: the stop leaves out its own process, also when a run's pid names it: it returns at once and announces nothing${why:+ ($why)}" \
    eval 'grep -qx "parent $$" "$W/self.out" && grep -qx returned "$W/self.out" && ! grep -q "^run_all: stopping" "$W/self.out"'
  # a stop that took itself is stopped (STOP) now: end it, by pid
  gone_pid "$sp" || kill -KILL "$sp" 2>/dev/null
  wait "$sp" 2>/dev/null
}
# immune_case: a signal that reaches the stop hook while it lists the runs
# does not end it. Closing a terminal sends HUP to the suite's process group,
# which holds the hook, and the terminal's shell sends HUP once more: the
# second one arrives within milliseconds, while the hook is still listing the
# runs. A hook that ignored signals only from its STOP of the runs on died
# there, announced nothing and stopped nothing, and every run went on as an
# orphan (a killed tmux pane did this to a real suite: 17 section runs ran
# to their end with the suite gone). Here the hook runs as in self_case, in a
# subshell of this spec's own shell with one run, a child of this shell
# ("perl sleeping"), recorded; its listing (a ps of its own first on PATH)
# says so in a file and takes 2 s, and the HUP goes to the hook when the file
# is there, not at a time.
mkdir -p "$W/immune"
{
  echo '#!/bin/sh'
  echo '# the stop'"'"'s first listing (ps -A -o pid=,ppid=,stat=): says so in IMMUNE_FLAG, then takes 2 s'
  echo 'if [ "$*" = "-A -o pid=,ppid=,stat=" ] && [ -n "${IMMUNE_FLAG:-}" ]; then : > "$IMMUNE_FLAG"; sleep 2; fi'
  printf 'exec %s "$@"\n' "$REAL_PS"
} > "$W/immune/ps"
chmod 755 "$W/immune/ps"
immune_case() {
  local run hook n
  : > "$W/immune.out"
  perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 300 < /dev/null > /dev/null 2>&1 &
  run=$!
  ( set +u
    export PATH="$W/immune:$PATH" IMMUNE_FLAG="$W/immune.flag"
    source "$REPO/tests/lib/suite/sections.sh"
    _JJ_N=1
    _JJ_STATE[0]=1
    _JJ_PID[0]="$run"
    _jnv_sec_stop
  ) > "$W/immune.out" 2>&1 < /dev/null &
  hook=$!
  n=0
  until [ -e "$W/immune.flag" ] || [ "$n" -ge 300 ]; do sleep 0.1; n=$((n + 1)); done
  kill -HUP "$hook" 2>/dev/null
  wait "$hook" 2>/dev/null
  # (the run is this shell's child: wait for it, or stop it here)
  n=0
  until gone_pid "$run" || [ "$n" -ge 30 ]; do sleep 0.1; n=$((n + 1)); done
  chk "immune: a HUP that reaches the stop while it lists the runs does not end it: it announces itself and stops the run" \
    eval 'grep -qx "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/immune.out" && gone_pid "$run"'
  gone_pid "$run" || kill -KILL "$run" 2>/dev/null
  wait "$run" 2>/dev/null
}
# The fake-suite cases of the stop at once: each is a fake suite of its own
# in a dir of its own, and each takes seconds of waiting (an exit 3 s
# slower, the 3 s before a KILL, a listing about a second late), which one
# after another set the time of this whole spec. They go beside B5 and B6
# (started before B5, printed after B6). self_case and immune_case run after
# B6, in this spec's own shell (see their comments), while these still go.
# INT as a Ctrl-C at the terminal. W2's child does not end on TERM, and
# W3's shell goes from a first child to a 60 s one while the stop takes its
# tree; in one case, so that the 3 s and the slow listing are waited once.
# Each still fails a stop of its own kind: one that takes the tree before
# it stops the runs lets W3 start its 60 s child; one that waits for the
# shells alone (W2's has ended at once) leaves W2's child; one that waits
# longer than 3 s holds the suite.
# HUP as a closed terminal or a dropped ssh connection sends it: it reaches
# only the suite (each section run is in a process group of its own).
# QUIT as Ctrl-\ sends it, also under a bash 3.2, which dies of it with no
# exit hook when it is not trapped.
# PIPE: the TERM case again, with the suite's stdout and stderr a pipe whose
# reader has ended (`2>&1 | tee log`, then Ctrl-C ends both): the stop's own
# messages must not end it. PIPESTUCK: a Ctrl-C with that pipe and a child that
# does not end on TERM (also under a bash 3.2, where a builtin keeps the
# bytes of a failed write for the stop's next command substitution: a stop
# that lets them through waits for nothing and sends that child no KILL).
# SLOWPS: the INT case with a stuck child again, and
# every poll of the stop 2 s slower, as the forks of a machine at a load of
# 100 are: the stop's 3 s are a time, so its KILL still comes about 3 s
# after the TERM (a stop that counts 15 polls of 0.2 s waits 33 s here).
# SECOND: a HUP, and TWICE a second INT, while the stop waits for the stuck
# child (also under a bash 3.2). PANE: a Ctrl-C and then the terminal
# closing, on a pseudo terminal.
# SIGPIPE: the suite's own write to a closed pipe. PANEORPH: the stop of a
# pane's session and of its server list what a killed pane program left, which
# holds the pane's terminal, and report it; PANEORPHKEEP: the same with
# JNV_KEEP_RUN=1.
CASE_RUNS=""
case_bg TERM sig_case TERM 143 3
case_bg INT sig_case INT 130 "" W2 W3
case_bg HUP sig_case HUP 129
case_bg QUIT sig_case QUIT 131
B7_NO32=0
if [ -x /bin/bash ] && [ "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"')" = 3 ]; then
  case_bg QUIT32 sig_case QUIT 131 "" "" "" "" "" /bin/bash
  case_bg SECOND32 sig_case INT 130 "" W2 "" "" "" /bin/bash HUP
  case_bg TWICE32 sig_case INT 130 "" W2 "" "" "" /bin/bash INT
  case_bg PIPESTUCK32 sig_case INT 130 "" W2 "" 1 "" /bin/bash
  case_bg PANE32 pane_case /bin/bash
else
  B7_NO32=1
fi
case_bg START start_case
case_bg HOLD hold_case
case_bg PIPE sig_case TERM 143 3 "" "" 1
case_bg PIPESTUCK sig_case INT 130 "" W2 "" 1
case_bg SLOWPS sig_case INT 130 "" W2 "" "" 2
case_bg SECOND sig_case INT 130 "" W2 "" "" "" "" HUP
case_bg TWICE sig_case INT 130 "" W2 "" "" "" "" INT
# TAILSLOW: the TERM case with every program of the stop's tail 6 s slower, as a
# machine at a load of 100 makes them; KILLSLOW: the INT case with every program
# of the stop's wait for the stuck child and of its KILL 6 s slower (the sleep
# of its first poll, the ps of its listing, and the ps and awk of its KILL
# listing, which start together: 18 s, so the KILL comes later than
# KILL_GAP_MAX after the TERM); SECONDLATE: the second
# signal's sender held in its first attempt until the stop's wait has ended (and
# 5 s more): that attempt is invalid, the next one is the case
case_bg TAILSLOW with SC_LABEL='tail 6 s slower' SC_EXPECT_HOST=stop SC_STOP_DELAY='waitend roots,tail,report:6' -- sig_case TERM 143 3
case_bg KILLSLOW with SC_LABEL='KILL wait 6 s slower' SC_EXPECT_HOST=KILL SC_STOP_DELAY='term,poll snap,waitend snap,list running,list killtree:6' -- sig_case INT 130 "" W2
case_bg SECONDLATE with SC_LABEL='sender held 5 s' SC_SENDER_SLEEP=1:5 -- sig_case INT 130 "" W2 "" "" "" "" HUP
# SLOWEXIT: the TERM case with the exit of every run 40 s long, on a machine factor twice this run's (as a slow machine
# stretches the exit of every run: 30 to 40 s for a 3 s one on the clamped macOS VM of CI at x4.1). The stop's wait for
# the runs' shells is held at the factor (60 s at x2), so it waits for all four to end; a wait of a fixed 30 s gives up on
# them after 33 s, says so, and the suite's cleanup then cuts their exits short.
SLOWEXIT_MF="$(awk -v f="${JNV_MACHINE_FACTOR:-1}" 'BEGIN { if (f + 0 < 1) f = 1; printf "%.2f", 2 * f }')"
case_bg SLOWEXIT with SC_LABEL="exit 40 s at x$SLOWEXIT_MF" JNV_MACHINE_FACTOR="$SLOWEXIT_MF" -- sig_case TERM 143 40
case_bg NEVERCAME nevercame_case
case_bg WAITTRACE wait_trace_case
case_bg TRACEENV traceenv_case
case_bg PANE pane_case
case_bg SIGPIPE pipe_case
case_bg STDIN stdin_case
case_bg REPORT report_case
case_bg EXIT exit_case
case_bg HOLDEXIT holdexit_case
case_bg HIDE hide_case
case_bg TERMKID termkid_case
case_bg HUNG hung_case
case_bg ORPHAN orphan_case
case_bg ORPHANKILL orphankill_case
case_bg ORPHANTERM orphankill_case term
case_bg OWNGRP owngrp_case
case_bg PANEORPH paneorph_case
case_bg PANEORPHKEEP paneorph_case keep

# ── B11's cases, started here ───────────────────────────
# (the five fake suites and the INT case of B11 run at once beside B5 to B7 and are printed under B11's header
# at the end: they keep their own list of runs, so that B7's case_wait does not print them)
# line_no FILE TEXT: the number of the first line of FILE that is TEXT, or 0
line_no() { grep -nxF -- "$2" "$1" | head -n 1 | cut -d: -f1 | grep . || echo 0; }
# marks_ok LOG: the events of the stamps in LOG (start and end of each run, FAKE_LOG's third word is the time):
# every run that has a NAME#1 and a NAME#2 stamp ran its second after every other run had started and ended
# before it (no run is going, none starts) and the second runs do not overlap each other either
alone_after() {
  python3 -I -c '
import sys
runs = {}
for line in open(sys.argv[1]):
    f = line.split()
    if len(f) >= 3 and f[0] in ("start", "end"):
        runs.setdefault(f[1], {})[f[0]] = float(f[2])
second = [n for n in runs if n.endswith("#2") and n[:-1] + "1" in runs]
if not second:
    sys.exit(1)
for s in second:
    for n, r in runs.items():
        if n == s:
            continue
        if n.endswith("#1") and r["end"] > runs[s]["start"]:
            sys.exit(1)            # a first run was still going when a second one started
        if not (r["end"] <= runs[s]["start"] or r["start"] >= runs[s]["end"]):
            sys.exit(1)            # another run overlaps a second run
' "$1"
}
# q_main: B asks once. (1) the block's order and the line that says why, (2) the second run started after every
# other run ended and none started during it, (3) it ran without JNV_SECTION_QUIET, (7) D follows B's block, the
# summary in table order, and the suite passes
q_main() {
  local rc n1 n2 n3 n4 nd
  suite again "$W/out" JNV_JOBS=4 FAKE_HOLD_OTHERS=1
  rc=$?
  n1="$(line_no "$W/out" "B first run")"
  n2="$(line_no "$W/out" "run_all: B is run again alone: B could not decide with the others running")"
  n3="$(line_no "$W/out" "B alone run")"
  n4="$(line_no "$W/out" "✓ B")"
  chk "QUIET (1) B's block is its first output, the line that says it is run again alone and why, its second output ($n1 $n2 $n3 $n4)" \
    eval '[ "$n1" -gt 0 ] && [ "$n1" -lt "$n2" ] && [ "$n2" -lt "$n3" ] && [ "$n3" -lt "$n4" ] \
      && [ "$(grep -c "is run again alone" "$W/out")" = 1 ] \
      && ! sed -n "${n1},${n4}p" "$W/out" | grep -qE "^(A|C|D) line"'
  chk "QUIET (2) the second run of B started after every other run had ended, and none started during it" alone_after "$W/log"
  chk "QUIET (3) the first run had JNV_SECTION_QUIET, the second ran without it" \
    eval 'grep -qx "env B#1 quiet=set" "$W/log" && grep -qx "env B#2 quiet=unset" "$W/log"'
  nd="$(line_no "$W/out" "D line 0")"
  chk "QUIET (7) D, after B in print order, is printed after B's block; the summary is in table order; the suite passes (rc $rc)" \
    eval '[ "$nd" -gt "$n4" ] && [ "$n4" -gt 0 ] && [ "$(line_no "$W/out" "✓ D")" -gt "$nd" ] && [ "$rc" = 0 ] \
      && [ "$(grep -E "^    PASS: " "$W/out" | tr "\n" "|")" = "    PASS: A|    PASS: B|    PASS: C|    PASS: D|    PASS: no leftover processes|" ] \
      && has "$W/out" "RESULTS: 5 passed, 0 failed"'
}
# q_b2fail: the second run exits 1
q_b2fail() {
  local rc
  suite again "$W/out" JNV_JOBS=4 FAKE_B2_RC=1
  rc=$?
  chk "QUIET (4) a second run that exits 1: the section fails with that status, RESULTS counts it, the suite exits 1 (rc $rc)" \
    eval 'has "$W/out" "✗ B (rc=1)" && has "$W/out" "RESULTS: 4 passed, 1 failed" && [ "$rc" = 1 ] \
      && has "$W/out" "run_all: B is run again alone: B could not decide with the others running" && grep -q "^end B#2 " "$W/log"'
}
# q_b1fail: a first run that writes the file and exits 1
q_b1fail() {
  local rc
  suite again "$W/out" JNV_JOBS=4 FAKE_B1_RC=1
  rc=$?
  chk "QUIET (5) a first run that writes the file and exits 1 is not run again: it fails as it ended (rc $rc)" \
    eval 'has "$W/out" "✗ B (rc=1)" && lacks "$W/out" "is run again alone" && ! grep -q "^start B#2 " "$W/log" \
      && has "$W/out" "RESULTS: 4 passed, 1 failed" && [ "$rc" = 1 ]'
}
# q_jobs1: one at a time
q_jobs1() {
  local rc
  suite again "$W/out" JNV_JOBS=1
  rc=$?
  chk "QUIET (6) JNV_JOBS=1: no run has JNV_SECTION_QUIET, no section is run again alone (rc $rc)" \
    eval 'lacks "$W/out" "is run again alone" && ! grep -q "quiet=set" "$W/log" && grep -qx "env B#1 quiet=unset" "$W/log" \
      && ! grep -q "^start B#2 " "$W/log" && has "$W/out" "✓ B" && [ "$rc" = 0 ]'
}
# q_leak: a first run leaves a process behind
q_leak() {
  local rc orphan
  : > "$W/log.orphan"
  suite again "$W/out" JNV_JOBS=4 FAKE_B1_LEAK=1
  rc=$?
  orphan="$(cat "$W/log.orphan" 2>/dev/null)"
  chk "QUIET (8) a first run that leaves a process fails no leftover processes, naming B (first run) and the process (rc $rc)" \
    eval 'has "$W/out" "✓ B" && grep -qx "B (first run):" "$W/out" && [ -n "$orphan" ] && grep -q "^$orphan$(printf "\t")" "$W/out" \
      && has "$W/out" "✗ no leftover processes (rc=1)" && [ "$rc" = 1 ] && gone_pid "$orphan"'
}
# q_gone: the first run of B asks and then ends its run's shell before its leftover check (what exec true does): the
# second run still happens, and the verdict fails on the first run's missing check, named B (first run)
q_gone() {
  local rc
  suite again "$W/out" JNV_JOBS=4 FAKE_B1_GONE=1
  rc=$?
  chk "QUIET (15) a first run that asked and never got to its leftover check fails the verdict, named B (first run) (rc $rc)" \
    eval '[ "$rc" = 1 ] && has "$W/out" "✓ B" && grep -q "^start B#2 " "$W/log" \
      && [ "$(sed -n "/^── hygiene ─$/,/ no leftover processes/p" "$W/out")" = "$(printf "%s\n" "── hygiene ─" \
        "B (first run): its run ended before its leftover check (rc=0)" "" "✗ no leftover processes (rc=1)")" ]'
}
# q_two: B and the two blocks of E ask: their second runs come one at a time, in print order, each after the others
q_two() {
  local rc
  suite again2 "$W/out" JNV_JOBS=4 FAKE_HOLD_OTHERS=1
  rc=$?
  chk "QUIET (10) three runs that ask (B and two blocks of E) run again one at a time, none beside another run (rc $rc)" \
    eval 'alone_after "$W/log" && [ "$rc" = 0 ] && [ "$(grep -c "^start .*#2 " "$W/log")" = 3 ] \
      && [ "$(grep "^start .*#2 " "$W/log" | awk "{ print \$2 }" | tr "\n" " ")" = "B#2 E[1/2]#2 E[2/2]#2 " ]'
  chk "QUIET (11) each block of the split section says it is run again alone, once, with its block, before its second output" \
    eval '[ "$(line_no "$W/out" "run_all: E [1/2] is run again alone: E could not decide with the others running")" -gt 0 ] \
      && [ "$(line_no "$W/out" "run_all: E [2/2] is run again alone: E could not decide with the others running")" -gt 0 ] \
      && [ "$(grep -c "is run again alone" "$W/out")" = 3 ] \
      && [ "$(line_no "$W/out" "E first run block 1/2")" -lt "$(line_no "$W/out" "run_all: E [1/2] is run again alone: E could not decide with the others running")" ] \
      && [ "$(line_no "$W/out" "run_all: E [1/2] is run again alone: E could not decide with the others running")" -lt "$(line_no "$W/out" "E alone run block 1/2")" ] \
      && [ "$(line_no "$W/out" "E alone run block 1/2")" -lt "$(line_no "$W/out" "E first run block 2/2")" ] \
      && [ "$(line_no "$W/out" "E alone run block 2/2")" -lt "$(line_no "$W/out" "✓ E")" ]'
}
# q_empty: a first run that leaves an empty file asks nothing
q_empty() {
  local rc
  suite again "$W/out" JNV_JOBS=4 FAKE_B1_EMPTY=1
  rc=$?
  chk "QUIET (14) an empty JNV_SECTION_QUIET file asks nothing: B is not run again and passes (rc $rc)" \
    eval '[ "$rc" = 0 ] && lacks "$W/out" "is run again alone" && ! grep -q "^start B#2 " "$W/log" && has "$W/out" "✓ B"'
}
# q_nonl: the first output of B does not end with a newline: the line that says it is run again alone still has a line of its own
q_nonl() {
  local rc
  suite again "$W/out" JNV_JOBS=4 FAKE_B1_NONL=1
  rc=$?
  chk "QUIET (13) a first output with no newline at its end: the line that says B is run again alone has a line of its own (rc $rc)" \
    eval '[ "$rc" = 0 ] && grep -qx "B first run, no newline at its end" "$W/out" \
      && grep -qx "run_all: B is run again alone: B could not decide with the others running" "$W/out"'
}
# q_inherit: a JNV_SECTION_QUIET the caller had never reaches a run that is not a first one with others running
q_inherit() {
  local rc
  suite again "$W/out1" JNV_JOBS=1 FAKE_KEEP_QUIET=1 "JNV_SECTION_QUIET=$W/stale.quiet"
  rc=$?
  chk "QUIET (12) JNV_JOBS=1 with a JNV_SECTION_QUIET from the caller: no run has it, no section is run again (rc $rc)" \
    eval '[ "$rc" = 0 ] && lacks "$W/out1" "is run again alone" && ! grep -q "quiet=set" "$W/log" && [ ! -e "$W/stale.quiet" ]'
  suite again "$W/out2" JNV_JOBS=4 FAKE_KEEP_QUIET=1 "JNV_SECTION_QUIET=$W/stale.quiet"
  rc=$?
  chk "QUIET (12) several at a time: a first run gets a file of its own, not the caller's, and the second run has none (rc $rc)" \
    eval '[ "$rc" = 0 ] && has "$W/out2" "run_all: B is run again alone: B could not decide with the others running" \
      && grep -qx "env B#1 quiet=set" "$W/log" && grep -qx "env B#2 quiet=unset" "$W/log" && [ ! -e "$W/stale.quiet" ]'
}
# q_wait: an INT while B waits for its run alone. Three at a time, so D (the shortest) waits for a slot: the runner
# starts it in the same pass in which it takes B's first run as ended and asking, so D's start mark is the sign that
# B waits; A and C stay until the stop (FAKE_HOLD_FILE, a file nobody makes)
q_wait() {
  local sp rc n left alive
  : > "$W/log"
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN -u JNV_SECTION_QUIET \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=again FAKE_LOG="$W/log" JNV_JOBS=3 FAKE_STOPMARK=1 \
    FAKE_HOLD_FILE="$W/hold.never" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.wait" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  n=0
  until grep -q '^start D ' "$W/log" || ! kill -0 "$sp" 2> /dev/null || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  kill -INT "$sp" 2> /dev/null
  wait "$sp"
  rc=$?
  deadline_end "the fake suite 'again' (QUIET, INT while B waits)"
  chk "QUIET (16) an INT while B waits for its run alone: the suite exits 130, B's second run never starts, and the stop names B as one that had asked to run again alone, with its first run's last lines (rc $rc)" \
    eval '[ "$rc" = 130 ] && grep -q "^end B#1 " "$W/log" && grep -q "^start D " "$W/log" && ! grep -q "^start B#2 " "$W/log" \
      && grep -qx "run_all: B had asked to run again alone and was not run again; the last lines of its first run:" "$W/sig.wait" \
      && grep -qx "    B first run" "$W/sig.wait" && ! grep -qF "run_all: B was stopped" "$W/sig.wait" \
      && grep -qx "run_all: A was stopped; the last lines it printed:" "$W/sig.wait"'
  start_left
  chk "QUIET (16) and no run dir is left, nor a process of one${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^start A " "$W/log"'
}
# q_hand: `--section B` by hand from a shell that exported a JNV_SECTION_QUIET: the section never sees it (no runner
# asked for it), so it decides in that run (FAKE_SUITE_PID, which names qfake's marker file, is given: the fake suite
# sets it only after its --section line)
q_hand() {
  local rc
  SUITE_SECTION=B suite again "$W/hand" FAKE_SUITE_PID=hand "JNV_SECTION_QUIET=$W/hand.quiet"
  rc=$?
  chk "QUIET (17) --section B by hand with a JNV_SECTION_QUIET exported in the caller's shell: the section has none and writes nothing there (rc $rc)" \
    eval '[ "$rc" = 0 ] && grep -qx "env B#1 quiet=unset" "$W/log" && [ ! -e "$W/hand.quiet" ] && has "$W/hand" "B first run"'
}
# q_int: an INT during the second run
q_int() {
  local sp rc n left alive
  : > "$W/log"
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN -u JNV_SECTION_QUIET \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=again FAKE_LOG="$W/log" JNV_JOBS=4 FAKE_STOPMARK=1 \
    FAKE_B2_SLEEP=60 FAKE_B2_TESTENV=1 \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.again" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  # B's second run is going (at most 60 s: A and C and two runs are made first)
  n=0
  until grep -q '^start B#2 ' "$W/log" || ! kill -0 "$sp" 2> /dev/null || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  kill -INT "$sp" 2> /dev/null
  wait "$sp"
  rc=$?
  deadline_end "the fake suite 'again' (QUIET, INT)"
  chk "QUIET (9) an INT during the second run: the suite exits 130 and the stop names B with the last lines of that run (rc $rc)" \
    eval '[ "$rc" = 130 ] && grep -qxF "run_all: stopping the sections still running (each one'"'"'s exit hook removes its run)" "$W/sig.again" \
      && grep -qx "run_all: B was stopped; the last lines it printed:" "$W/sig.again" && grep -qx "    B alone run" "$W/sig.again" \
      && ! grep -qx "    B first run" "$W/sig.again" && ! grep -qx "✓ B" "$W/sig.again"'
  chk "QUIET (9) the stop took the second run as one still going: no wait of $(($(roots_wait) + 3)) s for it, and it never reached its own end" \
    eval '! grep -qF "$(stuck_line)" "$W/sig.again" && ! grep -q "^end B#2 " "$W/log"'
  chk "QUIET (9) and what the second run said of a run dir it could not remove (a test env: line) reaches the suite's stderr" \
    grep -qx "test env: B alone run could not remove its run dir" "$W/sig.again"
  start_left
  chk "QUIET (9) and no run dir is left, nor a process of one${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^start B#2 " "$W/log" && grep -q "^start A " "$W/log"'
}
CASE_RUNS_B7="$CASE_RUNS"
CASE_RUNS=""
case_bg QMAIN q_main
case_bg QB2FAIL q_b2fail
case_bg QB1FAIL q_b1fail
case_bg QJOBS1 q_jobs1
case_bg QLEAK q_leak
case_bg QGONE q_gone
case_bg QTWO q_two
case_bg QINT q_int
case_bg QINHERIT q_inherit
case_bg QNONL q_nonl
case_bg QEMPTY q_empty
case_bg QWAIT q_wait
case_bg QHAND q_hand
CASE_RUNS_B11="$CASE_RUNS"

# ── B15's cases, started here ───────────────────────────
# (on a runner, JNV_SUITE_RERUN=1: a section whose run failed beside the others runs again alone and decides; they run
# at once beside B5 to B7 and B11 and are printed under B15's header at the end)
# rr_block OUT: the lines of B's block in OUT, from its first output to its verdict line
rr_block() { sed -n '/^B first run/,/^[✓✗] B/p' "$1"; }
# rr_flaky: B's first run fails (3) beside A, C and D, asking nothing; its run alone passes
rr_flaky() {
  local rc n1 n2 n3 n4
  suite again "$W/out" JNV_JOBS=4 JNV_SUITE_RERUN=1 FAKE_HOLD_OTHERS=1 FAKE_B1_EMPTY=1 FAKE_B1_RC=3
  rc=$?
  n1="$(line_no "$W/out" "B first run")"
  n2="$(line_no "$W/out" "run_all: B is run again alone: it failed beside other sections (rc=3)")"
  n3="$(line_no "$W/out" "B alone run")"
  n4="$(line_no "$W/out" "✓ B")"
  chk "RERUN (1) a section that failed beside others: its block is its first output, the line that says it failed beside other sections (rc=3) and runs again alone, its second output, its verdict ($n1 $n2 $n3 $n4)" \
    eval '[ "$n1" -gt 0 ] && [ "$n1" -lt "$n2" ] && [ "$n2" -lt "$n3" ] && [ "$n3" -lt "$n4" ] \
      && [ "$(grep -c "is run again alone" "$W/out")" = 1 ] && ! rr_block "$W/out" | grep -qE "^(A|C|D) line"'
  chk "RERUN (2) its run again started after every other run had ended, and none started during it" alone_after "$W/log"
  chk "RERUN (3) the run alone decides: B passes, RESULTS counts it passed, the suite passes, and the summary names it FLAKY once, after the sections (rc $rc)" \
    eval '[ "$rc" = 0 ] && has "$W/out" "RESULTS: 5 passed, 0 failed" \
      && [ "$(sed -n "/^RESULTS: /,\$p" "$W/out" | tr "\n" "|")" = "RESULTS: 5 passed, 0 failed|    PASS: A|    PASS: B|    PASS: C|    PASS: D|    PASS: no leftover processes|    FLAKY: B failed beside other sections and passed alone|" ]'
  chk "RERUN (4) no run of the section got JNV_SUITE_RERUN, the first nor the second" \
    eval 'grep -qx "rerunenv B#1 unset" "$W/log" && grep -qx "rerunenv B#2 unset" "$W/log" && ! grep -q "^rerunenv .* 1$" "$W/log"'
}
# rr_fail: B fails beside the others (3) and again alone (4)
rr_fail() {
  local rc
  suite again "$W/out" JNV_JOBS=4 JNV_SUITE_RERUN=1 FAKE_B1_EMPTY=1 FAKE_B1_RC=3 FAKE_B2_RC=4
  rc=$?
  chk "RERUN (5) a section that fails beside others and again alone fails with the second run's status, RESULTS counts it once, the summary names it FAIL after its verdict, the suite exits 1 (rc $rc)" \
    eval '[ "$rc" = 1 ] && has "$W/out" "✗ B (rc=4)" && has "$W/out" "RESULTS: 4 passed, 1 failed" && grep -q "^end B#2 " "$W/log" \
      && has "$W/out" "run_all: B is run again alone: it failed beside other sections (rc=3)" \
      && [ "$(sed -n "/^RESULTS: /,\$p" "$W/out" | grep -E "^    (FAIL|FLAKY): " | tr "\n" "|")" = "    FAIL: B (rc=4)|    FAIL: B failed beside other sections and again alone|" ]'
}
# rr_asked: B's first run passes and asks to run alone (it could not decide beside the others); that run alone fails
rr_asked() {
  local rc rc2 rc3 rc4
  suite again "$W/out" JNV_JOBS=4 JNV_SUITE_RERUN=1 FAKE_B2_RC=3
  rc=$?
  cp "$W/log" "$W/log.asked"
  suite again "$W/out2" JNV_JOBS=4 JNV_SUITE_RERUN=1 FAKE_B2_RC=3 FAKE_B3_RC=4
  rc2=$?
  cp "$W/log" "$W/log.asked2"
  suite again "$W/out3" JNV_JOBS=4 FAKE_B2_RC=3
  rc3=$?
  cp "$W/log" "$W/log.asked3"
  suite again "$W/out4" JNV_JOBS=4 JNV_SUITE_RERUN=1 FAKE_B1_EMPTY=1 FAKE_B1_RC=3 FAKE_B2_RC=4
  rc4=$?
  chk "RERUN (13) on a runner a run alone that B asked for and that fails runs once more right away in itself (the section's own command never sees JNV_SECTION_AGAIN), that run decides, and the summary names it FLAKY (rc $rc)" \
    eval '[ "$rc" = 0 ] && has "$W/out" "run_all: B is run again: it failed alone (rc=3)" && has "$W/out" "B third run" && has "$W/out" "✓ B" \
      && grep -q "^end B#3 " "$W/log.asked" && grep -qx "againenv B#2 unset" "$W/log.asked" && has "$W/out" "RESULTS: 5 passed, 0 failed" \
      && [ "$(sed -n "/^RESULTS: /,\$p" "$W/out" | grep -E "^    (FAIL|FLAKY): " | tr "\n" "|")" = "    FLAKY: B failed and passed when run again|" ]'
  chk "RERUN (14) when that run fails again B fails with its status and the summary names it FAIL (rc $rc2)" \
    eval '[ "$rc2" = 1 ] && has "$W/out2" "✗ B (rc=4)" && has "$W/out2" "RESULTS: 4 passed, 1 failed" \
      && [ "$(sed -n "/^RESULTS: /,\$p" "$W/out2" | grep -E "^    (FAIL|FLAKY): " | tr "\n" "|")" = "    FAIL: B (rc=4)|    FAIL: B failed and again when run again|" ]'
  chk "RERUN (15) off a runner the run alone decides as it ends, never run once more; nor is a run alone after a failure beside the others (rc $rc3 $rc4)" \
    eval '[ "$rc3" = 1 ] && has "$W/out3" "✗ B (rc=3)" && lacks "$W/out3" "it failed alone" \
      && ! grep -q "^start B#3 " "$W/log.asked3" && [ "$rc4" = 1 ] && ! grep -q "^start B#3 " "$W/log" \
      && lacks "$W/out4" "it failed alone"'
}
# rr_off: the same failure with no JNV_SUITE_RERUN (off a runner) or one that is not 1: B is never run again; with
# JNV_JOBS=1 on a runner it runs once more right away (the macOS runner's one at a time)
rr_off() {
  local rc rc0 rc1 rc2
  suite again "$W/out" JNV_JOBS=4 FAKE_B1_EMPTY=1 FAKE_B1_RC=3
  rc=$?
  cp "$W/log" "$W/log.off"
  suite again "$W/out0" JNV_JOBS=4 JNV_SUITE_RERUN=true FAKE_B1_EMPTY=1 FAKE_B1_RC=3
  rc0=$?
  cp "$W/log" "$W/log.off0"
  suite again "$W/out1" JNV_JOBS=1 JNV_SUITE_RERUN=1 FAKE_B1_EMPTY=1 FAKE_B1_RC=3
  rc1=$?
  cp "$W/log" "$W/log.one"
  suite again "$W/out2" JNV_JOBS=1 JNV_SUITE_RERUN=1 FAKE_B1_EMPTY=1 FAKE_B1_RC=3 FAKE_B2_RC=4
  rc2=$?
  chk "RERUN (6) off a runner (no JNV_SUITE_RERUN, or one that is not 1) a section that fails is not run again: it fails as it ended, with no FLAKY or second FAIL line (rc $rc $rc0)" \
    eval 'for o in out out0; do { has "$W/$o" "✗ B (rc=3)" && lacks "$W/$o" "is run again alone" && lacks "$W/$o" "failed beside other sections" \
        && has "$W/$o" "RESULTS: 4 passed, 1 failed"; } || exit 1; done; [ "$rc" = 1 ] && [ "$rc0" = 1 ] \
      && ! grep -q "^start B#2 " "$W/log.off" && ! grep -q "^start B#2 " "$W/log.off0"'
  chk "RERUN (7) JNV_JOBS=1 with JNV_SUITE_RERUN=1 (the macOS runner): B that failed runs once more right away, that run decides, and the summary names it FLAKY (rc $rc1)" \
    eval '[ "$rc1" = 0 ] && has "$W/out1" "run_all: B is run again: it failed (rc=3)" && has "$W/out1" "✓ B" \
      && grep -q "^start B#2 " "$W/log.one" && has "$W/out1" "RESULTS: 5 passed, 0 failed" \
      && [ "$(sed -n "/^RESULTS: /,\$p" "$W/out1" | grep -cE "^    FLAKY: B failed and passed when run again$")" = 1 ]'
  chk "RERUN (7b) JNV_JOBS=1 with JNV_SUITE_RERUN=1: B that fails again fails with the second run's status, and the summary names it FAIL (rc $rc2)" \
    eval '[ "$rc2" = 1 ] && has "$W/out2" "✗ B (rc=4)" && has "$W/out2" "RESULTS: 4 passed, 1 failed" \
      && [ "$(sed -n "/^RESULTS: /,\$p" "$W/out2" | grep -cE "^    FAIL: B failed and again when run again$")" = 1 ]'
}
# rr_hygiene: B's first run fails and leaves a process behind; its run alone passes
rr_hygiene() {
  local rc orphan
  : > "$W/log.orphan"
  suite again "$W/out" JNV_JOBS=4 JNV_SUITE_RERUN=1 FAKE_B1_EMPTY=1 FAKE_B1_RC=3 FAKE_B1_LEAK=1
  rc=$?
  orphan="$(cat "$W/log.orphan" 2>/dev/null)"
  chk "RERUN (8) the leftover check is never run again: B passes alone and is FLAKY, its first run's leftover fails the run hygiene as B (first run), which runs once and is no FLAKY section (rc $rc)" \
    eval '[ "$rc" = 1 ] && has "$W/out" "✓ B" && has "$W/out" "    FLAKY: B failed beside other sections and passed alone" \
      && grep -qx "B (first run):" "$W/out" && [ -n "$orphan" ] && grep -q "^$orphan$(printf "\t")" "$W/out" && gone_pid "$orphan" \
      && [ "$(grep -c "^✗ no leftover processes (rc=1)$" "$W/out")" = 1 ] && lacks "$W/out" "no leftover processes failed beside" \
      && [ "$(grep -c "is run again alone" "$W/out")" = 1 ]'
}
# rr_split: B and both blocks of the split section E fail beside the others and pass alone
rr_split() {
  local rc
  suite again2 "$W/out" JNV_JOBS=4 JNV_SUITE_RERUN=1 FAKE_HOLD_OTHERS=1 FAKE_B1_EMPTY=1 FAKE_B1_RC=3
  rc=$?
  chk "RERUN (9) the failed runs (B and both blocks of E) run again one at a time, none beside another run, each block saying so with its block; one FLAKY line a section, in print order (rc $rc)" \
    eval '[ "$rc" = 0 ] && alone_after "$W/log" && [ "$(grep "^start .*#2 " "$W/log" | awk "{ print \$2 }" | tr "\n" " ")" = "B#2 E[1/2]#2 E[2/2]#2 " ] \
      && has "$W/out" "run_all: E [1/2] is run again alone: it failed beside other sections (rc=3)" \
      && has "$W/out" "run_all: E [2/2] is run again alone: it failed beside other sections (rc=3)" \
      && [ "$(grep -E "^    FLAKY: " "$W/out" | tr "\n" "|")" = "    FLAKY: B failed beside other sections and passed alone|    FLAKY: E failed beside other sections and passed alone|" ] \
      && has "$W/out" "RESULTS: 5 passed, 0 failed"'
}
# rr_wait: an INT while B's failed run waits for its run alone (D, the shortest, waits for a slot: its start mark is the
# sign that B's first run was taken as ended; A and C stay until the stop)
rr_wait() {
  local sp rc n left alive
  : > "$W/log"
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN -u JNV_SECTION_QUIET \
    -u JUPYNVIM_TEST_KERNEL_PYTHON -u JUPYNVIM_TEST_TS_SITE -u JNV_SEED_LINK \
    FAKE_REPO="$REPO" FAKE_SELF="$SUITE_PATH" FAKE_SET=again FAKE_LOG="$W/log" JNV_JOBS=3 FAKE_STOPMARK=1 \
    JNV_SUITE_RERUN=1 FAKE_B1_EMPTY=1 FAKE_B1_RC=3 FAKE_HOLD_FILE="$W/hold.never" \
    perl -e 'setpgrp(0, 0) or exit 126; $SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or exit 127' \
    "$BASH" "$SUITE_PATH" > "$W/sig.wait" 2>&1 < /dev/null &
  sp=$!
  deadline_start "$sp"
  n=0
  until grep -q '^start D ' "$W/log" || ! kill -0 "$sp" 2> /dev/null || [ "$n" -ge 600 ]; do sleep 0.1; n=$((n + 1)); done
  kill -INT "$sp" 2> /dev/null
  wait "$sp"
  rc=$?
  deadline_end "the fake suite 'again' (RERUN, INT while B waits)"
  chk "RERUN (10) an INT while B's failed run waits for its run alone: the suite exits 130, B's second run never starts, and the stop names B as one that failed beside other sections, with its first run's last lines (rc $rc)" \
    eval '[ "$rc" = 130 ] && grep -q "^end B#1 " "$W/log" && grep -q "^start D " "$W/log" && ! grep -q "^start B#2 " "$W/log" \
      && grep -qx "run_all: B had failed beside other sections and was not run again alone; the last lines of its first run:" "$W/sig.wait" \
      && grep -qx "    B first run" "$W/sig.wait" && ! grep -qF "run_all: B was stopped" "$W/sig.wait"'
  start_left
  chk "RERUN (10) and no run dir is left, nor a process of one${left:+ (left:$left)}${alive:+ (still running:$alive)}" \
    eval '[ -z "$left" ] && [ -z "$alive" ] && grep -q "^start A " "$W/log"'
}
# RERUN (12): the lines a step wrote to JNV_STEP_RERUNS (a runner's web engine and cargo test run their own failed
# parts again alone) are in the summary, before the FLAKY and FAIL lines of the sections
rr_step() {
  local rc
  printf '%s\n' "FLAKY: web engine case chrome::e18_x failed beside other cases and passed alone" > "$W/steps"
  suite again "$W/out" JNV_JOBS=4 JNV_SUITE_RERUN=1 JNV_STEP_RERUNS="$W/steps" FAKE_HOLD_OTHERS=1 FAKE_B1_EMPTY=1 FAKE_B1_RC=3
  rc=$?
  chk "RERUN (12) a step's FLAKY line from JNV_STEP_RERUNS is in the summary, before the sections' (rc $rc)" \
    eval '[ "$rc" = 0 ] && [ "$(sed -n "/^RESULTS: /,\$p" "$W/out" | grep -E "^    FLAKY: " | tr "\n" "|")" = "    FLAKY: web engine case chrome::e18_x failed beside other cases and passed alone|    FLAKY: B failed beside other sections and passed alone|" ]'
}
CASE_RUNS=""
case_bg RRFLAKY rr_flaky
case_bg RRSTEP rr_step
case_bg RRFAIL rr_fail
case_bg RRASKED rr_asked
case_bg RROFF rr_off
case_bg RRHYG rr_hygiene
case_bg RRSPLIT rr_split
case_bg RRWAIT rr_wait
CASE_RUNS_B15="$CASE_RUNS"

# ── B12's cases (started after B7's: see below) ────────
# tests/run_concurrent.sh takes the suite of a copy as ended on proof, as the section runner does: the status the copy's shell
# wrote as its last act (JNV_EXIT_STATUS), else its pid gone (a second look at the file, then the wait), else its pid proven
# not to be the runner's child. The tree is a fake one in the case's dir: the real run_concurrent.sh and tests/lib/suite, and a
# tests/run_all.sh that sources the tree's test_env.sh, prints a RESULTS line and exits with the status FAKE_RC1 or FAKE_RC2
# gives its copy (copy 1 KILLs its own shell with FAKE_KILL1: it writes no status). A BASH_ENV file is read by every bash the
# runner starts unless its first line unsets the variable: then the runner alone takes the wait or the pid test it wraps.
b12_tree() {
  mkdir -p "$W/tree/tests/lib/suite"
  cp "$REPO/tests/run_concurrent.sh" "$W/tree/tests/run_concurrent.sh"
  find "$REPO/tests/lib/suite" -maxdepth 1 -type f -exec cp {} "$W/tree/tests/lib/suite/" \;
  cat > "$W/tree/tests/run_all.sh" <<'FAKEALL'
#!/usr/bin/env bash
set -u
source "$(dirname "$0")/lib/suite/test_env.sh"
echo "fake suite in $(basename "$PWD")"
case "$(basename "$PWD")" in
  copy1) [ -z "${FAKE_KILL1:-}" ] || kill -KILL $$; rc="${FAKE_RC1:-0}" ;;
  *) rc="${FAKE_RC2:-0}" ;;
esac
echo "RESULTS: 1 passed, $([ "$rc" = 0 ] && echo 0 || echo 1) failed"
exit "$rc"
FAKEALL
}
# b12_run OUT [NAME=VALUE...]: tests/run_concurrent.sh 2 of the fake tree, as a suite of its own (the run variables dropped)
b12_run() {
  local out="$1"
  shift
  bounded "$out" "run_concurrent.sh on the fake tree" \
    env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN "$@" \
    "${SUITE_BASH:-$BASH}" "$W/tree/tests/run_concurrent.sh" 2
}
# b12_lost: bash lost copy 1's status (the wait answers 127, after reaping it)
b12_lost() {
  local rc
  b12_tree
  printf '%s\n' 'unset BASH_ENV' 'wait() {' '  if [ "${1:-}" = "${PIDS[1]:-x}" ]; then builtin wait "$1"; return 127; fi' \
    '  builtin wait "$@"' '}' > "$W/lostwait.sh"
  b12_run "$W/out" "BASH_ENV=$W/lostwait.sh"
  rc=$?
  chk "RCONC: copy 1's status, lost by bash (the wait answers 127), is read from the file its suite wrote: both copies pass (rc $rc)" \
    eval '[ "$rc" = 0 ] && grep -q "^copy1: rc=0 " "$W/out" && grep -q "^copy2: rc=0 " "$W/out" \
      && grep -q "^run_concurrent: every copy passed" "$W/out"'
}
# b12_rc: copy 2's suite exits 3 (no BASH_ENV file)
b12_rc() {
  local rc
  b12_tree
  b12_run "$W/out" FAKE_RC2=3
  rc=$?
  chk "RCONC: a copy whose suite exits 3 fails with 3, the other passes, and the runner exits 1 (rc $rc)" \
    eval '[ "$rc" = 1 ] && grep -q "^copy1: rc=0 " "$W/out" && grep -q "^copy2: rc=3 " "$W/out" \
      && grep -q "^run_concurrent: not every copy passed" "$W/out"'
}
# b12_held: copy 1 KILLs its own shell (no status file) and its pid keeps answering the pid test, as a pid held by something else
b12_held() {
  local el rc
  DEADLINE="$(jnv_mf_scale 40)"
  b12_tree
  printf '%s\n' 'unset BASH_ENV' 'kill() {' '  if [ "$#" = 2 ] && [ "$1" = -0 ] && [ "$2" = "${PIDS[1]:-x}" ]; then return 0; fi' \
    '  builtin kill "$@"' '}' > "$W/heldpid.sh"
  b12_run "$W/out" "BASH_ENV=$W/heldpid.sh" FAKE_KILL1=1
  rc=$?
  # (the seconds in the runner's line are the copy's own, from its start to its end: the copying before it is not in them)
  el="$(sed -n 's/^copy1: rc=137 \([0-9]*\)s .*/\1/p' "$W/out")"
  chk "RCONC: a copy whose pid answers the pid test after it ended, with no status written, is ended by the parent check: copy 1 fails with 137, within 20 s of its start (${el:-none} s, rc $rc)" \
    eval '[ "$rc" = 1 ] && [ -n "$el" ] && [ "$el" -le 20 ] && grep -q "^copy2: rc=0 " "$W/out"'
}
CASE_RUNS="$CASE_RUNS_B7"

# ── B5 a split section ──────────────────────────────────
echo "B5 a section split into blocks"
# (started with a JNV_SHARD of its own, as from a shell where one block of
# a screen test was run by hand: no section may take it, see below)
suite shard "$W/shard3" JNV_JOBS=3 JNV_SHARD=1/2
rc5=$?
block_lines() { grep -E '^(S line|T block|✓|✗)' "$1" | tr '\n' '|'; }
want5='✓ P|S line 0 block 1/3|S line 0 block 2/3|S line 0 block 3/3|✓ S|T block 1/3|T block 2/3|T block 3/3|✗ T (rc=4)|✗ no leftover processes (rc=1)|'
chk "each block a run, printed in block order as one section; a failed block fails it (rc $rc5)" \
  eval '[ "$(block_lines "$W/shard3")" = "$want5" ] && [ "$rc5" = 2 ]'
# Each block's run has a leftover check of its own, which reaches the
# verdict: the leak block 2 of T recorded in its run, under that block's
# label (T's blocks are the last three of the seven runs, so a hygiene that
# went by sections, not runs, would never get to them; one that reported
# only the first or only the last block of a split section, or one block's
# record for every block, would miss it or show it more than once). That
# check is the only one of this suite that fails, in neither the last run
# nor the first block of its section, so a verdict taken from another run
# (the last run's, or the first block's for every block) misses it, and
# the check above, which wants "no leftover processes" failed, fails.
chk "the leftover check of every block's run reaches the verdict, under its section's name" \
  block_leak T 3 "$W/shard3"
chk "a JNV_SHARD in the suite's environment reaches no section (the unsplit P runs whole)" \
  grep -qx "P line 0" "$W/shard3"
suite shard "$W/shard1" JNV_JOBS=1
want1='✓ P|S line 0|✓ S|T block none|✓ T|✓ no leftover processes|'
chk "one at a time, a split section runs whole, in one run" eval '[ "$(block_lines "$W/shard1")" = "$want1" ]'

# ── B6 the leftover check of every run ─────────────────
echo "B6 a leftover check in every section's run"
suite leak "$W/leak" JNV_JOBS=3
rc6=$?
orphan="$(cat "$W/log.orphan" 2>/dev/null)"
k_root="$(awk '$1 == "start" && $2 == "K" { print $4 }' "$W/log")"
chk "the section that left a process passes, the hygiene fails (rc $rc6)" \
  eval 'has "$W/leak" "✓ L" && has "$W/leak" "✗ no leftover processes (rc=1)" && [ "$rc6" = 2 ]'
# (the name on a line of its own: "L:" alone is in "FAIL: K (rc=137)")
chk "the hygiene names that section and the process" \
  eval 'grep -qx "L:" "$W/leak" && [ -n "$orphan" ] && grep -q "^$orphan$(printf "\\t")" "$W/leak"'
chk "and that process was stopped" gone_pid "$orphan"
chk "a leak recorded in a section's run (its leaks file) is reported under its name" \
  eval 'has "$W/leak" "✓ R" && leak_under R'
chk "a section that killed its own run fails, and the hygiene says it never got to its check" \
  eval 'has "$W/leak" "✗ K (rc=137)" && has "$W/leak" "K: its run ended before its leftover check (rc=137)"'
# A run that never got to its leftover check fails the verdict by itself,
# also when its section passed: in both default runs (B3), G's command
# `exec true` ended its run's shell with status 0 before its check
# (jnv_sec_child evals the command in that shell), and nothing else of
# those suites fails the hygiene. G is the last run of the plain default
# run and neither the first nor the last of the one with one CPU, so a
# hygiene that fails the verdict for such a run only by where that run is
# (only the last, only the first or the last, only one in between) fails
# this check. (In the runs above L's and R's failed checks fail the verdict
# by themselves, so they cannot show it.)
hygiene_of() { sed -n '/^── hygiene ─$/,/ no leftover processes/p' "$1"; }
# gone_in OUT RC: OUT's suite passed G, named its run in the hygiene and
# nothing else, and failed the verdict for it alone (RC 1)
gone_in() {
  [ "$2" = 1 ] && grep -qx "✓ G" "$1" \
    && [ "$(hygiene_of "$1")" = "$(printf '%s\n' "── hygiene ─" \
      "G: its run ended before its leftover check (rc=0)" "" "✗ no leftover processes (rc=1)")" ]
}
gone_alone() { gone_in "$B3_CONCD" "$rc3d" && gone_in "$B3_CONCD1" "$rc3d1"; }
if ! chk "a run that never got to its check fails the verdict by itself, also when its section passed (rc $rc3d, $rc3d1)" \
  gone_alone; then
  echo "    last run (default):"; hygiene_of "$B3_CONCD" | sed 's/^/      /'
  echo "    run 4 of 7 (one CPU):"; hygiene_of "$B3_CONCD1" | sed 's/^/      /'
fi
# One at a time, every section run's leftover check reaches the verdict as
# well: the process L left (named, with its pid, and stopped), R's leaks
# record, and K, which never got to its check. (The orphan file is emptied
# first: it still names the orphan of the run above.)
: > "$W/log.orphan"
suite leak "$W/leak1" JNV_JOBS=1
rc6s=$?
orphan1="$(cat "$W/log.orphan" 2>/dev/null)"
j1_hygiene() {
  [ "$rc6s" = 2 ] && has "$W/leak1" "✗ no leftover processes (rc=1)" && grep -qx "L:" "$W/leak1" \
    && [ -n "$orphan1" ] && grep -q "^$orphan1$(printf '\t')" "$W/leak1" && gone_pid "$orphan1" \
    && leak_under R "$W/leak1" && has "$W/leak1" "K: its run ended before its leftover check (rc=137)"
}
chk "JNV_JOBS=1: every section run's leftover check reaches the verdict too (rc $rc6s)" j1_hygiene
# By hand (--section NAME, no record): the run's leftover check is printed,
# it fails the section although the section itself passed, and the process
# is stopped. (The orphan file is emptied first: it still names the orphan
# of the run above.)
by_hand() {
  local rc pid
  : > "$W/log.orphan"
  SUITE_SECTION=L suite leak "$W/hand"
  rc=$?
  pid="$(cat "$W/log.orphan" 2>/dev/null)"
  [ "$rc" = 1 ] && has "$W/hand" "leftover check of this run: FAILED" && [ -n "$pid" ] \
    && grep -q "^$pid$(printf '\t')" "$W/hand" && gone_pid "$pid"
}
chk "by hand, --section L prints its run's leftover check, which fails it (rc 1), and stops the process" by_hand

# ── B7 a signal stops every section run ─────────────────
echo "B7 TERM, INT or HUP stops every section run"
if [ "$B7_NO32" = 1 ]; then
  echo "  -- no bash 3.2 here (/bin/bash is not version 3)"
fi
chk "the gaps a stop is judged by keep their point and their fractions in a locale with a decimal comma" gaps_keep_their_point
# proof_fault LOG FROM TO WANT [WAIT]: stop_proof does not hold for LOG, and its
# fault names WANT
proof_fault() {
  local out
  if out="$(stop_proof "$1" "$2" "$3" "${5:-}")"; then echo "    stop_proof held: $out"; return 1; fi
  case "$out" in *"$4"*) return 0 ;; esac
  echo "    stop_proof said: $out (wanted a fault naming '$4')"
  return 1
}
# proof_units: stop_proof on logs of stops whose every step is known: a calm tail
# holds, and each of its faults (a sleep nothing announced, a poll past the
# deadline of its wait, no wait that ended with all of the runs gone, a ps
# nothing announced, a KILL after a wait nothing cut short) is found
proof_units() {
  local d="$W/proof"
  mkdir -p "$d"
  printf '%s\n' 'stoptrace roots 10' 'stoptrace poll roots 10' 'prog sleep' 'stoptrace waitend roots all 10' \
    'stoptrace tail 10' 'prog perl' 'prog ps' 'stoptrace end 10' > "$d/calm"
  chk "stop_proof: a calm tail (the sleep of the last poll, then perl and ps, each announced) holds" proof_ok "$d/calm" tail end
  printf '%s\n' 'stoptrace roots 10' 'stoptrace poll roots 10' 'prog sleep' 'stoptrace waitend roots all 10' \
    'prog sleep' 'stoptrace tail 10' 'prog perl' 'prog ps' 'stoptrace end 22' > "$d/sleep"
  chk "stop_proof: a sleep after the last wait that nothing announced is a fault" proof_fault "$d/sleep" tail end "sleep was started"
  printf '%s\n' 'stoptrace term 10' 'stoptrace poll snap 10' 'prog sleep' 'stoptrace poll snap 15' 'prog sleep' \
    'stoptrace waitend snap deadline 16' 'stoptrace kill 16' > "$d/late"
  chk "stop_proof: a poll of the 3 s wait at 15 s, after the term at 10 s, is a fault" proof_fault "$d/late" term kill "poll snap at 15" snap
  printf '%s\n' 'stoptrace term 10' 'stoptrace poll snap 10' 'prog sleep' 'stoptrace poll snap 14' 'prog sleep' \
    'stoptrace waitend snap deadline 14' 'stoptrace kill 14' > "$d/tick"
  chk "stop_proof: a poll of the 3 s wait at 14 s, after the term at 10 s (the wait read SECONDS a tick after the term's line), holds" proof_ok "$d/tick" term kill snap
  printf '%s\n' 'stoptrace term 10' 'stoptrace poll snap 10' 'prog sleep' 'stoptrace waitend snap deadline 14' \
    'stoptrace list running 14' 'prog ps' 'stoptrace list killtree 14' 'prog ps' 'prog awk' 'stoptrace kill 18' > "$d/slowkill"
  chk "stop_proof: a KILL 8 s after the term, every poll within 3 s of it and every program announced, holds" proof_ok "$d/slowkill" term kill snap
  printf '%s\n' 'stoptrace roots 10' 'stoptrace poll roots 10' 'prog sleep' 'stoptrace waitend roots deadline 41' \
    'stoptrace tail 41' 'prog perl' 'prog ps' 'stoptrace end 41' > "$d/nowait"
  chk "stop_proof: no wait for the runs that ended with all of them gone is a fault" proof_fault "$d/nowait" tail end "no waitend roots all"
  printf '%s\n' 'stoptrace term 10' 'stoptrace poll snap 10' 'prog sleep' 'prog ps' 'stoptrace waitend snap deadline 14' \
    'stoptrace kill 14' > "$d/ps"
  chk "stop_proof: a ps with no listing announced before it is a fault" proof_fault "$d/ps" term kill "ps was started" snap
  printf '%s\n' 'stoptrace term 10' 'stoptrace poll snap 10' 'prog sleep' 'stoptrace waitend snap all 10' \
    'stoptrace kill 10' > "$d/all"
  chk "stop_proof: a KILL after a wait that ended with every process gone, not at its deadline, is a fault" proof_fault "$d/all" term kill "no waitend snap deadline or signal" snap
  listing_units() {
    local k progs
    for k in "tree:ps awk" "forest:ps awk" "killtree:ps awk" "starts:ps tr awk" "running:ps" "groups:ps"; do
      progs="${k#*:}"
      { echo "stoptrace term 10"; echo "stoptrace list ${k%%:*} 10"; for p in $progs; do echo "prog $p"; done; echo "stoptrace kill 10"; } > "$d/list.${k%%:*}"
      stop_proof "$d/list.${k%%:*}" term kill > /dev/null || { echo "    the listing ${k%%:*} does not announce $progs"; return 1; }
      { echo "stoptrace term 10"; echo "stoptrace list ${k%%:*} 10"; for p in $progs; do echo "prog $p"; done; echo "prog grep"; echo "stoptrace kill 10"; } > "$d/list2.${k%%:*}"
      ! stop_proof "$d/list2.${k%%:*}" term kill > /dev/null || { echo "    the listing ${k%%:*} announces a grep"; return 1; }
    done
  }
  chk "stop_proof: each listing of the stop announces its own programs (tree, forest and killtree a ps and an awk; starts a ps, a tr and an awk; running and groups a ps) and no more" listing_units
}
proof_units
# tail_calm_units: tail_calm on the logs of known stops: a calm tail is its two programs, one that found a
# leftover or sent a KILL after the last wait, or had no such wait, is not calm
tail_calm_units() {
  local d="$W/calm" a b c e
  mkdir -p "$d"
  printf '%s\n' 'stoptrace waitend roots all 10' 'stoptrace tail 10' 'prog ps' 'prog perl' 'stoptrace end 10' > "$d/a"
  printf '%s\n' 'stoptrace waitend roots all 10' 'stoptrace tail 10' 'prog perl' 'prog ps' 'stoptrace leftover 10' 'prog sleep' 'stoptrace end 10' > "$d/b"
  printf '%s\n' 'stoptrace waitend roots all 10' 'stoptrace tail 10' 'prog perl' 'prog ps' 'stoptrace kill 10' 'stoptrace end 10' > "$d/c"
  printf '%s\n' 'stoptrace waitend roots deadline 10' 'stoptrace tail 10' 'prog perl' 'stoptrace end 10' > "$d/e"
  a="$(tail_calm "$d/a")"; b="$(tail_calm "$d/b")"; c="$(tail_calm "$d/c")"; e="$(tail_calm "$d/e")"
  [ "$a" = "perl ps" ] && [ "$b" = notcalm ] && [ "$c" = notcalm ] && [ "$e" = notcalm ] && return 0
  echo "    calm: '$a'; leftover: '$b'; kill: '$c'; no wait that ended with all gone: '$e'"
  return 1
}
chk "tail_calm: the programs of a calm tail, sorted; a tail with a leftover or a KILL, or none that ended with all gone, is not calm" tail_calm_units
# evidence_units: case_evidence lists the files of the retry dirs too
evidence_units() {
  local d="$W/evid" out
  mkdir -p "$d/try2"
  echo a > "$d/log"
  echo b > "$d/try2/log"
  out="$( W="$d"; case_evidence )"
  case "$out" in *"evidence: log ("*) ;; *) echo "    no evidence of log"; return 1 ;; esac
  case "$out" in *"evidence: try2/log ("*) return 0 ;; esac
  echo "    no evidence of try2/log"
  return 1
}
chk "case_evidence: the files of the retry dirs of a case are listed with the case's own" evidence_units
# verdict_units: the verdicts of the cases, on a stop and a KILL whose every step is known
# (W is a dir of this check): 12 s after the last wait with every program announced is the
# host's, with one sleep nothing announced it is not, with no end mark it is no verdict;
# a KILL 19 s after the TERM with every program announced is the host's, one under the 2 s
# floor is not whatever the proof says
verdict_units() {
  local d="$W/verdict" got want bad=""
  mkdir -p "$d"
  mkdir -p "$d/a" "$d/b" "$d/c" "$d/e" "$d/f"
  printf '%s\n' 'stoptrace roots 10' 'stoptrace poll roots 10' 'prog sleep' 'stoptrace waitend roots all 10' \
    'stoptrace tail 10' 'prog perl' 'prog ps' 'stoptrace end 22' 'stopdone suite 1730000012.000 r' > "$d/a/log"
  printf '%s\n' 'gone child G 101 1730000000.000' > "$d/a/gone"
  printf '%s\n' 'stoptrace roots 10' 'stoptrace poll roots 10' 'prog sleep' 'stoptrace waitend roots all 10' 'prog sleep' \
    'stoptrace tail 10' 'prog perl' 'prog ps' 'stoptrace end 22' 'stopdone suite 1730000012.000 r' > "$d/b/log"
  cp "$d/a/gone" "$d/b/gone"
  grep -v '^stopdone' "$d/a/log" > "$d/c/log"
  cp "$d/a/gone" "$d/c/gone"
  printf '%s\n' 'termseen H 1730000000.000' 'stoptrace term 10' 'stoptrace poll snap 10' 'prog sleep' 'stoptrace waitend snap deadline 14' \
    'stoptrace list running 14' 'prog ps' 'stoptrace list killtree 14' 'prog ps' 'prog awk' 'stoptrace kill 18' > "$d/e/log"
  printf '%s\n' 'gone child H 102 1730000019.000' > "$d/e/gone"
  cp "$d/e/log" "$d/f/log"
  printf '%s\n' 'gone child H 102 1730000001.000' > "$d/f/gone"
  got="$( W="$d/a"; stop_gap_verdict; echo "$JG_OK"
          W="$d/b"; stop_gap_verdict; echo "$JG_OK"
          W="$d/c"; stop_gap_verdict; echo "$JG_OK"
          W="$d/e"; kill_gap_verdict H term snap 2; echo "$JG_OK"
          W="$d/f"; kill_gap_verdict H term snap 2; echo "$JG_OK" )"
  want="0
1
1
0
1"
  [ "$got" = "$want" ] && return 0
  echo "    verdicts (stop 12 s proven, stop 12 s with a sleep, stop with no end mark, KILL 19 s proven, KILL 1 s): $(echo $got) (wanted 0 1 1 0 1)"
  return 1
}
chk "the verdicts: a missed bound is the host's only with the proof (stop and KILL), a KILL under its floor never, no end mark no verdict" verdict_units
# stamp_units: stop_gap on a mark with - for its time reads the time watch.pl stamped on it, and
# is none when nothing stamped it (never 0)
stamp_units() {
  local d="$W/stamps" a b
  mkdir -p "$d/a" "$d/b"
  printf '%s\n' 'stopdone suite - r' > "$d/a/log"
  printf '%s\n' 'gone child G 101 1730000000.000' 'stamp stopdone suite 1730000004.500' > "$d/a/gone"
  cp "$d/a/log" "$d/b/log"
  printf '%s\n' 'gone child G 101 1730000000.000' > "$d/b/gone"
  a="$( W="$d/a"; stop_gap )"
  b="$( W="$d/b"; stop_gap )"
  [ "$a" = 4.5 ] && [ "$b" = none ] && return 0
  echo "    with a stamp: '$a' (wanted 4.5); without: '$b' (wanted none)"
  return 1
}
chk "stamps: stop_gap reads the time watch.pl stamped on a mark that has - for its time, and finds none where nothing did" stamp_units
# second_late_units: why an attempt of a second-signal case is not valid
second_late_units() {
  local d="$W/secondlate" a b c e f g
  mkdir -p "$d"
  printf '%s\n' 'stoptrace poll snap 10' 'sending HUP 11 12' 'sent HUP 2' 'stoptrace waitend snap signal 10' > "$d/ok"
  printf '%s\n' 'stoptrace poll snap 10' 'stoptrace waitend snap deadline 13' 'sending HUP 11 12' 'sent HUP 2' > "$d/late"
  printf '%s\n' 'stoptrace poll snap 10' 'stoptrace waitend snap deadline 13' > "$d/none"
  # (race: the stop wrote the end of its wait before the sender wrote "sent";
  # held: the host held the sender between its two lines, past the wait;
  # deaf: a stop that got the signal in its wait and did not end it)
  printf '%s\n' 'stoptrace poll snap 10' 'sending HUP 11 12' 'stoptrace waitend snap signal 10' 'sent HUP 2' > "$d/race"
  printf '%s\n' 'stoptrace poll snap 10' 'sending HUP 11 12' 'stoptrace waitend snap deadline 13' 'sent HUP 2' > "$d/held"
  printf '%s\n' 'stoptrace poll snap 10' 'sending HUP 11 12' 'sent HUP 2' 'stoptrace waitend snap deadline 13' > "$d/deaf"
  a="$(second_late "$d/ok")"; b="$(second_late "$d/late")"; c="$(second_late "$d/none")"
  e="$(second_late "$d/race")"; f="$(second_late "$d/held")"; g="$(second_late "$d/deaf")"
  [ -z "$a" ] && [ "$b" = "the second signal came after the stop's wait ended" ] && [ "$c" = "the second signal was never sent" ] \
    && [ -z "$e" ] && [ "$f" = "the second signal came after the stop's wait ended" ] && [ -z "$g" ] && return 0
  echo "    valid: '$a'; late: '$b'; never sent: '$c'; the wait ended by the signal before the sender said sent: '$e'; the sender held between its two lines: '$f'; a stop that did not hear it: '$g'"
  return 1
}
chk "a second signal is a valid attempt when the stop's wait ended by it or it was delivered before that wait's end, and not when it came after or was never sent" second_late_units
# keep_units: SECSPEC_KEEP_DIR makes a stop case keep its log and marks
keep_units() {
  local d="$W/keepcase"
  mkdir -p "$d/w"
  echo log > "$d/w/log"; echo gone > "$d/w/gone"
  ( W="$d/w"; CASE_TAG=K; keep_case )
  [ ! -e "$d/keep" ] || { echo "    kept without SECSPEC_KEEP_DIR"; return 1; }
  ( W="$d/w"; CASE_TAG=K; SECSPEC_KEEP_DIR="$d/keep"; keep_case )
  [ "$(cat "$d/keep/K.log" 2>/dev/null)" = log ] && [ "$(cat "$d/keep/K.gone" 2>/dev/null)" = gone ]
}
chk "SECSPEC_KEEP_DIR: a stop case keeps its log and the marks of its watcher there, and keeps nothing without it" keep_units
# tail_froze_nothing: the tail of a stop that froze nothing (no group recorded) takes no listing: it starts
# the one perl, which prints the report
tail_froze_nothing() {
  local t="$W/tailnone" prog real calls
  mkdir -p "$t/cnt"
  for prog in perl ps awk tr; do
    real="$(command -v "$prog")"
    printf '#!/bin/sh\necho %s >> "$CNT_FILE"\nexec %s "$@"\n' "$prog" "$real" > "$t/cnt/$prog"
    chmod 755 "$t/cnt/$prog"
  done
  : > "$t/calls"
  printf 'a line\nlast line\n' > "$t/0.out"
  ( export PATH="$t/cnt:$PATH" CNT_FILE="$t/calls"
    source "$REPO/tests/lib/suite/sections.sh"
    _JS_DIR="$t"; _JJ_N=1; _JS_NAME[0]=run; _JJ_SEC[0]=0; _JJ_SHARD[0]=""; _JJ_STATE[0]=1
    _JS_GRP=""
    _jnv_sec_tail 99999 > "$t/out" 2>&1 )
  calls="$(tr '\n' ' ' < "$t/calls")"
  [ "$calls" = "perl " ] && grep -qx '    last line' "$t/out" && return 0
  echo "    programs started: '$calls' (wanted perl alone); output: $(tr '\n' '|' < "$t/out")"
  return 1
}
chk "the tail of a stop that froze nothing starts one perl, which prints the report, and takes no listing" tail_froze_nothing
# mark_nofork: where the bash has no EPOCHREALTIME (3.2; on a newer one it is unset
# here), the mark of a case that gives FAKE_STAMPS starts no program and writes
# "-" for its time, and one that does not still has the time of a perl (what
# overlap, sequential and printed_early read). A perl first on PATH counts its starts.
mark_nofork() {
  local t="$W/marknf" b=/bin/bash real nstamp nplain tstamp tplain
  [ -x "$b" ] || b="$BASH"
  mkdir -p "$t/countperl"
  real="$(command -v perl)"
  printf '#!/bin/sh\necho x >> "%s/count"\nexec %s "$@"\n' "$t" "$real" > "$t/countperl/perl"
  chmod 755 "$t/countperl/perl"
  { sed -n '/^now() /p' "$SUITE_PATH"; sed -n '/^mark() {$/,/^}$/p' "$SUITE_PATH"; } > "$t/mark.sh"
  : > "$t/count"; : > "$t/log"
  FAKE_LOG="$t/log" JNV_RUN_ROOT=r FAKE_STAMPS=1 PATH="$t/countperl:$PATH" "$b" -c 'unset EPOCHREALTIME; . "$1"; mark x y' x "$t/mark.sh"
  nstamp="$(wc -l < "$t/count" | tr -d ' ')"
  tstamp="$(awk '$1 == "x" { print $3 }' "$t/log")"
  : > "$t/count"; : > "$t/log"
  FAKE_LOG="$t/log" JNV_RUN_ROOT=r PATH="$t/countperl:$PATH" "$b" -c 'unset EPOCHREALTIME; . "$1"; mark x y' x "$t/mark.sh"
  nplain="$(wc -l < "$t/count" | tr -d ' ')"
  tplain="$(awk '$1 == "x" { print $3 }' "$t/log")"
  [ "$nstamp" = 0 ] && [ "$tstamp" = - ] && [ "$nplain" = 1 ] && case "$tplain" in [0-9]*.[0-9]*) true ;; *) false ;; esac && return 0
  echo "    with FAKE_STAMPS: $nstamp perl starts, time '$tstamp' (wanted 0 and -); without: $nplain, '$tplain' (wanted 1 and a time)"
  return 1
}
chk "a mark with FAKE_STAMPS starts no program and writes - for its time where there is no EPOCHREALTIME, and keeps the time of a perl without it" mark_nofork
self_case
immune_case
case_wait

# The run K killed was left behind: the runs made since then next to it
# swept it.
chk "the run a section killed was swept by a later run made next to it" eval '[ -n "$k_root" ] && [ ! -e "$k_root" ]'

# ── B12's cases, started here ───────────────────────────
# (the three runs of tests/run_concurrent.sh of B12 start once B7's cases are over, whose timed checks a load of their own would
# move, and run beside B8 to B10; they are printed under B12's header at the end)
CASE_RUNS=""
case_bg RCLOST b12_lost
case_bg RCFAIL b12_rc
case_bg RCHELD b12_held
CASE_RUNS_B12="$CASE_RUNS"
CASE_RUNS=""

# ── B14's cases (started with B12's) ───────────────────
# PARTSRA: tests/run_all.sh itself, read through its listings (--parts N and --list, of a part with JNV_SUITE_PART):
# never the suite. b14_ra OUT [NAME=VALUE...] -- WORDS...: run_all.sh WORDS as a program of its own (the run variables
# and a JNV_SUITE_PART of the caller dropped, NAME=VALUE given), its output in OUT, under a deadline. A listing needs no
# treesitter parsers, so its run seeds none (JUPYNVIM_TEST_TS_SITE=none: no copy of them for each of its runs).
b14_ra() {
  local out="$1" e rc
  e=()
  shift
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do e[${#e[@]}]="$1"; shift; done
  shift
  bounded "$out" "run_all.sh $*" env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_SUITE_PART \
    JUPYNVIM_TEST_TS_SITE=none ${e[@]+"${e[@]}"} "${B14_BASH:-$BASH}" "$REPO/tests/run_all.sh" "$@"
  rc=$?
  # (a run made fresh may say what it set up: a line of its own, no line of a listing)
  grep -v '^test env: ' "$out" > "$out.x"
  mv -f "$out.x" "$out"
  return "$rc"
}
# b14_names FILE: the names of a --list (its second column), one per line, in order
b14_names() { cut -f 2 "$1"; }
b14_ra_case() {
  local k bad n v out c1 c2 wn wos wns
  b14_ra "$W/parts2" -- --parts 2 > /dev/null 2>&1 || :
  b14_ra "$W/parts2b" -- --parts 2 > /dev/null 2>&1 || :
  b14_ra "$W/parts3" -- --parts 3 > /dev/null 2>&1 || :
  # the workflow's parts on each system: the parts N of each row of its suite job's matrix include list, by the row's
  # os ("ubuntu-24.04 4", "macos-15 8"), and the split into each N
  wos="$(awk '/^ *- os: / { os = $3 } /^ *parts: [0-9]+$/ { print os " " $2 }' "$REPO/.github/workflows/ci.yml" | LC_ALL=C sort -u)"
  wns="$(printf '%s\n' "$wos" | awk 'NF == 2 { print $2 }' | LC_ALL=C sort -un)"
  for wn in $wns; do b14_ra "$W/partsw$wn" -- --parts "$wn" > /dev/null 2>&1 || :; done
  b14_ra "$W/list" -- --list > /dev/null 2>&1 || :
  # every row: a part 1 to N or every, a name, a cost (- for every); every name once
  b14_rows_ok() {
    awk -F '\t' -v n="$2" '
      NF != 3 { print "    not 3 columns: " $0; bad = 1; next }
      ($1 == "every" && $3 != "-") || ($1 != "every" && ($1 !~ /^[0-9]+$/ || $1 < 1 || $1 > n || $3 !~ /^[0-9]+$/)) {
        print "    a row with no part of " n ": " $0; bad = 1 }
      seen[$2]++ { print "    twice: " $2; bad = 1 }
      { rows++ }
      END { if (rows < 2) { print "    " rows " rows"; bad = 1 }; exit bad }' "$1"
  }
  chk "PARTS (1) run_all.sh --parts 2 and --parts 3: every step and section once, each in a part 1 to N or in every part" \
    eval 'b14_rows_ok "$W/parts2" 2 && b14_rows_ok "$W/parts3" 3'
  # the whole suite: the table (--list) and the steps of the script's own shell, the build and the leftover check in every part
  b14_whole() {
    local f="$1" want
    want="$( { b14_names "$W/list"; sed -n 's/^jnv_sec_step "\([^"]*\)".*/\1/p' "$REPO/tests/run_all.sh"; } | LC_ALL=C sort)"
    [ -s "$W/list" ] && [ "$(cut -f 2 "$f" | LC_ALL=C sort)" = "$want" ] \
      || { echo "    $f is not the table and the steps:"; diff <(cut -f 2 "$f" | LC_ALL=C sort) <(printf '%s\n' "$want") | head -n 5 | sed 's/^/      /'; return 1; }
    [ "$(awk -F '\t' '$1 == "every" { print $2 }' "$f" | tr '\n' '|')" = "cargo build|no leftover processes|" ] \
      || { echo "    every part runs: $(awk -F '\t' '$1 == "every" { print $2 }' "$f" | tr '\n' '|')"; return 1; }
  }
  chk "PARTS (2) the parts of --parts 2 and of --parts 3 together are the whole suite: the sections of --list and the jnv_sec_step steps, the build and the leftover check in every part" \
    eval 'b14_whole "$W/parts2" && b14_whole "$W/parts3"'
  # each part's cost: within the cost of one step or section of the others (the split's own bound), and for the
  # workflow's parts within PCT% of the whole suite's cost, but a part that one step or section fills alone and that
  # costs more than an Nth of the suite (web engine in 8 parts): the split gives it a part of its own, and nothing could
  # balance it
  b14_balance() {
    awk -F '\t' -v n="$2" -v pct="$3" '
      $1 != "every" { c[$1] += $3; r[$1]++; t += $3; if ($3 > big) big = $3 }
      END { lo = -1; blo = -1; for (k = 1; k <= n; k++) { if (!(k in c)) c[k] = 0; if (c[k] > hi) hi = c[k]; if (lo < 0 || c[k] < lo) lo = c[k]
              if (r[k] == 1 && c[k] * n > t) { alone = alone " " k; continue }
              if (c[k] > bhi) bhi = c[k]; if (blo < 0 || c[k] < blo) blo = c[k] }
            printf "    the parts of %d cost", n; for (k = 1; k <= n; k++) printf " %d", c[k]; printf " of %d (the largest one %d", t, big
            printf "%s)\n", (alone == "" ? "" : "; one alone, out of the " pct "%: part" alone)
            exit !(lo > 0 && hi - lo <= big && (pct == "" || blo < 0 || (bhi - blo) * 100 <= pct * t)) }' "$1"
  }
  # the workflow's parts on every system it names, each split within 2%
  b14_wf_balance() {
    local n bad=0
    [ -n "$wns" ] || { echo "    the workflow's matrix names no parts N of a system"; return 1; }
    for n in $wns; do
      if [ "$n" -lt 2 ]; then echo "    the workflow runs a system in $n part"; bad=1
      else b14_balance "$W/partsw$n" "$n" 2 || bad=1; fi
    done
    return "$bad"
  }
  # the rule itself on made-up splits: a part one row fills alone and outweighs an Nth of the whole is let be, the
  # others are held to the 2%; a costly part of two rows is not alone
  printf '1\ta\t500\n2\tb\t300\n3\tc\t296\n' > "$W/bal_alone"
  printf '1\ta\t500\n2\tb\t300\n3\tc\t250\n' > "$W/bal_rest"
  printf '1\ta\t300\n1\td\t200\n2\tb\t300\n3\tc\t296\n' > "$W/bal_two"
  chk "PARTS (3) balanced: the parts' costs differ by at most one step's or section's (2 and 3 parts), and the workflow's parts on each system ($(printf '%s' "$wos" | tr '\n' ',' | sed 's/,/, /g')) by at most 2% of the suite, but a part one step or section fills alone (costlier than an Nth of the suite)" \
    eval 'b14_balance "$W/parts2" 2 2 && b14_balance "$W/parts3" 3 "" && b14_wf_balance'
  chk "PARTS (3) the 2% rule on made-up splits: a row alone that outweighs an Nth is let be, unbalanced others fail, and so does a costly part of two rows" \
    eval 'b14_balance "$W/bal_alone" 3 2 && ! b14_balance "$W/bal_rest" 3 2 && ! b14_balance "$W/bal_two" 3 2'
  chk "PARTS (4) deterministic: --parts 2 twice gives the same split, row for row" \
    eval 'b14_rows_ok "$W/parts2" 2 > /dev/null && cmp -s "$W/parts2" "$W/parts2b"'
  # the bash of macOS (3.2, which the GitHub runner starts every section with) splits the same way as this one
  if [ -x /bin/bash ] && [ "$(/bin/bash -c 'echo ${BASH_VERSINFO[0]}')" != "${BASH_VERSINFO[0]}" ]; then
    B14_BASH=/bin/bash b14_ra "$W/parts2c" -- --parts 2 > /dev/null 2>&1 || :
    chk "PARTS (4) the same split under /bin/bash $(/bin/bash -c 'echo $BASH_VERSION')" \
      eval 'b14_rows_ok "$W/parts2" 2 > /dev/null && cmp -s "$W/parts2" "$W/parts2c"'
  fi
  # a part's --list: its sections of the table, in print order, what --parts 2 puts in that part
  for k in 1 2; do
    b14_ra "$W/list$k" JNV_SUITE_PART="$k/2" -- --list > /dev/null 2>&1 || :
    awk -F '\t' -v k="$k" 'NR == FNR { if ($1 == k) want[$2] = 1; next } ($2 in want) { print }' "$W/parts2" "$W/list" > "$W/want$k"
  done
  b14_ra "$W/list0" JNV_SUITE_PART= -- --list > /dev/null 2>&1 || :
  chk "PARTS (5) JNV_SUITE_PART=K/2 --list: the sections of part K in print order, as the table lists them, each in one of the two; an empty JNV_SUITE_PART lists the whole suite, as none does" \
    eval '[ -s "$W/list1" ] && [ -s "$W/list2" ] && cmp -s "$W/list1" "$W/want1" && cmp -s "$W/list2" "$W/want2" \
      && [ -z "$(cat "$W/list1" "$W/list2" | cut -f 2 | sort | uniq -d)" ] \
      && [ "$(cat "$W/list1" "$W/list2" | LC_ALL=C sort)" = "$(LC_ALL=C sort "$W/list")" ] && cmp -s "$W/list0" "$W/list"'
  bad=""
  for v in 0/2 3/2 1/0 a/2 1/2/3 1/100 " 1/2" 2; do
    b14_ra "$W/bad" JNV_SUITE_PART="$v" -- --list > /dev/null 2>&1
    n=$?
    if [ "$n" != 2 ] || ! grep -qF "JNV_SUITE_PART must be K/N" "$W/bad" || grep -q "$(printf '\t')" "$W/bad"; then
      bad="$bad '$v' (rc $n)"
    fi
  done
  for v in 0 100 x; do
    b14_ra "$W/bad" -- --parts "$v" > /dev/null 2>&1
    n=$?
    if [ "$n" != 2 ] || ! grep -qF -- "--parts N takes" "$W/bad"; then bad="$bad --parts '$v' (rc $n)"; fi
  done
  chk "PARTS (6) a JNV_SUITE_PART that is not K/N with 1 <= K <= N <= 99 is refused, exit 2, nothing listed; so is --parts with no 1 to 99${bad:+:$bad}" \
    test -z "$bad"
}

# PARTSRUN: a suite in parts as tests/run_all.sh is one, on the real runner: steps of its own shell in their
# `if jnv_sec_on` blocks, the build in every part, a table of the sections check_log.py requires (one of them split in
# two blocks) and styler screen, the leftover check, the summary and its plan lines. Each part's log and the whole one
# are then read by the real tests/ci/check_log.py.
b14_suite() {
  cat > "$W/parts_suite.sh" <<'PSUITE'
#!/usr/bin/env bash
set -u
source "$FAKE_REPO/tests/lib/suite/test_env.sh"
source "$FAKE_REPO/tests/lib/suite/sections.sh"
PASS=0
FAIL=0
SECTIONS=()
section() {
  if [ "$2" -eq 0 ]; then PASS=$((PASS + 1)); SECTIONS+=("PASS: $1"); echo; echo "✓ $1"
  else FAIL=$((FAIL + 1)); SECTIONS+=("FAIL: $1 (rc=$2)"); echo; echo "✗ $1 (rc=$2)"; fi
}
# (with FAKE_FLAKY=NAME the first run of NAME fails, every later one passes: FAKE_FLAKY_MARK is made by the first)
say() {
  echo "ran $1 part=${JNV_SUITE_PART-unset}${JNV_SHARD:+ block $JNV_SHARD}"
  if [ "${FAKE_FLAKY:-}" = "$1" ] && [ ! -e "$FAKE_FLAKY_MARK" ]; then : > "$FAKE_FLAKY_MARK"; echo "$1 failed"; return 1; fi
}
jnv_sec_step "cargo test" 7
jnv_sec_step "audit" 1
jnv_sec_step "cargo build" every
jnv_sec_group 2 "── 2/2 the table ─"
jnv_sec_add 2 "backend integration" 6 1 say "backend integration"
jnv_sec_add 2 "lua e2e" 5 1 say "lua e2e"
jnv_sec_add 2 "cell-ui spec" 4 1 say "cell-ui spec"
jnv_sec_add 2 "frame layout" 4 2 say "frame layout"
jnv_sec_add 2 "widget protocol" 3 1 say "widget protocol"
jnv_sec_add 2 "widget_spec" 2 1 say "widget_spec"
jnv_sec_add 2 "widget_e2e" 2 1 say "widget_e2e"
jnv_sec_add 2 "widget screen" 1 1 say "widget screen"
jnv_sec_step "no leftover processes" every
case "${1:-}" in
  "") ;;
  --list) jnv_sec_part; jnv_sec_list; exit 0 ;;
  --parts) jnv_sec_parts "${2:-}"; exit 0 ;;
  --section) jnv_sec_child "${2:-}" ;;
esac
jnv_sec_jobs
jnv_sec_part
echo "==================================================="
echo "  parsers:  /fake"
[ -z "$JNV_SEC_PART" ] || echo "  part:     $JNV_SEC_PART (JNV_SUITE_PART): $JNV_SEC_PART_WHY"
echo "==================================================="
if jnv_sec_on "cargo test"; then
  say "cargo test"
  section "cargo test" 0
fi
if jnv_sec_on "audit"; then
  say "audit"
  section "audit" 0
fi
say "cargo build"
section "cargo build" 0
jnv_sec_run "$FAKE_SELF" section
leak=0
jnv_sec_hygiene || leak=1
python3 -I "$JNV_REPO/tests/lib/suite/run_procs.py" scan --grace 15 --kill || leak=1
section "no leftover processes" "$leak"
echo
echo "==================================================="
echo "  RESULTS: $PASS passed, $FAIL failed"
for s in ${SECTIONS[@]+"${SECTIONS[@]}"}; do echo "    $s"; done
jnv_sec_rerun_lines
jnv_sec_plan_lines
echo "==================================================="
exit $FAIL
PSUITE
}
# b14_run OUT [NAME=VALUE...]: the suite in parts above as a suite of its own (the run variables dropped), 2 at a time,
# with no treesitter parsers seeded (its sections need none)
b14_run() {
  local out="$1"
  shift
  bounded "$out" "the suite in parts (${out##*/})" \
    env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN -u JNV_SECTION_REC \
    -u JNV_SECTION_QUIET -u JUPYNVIM_TEST_KERNEL_PYTHON -u JNV_SEED_LINK -u JNV_SUITE_PART JUPYNVIM_TEST_TS_SITE=none \
    FAKE_REPO="$REPO" FAKE_SELF="$W/parts_suite.sh" JNV_JOBS=2 "$@" "$BASH" "$W/parts_suite.sh"
}
# b14_ran OUT: the "ran" lines of OUT, sorted
b14_ran() { grep '^ran ' "$1" | LC_ALL=C sort; }
b14_run_case() {
  local r1 r2 rw r2f c rc
  b14_suite
  b14_run "$W/p1" JNV_SUITE_PART=1/2; r1=$?
  b14_run "$W/p2" JNV_SUITE_PART=2/2; r2=$?
  b14_run "$W/pw"; rw=$?
  # the split of the made-up table, worked out by hand: costliest first, each to the cheaper part (the first of two equal)
  chk "PARTS (7) a run of part 1 runs its own and every part's, nothing else, the steps in its shell (which has the part) and the sections in runs of their own (which do not), the split section's two blocks in its part (rc $r1)" \
    eval '[ "$r1" = 0 ] && [ "$(b14_ran "$W/p1" | tr "\n" "|")" = "ran cargo build part=1/2|ran cargo test part=1/2|ran cell-ui spec part=unset|ran frame layout part=unset block 1/2|ran frame layout part=unset block 2/2|ran widget screen part=unset|ran widget_e2e part=unset|" ] \
      && grep -q "^  RESULTS: 7 passed, 0 failed$" "$W/p1"'
  chk "PARTS (7) a run of part 2 runs the others (rc $r2)" \
    eval '[ "$r2" = 0 ] && [ "$(b14_ran "$W/p2" | tr "\n" "|")" = "ran audit part=2/2|ran backend integration part=unset|ran cargo build part=2/2|ran lua e2e part=unset|ran widget protocol part=unset|ran widget_spec part=unset|" ] \
      && grep -q "^  RESULTS: 7 passed, 0 failed$" "$W/p2"'
  chk "PARTS (7) with no JNV_SUITE_PART the suite runs whole and says nothing of parts (rc $rw)" \
    eval '[ "$rw" = 0 ] && [ "$(b14_ran "$W/pw" | wc -l | tr -d " ")" = 12 ] && grep -q "^  RESULTS: 12 passed, 0 failed$" "$W/pw" \
      && ! grep -q "PART\|^  part:\|in every part\|in part " "$W/pw"'
  chk "PARTS (8) each part's summary ends with its PART line and the same plan, every step and section of the whole suite in its part" \
    eval 'grep -qF "  PART 1/2 of the suite (JNV_SUITE_PART): where each of its 12 steps and sections runs" "$W/p1" \
      && grep -qF "  PART 2/2 of the suite (JNV_SUITE_PART): where each of its 12 steps and sections runs" "$W/p2" \
      && [ "$(grep "^    in " "$W/p1")" = "$(grep "^    in " "$W/p2")" ] \
      && [ "$(grep "^    in " "$W/p1" | tr "\n" "|")" = "    in part 1/2: cargo test|    in part 2/2: audit|    in every part: cargo build|    in part 2/2: backend integration|    in part 2/2: lua e2e|    in part 1/2: cell-ui spec|    in part 1/2: frame layout|    in part 2/2: widget protocol|    in part 2/2: widget_spec|    in part 1/2: widget_e2e|    in part 1/2: widget screen|    in every part: no leftover processes|" ]'
  rc=0
  c="$(python3 -I "$REPO/tests/ci/check_log.py" --system Linux "$W/p1" "$r1" "$W/p2" "$r2" 2>&1)" || rc=$?
  chk "PARTS (9) tests/ci/check_log.py reads both parts' logs as one whole run (rc $rc: $(printf '%s\n' "$c" | tail -n 1))" \
    eval '[ "$rc" = 0 ] && printf "%s\n" "$c" | tail -n 1 | grep -q "^the suite ran whole in 2 parts: "'
  rc=0
  c="$(python3 -I "$REPO/tests/ci/check_log.py" --system Linux "$W/p1" "$r1" 2>&1)" || rc=$?
  chk "PARTS (9) and part 1's log alone as part 1 (rc $rc)" \
    eval '[ "$rc" = 0 ] && printf "%s\n" "$c" | tail -n 1 | grep -q "^part 1/2 of the suite ran whole: RESULTS: 7 passed, 0 failed "'
  rc=0
  c="$(python3 -I "$REPO/tests/ci/check_log.py" --system Linux "$W/pw" "$rw" 2>&1)" || rc=$?
  chk "PARTS (9) and the whole run's log as before (rc $rc)" \
    eval '[ "$rc" = 0 ] && printf "%s\n" "$c" | tail -n 1 | grep -q "^the suite ran whole: RESULTS: 12 passed, 0 failed"'
  # a part whose plan says a section is its own and that did not run it: check_log.py names it
  grep -v "PASS: widget screen" "$W/p1" | sed "s/RESULTS: 7 passed/RESULTS: 6 passed/" > "$W/p1x"
  rc=0
  c="$(python3 -I "$REPO/tests/ci/check_log.py" --system Linux "$W/p1x" 0 "$W/p2" "$r2" 2>&1)" || rc=$?
  chk "PARTS (9) a section that fell out of its part's run is named" \
    eval '[ "$rc" = 1 ] && printf "%s\n" "$c" | grep -q "widget screen is in part 1/2.s plan and did not run"'
  b14_run "$W/pbad" JNV_SUITE_PART=3/2; rc=$?
  chk "PARTS (10) a suite given JNV_SUITE_PART=3/2 stops before anything runs (rc $rc)" \
    eval '[ "$rc" = 2 ] && grep -qF "JNV_SUITE_PART must be K/N" "$W/pbad" && ! grep -q "^ran " "$W/pbad"'
  # (B15) on a runner a section of part 2 fails beside another and passes alone: the real check_log.py lists its FLAKY
  # line and passes the run
  b14_run "$W/p2f" JNV_SUITE_PART=2/2 JNV_SUITE_RERUN=1 FAKE_FLAKY=widget_spec FAKE_FLAKY_MARK="$W/flaky.mark"; r2f=$?
  rc=0
  c="$(python3 -I "$REPO/tests/ci/check_log.py" --system Linux "$W/p1" "$r1" "$W/p2f" "$r2f" 2>&1)" || rc=$?
  chk "PARTS (15) on a runner a section of part 2 that failed beside another and passed alone: the part is green, its summary names it FLAKY, and tests/ci/check_log.py lists that line and finds the two parts one whole run (rc $r2f $rc: $(printf '%s\n' "$c" | tail -n 1))" \
    eval '[ "$r2f" = 0 ] && grep -qx "    FLAKY: widget_spec failed beside other sections and passed alone" "$W/p2f" && [ "$rc" = 0 ] \
      && grep -qx "run_all: widget_spec is run again alone: it failed beside other sections (rc=1)" "$W/p2f" \
      && printf "%s\n" "$c" | grep -q "p2f: FLAKY: widget_spec failed beside other sections and passed alone$" \
      && printf "%s\n" "$c" | grep -q "^1 section failed beside other sections and passed alone: flaky, not failed" \
      && printf "%s\n" "$c" | tail -n 1 | grep -q "^the suite ran whole in 2 parts: "'
}
# (B14's two cases run beside B8 to B10 too, and are printed under B14's header at the end)
case_bg PARTSRA b14_ra_case
case_bg PARTSRUN b14_run_case
CASE_RUNS_B14="$CASE_RUNS"
CASE_RUNS=""

# ── B8 tests/run_all.sh ─────────────────────────────────
echo "B8 the sections of tests/run_all.sh"
# (only a run_all.sh that knows --list is started: an older one would run
# the whole suite)
if grep -q -- '--list)' "$REPO/tests/run_all.sh"; then
  bounded "$W/list" "run_all.sh --list" bash "$REPO/tests/run_all.sh" --list
else
  : > "$W/list"
fi
chk "run_all.sh --list prints its sections" test -s "$W/list"
unique_names() { [ -s "$W/list" ] && [ -z "$(cut -f 2 "$W/list" | sort | uniq -d)" ]; }
chk "every section name is unique" unique_names
split_ok() {
  local shards cmd script
  [ -s "$W/list" ] || return 1
  while IFS="$(printf '\t')" read -r _ _ _ shards cmd; do
    [ "$shards" -gt 1 ] || continue
    script="$(printf '%s\n' "$cmd" | tr ' ' '\n' | grep '\.sh$' | head -1)"
    eval "script=$script"
    grep -q 'source .*screen_lib\.sh' "$script" || { echo "    $script does not source screen_lib.sh"; return 1; }
    # (the source line alone is not enough: isolation_spec.sh writes it into
    # a script of its own, and never calls run_cases)
    grep -q '^run_cases ' "$script" || { echo "    $script does not call run_cases"; return 1; }
  done < "$W/list"
}
chk "every split section runs a screen test whose cases go through screen_lib.sh run_cases" split_ok
# A section's output is a file in the suite's run, which Python block-buffers:
# an uncaught traceback (stderr, unbuffered) then lands above the check lines
# that were printed before it. At a terminal the sequential runner had a
# line-buffered stdout. So a section that runs python runs it with -u (not
# PYTHONUNBUFFERED in the run's environment: it would reach the kernels too
# and change when their streams flush).
python_unbuffered() {
  local name cmd
  [ -s "$W/list" ] || return 1
  while IFS="$(printf '\t')" read -r _ name _ _ cmd; do
    case "$cmd" in
      "python "*|"python3 "*) case "$cmd" in *" -u "*) ;; *) echo "    $name: $cmd"; return 1 ;; esac ;;
    esac
  done < "$W/list"
}
chk "every section that runs python runs it unbuffered (python -u), as its output is a file" python_unbuffered
# Every section's run (`--section NAME`) and `--list` read run_all.sh up to
# its `case "${1:-}" in` line. A test called above it, the way the
# sequential suite wired one (`bash "$ROOT/tests/screen/x/x_screen.sh"`
# then `section "x screen" "$?"`, or its loop of specs), would run in the
# suite's own shell before the build and once more in every section's run,
# many at a time, and no other check here sees it: the ones above read only
# the table. ra_defines_only FILE: every line of FILE above that line, at
# its top level (not in a function's body, nor a line a trailing backslash
# continues), is blank, a comment, a set, shopt, cd, export, unset or
# declare, an assignment, a source of tests/lib/, a function's first line, a
# jnv_sec_group or a jnv_sec_add line; one of the first kinds that also
# chains a command (;, &&, | or ||, but a last `|| exit N`) is not. Each
# other line is printed with its number, and a FILE with no such case line
# fails. (Read, not run.)
ra_defines_only() {
  awk '
    function bad() { printf "    line %d runs above the case line: %s\n", NR, $0; nbad++ }
    function chained(s) { sub(/[ \t]*\|\|[ \t]*exit[ \t]+[0-9]+[ \t]*$/, "", s); return s ~ /;|&&|\|/ }
    index($0, "case \"${1:-}\" in") == 1 { found = 1; exit }
    body { if ($0 ~ /^}/) body = 0; next }
    cont { cont = ($0 ~ /\\$/); next }
    { cont = ($0 ~ /\\$/) }
    /^[ \t]*(#|$)/ { next }
    /^(function[ \t]+)?[A-Za-z_][A-Za-z0-9_]*[ \t]*\(\)[ \t]*\{/ || /^function[ \t]+[A-Za-z_][A-Za-z0-9_]*[ \t]*\{/ {
      if ($0 !~ /\}[ \t]*$/) body = 1
      next
    }
    /^jnv_sec_(group|add|step)[ \t]/ { next }
    /^(set|shopt|cd|export|unset|declare|typeset|readonly)[ \t]/ || /^[A-Za-z_][A-Za-z0-9_]*\+?=/ ||
    /^(source|\.)[ \t]+"?\$\{?ROOT\}?\/tests\/lib\// {
      if (chained($0)) bad()
      next
    }
    { bad() }
    END {
      if (!found) { print "    no line starts with: case \"${1:-}\" in"; exit 1 }
      exit (nbad > 0)
    }' "$1"
}
chk "run_all.sh runs no test above its case line, which every section's run reads it up to: only settings, variables, sources of tests/lib/, functions and the table" \
  ra_defines_only "$REPO/tests/run_all.sh"
# ra_with LABEL LINE...: $W/ra_top.LABEL, a copy of run_all.sh with the LINEs
# after its last jnv_sec_add line (1 when it has none)
ra_with() {
  local f="$W/ra_top.$1"
  shift
  printf '%s\n' "$@" > "$f.add"
  awk 'NR == FNR { add = add $0 "\n"; next }
       { line[FNR] = $0; n = FNR }
       /^jnv_sec_add / { last = FNR }
       END { for (i = 1; i <= n; i++) { print line[i]; if (i == last) printf "%s", add }; exit (last == 0) }' \
    "$f.add" "$REPO/tests/run_all.sh" > "$f"
}
# ra_refuses LABEL LINE...: that copy fails ra_defines_only, which names the
# first LINE
ra_refuses() {
  local label="$1"
  shift
  ra_with "$label" "$@" || { echo "    no jnv_sec_add line in run_all.sh to add the lines after"; return 1; }
  if ra_defines_only "$W/ra_top.$label" > "$W/ra_top.$label.out"; then
    echo "    the copy passed"
    return 1
  fi
  grep -qF -- "runs above the case line: $1" "$W/ra_top.$label.out" && return 0
  echo "    the copy failed, but not on its line '$1':"
  sed 's/^/  /' "$W/ra_top.$label.out"
  return 1
}
chk "ra_defines_only names a test call put after the table, as the sequential suite wired one" \
  ra_refuses call 'bash "$ROOT/tests/screen/cells/x_screen.sh"'
chk "ra_defines_only names a section line put after the table" \
  ra_refuses section 'section "x screen" "$?"'
chk "ra_defines_only names a loop of specs put after the table" \
  ra_refuses loop 'for spec in spec/cells/x_spec; do' '  exit_spec "$spec"' '  section "$spec" "$?"' 'done'
chk "ra_defines_only names a test chained to a setting put after the table" \
  ra_refuses chain 'set -u; bash "$ROOT/tests/screen/cells/x_screen.sh"'
# ra_accepts: ra_defines_only names none of the lines of that kind put after
# the table (judged on those lines alone: a run_all.sh that fails the check
# above fails it there, not here)
ra_accepts() {
  local l
  set -- 'x_helper() {' '  bash "$ROOT/tests/screen/cells/x_screen.sh" "$@"' '  section "x screen" "$?"' '}' \
    'X_COST=12' 'jnv_sec_add 5 "x screen" "$X_COST" 1 \' '  x_helper'
  ra_with ok "$@" || { echo "    no jnv_sec_add line in run_all.sh to add the lines after"; return 1; }
  ra_defines_only "$W/ra_top.ok" > "$W/ra_top.ok.out"
  for l in "$@"; do
    if grep -qF -- "runs above the case line: $l" "$W/ra_top.ok.out"; then
      echo "    it named the line '$l'"
      return 1
    fi
  done
  lacks "$W/ra_top.ok.out" "no line starts with"
}
chk "ra_defines_only passes a helper function, a variable and a table line a backslash continues put after the table" ra_accepts
no_case_line() {
  grep -v '^case "${1:-}" in' "$REPO/tests/run_all.sh" > "$W/ra_top.nocase"
  ! ra_defines_only "$W/ra_top.nocase" > "$W/ra_top.nocase.out" && grep -qF 'no line starts with' "$W/ra_top.nocase.out"
}
chk "ra_defines_only fails a run_all.sh with no case line" no_case_line
# ra_in_order TEXT...: run_all.sh has a line that starts with each TEXT, and
# the first such line of each comes after the first of the one before it.
# (Read, not run: a run_all.sh that ignored JNV_JOBS would start the whole
# suite inside this spec.)
ra_in_order() {
  [ -s "$W/list" ] || return 1
  awk -v texts="$(printf '%s\t' "$@")" '
    BEGIN { n = split(texts, t, "\t") - 1 }
    { line = $0; sub(/^[ \t]+/, "", line); for (i = 1; i <= n; i++) if (!at[i] && index(line, t[i]) == 1) at[i] = NR }
    END { for (i = 1; i <= n; i++) if (!at[i] || (i > 1 && at[i] <= at[i - 1])) exit 1 }' \
    "$REPO/tests/run_all.sh"
}
chk "run_all.sh checks JNV_JOBS before its first section" \
  ra_in_order "jnv_sec_jobs" 'section "isolation audit"'
# (B11) a JNV_SECTION_QUIET the caller had is no run's own: run_all.sh drops it before it starts its sections
chk "run_all.sh drops an inherited JNV_SECTION_QUIET before it starts its sections" \
  ra_in_order "unset JNV_SECTION_QUIET" "jnv_sec_run "
# Each section's run, its leaks file included, is gone once it ends: its
# leftover check reaches the verdict only through the suite's last section.
chk "run_all.sh's last section reports the leftover check of every section run before its verdict" \
  ra_in_order "jnv_sec_run " "jnv_sec_hygiene || leak=1" 'section "no leftover processes"'
# A run_all.sh that keeps a headless spec's log under JNV_SPEC_LOGS/<run id>
# (spec_out, from the tree that has the widget and library specs): every
# section is a run with a run id of its own, so the suite hands its own to
# its sections (JNV_SPEC_RUN_ID) before it starts them, or one suite's logs
# spread over one dir per section, and two suites that share a JNV_SPEC_LOGS
# (tests/run_concurrent.sh) cannot be told apart. Read, not run, as above.
if grep -q 'JNV_SPEC_LOGS' "$REPO/tests/run_all.sh"; then
  chk "run_all.sh exports its run id as JNV_SPEC_RUN_ID before it starts the sections (one suite's spec logs in one dir)" \
    ra_in_order 'export JNV_SPEC_RUN_ID="$JNV_RUN_ID"' 'jnv_sec_run '
else
  echo "  -- run_all.sh keeps no spec logs (no JNV_SPEC_LOGS in it)"
fi

# ── B9 the blocks of a screen test ──────────────────────
echo "B9 a screen test takes its block of cases (tests/lib/screen/screen_lib.sh run_cases)"
# A screen test as the real ones are written, with five cases that only
# say they ran; it runs in this run.
cat > "$W/fake_screen.sh" <<'SCREEN'
#!/usr/bin/env bash
set -u
source "$FAKE_REPO/tests/lib/screen/screen_lib.sh"
case_1() { echo "ran case 1"; }
case_2() { echo "ran case 2"; }
case_3() { echo "ran case 3"; }
case_4() { echo "ran case 4"; }
case_5() { echo "ran case 5"; }
run_cases "$@"
finish "FAKE SCREEN"
SCREEN
# fake_screen BASH OUT SHARD [CASE...]: the fake screen test under BASH with
# JNV_SHARD=SHARD (unset when SHARD is empty), under a deadline, its output
# in OUT; sets got (the caller's) to its status and the lines that matter as
# one string: "rc=N|ran case 1|...|FAKE SCREEN...: ALL OK|"
fake_screen() {
  local b="$1" out="$2" shard="$3" rc
  shift 3
  bounded "$out" "the fake screen test (${out##*/}${shard:+, JNV_SHARD=$shard})" \
    env -u JNV_SHARD ${shard:+"JNV_SHARD=$shard"} FAKE_REPO="$REPO" "$b" "$W/fake_screen.sh" "$@"
  rc=$?
  got="rc=$rc|$(grep -E '^(ran case |FAKE SCREEN|FAIL |SKIP )' "$out" | tr '\n' '|')"
}
screen_case() {
  local label="$1" b="$2" got want s
  fake_screen "$b" "$W/scr.all" ""
  chk "$label: the screen test ran (a SKIP fails: build the core first)" lacks "$W/scr.all" "SKIP"
  chk "$label: without JNV_SHARD every case once, in order, the plain title" \
    test "$got" = "rc=0|ran case 1|ran case 2|ran case 3|ran case 4|ran case 5|FAKE SCREEN: ALL OK|"
  for s in 1 2 3; do
    fake_screen "$b" "$W/scr.$s" "$s/3"
    case "$s" in
      1) want="rc=0|ran case 1|FAKE SCREEN (part 1 of 3: cases 1 to 1 of 5): ALL OK|" ;;
      2) want="rc=0|ran case 2|ran case 3|FAKE SCREEN (part 2 of 3: cases 2 to 3 of 5): ALL OK|" ;;
      3) want="rc=0|ran case 4|ran case 5|FAKE SCREEN (part 3 of 3: cases 4 to 5 of 5): ALL OK|" ;;
    esac
    if ! chk "$label: JNV_SHARD=$s/3 runs block $s of the five cases and names it in its title" \
      test "$got" = "$want"; then
      echo "    got:  $got"
      echo "    want: $want"
    fi
  done
  fake_screen "$b" "$W/scr.named" 2/3 2 4 5
  chk "$label: with cases 2 4 5 named, JNV_SHARD=2/3 runs only case 4 ($got)" \
    test "$got" = "rc=0|ran case 4|FAKE SCREEN (part 2 of 3: cases 2 to 2 of 3): ALL OK|"
  fake_screen "$b" "$W/scr.bad" 4/3
  chk "$label: JNV_SHARD=4/3 runs no case, says it is not S/K and fails ($got)" \
    test "$got" = "rc=1|FAIL fake_screen.sh: JNV_SHARD=4/3 is not S/K|FAKE SCREEN: 1 FAILED|"
}
screen_case "bash $BASH_VERSION" "$BASH"
if [ -x /bin/bash ] && [ "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"')" = 3 ]; then
  screen_case "bash 3.2" /bin/bash
else
  echo "  -- no bash 3.2 here (/bin/bash is not version 3)"
fi

# ── B10 the copies of tests/run_concurrent.sh ───────────
echo "B10 COPY: tests/lib/suite/copy_tree.py, the copy each suite of tests/run_concurrent.sh runs in"
# The case's own dir, and git sees the config in it and no other: never the
# person's (HOME is the case's too, for a git that does not know
# GIT_CONFIG_GLOBAL, and GIT_CONFIG_NOSYSTEM drops the system's), so what an
# exclude file hides is what this case says. The excludes file holds *.local.
CP="$(mktemp -d "$JNV_RUN_ROOT/copycase.XXXXXX")"
mkdir -p "$CP/home" "$CP/xdg" "$CP/nogit" "$CP/fakegit" "$CP/emptygit" "$CP/modegit"
printf '*.local\n.DS_Store\n' > "$CP/ignore"
# the stamp of COPY (30): no program of this block writes bytecode into the tree it tests (a stamp two seconds old, so that a
# file system with coarse times still sees a file written after it as newer)
CP_STAMP="$CP/bytecode.stamp"
: > "$CP_STAMP"
perl -e 'my $t = time - 2; utime $t, $t, $ARGV[0]' "$CP_STAMP"
printf '[user]\n\tname = copy case\n\temail = copy-case@example.invalid\n[core]\n\texcludesFile = %s\n[commit]\n\tgpgsign = false\n' \
  "$CP/ignore" > "$CP/gitconfig"
cp "$CP/gitconfig" "$CP/home/.gitconfig"
CP_ENV=(env GIT_CONFIG_GLOBAL="$CP/gitconfig" GIT_CONFIG_NOSYSTEM=1 HOME="$CP/home" XDG_CONFIG_HOME="$CP/xdg")
CP_PY="$(command -v python3)"
CP_NFD=$'e\xcc\x81.local'   # a name that macOS lists composed and its file system holds decomposed
CP_GIT=1
command -v git > /dev/null 2>&1 || CP_GIT=0

# cp_git DIR ARGS...: git in DIR under the case's config
cp_git() { local d="$1"; shift; ${CP_ENV[@]+"${CP_ENV[@]}"} git -C "$d" "$@"; }
# cp_fixture DIR GIT: the tree the copy decides on, as a git repository with
# one commit when GIT is 1 (gone.txt is tracked and then removed from disk)
cp_fixture() {
  local fx="$1"
  mkdir -p "$fx/.github" "$fx/pkg/node_modules" "$fx/mixd" "$fx/outdir/deep" "$fx/core/target"
  # dirs that no tracked file is in: ignored files of one kind only (onlyg: by the .gitignore file, onlyl: by the excludes file),
  # of both kinds at one level (mixd), below one (deep/in), beside a name the excludes file gives (lib2, .DS_Store), and with an
  # ignored dir and a dir that holds both beside a file the excludes file names (mixb); and one in a dir a tracked file is in
  # (pkg/e1 beside pkg/p.txt) whose only entry a .gitignore file ignores is an empty dir (pkg/e1/build), so nothing in it is
  # copied but that dir, and one whose name starts with a colon (:c), which git would read as pathspec magic
  mkdir -p "$fx/onlyg" "$fx/onlyl" "$fx/deep/in" "$fx/lib2" "$fx/mixb/build" "$fx/mixb/sub" "$fx/m[x]*" "$fx/mixd/outd"
  mkdir -p "$fx/pkg/e1/build" "$fx/:c"
  # names the walk leaves out at the top only: below it they are copied (the dir examples, a hidden dir, a dir target)
  mkdir -p "$fx/pkg/examples" "$fx/pkg/.hid" "$fx/pkg/target"
  printf 'a\n' > "$fx/a.txt"
  printf '*.o\n*.so\nbuild/\n' > "$fx/.gitignore"
  printf 'on: push\n' > "$fx/.github/w.yml"
  printf 'p\n' > "$fx/pkg/p.txt"
  printf 'gone\n' > "$fx/gone.txt"
  ln -s a.txt "$fx/link"
  printf 't\n' > "$fx/tracked.local"   # tracked, and named by the excludes file all the same
  if [ "$2" = 1 ]; then
    cp_git "$fx" init -q . && cp_git "$fx" add . && cp_git "$fx" add -f tracked.local && cp_git "$fx" commit -q -m fixture || return 1
  fi
  rm -f "$fx/gone.txt"
  # what the walk leaves out whatever git says
  mkdir -p "$fx/__pycache__" "$fx/examples" "$fx/.hidden"
  printf 'x\n' > "$fx/__pycache__/m.pyc"; printf 'x\n' > "$fx/examples/e"; printf 'x\n' > "$fx/.hidden/h"
  printf 'x\n' > "$fx/core/target/x"; printf 'x\n' > "$fx/pkg/node_modules/n"
  printf 'x\n' > "$fx/pkg/examples/e"; printf 'x\n' > "$fx/pkg/.hid/h"; printf 'x\n' > "$fx/pkg/target/t"
  # untracked and not ignored, or ignored by the .gitignore file (both.o also by the exclude file)
  printf 'n\n' > "$fx/new.txt"; printf 'c\n' > "$fx/core/c.txt"
  printf 'o\n' > "$fx/built.o"; printf 'o\n' > "$fx/both.o"; printf 'o\n' > "$fx/pkg/sub.o"; printf 'o\n' > "$fx/mixd/a.o"
  printf 'o\n' > "$fx/onlyg/a.o"; printf 'o\n' > "$fx/deep/in/a.o"; printf 's\n' > "$fx/lib2/x.so"
  printf 'b\n' > "$fx/mixb/build/b.bin"; printf 'o\n' > "$fx/mixb/sub/y.o"; printf 'o\n' > "$fx/m[x]*/a.o"; printf 'o\n' > "$fx/:c/a.o"
  # a .gitignore file in a sub dir: what it ignores comes over, what it names again with ! is not ignored by the excludes file either
  mkdir -p "$fx/sub"
  printf '*.tmp\n!keep.local\n' > "$fx/sub/.gitignore"
  printf 'x\n' > "$fx/sub/x.tmp"; printf 'k\n' > "$fx/sub/keep.local"; printf 'o\n' > "$fx/sub/other.local"
  # ignored only through the exclude file of the checkout or the person's excludes file
  printf 's\n' > "$fx/scratch.txt"; printf 'f\n' > "$fx/outdir/deep/f"; printf 'g\n' > "$fx/outdir/g"
  printf 'l\n' > "$fx/notes.local"; printf 'l\n' > "$fx/pkg/deep.local"; printf 'l\n' > "$fx/mixd/b.local"
  printf 'l\n' > "$fx/onlyl/b.local"; printf 'l\n' > "$fx/deep/in/c.local"; printf 'd\n' > "$fx/deep/.DS_Store"
  printf 'd\n' > "$fx/lib2/.DS_Store"; printf 'l\n' > "$fx/mixb/x.local"; printf 'l\n' > "$fx/mixb/sub/z.local"
  printf 'l\n' > "$fx/m[x]*/b.local"; printf 'l\n' > "$fx/mixd/outd/f.local"; printf 'l\n' > "$fx/pkg/e1/b.local"
  printf 'l\n' > "$fx/:c/b.local"
  [ "$(uname -s)" = Darwin ] && printf 'l\n' > "$fx/$CP_NFD"
  if [ "$2" = 1 ]; then
    mkdir -p "$fx/.git/info"
    printf 'scratch.txt\noutdir/\nboth.o\n' >> "$fx/.git/info/exclude"
  fi
  return 0
}
# cp_lst DIR: every path under DIR, sorted
cp_lst() { ( cd "$1" && find . | LC_ALL=C sort ); }
# cp_has DIR PATH..., cp_lacks DIR PATH...: each path is there (a symlink too) / none is, naming every one that is not / is
cp_has() {
  local d="$1" p bad=0
  shift
  for p in "$@"; do [ -e "$d/$p" ] || [ -L "$d/$p" ] || { echo "    missing: $p"; bad=1; }; done
  return "$bad"
}
cp_lacks() {
  local d="$1" p bad=0
  shift
  for p in "$@"; do if [ -e "$d/$p" ] || [ -L "$d/$p" ]; then echo "    present: $p"; bad=1; fi; done
  return "$bad"
}
# cp_copy TAG SRC [NAME=VALUE...]: tests/lib/suite/copy_tree.py SRC into $CP/TAG
# under a deadline, with the NAME=VALUE pairs added to its environment; its
# output is in $CP/TAG.out and its status in cp_rc
cp_copy() {
  local tag="$1" src="$2"
  shift 2
  bounded "$CP/$tag.out" "copy_tree.py ($tag)" ${CP_ENV[@]+"${CP_ENV[@]}"} "$@" "$CP_PY" -I "$REPO/tests/lib/suite/copy_tree.py" "$src" "$CP/$tag"
  cp_rc=$?
}

cp_fixture "$CP/plain" 0
cp_copy t4 "$CP/plain"
chk "COPY (4) a tree with no .git is copied as the walk always did: the files only an exclude file names come over, the walk's own skips (.hidden, core/target, ...) do not (rc $cp_rc)" \
  eval '[ "$cp_rc" = 0 ] && cp_has "$CP/t4" a.txt .gitignore .github/w.yml new.txt built.o scratch.txt notes.local outdir/deep/f outdir/g pkg/deep.local mixd/b.local \
      pkg/examples/e pkg/.hid/h pkg/target/t \
    && cp_lacks "$CP/t4" __pycache__ examples .hidden core/target .git gone.txt pkg/node_modules'
if [ "$CP_GIT" = 0 ]; then
  echo "  -- no git here: the checks that need a repository are not run"
elif ! cp_fixture "$CP/repo" 1; then
  chk "COPY the fixture repository could not be made" false
else
  { cp_lst "$CP/repo"; cksum < "$CP/repo/.git/index"; } > "$CP/repo.before"
  cp_copy t1 "$CP/repo"
  chk "COPY (1) a git checkout: the tracked files, those git does not ignore, those a .gitignore file ignores and a symlink come over (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && cp_has "$CP/t1" a.txt .gitignore .github/w.yml pkg/p.txt new.txt core/c.txt built.o both.o pkg/sub.o link \
      pkg/examples/e pkg/.hid/h pkg/target/t onlyg/a.o \
      && [ -L "$CP/t1/link" ] && [ "$(readlink "$CP/t1/link")" = a.txt ]'
  chk "COPY (2) a path git ignores only through .git/info/exclude or the excludes file stays out: scratch.txt, notes.local, pkg/deep.local, outdir (a dir, whole), onlyl (a dir, whole) and mixd/b.local" \
    cp_lacks "$CP/t1" scratch.txt notes.local pkg/deep.local outdir outdir/deep/f outdir/g mixd/b.local onlyl onlyl/b.local
  chk "COPY (3) no __pycache__, examples, hidden dir, core/target, node_modules, .git, and no file that is gone from the disk" \
    cp_lacks "$CP/t1" __pycache__ examples .hidden core/target .git gone.txt pkg/node_modules
  if [ "$(uname -s)" = Darwin ]; then
    chk "COPY (9) a name macOS lists composed and holds decomposed (e plus a combining accent) is matched: that .local file stays out" \
      cp_lacks "$CP/t1" "$CP_NFD"
  else
    echo "  -- COPY (9) is for macOS, whose git lists names composed; not run here"
  fi
  # (5) run_concurrent.sh's copy_tree: its text from the script, run alone with the script's SRC set to this tree
  sed -n '/^copy_tree() {$/,/^}$/p' "$REPO/tests/run_concurrent.sh" > "$CP/rc_copy_tree.fn"
  { printf 'SRC=%q\n' "$REPO"; cat "$CP/rc_copy_tree.fn"; printf 'copy_tree "$@"\n'; } > "$CP/rc_copy_tree.sh"
  bounded "$CP/rc.out" "run_concurrent.sh copy_tree" ${CP_ENV[@]+"${CP_ENV[@]}"} bash "$CP/rc_copy_tree.sh" "$CP/repo" "$CP/rc"
  rc5=$?
  chk "COPY (5) run_concurrent.sh's copy_tree makes the copy copy_tree.py makes (rc $rc5)" \
    eval '[ "$rc5" = 0 ] && [ "$(cp_lst "$CP/rc")" = "$(cp_lst "$CP/t1")" ]'
  # no git program, a git that hangs, git's own variables set by a hook: the copy is made all the same
  cp_copy t6 "$CP/repo" PATH="$CP/nogit"
  chk "COPY (6) with no git to run the copy is the one of a tree with no .git (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && [ "$(cp_lst "$CP/t6")" = "$(cp_lst "$CP/t4")" ]'
  printf '#!/bin/sh\necho "$*" >> "$FAKEGIT_LOG"\nexec perl -e '\''eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'\'' sleep 30\n' > "$CP/fakegit/git"
  chmod +x "$CP/fakegit/git"
  t0=$SECONDS
  cp_copy t10 "$CP/repo" PATH="$CP/fakegit:$PATH" JNV_COPY_GIT_SECONDS=1 FAKEGIT_LOG="$CP/fakegit.log"
  chk "COPY (10) a git that hangs does not hang the copy: after JNV_COPY_GIT_SECONDS it is the one of a tree with no .git (rc $cp_rc, $((SECONDS - t0)) s)" \
    eval '[ "$cp_rc" = 0 ] && [ $((SECONDS - t0)) -lt 20 ] && [ "$(cp_lst "$CP/t10")" = "$(cp_lst "$CP/t4")" ]'
  # a git that prints nothing where it should print the top of the work tree
  printf '#!/bin/sh\nexit 0\n' > "$CP/emptygit/git"
  chmod +x "$CP/emptygit/git"
  cp_copy t15 "$CP/repo" PATH="$CP/emptygit:$PATH"
  chk "COPY (15) a git that prints no top for the work tree: the copy is the one of a tree with no .git (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && [ "$(cp_lst "$CP/t15")" = "$(cp_lst "$CP/t4")" ]'
  # GIT_INDEX_FILE: a pre-commit hook of another repository exports it (the index of that one), and with it git lists every
  # tracked file of this tree as untracked, so a tracked file the excludes also name would be left out
  mkdir -p "$CP/idxrepo"
  cp_git "$CP/idxrepo" init -q . && printf 'o\n' > "$CP/idxrepo/o.txt" && cp_git "$CP/idxrepo" add o.txt
  hook_ok() {
    local nv i=0
    for nv in "GIT_DIR=$CP/none" "GIT_WORK_TREE=$CP/none" "GIT_COMMON_DIR=$CP/none" "GIT_OBJECT_DIRECTORY=$CP/none" \
              "GIT_INDEX_FILE=/nonexistent/index" "GIT_INDEX_FILE=$CP/idxrepo/.git/index" "GIT_CEILING_DIRECTORIES=$CP/repo"; do
      i=$((i + 1))
      cp_copy "t11_$i" "$CP/repo" "$nv"
      [ "$cp_rc" = 0 ] && cp_lacks "$CP/t11_$i" scratch.txt notes.local outdir && cp_has "$CP/t11_$i" tracked.local || { echo "    with $nv set"; return 1; }
    done
  }
  chk "COPY (11) GIT_DIR, GIT_WORK_TREE, GIT_COMMON_DIR, GIT_OBJECT_DIRECTORY, GIT_INDEX_FILE (also naming another repository's index) or GIT_CEILING_DIRECTORIES (the tree itself) in the environment (a git hook sets them) do not point the listing elsewhere: what the excludes name stays out, tracked.local comes over" hook_ok
  # a dir inside a work tree that is not its top is copied by the walk alone
  cp_copy t7 "$CP/repo/pkg"
  chk "COPY (7) a dir inside a work tree, not its top, is copied as a tree with no .git: pkg/deep.local comes over (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && cp_has "$CP/t7" p.txt sub.o deep.local && cp_lacks "$CP/t7" node_modules'
  # a dir with a .git that is no repository (empty) inside a work tree: git looks past it, so it is not a top either
  mkdir -p "$CP/outer/inner/.git"
  printf 'k\n' > "$CP/outer/inner/k.txt"; printf 's\n' > "$CP/outer/inner/s.local"
  if cp_git "$CP/outer" init -q . && cp_git "$CP/outer" add . 2> /dev/null; then
    cp_copy t12 "$CP/outer/inner"
    chk "COPY (12) a dir whose .git is no repository, inside a work tree, is no top: its copy is the walk's (s.local comes over; rc $cp_rc)" \
      eval '[ "$cp_rc" = 0 ] && cp_has "$CP/t12" k.txt s.local'
  else
    chk "COPY (12) the outer repository could not be made" false
  fi
  # a .gitignore file in a sub dir, and a tracked file the excludes also name (the tracked file wins)
  chk "COPY (24) a .gitignore file in a sub dir: what it ignores (sub/x.tmp) comes over, what it names again with ! (sub/keep.local) too, the other .local file (sub/other.local) does not" \
    eval 'cp_has "$CP/t1" sub/.gitignore sub/x.tmp sub/keep.local && cp_lacks "$CP/t1" sub/other.local'
  chk "COPY (27) a tracked file the excludes file also names (tracked.local) is copied" cp_has "$CP/t1" tracked.local
  # a dir no tracked file is in that holds files a .gitignore file ignores beside files only the excludes name
  mixed_ok() {
    cp_has "$1" mixd/a.o deep/in/a.o lib2/x.so mixb/build/b.bin mixb/sub/y.o "m[x]*/a.o" \
      && cp_lacks "$1" mixd/b.local mixd/outd deep/in/c.local deep/.DS_Store lib2/.DS_Store mixb/x.local mixb/sub/z.local "m[x]*/b.local"
  }
  chk "COPY (31) a dir with ignored files of both kinds: what a .gitignore file ignores comes over, what only the excludes name stays out (mixd, deep/in, lib2 beside a .DS_Store, mixb with an ignored dir, a dir named m[x]*)" \
    mixed_ok "$CP/t1"
  # trouble with git itself: the copy is the one of a tree with no .git all the same, and nothing git printed before it failed is used
  CP_REALGIT="$(command -v git)"
  cat > "$CP/modegit/git" <<'MODEGIT'
#!/bin/sh
# FAKEGIT_MODE picks what this git does: top (no top for the work tree), first or second (the listing with the standard
# excludes, or with the .gitignore files alone, fails), third (the listing of the files under one dir fails), partial (the
# first prints two entries and then fails), log (every call is written to FAKEGIT_LOG, then git as it is), warn (a
# warning on stderr, then git as it is), stdin (waits for a line on stdin, then git as it is), collapse (a listing with
# --directory prints a dir that holds only ignored files as that one entry and none of the entries under it, as a git
# older than the ones this was written on may)
case "$FAKEGIT_MODE:$*" in
  top:*rev-parse*) exit 128 ;;
  log:*) echo "$*" >> "$FAKEGIT_LOG" ;;
  first:*--exclude-standard*) exit 1 ;;
  second:*--exclude-per-directory*) exit 1 ;;
  third:*--full-name*) exit 1 ;;
  partial:*--exclude-standard*) printf 'scratch.txt\0notes.local\0'; exit 3 ;;
  warn:*) echo "warning: unable to access '/nowhere/.config/git/ignore': Permission denied" >&2 ;;
  stdin:*) read -r line ;;
  collapse:*--directory*)
    out="$(mktemp)" && "$FAKEGIT_REAL" "$@" > "$out" || exit $?
    perl -e 'local $/ = "\0"; my @e = <STDIN>; chomp @e; my @d = grep { m{/$} } @e;
      for my $e (@e) { next if grep { $e ne $_ && index($e, $_) == 0 } @d; print "$e\0" }' < "$out"
    rm -f "$out"
    exit 0 ;;
esac
exec "$FAKEGIT_REAL" "$@"
MODEGIT
  chmod +x "$CP/modegit/git"
  gitfail_ok() {
    local m
    for m in top first second third partial; do
      cp_copy "t16$m" "$CP/repo" PATH="$CP/modegit:$PATH" FAKEGIT_MODE="$m" FAKEGIT_REAL="$CP_REALGIT"
      [ "$cp_rc" = 0 ] && [ "$(cp_lst "$CP/t16$m")" = "$(cp_lst "$CP/t4")" ] || { echo "    with mode $m (rc $cp_rc)"; return 1; }
    done
  }
  chk "COPY (16) a git that fails for the top of the work tree, for any of the three listings, or after it printed part of one: the copy is the one of a tree with no .git, and what it printed is not used" gitfail_ok
  # the cost: three calls of git for a tree with no dir of ignored files of both kinds (the top and the two listings), one more
  # for each dir that has them
  mkdir -p "$CP/nomix"
  printf '*.o\n' > "$CP/nomix/.gitignore"; printf 'a\n' > "$CP/nomix/a.txt"
  cp_git "$CP/nomix" init -q . && cp_git "$CP/nomix" add . && cp_git "$CP/nomix" commit -q -m nomix
  mkdir -p "$CP/nomix/onlyg" "$CP/nomix/onlyl"
  printf 'o\n' > "$CP/nomix/onlyg/a.o"; printf 'l\n' > "$CP/nomix/onlyl/b.local"; printf 'l\n' > "$CP/nomix/n.local"
  cp_copy t34 "$CP/nomix" PATH="$CP/modegit:$PATH" FAKEGIT_MODE=log FAKEGIT_REAL="$CP_REALGIT" FAKEGIT_LOG="$CP/git34.log"
  rc34=$cp_rc
  cp_copy t34b "$CP/repo" PATH="$CP/modegit:$PATH" FAKEGIT_MODE=log FAKEGIT_REAL="$CP_REALGIT" FAKEGIT_LOG="$CP/git34b.log"
  chk "COPY (34) a tree with no dir of ignored files of both kinds costs three calls of git and none that lists under a dir ($(wc -l < "$CP/git34.log" | tr -d ' ') calls); the fixture, with such dirs, costs one more for each ($(wc -l < "$CP/git34b.log" | tr -d ' ') calls)" \
    eval '[ "$rc34" = 0 ] && [ "$(wc -l < "$CP/git34.log" | tr -d " ")" = 3 ] && ! grep -q -- --full-name "$CP/git34.log" \
      && cp_has "$CP/t34" a.txt onlyg/a.o && cp_lacks "$CP/t34" n.local onlyl \
      && [ "$cp_rc" = 0 ] && [ "$(grep -c -- --full-name "$CP/git34b.log")" -ge 1 ] && [ "$(wc -l < "$CP/git34b.log" | tr -d " ")" = "$((3 + $(grep -c -- --full-name "$CP/git34b.log")))" ]'
  cp_copy t33 "$CP/repo" PATH="$CP/modegit:$PATH" FAKEGIT_MODE=collapse FAKEGIT_REAL="$CP_REALGIT"
  chk "COPY (33) a git that prints a dir of ignored files as one entry, none of those under it: the dirs with ignored files of both kinds still come out as with every entry printed (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && [ "$(cp_lst "$CP/t33")" = "$(cp_lst "$CP/t1")" ] && mixed_ok "$CP/t33"'
  # pkg/e1, a dir with ignored files of both kinds inside pkg, which holds the tracked pkg/p.txt: what stays out of it is
  # its own files, never a dir above it
  chk "COPY (35) a dir with ignored files of both kinds inside a dir a tracked file is in (pkg/e1 in pkg): the dirs above it and what is in them come over (pkg/p.txt, pkg/sub.o), with every entry printed and with the dir printed as one entry" \
    eval 'cp_has "$CP/t1" pkg/p.txt pkg/sub.o && cp_has "$CP/t33" pkg/p.txt pkg/sub.o'
  chk "COPY (36) a dir with ignored files of both kinds where nothing is copied but an empty dir a .gitignore file ignores (pkg/e1/build): the dir and that empty dir come over, pkg/e1/b.local does not, with every entry printed and with the dir printed as one entry" \
    eval '[ -d "$CP/t1/pkg/e1/build" ] && [ -d "$CP/t33/pkg/e1/build" ] && cp_lacks "$CP/t1" pkg/e1/b.local && cp_lacks "$CP/t33" pkg/e1/b.local'
  # :c, a name git would read as pathspec magic: its files are listed by git run inside it, with no pathspec
  chk "COPY (37) a dir with ignored files of both kinds whose name starts with a colon (:c), also with a git that prints it as one entry: :c/a.o comes over, :c/b.local does not" \
    eval 'cp_has "$CP/t1" :c/a.o && cp_lacks "$CP/t1" :c/b.local && cp_has "$CP/t33" :c/a.o && cp_lacks "$CP/t33" :c/b.local'
  cp_fixture "$CP/corrupt" 1 && printf '[broken\n' >> "$CP/corrupt/.git/config"
  cp_copy t17 "$CP/corrupt"
  chk "COPY (17) a repository git cannot read (a damaged .git/config): the copy is the one of a tree with no .git (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && [ "$(cp_lst "$CP/t17")" = "$(cp_lst "$CP/t4")" ]'
  cp_copy t18 "$CP/repo" PATH="$CP/modegit:$PATH" FAKEGIT_MODE=warn FAKEGIT_REAL="$CP_REALGIT"
  chk "COPY (18) a warning git writes to its stderr is not the copy's output, and the copy is the same (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && [ ! -s "$CP/t18.out" ] && [ "$(cp_lst "$CP/t18")" = "$(cp_lst "$CP/t1")" ]'
  # a git that waits for input (a shim, a prompt) while the copy's own stdin stays open: it gets none, and does not hold the copy.
  # The wait a git that got input would cost is 30 s (JNV_COPY_GIT_SECONDS) and the copy is done in under 15, a margin a loaded host keeps
  cat > "$CP/stdin_driver.py" <<'DRIVER'
import subprocess, sys, time
t0 = time.time()
p = subprocess.Popen([sys.executable, "-I"] + sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    rc = p.wait(timeout=80)
except subprocess.TimeoutExpired:
    p.kill()
    rc = -9
print("rc=%s secs=%d" % (rc, time.time() - t0))
DRIVER
  bounded "$CP/t19.out" "copy_tree.py with an open stdin" ${CP_ENV[@]+"${CP_ENV[@]}"} PATH="$CP/modegit:$PATH" FAKEGIT_MODE=stdin FAKEGIT_REAL="$CP_REALGIT" \
    JNV_COPY_GIT_SECONDS=30 "$CP_PY" "$CP/stdin_driver.py" "$REPO/tests/lib/suite/copy_tree.py" "$CP/repo" "$CP/t19"
  chk "COPY (19) a git that waits for input gets none while the copy's stdin is open: no wait for JNV_COPY_GIT_SECONDS, the same copy ($(tr '\n' ' ' < "$CP/t19.out"))" \
    eval 'grep -Eq "^rc=0 secs=([0-9]|1[0-4])$" "$CP/t19.out" && [ "$(cp_lst "$CP/t19")" = "$(cp_lst "$CP/t1")" ]'
  secs_ok() {
    local v i=0
    for v in abc "" 0 -5 1.5; do
      i=$((i + 1))
      cp_copy "t20_$i" "$CP/repo" JNV_COPY_GIT_SECONDS="$v"
      [ "$cp_rc" = 0 ] && [ "$(cp_lst "$CP/t20_$i")" = "$(cp_lst "$CP/t1")" ] || { echo "    with JNV_COPY_GIT_SECONDS='$v' (rc $cp_rc)"; return 1; }
    done
  }
  chk "COPY (20) a JNV_COPY_GIT_SECONDS that is not a number of seconds, empty, 0 or negative still lets git run: the same copy as with none" secs_ok
  # names with a space, a quote, an accent, CJK, a newline or a leading dash: the excludes file's *.local names stay out, the others come over
  mkdir -p "$CP/names"
  cp_git "$CP/names" init -q .
  CP_NAMES_OUT=("sp ace.local" 'q"uote.local' $'caf\xc3\xa9.local' $'\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e.local' -dash.local $'new\nline.local' $'d\xc3\xbcr/in ner.local')
  CP_NAMES_IN=("my notebook.ipynb" $'caf\xc3\xa9 au lait.ipynb' $'\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e.ipynb' -d.txt $'new\nline.txt' 'q"u.txt' $'d\xc3\xbcr/in ner.ipynb')
  for cp_n in ${CP_NAMES_OUT[@]+"${CP_NAMES_OUT[@]}"} ${CP_NAMES_IN[@]+"${CP_NAMES_IN[@]}"}; do
    mkdir -p "$(dirname -- "$CP/names/$cp_n")"
    printf 'x\n' > "$CP/names/$cp_n"
  done
  cp_copy t21 "$CP/names"
  chk "COPY (21) names with a space, a quote, an accent, CJK, a newline or a leading dash: those the excludes file names stay out, the others come over (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && cp_has "$CP/t21" ${CP_NAMES_IN[@]+"${CP_NAMES_IN[@]}"} && cp_lacks "$CP/t21" ${CP_NAMES_OUT[@]+"${CP_NAMES_OUT[@]}"}'
  # git's default global ignore file ($XDG_CONFIG_HOME/git/ignore), read when core.excludesFile is not set
  mkdir -p "$CP/xdg/git" "$CP/xdgrepo"
  printf '*.xdg\n' > "$CP/xdg/git/ignore"
  printf '[user]\n\tname = copy case\n\temail = copy-case@example.invalid\n[commit]\n\tgpgsign = false\n' > "$CP/gitconfig-noexcl"
  # a git older than 2.32 does not know GIT_CONFIG_GLOBAL and reads HOME/.gitconfig: this copy gets a HOME whose one has none either
  mkdir -p "$CP/home-noexcl"
  cp "$CP/gitconfig-noexcl" "$CP/home-noexcl/.gitconfig"
  cp_git "$CP/xdgrepo" init -q .
  printf 'a\n' > "$CP/xdgrepo/a.txt"; cp_git "$CP/xdgrepo" add a.txt
  printf 'x\n' > "$CP/xdgrepo/n.xdg"; printf 'x\n' > "$CP/xdgrepo/n.keep"; printf 'x\n' > "$CP/xdgrepo/w.local"
  cp_copy t25 "$CP/xdgrepo" GIT_CONFIG_GLOBAL="$CP/gitconfig-noexcl" HOME="$CP/home-noexcl"
  chk "COPY (25) git's default global ignore file, with no core.excludesFile: its names stay out (n.xdg), other files come over (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && cp_has "$CP/t25" a.txt n.keep w.local && cp_lacks "$CP/t25" n.xdg'
  # a work tree whose .git is a file (the repository, its info/exclude and all, is elsewhere), in a repository with no commit
  mkdir -p "$CP/sepsrc"
  cp_git "$CP/sepsrc" init -q --separate-git-dir "$CP/sepgitdir" .
  printf 'a\n' > "$CP/sepsrc/a.txt"; cp_git "$CP/sepsrc" add a.txt
  mkdir -p "$CP/sepgitdir/info"; printf 'scratch.txt\n' >> "$CP/sepgitdir/info/exclude"
  printf 's\n' > "$CP/sepsrc/scratch.txt"; printf 's\n' > "$CP/sepsrc/n.local"; printf 'n\n' > "$CP/sepsrc/n.txt"
  cp_copy t26 "$CP/sepsrc"
  chk "COPY (26) a work tree whose .git is a file, with no commit: the excludes of its repository apply (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && cp_has "$CP/t26" a.txt n.txt && cp_lacks "$CP/t26" scratch.txt n.local .git'
  # a work tree made by git worktree add: its .git is a file too
  mkdir -p "$CP/wtmain"
  cp_git "$CP/wtmain" init -q . && printf 'a\n' > "$CP/wtmain/a.txt" && cp_git "$CP/wtmain" add a.txt \
    && cp_git "$CP/wtmain" commit -q -m wt && cp_git "$CP/wtmain" worktree add -q "$CP/wtree" -b wtb
  printf 'n\n' > "$CP/wtree/n.txt"; printf 'l\n' > "$CP/wtree/n.local"
  cp_copy t32 "$CP/wtree"
  chk "COPY (32) a work tree made by git worktree add (its .git is a file): no .git in the copy, its files come over, what the excludes name stays out (rc $cp_rc)" \
    eval '[ -f "$CP/wtree/.git" ] && [ "$cp_rc" = 0 ] && cp_has "$CP/t32" a.txt n.txt && cp_lacks "$CP/t32" .git n.local'
  # the source spelled with a trailing slash, with .., or through a symlink
  ln -s repo "$CP/repolink"
  CP_REAL="$(cd "$CP" && pwd -P)"   # the case dir as git spells it (the temp dir may be reached through a symlink)
  spell_ok() {
    local s i=0
    for s in "$CP_REAL/repo" "$CP_REAL/repo/" "$CP_REAL/repo/../repo" "$CP_REAL/repolink" "$CP/repo/"; do
      i=$((i + 1))
      cp_copy "t28_$i" "$s"
      [ "$cp_rc" = 0 ] && [ "$(cp_lst "$CP/t28_$i")" = "$(cp_lst "$CP/t1")" ] || { echo "    with SRC $s (rc $cp_rc)"; return 1; }
    done
  }
  chk "COPY (28) the source spelled with a trailing slash, with .., or through a symlink: the same copy" spell_ok
  if [ "$(uname -s)" = Darwin ]; then
    # git lists the name as the file system holds it (decomposed) when core.precomposeunicode is off: that file stays out too
    cp_fixture "$CP/nopc" 1 && cp_git "$CP/nopc" config core.precomposeunicode false
    cp_copy t29 "$CP/nopc"
    chk "COPY (29) a name git lists decomposed (core.precomposeunicode off) and the file system holds decomposed: that .local file stays out too (rc $cp_rc)" \
      eval '[ "$cp_rc" = 0 ] && cp_lacks "$CP/t29" "$CP_NFD" scratch.txt notes.local'
  else
    echo "  -- COPY (29) is for macOS, whose git can list names composed; not run here"
  fi
  { cp_lst "$CP/repo"; cksum < "$CP/repo/.git/index"; } > "$CP/repo.after"
  chk "COPY the source tree (its files and its git index) is as it was after every copy" cmp -s "$CP/repo.before" "$CP/repo.after"
fi
# (8) a copy that fails says so and returns 1, a wrong call returns 2
cp_copy t8a "$CP/does-not-exist"
rc8a=$cp_rc
mkdir -p "$CP/t8b"
cp_copy t8b "$CP/plain"
rc8b=$cp_rc
bounded "$CP/t8c.out" "copy_tree.py (t8c)" ${CP_ENV[@]+"${CP_ENV[@]}"} "$CP_PY" -I "$REPO/tests/lib/suite/copy_tree.py" "$CP/plain"
rc8c=$?
# (13) git is never started for a tree with no .git (a Mac without developer tools would show its install prompt)
if [ "$CP_GIT" = 1 ]; then
  cp_copy t13 "$CP/plain" PATH="$CP/fakegit:$PATH" JNV_COPY_GIT_SECONDS=1 FAKEGIT_LOG="$CP/fakegit13.log"
  chk "COPY (13) a tree with no .git is copied without starting git (rc $cp_rc)" \
    eval '[ "$cp_rc" = 0 ] && [ ! -e "$CP/fakegit13.log" ] && [ "$(cp_lst "$CP/t13")" = "$(cp_lst "$CP/t4")" ]'
fi
# (14) a file that cannot be copied (a named pipe): the rest is copied, rc 1, the message names it
mkdir -p "$CP/fifosrc"
printf 'k\n' > "$CP/fifosrc/ok.txt"
if mkfifo "$CP/fifosrc/pipe" 2> /dev/null; then
  cp_copy t14 "$CP/fifosrc"
  chk "COPY (14) a file that cannot be copied (a named pipe): rc 1, a line for it (its path and why) in the message, no traceback, the other files copied (rc $cp_rc)" \
    eval '[ "$cp_rc" = 1 ] && grep -q "^copy_tree: " "$CP/t14.out" && grep -q "^  .*/pipe: .*named pipe" "$CP/t14.out" && ! grep -q Traceback "$CP/t14.out" && cp_has "$CP/t14" ok.txt'
else
  echo "  -- COPY (14) needs mkfifo; not run here"
fi
chk "COPY (8) a source that is not there, a destination that is: rc 1 and a copy_tree: message, no traceback; a wrong call: rc 2 and the usage (rc $rc8a, $rc8b, $rc8c)" \
  eval '[ "$rc8a" = 1 ] && [ "$rc8b" = 1 ] && [ "$rc8c" = 2 ] && grep -q "^copy_tree: " "$CP/t8a.out" && grep -q "^copy_tree: " "$CP/t8b.out" \
    && ! grep -q Traceback "$CP/t8a.out" "$CP/t8b.out" "$CP/t8c.out" && grep -q "^usage: " "$CP/t8c.out"'
# (23) more files that cannot be copied than the message lists: it names five and the copy is still rc 1
mkdir -p "$CP/fifosrc7"
printf 'k\n' > "$CP/fifosrc7/ok.txt"
if mkfifo "$CP/fifosrc7/p1" "$CP/fifosrc7/p2" "$CP/fifosrc7/p3" "$CP/fifosrc7/p4" "$CP/fifosrc7/p5" "$CP/fifosrc7/p6" "$CP/fifosrc7/p7" 2> /dev/null; then
  cp_copy t23 "$CP/fifosrc7"
  chk "COPY (23) seven files that cannot be copied: rc 1 and the message names five of them ($(grep -c '^  ' "$CP/t23.out") lines, rc $cp_rc)" \
    eval '[ "$cp_rc" = 1 ] && [ "$(grep -c "^  " "$CP/t23.out")" = 5 ] && cp_has "$CP/t23" ok.txt'
else
  echo "  -- COPY (23) needs mkfifo; not run here"
fi
# (22) the helper's functions, called from a script: a name as macOS and as Linux keep it, the entries git prints, no work on
# names when nothing is left out, a copy error that is not a list of files
cat > "$CP/unit_check.py" <<'UNIT'
import sys
sys.dont_write_bytecode = True   # python3 -I does not read the run's PYTHONDONTWRITEBYTECODE: loading the module would leave a .pyc in the tree
import importlib.util, io
spec = importlib.util.spec_from_file_location("copy_tree", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
nfd, nfc = "é.local", "é.local"
m.sys.platform = "linux"
assert m.key(nfd) == nfd, "key changed a name off macOS"
m.sys.platform = "darwin"
assert m.key(nfd) == nfc and m.key(nfc) == nfc, "key did not compose a name on macOS"
real_git = m.git
m.git = lambda src, *a: b"a.o\0dir/\0"
assert m.ignored("x", "--e") == ["a.o", "dir/"], m.ignored("x", "--e")
m.git = lambda src, *a: b""
assert m.ignored("x", "--e") == []
m.git = lambda src, *a: None
assert m.ignored("x", "--e") is None
m.git = real_git
calls = []
real_key = m.key
m.key = lambda p: (calls.append(p), real_key(p))[1]
sk = m.make_skip("/s", set())
assert sk("/s/pkg", ["a", "b"]) == set() and not calls, "make_skip worked on names with nothing to leave out"
sk = m.make_skip("/s", {"pkg/b"})
assert sk("/s/pkg", ["a", "b"]) == {"b"} and calls, "make_skip missed pkg/b"
assert sk("/s", ["pkg", "b"]) == set(), "make_skip took a name at the top for pkg/b"
m.key = real_key
def boom(*a, **k):
    raise m.shutil.Error("not a list")
m.shutil.copytree = boom
err = io.StringIO()
m.sys.stderr = err
rc = m.main(["copy_tree", "/nowhere-src", "/nowhere-dst"])
assert rc == 1 and "not a list" in err.getvalue() and "Traceback" not in err.getvalue(), (rc, err.getvalue())
print("unit ok")
UNIT
bounded "$CP/t22.out" "copy_tree.py unit check" "$CP_PY" -I "$CP/unit_check.py" "$REPO/tests/lib/suite/copy_tree.py"
rc22=$?
chk "COPY (22) the helper's own functions give what they promise: names as each OS keeps them, the entries git prints, no work on names when nothing is left out, a copy error that is no list of files (rc $rc22: $(tail -1 "$CP/t22.out"))" \
  eval '[ "$rc22" = 0 ] && grep -q "^unit ok$" "$CP/t22.out"'
# (30) no program of this block wrote bytecode into the tree it tests: under python3 -I the run's PYTHONDONTWRITEBYTECODE is not read, so a
# program that loads a module of the tree sets sys.dont_write_bytecode itself (only tests/lib/suite: the folder of the module the unit check
# loads, where another section's file under the parallel runner would not be)
# A valid bytecode file already in the tree is read and not written again, so the same unit check also loads a copy of the module that has
# none to read: there a program that did not set the flag leaves __pycache__ at once.
mkdir -p "$CP/bytecode/suite"
cp "$REPO/tests/lib/suite/copy_tree.py" "$CP/bytecode/suite/copy_tree.py"
bounded "$CP/t30.out" "copy_tree.py unit check on a copy of the module" "$CP_PY" -I "$CP/unit_check.py" "$CP/bytecode/suite/copy_tree.py"
cp_bytecode() {
  [ -z "$(find "$REPO/tests/lib/suite" -name '*.pyc' -newer "$CP_STAMP" 2> /dev/null)" ] && [ ! -e "$CP/bytecode/suite/__pycache__" ] \
    && grep -q "^unit ok$" "$CP/t30.out"
}
chk "COPY (30) no bytecode file is written by the programs of this block, under tests/lib/suite or beside a copy of the module$(find "$REPO/tests/lib/suite" "$CP/bytecode" -name '*.pyc' -newer "$CP_STAMP" 2> /dev/null | sed 's/^/ [/;s/$/]/' | tr -d '\n')" cp_bytecode

# ── B11 QUIET: a section that cannot decide its timing runs again alone ─
echo "B11 QUIET: a section that could not decide runs again alone (D30)"
CASE_RUNS="$CASE_RUNS_B11"
case_wait

# ── B12 RCONC: tests/run_concurrent.sh takes a copy as ended on proof ─
echo "B12 RCONC: a copy's suite is ended by its status, its pid gone or its pid proven not the runner's child"
CASE_RUNS="$CASE_RUNS_B12"
case_wait

# ── B13 LIFE: a helper of 10 s or more ends with this spec ─
echo "B13 LIFE: a helper of 10 s or more ends with this spec"
# life_now: the time in seconds to the millisecond (bash 5's EPOCHREALTIME where there is one)
life_now() {
  if [ -n "${EPOCHREALTIME:-}" ]; then printf '%s' "${EPOCHREALTIME/,/.}"
  else perl -MTime::HiRes=time -e 'printf "%.3f", time'; fi
}
# life_took A B LOW HIGH: B - A is from LOW to HIGH seconds
life_took() { perl -e 'exit !($ARGV[1] - $ARGV[0] >= $ARGV[2] && $ARGV[1] - $ARGV[0] <= $ARGV[3])' "$1" "$2" "$3" "$4"; }
# life_end MODE: the unit of jnv_life. A helper (a perl with JNV_LIFE, as every helper of this spec is) whose owner is a
# stand-in this check starts (a perl that sleeps through jnv_life under an alarm): the helper still runs a moment after
# it has set up, while its owner runs, and ends within 2 s after the owner is stopped by pid; with MODE term it had
# caught a TERM and got one first, so that only the poll can end it. The helper writes LIFE_MARK once it has set up, and
# the clock starts at the stop of the owner, never at a start a loaded machine stretches. The answers are in
# LIFE_RUN (the helper was running), LIFE_GONE and LIFE_T0, LIFE_T1.
life_end() {
  local mode="$1" own hp n=0 mark="$W/life.$1"
  rm -f "$mark"
  perl -e 'alarm 40; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 30 < /dev/null > /dev/null 2>&1 &
  own=$!
  if [ "$mode" = term ]; then
    JNV_SPEC_OWNER="$own" LIFE_MARK="$mark" perl -e 'alarm 50; $SIG{TERM} = sub { }; open(my $f, ">", $ENV{LIFE_MARK}) and close $f; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 40 < /dev/null > /dev/null 2>&1 &
  else
    JNV_SPEC_OWNER="$own" LIFE_MARK="$mark" perl -e 'alarm 50; open(my $f, ">", $ENV{LIFE_MARK}) and close $f; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 40 < /dev/null > /dev/null 2>&1 &
  fi
  hp=$!
  until [ -e "$mark" ] || [ "$n" -ge 900 ]; do sleep 0.1; n=$((n + 1)); done
  [ "$mode" != term ] || kill -TERM "$hp" 2> /dev/null
  sleep 1.5
  if gone_pid "$hp"; then LIFE_RUN=0; else LIFE_RUN=1; fi
  LIFE_T0="$(life_now)"
  kill -KILL "$own" 2> /dev/null && wait "$own" 2> /dev/null
  n=0
  until gone_pid "$hp" || [ "$n" -ge 200 ]; do sleep 0.05; n=$((n + 1)); done
  LIFE_T1="$(life_now)"
  if gone_pid "$hp"; then LIFE_GONE=1; else LIFE_GONE=0; fi
  kill -KILL "$hp" 2> /dev/null && wait "$hp" 2> /dev/null
  return 0
}
# life_after MODE: life_end, then the three answers; a failure says what each was
life_after() {
  life_end "$1"
  [ "$LIFE_RUN" = 1 ] && [ "$LIFE_GONE" = 1 ] && life_took "$LIFE_T0" "$LIFE_T1" 0 2 && return 0
  echo "    $1: the helper ran while its owner ran: $LIFE_RUN; it was gone: $LIFE_GONE; the owner stopped at $LIFE_T0, the helper gone at $LIFE_T1 (within 2 s wanted)"
  return 1
}
life_kill() { life_after kill; }
life_term() { life_after term; }
chk "life: a helper that sleeps through jnv_life runs while its owner runs and ends within 2 s after the owner is stopped by pid" life_kill
chk "life: one that caught a TERM and got one still ends within 2 s after its owner" life_term
# life_cap: with the owner alive, jnv_life(2) ends at its own length (its clock counts whole seconds, so 1 to 2.5 s after the
# helper has set up), and not at its first poll
life_cap() {
  local own hp n=0 mark="$W/life.cap"
  rm -f "$mark"
  perl -e 'alarm 40; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 30 < /dev/null > /dev/null 2>&1 &
  own=$!
  JNV_SPEC_OWNER="$own" LIFE_MARK="$mark" perl -e 'alarm 20; open(my $f, ">", $ENV{LIFE_MARK}) and close $f; eval $ENV{JNV_LIFE}; jnv_life(2)' < /dev/null > /dev/null 2>&1 &
  hp=$!
  until [ -e "$mark" ] || [ "$n" -ge 900 ]; do sleep 0.1; n=$((n + 1)); done
  LIFE_T0="$(life_now)"
  n=0
  until gone_pid "$hp" || [ "$n" -ge 200 ]; do sleep 0.05; n=$((n + 1)); done
  LIFE_T1="$(life_now)"
  if gone_pid "$hp"; then LIFE_GONE=1; else LIFE_GONE=0; fi
  kill -KILL "$hp" 2> /dev/null && wait "$hp" 2> /dev/null
  kill -KILL "$own" 2> /dev/null && wait "$own" 2> /dev/null
  [ "$LIFE_GONE" = 1 ] && life_took "$LIFE_T0" "$LIFE_T1" 0.7 4 && return 0
  echo "    gone: $LIFE_GONE; the helper had set up at $LIFE_T0 and was gone at $LIFE_T1 (0.7 to 4 s wanted)"
  return 1
}
chk "life: jnv_life(2) with its owner alive ends at its own length, within 4 s" life_cap
# life_watch: the unit of JNV_WATCH. Four targets (perls this spec starts that name the run dir and sleep through
# jnv_life, a TERM ends them), each with a watcher started from the run dir, as a nested run starts one: 1 whose owner
# is a stand-in, 2 that gets a TERM, 3 whose target is stopped, 4 given a start that is not its target's, with a
# stand-in owner; watcher 1 is started with a pipe to a reader on a descriptor above 2, which it must not keep (a
# reader that waits for the end of the pipe would wait for the watcher). No stop of this run finds a watcher:
# run_procs.py scan lists the four targets and none of the watchers. Then at once the two stand-ins are stopped by pid, watcher 2 gets a TERM and target 3 is stopped by pid:
# within 2 s every watcher is gone, targets 1 and 2 with them (stopped by their watchers), and target 4 still runs.
life_watch() {
  local i o1 o4 t1 t2 t3 t4 w1 w2 w3 w4 rd scan n=0 bad="" t0 te
  perl -e 'alarm 40; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 30 < /dev/null > /dev/null 2>&1 &
  o1=$!
  perl -e 'alarm 40; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 30 < /dev/null > /dev/null 2>&1 &
  o4=$!
  for i in 1 2 3 4; do
    perl -e 'alarm 40; $SIG{TERM} = sub { exit 0 }; eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' "$W/life.watch.$i" sleep 30 < /dev/null > /dev/null 2>&1 &
    eval "t$i=\$!"
  done
  rm -f "$W/life.watch.pipe"; mkfifo "$W/life.watch.pipe"
  perl -e 'alarm 40; open(my $f, "<", $ARGV[0]) or exit 1; 1 while <$f>; exit 0' "$W/life.watch.pipe" < /dev/null > /dev/null 2>&1 &
  rd=$!
  w1="$(cd "$W" && JNV_SPEC_OWNER="$o1" perl -e 'eval $ENV{JNV_WATCH}; die $@' "$t1" "$(jnv_proc_ident "$t1")" 30 9> "$W/life.watch.pipe")"
  w2="$(cd "$W" && perl -e 'eval $ENV{JNV_WATCH}; die $@' "$t2" "$(jnv_proc_ident "$t2")" 30)"
  w3="$(cd "$W" && perl -e 'eval $ENV{JNV_WATCH}; die $@' "$t3" - 30)"
  w4="$(cd "$W" && JNV_SPEC_OWNER="$o4" perl -e 'eval $ENV{JNV_WATCH}; die $@' "$t4" "Thu Jan  1 00:00:00 1970" 30)"
  until gone_pid "$rd" || [ "$n" -ge 20 ]; do sleep 0.1; n=$((n + 1)); done
  gone_pid "$rd" || bad="$bad watcher 1 keeps the pipe it was started with (its reader $rd got no end of it in 2 s);"
  n=0
  scan="$(python3 -I "$JNV_REPO/tests/lib/suite/run_procs.py" scan 2> /dev/null | awk -F '\t' '{ print " " $1 " " }' | tr -d '\n')"
  for i in "$t1" "$t2" "$t3" "$t4"; do case "$scan" in *" $i "*) ;; *) bad="$bad target $i not found by the scan;" ;; esac; done
  for i in "$w1" "$w2" "$w3" "$w4"; do
    case "$i" in ''|*[!0-9]*) bad="$bad a watcher did not start ('$i');"; continue ;; esac
    case "$scan" in *" $i "*) bad="$bad watcher $i found by the scan;" ;; esac
    gone_pid "$i" && bad="$bad watcher $i gone before its time;"
  done
  t0="$(life_now)"
  kill -KILL "$o1" "$o4" "$t3" 2> /dev/null; wait "$o1" "$o4" "$t3" 2> /dev/null
  [ -z "$w2" ] || kill -TERM "$w2" 2> /dev/null
  until { gone_pid "$w1" && gone_pid "$w2" && gone_pid "$w3" && gone_pid "$w4" && gone_pid "$t1" && gone_pid "$t2"; } || [ "$n" -ge 40 ]; do
    sleep 0.1; n=$((n + 1))
  done
  te="$(life_now)"
  for i in "$w1" "$w2" "$w3" "$w4" "$t1" "$t2"; do gone_pid "$i" || bad="$bad $i still runs;"; done
  gone_pid "$t4" && bad="$bad target 4 ($t4) was stopped though its start is not the one its watcher was given;"
  life_took "$t0" "$te" 0 2 || bad="$bad the events at $t0, all gone at $te (within 2 s wanted);"
  for i in "$w1" "$w2" "$w3" "$w4"; do gone_as "$i" JNV_WATCH || kill -KILL "$i" 2> /dev/null; done
  kill -KILL "$t1" "$t2" "$t4" "$rd" 2> /dev/null; wait "$t1" "$t2" "$t4" "$rd" 2> /dev/null
  [ -z "$bad" ] && return 0
  echo "   $bad"
  return 1
}
chk "life: the watcher of what cannot sleep through jnv_life keeps no descriptor of its parent, is found by no stop, stops its target once its owner is gone or on a TERM, ends with its target, and never signals a process with another start" life_watch
# life_text_bad FILE: the lines of FILE (code, not comments) that hold a sleep of 10 s or more outside a line that calls
# jnv_life, or a sleep that never ends. What only looks like one is allowed, by its text:
#   gone_as ... "sleep 300"   a check of a helper's command line (the helper's arguments end in the words sleep 300)
#   sleep 99                  the command text of a leak record (a line of a file, never run)
life_text_bad() {
  awk '
    /^[ \t]*#/ { next }
    /jnv_life/ { next }
    /gone_as .*"sleep [0-9]+"/ { next }
    /sleep 99/ { next }
    /sleep[ \t]+[0-9][0-9]+/ || /sleep.*while[ ]1/ { printf "%d: %s\n", NR, $0 }
  ' "$1"
}
# life_text_case: the check finds the lines it is for, and only those (a planted file), and this spec has none
life_text_case() {
  local f="$W/life.text" bad
  {
    printf "perl -e 'sleep %s' marker\n" 300
    printf 'exec perl -e "alarm 9; sleep %s while %s"\n' 300 1
    printf "perl -e '%s' sleep %s\n" 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' 300
    printf '# a comment about sleep %s\n' 300
    printf 'gone_as "$pid" "sleep %s" || alive=1\n' 300
    printf 'sleep 0.1; sleep 2; sleep %s\n' 9
  } > "$f"
  bad="$(life_text_bad "$f" | cut -d: -f1 | tr '\n' ' ')"
  [ "$bad" = "1 2 " ] || { echo "    the planted file's bad lines: '$bad' (1 2 wanted)"; return 1; }
  bad="$(life_text_bad "$0")"
  [ -z "$bad" ] || { printf '%s\n' "$bad" | head -n 5 | cut -c1-160 | sed 's/^/    /'; return 1; }
}
chk "life: this spec holds no sleep of 10 s or more outside a call of jnv_life, and no sleep that never ends (the check finds the planted ones)" life_text_case

# ── B14 PARTS: a suite in parts ─────────────────────────
echo "B14 PARTS: a suite in parts (JNV_SUITE_PART=K/N): the split of tests/run_all.sh, a suite run in parts"
CASE_RUNS="$CASE_RUNS_B14"
case_wait
# b14_split N LINE...: "PART:NAME|" for each row of jnv_sec_parts N, in a shell that sources the runner and runs the
# jnv_sec_step and jnv_sec_add LINEs (and its status, after a last "rc=N|")
b14_split() {
  local n="$1"
  shift
  ( set -u
    source "$REPO/tests/lib/suite/sections.sh"
    for l in "$@"; do eval "$l"; done
    jnv_sec_parts "$n" ) 2>&1 | cut -f 1,2 | tr '\t\n' ':|'
  printf 'rc=%s|' "${PIPESTATUS[0]}"
}
B14_TABLE=('jnv_sec_step "cargo test" 7' 'jnv_sec_step audit 1' 'jnv_sec_step "cargo build" every'
  'jnv_sec_add 2 B 6 1 true' 'jnv_sec_add 2 L 5 1 true' 'jnv_sec_add 2 C 4 1 true' 'jnv_sec_add 2 F 4 2 true'
  'jnv_sec_add 2 W 3 1 true' 'jnv_sec_add 2 S 2 1 true' 'jnv_sec_add 2 E 2 1 true' 'jnv_sec_add 2 X 1 1 true'
  'jnv_sec_step "no leftover processes" every')
chk "PARTS (11) the split: the costliest first, each to the part that costs least so far (the first of equal ones), steps and sections alike, every part's in every part, in print order" \
  eval '[ "$(b14_split 2 ${B14_TABLE[@]+"${B14_TABLE[@]}"})" = "1:cargo test|2:audit|every:cargo build|2:B|2:L|1:C|1:F|2:W|2:S|1:E|1:X|every:no leftover processes|rc=0|" ]'
chk "PARTS (11) equal costs alternate in print order, and a section that cannot fill a part leaves it empty" \
  eval '[ "$(b14_split 2 "jnv_sec_step a 3" "jnv_sec_step b 3" "jnv_sec_step c 3" "jnv_sec_step d 3")" = "1:a|2:b|1:c|2:d|rc=0|" ] \
    && [ "$(b14_split 5 "jnv_sec_step a 3" "jnv_sec_add 1 b 2 1 true" "jnv_sec_step c every")" = "1:a|2:b|every:c|rc=0|" ]'
# a table of 60 made up costs (a fixed sequence), split into 2, 3, 4 and 7 parts: every row once, and the parts' costs
# within the largest cost of a row, the split's own bound
b14_bound() {
  local n i=0 c=7 out lines
  lines=()
  while [ "$i" -lt 60 ]; do
    c=$(( (c * 1103 + 12345) % 3001 ))
    lines[$i]="jnv_sec_step s$i $(( c % 977 + 1 ))"
    i=$((i + 1))
  done
  for n in 2 3 4 7; do
    out="$( ( set -u; source "$REPO/tests/lib/suite/sections.sh"; for l in ${lines[@]+"${lines[@]}"}; do eval "$l"; done; jnv_sec_parts "$n" ) )"
    printf '%s\n' "$out" | awk -F '\t' -v n="$n" '
      { c[$1] += $3; if ($3 > big) big = $3; rows++; if (seen[$2]++) bad = 1 }
      END { lo = -1; for (k = 1; k <= n; k++) { if (c[k] > hi) hi = c[k]; if (lo < 0 || c[k] < lo) lo = c[k] }
            if (rows != 60 || bad || hi - lo > big) { printf "    %d parts: %d rows, costs from %d to %d, the largest row %d\n", n, rows, lo, hi, big; exit 1 } }' \
      || return 1
  done
}
chk "PARTS (12) on 60 made-up costs in 2, 3, 4 and 7 parts every row is in one part and the parts' costs differ by at most the largest row's" b14_bound
chk "PARTS (12) a step with a COST that is no whole number or every, or with no name, stops the table (exit 2)" \
  eval 'case "$(b14_split 2 "jnv_sec_step x abc")" in *"COST must be whole seconds or every"*"rc=2|") ;; *) false ;; esac \
    && case "$(b14_split 2 "jnv_sec_step \"\" 3")" in *"no name"*"rc=2|") ;; *) false ;; esac'
# b14_guarded FILE: every step tests/run_all.sh reports from its own shell (`section "NAME" "$..."`, code lines) is a
# jnv_sec_step, one of a single part inside its own `if jnv_sec_on "NAME"; then ... fi` block, and every jnv_sec_step
# is reported; each line that breaks this is printed. (Read, not run.)
b14_guarded() {
  awk '
    /^[ \t]*#/ { next }
    /^jnv_sec_step "[^"]+" [^ \t]+/ { s = $0; sub(/^jnv_sec_step "/, "", s); name = s; sub(/".*$/, "", name)
      cost = s; sub(/^[^"]*" /, "", cost); sub(/[ \t].*$/, "", cost); step[name] = cost; order[++n] = name; next }
    /^[ \t]*if jnv_sec_on "[^"]+"; then[ \t]*$/ { s = $0; sub(/^[ \t]*if jnv_sec_on "/, "", s); sub(/".*$/, "", s)
      ind = $0; sub(/[^ \t].*$/, "", ind); open[++sp] = s; at[sp] = length(ind); next }
    /^[ \t]*fi[ \t]*$/ { ind = $0; sub(/[^ \t].*$/, "", ind); if (sp > 0 && at[sp] == length(ind)) sp--; next }
    /^[ \t]*section "[^"]+" "\$/ { s = $0; sub(/^[ \t]*section "/, "", s); sub(/".*$/, "", s); called[s] = NR
      g = 0; for (i = 1; i <= sp; i++) if (open[i] == s) g = 1
      if (!(s in step)) { printf "    line %d: section \"%s\" is no jnv_sec_step\n", NR, s; bad = 1 }
      else if (step[s] != "every" && !g) { printf "    line %d: section \"%s\" is not in its if jnv_sec_on block\n", NR, s; bad = 1 } }
    END { for (i = 1; i <= n; i++) if (!(order[i] in called)) { printf "    jnv_sec_step \"%s\" is never reported\n", order[i]; bad = 1 }
          if (n < 2) { print "    no jnv_sec_step lines"; bad = 1 }
          exit bad }' "$1"
}
chk "PARTS (13) run_all.sh: each step it reports is a jnv_sec_step, each of one part inside its if jnv_sec_on block, and each jnv_sec_step is reported" \
  b14_guarded "$REPO/tests/run_all.sh"
# b14_refused LABEL WANT SED: a copy of run_all.sh edited by SED fails b14_guarded, naming WANT
b14_refused() {
  sed "$3" "$REPO/tests/run_all.sh" > "$W/ra_parts.$1"
  if b14_guarded "$W/ra_parts.$1" > "$W/ra_parts.$1.out"; then echo "    the copy passed"; return 1; fi
  grep -qF -- "$2" "$W/ra_parts.$1.out" && return 0
  sed 's/^/  /' "$W/ra_parts.$1.out"
  return 1
}
chk "PARTS (13) b14_guarded names a step run outside its block, a block of another step, a step not in the split and a jnv_sec_step never reported" \
  eval 'b14_refused open "\"web timing\" is not in its if jnv_sec_on block" "s/^if jnv_sec_on \"web timing\"; then\$/if true; then/" \
    && b14_refused other "\"web timing\" is not in its if jnv_sec_on block" "s/^if jnv_sec_on \"web timing\"; then\$/if jnv_sec_on \"web engine\"; then/" \
    && b14_refused undeclared "section \"web timing\" is no jnv_sec_step" "/^jnv_sec_step \"web timing\" /d" \
    && b14_refused ghost "jnv_sec_step \"ghost\" is never reported" "s/^jnv_sec_step \"web timing\" 515\$/&\\
jnv_sec_step \"ghost\" 5/"'
chk "PARTS (14) run_all.sh checks JNV_SUITE_PART before its first step, and its summary ends with the plan lines" \
  eval 'ra_in_order "jnv_sec_jobs" "jnv_sec_part" "section \"isolation audit\"" && ra_in_order "for s in " "jnv_sec_plan_lines" "exit \$FAIL"'
chk "PARTS (14) a section's run never gets JNV_SUITE_PART" grep -q -- '-u JNV_SUITE_PART ' "$REPO/tests/lib/suite/sections.sh"


# ── B15 RERUN: on a runner a section that failed beside others runs again alone ─
echo "B15 RERUN: on a runner (JNV_SUITE_RERUN=1) a section that failed beside others runs again alone, and that run decides"
CASE_RUNS="$CASE_RUNS_B15"
case_wait
chk "RERUN (11) a section's run never gets JNV_SUITE_RERUN" grep -q -- '-u JNV_SUITE_RERUN ' "$REPO/tests/lib/suite/sections.sh"
chk "RERUN (11) run_all.sh's summary names the sections that ran again alone, after the sections and before the plan lines" \
  ra_in_order "for s in " "jnv_sec_rerun_lines" "jnv_sec_plan_lines"

echo
[ -z "$HUP_NOTE" ] || echo "$HUP_NOTE"
# (its own time, in the suite's output too, where the sections run at once)
echo "sections spec: $SECONDS s"
if [ "$FAILS" -eq 0 ]; then echo "ALL SECTIONS SPEC CHECKS PASSED"; else echo "$FAILS SECTIONS SPEC CHECKS FAILED"; fi
exit $((FAILS > 0))
