#!/usr/bin/env bash
# Runtime isolation spec. Every run of the suite lives in a run dir of its
# own (tests/lib/suite/test_env.sh), runs tmux on a private server
# (tests/lib/screen/tmux.sh) and only ever signals processes it provably started
# (tests/lib/suite/run_procs.py). Two suites at once must never share a path, a
# tmux server or a process, and neither may touch the user's own state.
#
#   bash tests/spec/suite/isolation_spec.sh
#
# S1 environment, S2 unique and removed run dirs and the exit hooks, S3 nvim,
# S4 tmux, S5 processes, S6 backend and kernel (tests/e2e/isolation_spec.py).
#
# S5 runs right after S1. Each fresh run in S2 owns its run dir and calls
# `run_procs.py cleanup` (scan --kill) when it exits, and jnv_tmux_stop in S4
# stops what `run_procs.py snapshot` lists. A finder that lists processes this
# run did not start would signal them, so it has to be caught before anything
# acts on what it finds: S5 checks that scan refuses a run dir test_env.sh did
# not make, and never takes a process that was running before the run dir
# was made or a parent of its own; that snapshot never starts from pid 1,
# this script's parent or an orphan outside the run; and, with one fresh run
# (whose exit stops what its finder takes, so it comes last), that a process
# someone else started that refers to a run is neither listed, snapshotted,
# reaped nor stopped by it, also when its parent is pid 1 (a holder of a
# run file in a session of its own, a tmux server started in the run dir, a
# `(cmd &)` job, a tail left by a shell that exited), while what the run
# started is: a double-forked process, a tmux server and its pane after
# their script was KILLed, an orphan in that pane's session. A stop of a pane
# (snapshot --tty, which the stops of tests/lib/screen/tmux.sh pass) lists, besides
# what runs under the pane, the process that holds the pane's terminal on fd 0
# to 2 and has lost its parent and its session (what is left of a pane's
# program once it is killed: an nvim server whose TUI is gone), and nothing
# outside the run: not a process of another tmux server's pane, not one that
# holds the pane's terminal on another fd. Scan also lists a session leader
# whose command line names a backend dir under the run's runtime dir (a kernel
# or the backend's guard), and neither one that names only the run dir nor a
# process that names such a dir but leads no session. When S5 cannot show
# that scan and snapshot are selective, S2 and S4 fail without running, and
# this script leaves without running its exit hooks, because the hook of the
# shell that owns a run dir runs scan --kill as well.
#
# What this script starts that no run of its own takes (a double-forked log
# holder, a (cmd &) job, a tail -F, a tmux server of its own, the processes
# and dirs of the killed runs of the sweep checks) is recorded by pid in files
# of its run dir, and its exit hook stops it from those files: a stop at any
# moment (a Ctrl-C of the suite, a TERM) leaves none of it, while the run's
# own cleanup takes only what names or holds a file of the run. Every helper of
# 10 s or more also sleeps through jnv_life (exported at the top, with the pid of
# this shell, which it polls every 0.5 s), so that it ends within 2 s after this
# shell is gone when no exit hook ran either (a KILL, or a stop the runner could
# not prove to be the run's): S7 reads this script's own text for a sleep that
# does not.
#
# S2 also checks the exit hooks and signals (HUP like TERM; a write to a
# closed pipe, of stdout, of stderr or of both, exits 141 through the hooks
# and leaves nothing to come out later, also of a hook that ignores SIGPIPE,
# under this script's bash and under bash 3.2), that a caller's
# Python and matplotlib settings and JUPYNVIM_RUNTIME_DIR stay out of a run
# and an interactive python's history stays in it, that a run's owner removes the tmux socket a
# killed script left, and that the next run sweeps a run whose owner was
# killed (and nothing else): while a section of that run still runs it
# leaves the dir, a later sweep removes it once (owner file last), and a
# kept run is never swept, killed or not. A run made with JNV_EXIT_STATUS
# leaves its exit status in that file as the last thing it does (7 for an
# exit 7, 143 after a TERM), and what it starts does not see the variable. A
# sweep decides that a run is dead only on proof: with a live run, a dead one
# and a ps first on the sweep's PATH that fails the way a loaded host does
# (nothing printed, a short or cut off listing, the live run's owner left
# out, every listing failing), the live run's dir, owner file and sleep stay,
# the dead run is removed (or stays when there is no listing at all), scan,
# cleanup, snapshot and reap end 2 without a listing and signal nothing, a
# dir that a live sweep claimed is left to it, and a sweep with no dead run
# reads the process table once. A caller's JNV_KEEP_RUN does not
# reach the runs this script starts (fresh_run drops it): only the kept-run
# check asks for a kept run, with iso_keep_nested=1. S4 also checks that
# tmux run around the wrapper finds no server outside the run, that a
# subshell gets a tmux server of its own, and that the screen tests' barriers
# (nv_sync, jnv_wait_nvim_exit) wait for nvim.
set -u
# Every helper of 10 s or more that this script starts (a nested run's, a pane's, a double-forked one) sleeps through
# jnv_life: it polls this shell every 0.5 s and ends within a poll of this shell's end, however that end came (a stop of
# the suite, a KILL), or at its own length. What no stop of the runner can prove to be the run's (a process that names
# nothing of it, its parent gone, in a group and session of its own) then still ends by itself. A helper calls
# `eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])` and ends its arguments with the words `sleep N`, so that its command line
# keeps the text its checks look for; a perl that keeps its own arguments calls jnv_life(N).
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
# The run this script was given, if any. When sourcing below makes a new run
# instead, this script owns that run dir.
iso_inherited_root="${JNV_RUN_ROOT:-}"
source "$(dirname "$0")/../../lib/suite/test_env.sh" || {
  echo "FAIL test env: tests/lib/suite/test_env.sh could not be sourced"
  echo
  echo "1 ISOLATION CHECKS FAILED"
  exit 1
}

FAILS=0
# chk NAME CMD...: run CMD, print "  ok NAME" or "FAIL NAME", count failures;
# returns CMD's verdict so a caller can act on it
chk() {
  local name="$1"; shift
  if "$@"; then echo "  ok $name"; return 0; fi
  echo "FAIL $name"; FAILS=$((FAILS + 1)); return 1
}
not() { ! "$@"; }
# is_under PATH BASE: PATH is BASE or inside it, both resolved
is_under() {
  [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 1
  python3 -I -c '
import os, sys
p, b = (os.path.realpath(a) for a in sys.argv[1:3])
sys.exit(0 if p == b or p.startswith(b.rstrip(os.sep) + os.sep) else 1)' "$1" "$2"
}
is_dir_under() { [ -n "${1:-}" ] && [ -d "$1" ] && is_under "$1" "$2"; }
mode_is() {
  [ -e "${2:-}" ] && python3 -I -c '
import os, stat, sys
sys.exit(0 if "%o" % stat.S_IMODE(os.stat(sys.argv[2]).st_mode) == sys.argv[1] else 1)' "$1" "$2"
}
gone() { [ -n "${1:-}" ] && [ ! -e "$1" ]; }
# poll_for SECS CMD...: CMD every 0.1 s until it succeeds; 1 on timeout
poll_for() {
  local n=0 max=$(( $1 * 10 )); shift
  until "$@"; do
    n=$((n + 1)); [ "$n" -ge "$max" ] && return 1
    sleep 0.1
  done
}
# deadline SECS CMD...: CMD with its exit status, or 142 when it is still
# running after SECS seconds; then CMD and every process it started are
# stopped, by pid, so a child that hangs fails its check instead of stalling
# the spec or leaving a grandchild behind that holds its output open. INT,
# TERM and HUP are passed on to CMD.
deadline() {
  python3 -I -c '
import os, signal, subprocess, sys
try:
    p = subprocess.Popen(sys.argv[2:])
except OSError as e:
    print("deadline: %s: %s" % (sys.argv[2], e), file=sys.stderr)
    sys.exit(127)
for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(s, lambda n, f: p.send_signal(n))
try:
    rc = p.wait(timeout=float(sys.argv[1]))
except subprocess.TimeoutExpired:
    rows = [r.split() for r in subprocess.run(["ps", "-A", "-o", "pid=,ppid="],
            capture_output=True, text=True).stdout.splitlines()]
    tree, todo = [], [p.pid]
    while todo:
        q = todo.pop()
        tree.append(q)
        todo += [int(a) for a, b in rows if int(b) == q and int(a) not in tree]
    for q in tree:
        try:
            os.kill(q, signal.SIGKILL)
        except OSError:
            pass
    p.wait()
    print("deadline: stopped after %ss: %s" % (sys.argv[1], " ".join(sys.argv[2:])),
          file=sys.stderr)
    sys.exit(142)
sys.exit(rc if rc >= 0 else 128 - rc)' "$@"
}

R="${JNV_RUN_ROOT:-}"
REPO="${JNV_REPO:-}"
PROCS="$REPO/tests/lib/suite/run_procs.py"

# Background processes this script started are stopped on any exit, by pid.
# The exit hooks run in a subshell, where `jobs` lists nothing, so iso_bg
# records each pid as it starts, and only a pid that is still a child of this
# shell is signalled: one that ended and was waited for may be someone
# else's by now.
ISO_BG=""
iso_bg() { ISO_BG="$ISO_BG $1"; }
_iso_cleanup() {
  local kids p
  kids=" $(ps -A -o pid=,ppid= | awk -v me="$$" '$2 == me { printf "%s ", $1 }')"
  # (ISO_EXIT_TRACE: S2's check of this script's own early way out reads this
  # listing; written by a program, which takes nothing of this shell's buffer)
  [ -z "${ISO_EXIT_TRACE:-}" ] || env printf 'kids=[%s]\n' "$kids" >> "$ISO_EXIT_TRACE"
  for p in $ISO_BG; do
    case "$kids" in *" $p "*) kill -9 "$p" 2>/dev/null ;; esac
  done
  # what the background jobs above started and nothing else takes (defined
  # below: not there yet when this runs before them)
  if type _iso_fixtures_cleanup >/dev/null 2>&1; then _iso_fixtures_cleanup; fi
  return 0
}
jnv_on_exit _iso_cleanup

# Until S5 shows that scan lists only this run's processes, every way out of
# this script skips the exit hooks: an owner's hook runs scan --kill. After
# that, iso_exit is a plain exit and the hooks run as usual.
scan_safe=0
snap_safe=0
iso_exit() {
  # (a write to a stdout with no reader brings this script here through its
  # PIPE trap, and bash 3.2 keeps the bytes it could not write for the next
  # output: the listing of _iso_cleanup would get them. Drained as
  # tests/lib/suite/test_env.sh's exit does.)
  printf '%s' '' >/dev/null
  [ "$scan_safe" = 1 ] && exit "$1"
  _iso_cleanup
  # The run dir is removed here only when this script made it, and only when
  # it is an absolute path whose last part is a run dir name.
  if [ -n "$R" ] && [ "$R" != "$iso_inherited_root" ] && [ -d "$R" ]; then
    case "$R" in
      /*) case "${R##*/}" in jnv.?*) rm -rf "$R" && echo "run dir removed here: $R" ;; esac ;;
    esac
  fi
  echo "exit hooks skipped: they run run_procs.py scan --kill, and S5 did not show that scan is selective"
  exec /bin/sh -c 'exit "$1"' sh "$1"
}
trap 'iso_exit 130' INT
trap 'iso_exit 143' TERM
trap 'iso_exit 129' HUP
trap 'trap "" PIPE; iso_exit 141' PIPE

# ── S1 environment ──────────────────────────────────────
echo "S1 environment"
run_root_ok() { [ -n "$R" ] && [ -d "$R" ]; }
chk "the run dir exists ($R)" run_root_ok
for v in TMPDIR XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR \
         JUPYTER_CONFIG_DIR JUPYTER_DATA_DIR JUPYTER_RUNTIME_DIR JUPYTER_PATH IPYTHONDIR \
         MPLCONFIGDIR JUPYNVIM_LOG_DIR; do
  chk "$v is a dir under the run dir" is_dir_under "${!v:-}" "$R"
done
outside_repo() { [ -n "$R" ] && [ -n "$REPO" ] && ! is_under "$R" "$REPO"; }
chk "the run dir is outside the repo" outside_repo
xrd="${XDG_RUNTIME_DIR:-}"
xrd_short() { [ -n "$xrd" ] && [ "${#xrd}" -le 80 ]; }
chk "XDG_RUNTIME_DIR is at most 80 characters (${#xrd})" xrd_short
chk "XDG_RUNTIME_DIR has mode 700" mode_is 700 "$xrd"
chk "SHELL is /bin/sh" test "${SHELL:-}" = /bin/sh
chk "TERM is xterm-256color" test "${TERM:-}" = xterm-256color
chk "KITTY_WINDOW_ID is 1" test "${KITTY_WINDOW_ID:-}" = 1
# An interactive sh saves its history when it exits, by default into HOME;
# the panes and :terminal run one, so the history file must be the run's.
hist_ok() { [ "${1:-}" = /dev/null ] || is_under "${1:-}" "$R"; }
chk "HISTFILE is /dev/null or under the run dir (${HISTFILE:-unset})" hist_ok "${HISTFILE:-}"
# An interactive python saves its history when it exits, by default into
# HOME; Python 3.13 and later save it to PYTHON_HISTORY instead.
chk "PYTHON_HISTORY is under the run dir (${PYTHON_HISTORY:-unset})" is_under "${PYTHON_HISTORY:-}" "$R"
# tmux run without -L or -S (around tests/lib/screen/tmux.sh) looks for its default
# server in TMUX_TMPDIR: in the run, never the user's server.
chk "TMUX_TMPDIR is the run dir or under it (${TMUX_TMPDIR:-unset})" is_under "${TMUX_TMPDIR:-}" "$R"
# The run's owner (the shell that made the run dir): its pid and start in
# owner, its process group in owner.info (run_procs.py: rule 3).
iso_owner_pid="$(cut -f 1 "$R/owner" 2>/dev/null)"
owner_ok() {
  local line; IFS= read -r line < "$R/owner" 2>/dev/null || return 1
  [ -n "$iso_owner_pid" ] && [ "$(jnv_proc_ident "$iso_owner_pid")" = "${line#*$'\t'}" ]
}
chk "the owner file names a running process by its pid and start ($iso_owner_pid)" owner_ok
group_ok() {
  [ -n "$iso_owner_pid" ] && [ "$(sed -n 's/^pgid=//p' "$R/owner.info" 2>/dev/null)" \
    = "$(ps -o pgid= -p "$iso_owner_pid" 2>/dev/null | tr -d ' ')" ]
}
chk "owner.info holds the owner's process group" group_ok
case "${OSTYPE:-}" in
  linux*)
    # the start in clock ticks since boot (field 22), which a step of the
    # wall clock does not move, and the ticks of the run dir's making
    ticks_ok() {
      [ "$(cut -f 2 "$R/owner")" = "$(awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$iso_owner_pid/stat")" ] \
        && grep -q '^born=[0-9][0-9]*$' "$R/owner.info"
    }
    chk "on Linux the owner's start is its start in ticks since boot, and owner.info has the run's" ticks_ok
    ;;
esac
for v in GHOSTTY_RESOURCES_DIR TMUX TERM_PROGRAM; do
  chk "$v is empty" test -z "${!v:-}"
done
# The caller's Python and matplotlib settings stay out of the run (and so
# out of every kernel): see tests/lib/suite/test_env.sh. S2 plants them in a fresh
# run's caller.
ISO_PY_VARS="PYTHONSTARTUP PYTHONPATH PYTHONHOME PYTHONSAFEPATH PYTHONINSPECT PYTHONOPTIMIZE
  PYTHONWARNINGS PYTHONVERBOSE PYTHONDEBUG PYTHONDEVMODE PYTHONBREAKPOINT PYTHONPYCACHEPREFIX
  PYTHONEXECUTABLE PYTHONIOENCODING PYTHONUTF8 MPLBACKEND MATPLOTLIBRC JUPYTER_CONFIG_PATH
  JUPYTER_PREFER_ENV_PATH JUPYTER_PLATFORM_DIRS"
is_unset() { [ -z "${!1+set}" ]; }
for v in $ISO_PY_VARS; do
  chk "$v is unset" is_unset "$v"
done
# The caller's choice of in-process library and release mirror stays out of
# the run: every run loads the repo's own library and never downloads.
for v in JUPYNVIM_NATIVE JUPYNVIM_RELEASE_BASE; do
  chk "$v is unset" is_unset "$v"
done
# A caller's JUPYNVIM_RUNTIME_DIR would move the run's kernel connection
# files out of the run dir. S2 plants one in a fresh run's caller.
chk "JUPYNVIM_RUNTIME_DIR is unset" is_unset JUPYNVIM_RUNTIME_DIR
has_spec() { [ -n "${JUPYTER_PATH:-}" ] && [ -f "$JUPYTER_PATH/kernels/python3/kernel.json" ]; }
chk "the run has its own python3 kernelspec" has_spec
kernel_has_ipykernel() {
  [ -n "${JNV_KERNEL_PYTHON:-}" ] && "$JNV_KERNEL_PYTHON" -c 'import ipykernel' >/dev/null 2>&1
}
chk "the kernel python imports ipykernel (${JNV_KERNEL_PYTHON:-unset})" kernel_has_ipykernel
# A kernel with matplotlib finds a font cache in the run: copied from the
# caller's, or built once while the run was made. Without one, the first plot
# of every test would build it (seconds, past what a test waits for).
kernel_has_mpl() {
  [ -n "${JNV_KERNEL_PYTHON:-}" ] && (cd / && "$JNV_KERNEL_PYTHON" -c \
    'import importlib.util,sys; sys.exit(importlib.util.find_spec("matplotlib") is None)') >/dev/null 2>&1
}
mpl_cached() {
  local f
  [ -n "${MPLCONFIGDIR:-}" ] || return 1
  for f in "$MPLCONFIGDIR"/fontlist-v*.json; do [ -f "$f" ] && return 0; done
  return 1
}
if kernel_has_mpl; then
  chk "MPLCONFIGDIR holds a matplotlib font cache (fontlist-v*.json)" mpl_cached
else
  echo "  -- matplotlib: the kernel python has none"
fi

# ── S5 processes (before S2 and S4, which act on what it finds) ──
echo "S5 processes"
# The holder older than block O's run dir (D37): started now, so it is
# seconds older than that dir, and until block O it refers to no run (its
# working dir is /, the path it waits for is in its environment, its command
# line has only a marker word), so S5's scans of this run never see it.
O="$R/iso-ofiles"
(cd / && ISO_OF="$O.root" exec perl -e 'alarm 300; my $f = $ENV{ISO_OF}; my $o = $ENV{JNV_SPEC_OWNER} || 0;
  for (1 .. 1200) { last if -s $f; exit 0 if $o > 1 && !kill("ZERO", $o); select(undef, undef, undef, 0.1) }
  open(my $r, "<", $f) or exit 1; chomp(my $d = <$r>); close $r;
  open(my $h, ">", "$d/iso-old-held") or exit 1;
  open(my $m, ">", "$f.held.part") or exit 1; close $m;
  rename("$f.held.part", "$f.held"); eval $ENV{JNV_LIFE}; jnv_life(300)' iso-ofiles-old </dev/null >/dev/null 2>&1) &
oold=$!; iso_bg "$oold"
procs() { deadline 60 python3 -I "$PROCS" "$@"; }
# wait_cmd PID TEXT: until the pid's command line contains TEXT, up to 5 s
wait_cmd() {
  local n=0
  while [ "$n" -lt 50 ]; do
    case "$(ps -ww -o command= -p "$1" 2>/dev/null)" in *"$2"*) return 0 ;; esac
    sleep 0.1; n=$((n + 1))
  done
  return 1
}
# stopped PID: no such process, or only its exit status is left
stopped() {
  local st; st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"
  [ -z "$st" ] || [ "${st#Z}" != "$st" ]
}
# pids_of TEXT: the first field of each line of TEXT that is a pid
pids_of() { printf '%s\n' "$1" | awk -F '\t' '$1 ~ /^[0-9]+$/ { print $1 }'; }
# pids_within TEXT PID...: every pid TEXT lists is one of PID...
pids_within() {
  local text="$1" p; shift
  for p in $(pids_of "$text"); do
    case " $* " in *" $p "*) ;; *) return 1 ;; esac
  done
  return 0
}
# same_pids TEXT PID...: TEXT lists exactly PID..., each once
same_pids() {
  local text="$1"; shift
  [ "$(pids_of "$text" | sort -n | tr '\n' ' ')" = "$(printf '%s\n' "$@" | sort -n | tr '\n' ' ')" ]
}
# in_list TEXT PID: TEXT lists PID
in_list() { [ -n "${2:-}" ] && pids_of "$1" | grep -qx "$2"; }
# ran_for PID SECS: ps says PID has been running for at least SECS seconds
ran_for() {
  local s
  s="$(ps -o etime= -p "$1" 2>/dev/null | awk '{ n = split($1, a, /[-:]/)
    m[1] = 1; m[2] = 60; m[3] = 3600; m[4] = 86400
    for (i = 1; i <= n; i++) t += a[n - i + 1] * m[i]; print t }')"
  [ -n "$s" ] && [ "$s" -ge "$2" ]
}
# procs_in ROOT ARGS...: run_procs.py for the run dir ROOT, with the
# JNV_RUN_ID of its name, and a deadline
procs_in() {
  local root="$1"; shift
  deadline 60 env JNV_RUN_ROOT="$root" JNV_RUN_ID="${root##*/jnv.}" python3 -I "$PROCS" "$@"
}
# fresh_run SCRIPT ARGS...: a fresh run, as a suite started from scratch
# would make: none of the variables that let a child reuse this run. Each
# gets a deadline. SCRIPT runs in the bash running this spec (in iso_shell
# when that is set), and sees the repo as $1 and ARGS from $2. With
# iso_signals=1, INT, TERM, HUP and QUIT start
# with their default actions, as in a script started from a terminal,
# whatever started this spec: a background job starts with INT ignored,
# and a shell cannot trap a signal that was ignored when it started. The
# run's shell leads a process group of its own, as a suite started from an
# interactive shell or by an agent's command does: what this script starts
# is not in its group (and what another suite started by the same command
# as this one leaves is not either). A fresh run's shell owns its run, and
# its exit hook runs run_procs.py cleanup (scan --kill), so it is used only
# once S5 has shown scan is selective. A caller's JNV_KEEP_RUN does not reach
# a fresh run (D33): this script checks the normal run, which removes its
# dir, and a suite started with JNV_KEEP_RUN=1 to keep its run for a look
# would otherwise leave every check of a removed dir red and its nested runs
# in the temp dir. The kept-run check asks for a kept run with
# iso_keep_nested=1, set in the subshell that starts it.
iso_signals=""
iso_keep_nested=""
# The shell a fresh run's script runs in: empty is this spec's own bash. The
# pipe cases of S2 set it to /bin/bash for a second pass where that is bash
# 3.2, whose builtins keep the bytes of a write that failed (see pipe_cases).
iso_shell=""
fresh_run() {
  local script="$1"; shift
  set -- perl -e 'my $sig = shift;
      if ($sig) { $SIG{$_} = "DEFAULT" for qw(INT TERM HUP QUIT) }
      setpgrp(0, 0) or exit 126;
      exec @ARGV or exit 127' "$iso_signals" "${iso_shell:-${BASH:-bash}}" -c "$script" _ "$REPO" "$@"
  deadline 120 env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN ${iso_keep_nested:+JNV_KEEP_RUN=1} "$@"
}
# cmd_has PID TEXT: PID runs and its command line contains TEXT (so a pid
# that was used again by another process is never signalled)
cmd_has() { case "$(ps -ww -o command= -p "$1" 2>/dev/null)" in *"$2"*) return 0 ;; esac; return 1; }
# stop_own PID TEXT: KILL PID, a process this script started that is not its
# child, only while its command line still contains TEXT
stop_own() { [ -n "${1:-}" ] && cmd_has "$1" "$2" && kill -9 "$1" 2>/dev/null; return 0; }
# stop_own_job PID TEXT: stop_own for PID that is a job of this script, waited for in the same breath. A job that ends by a signal gets a
# line on stderr when bash next reaps it ("Killed: 9", then the text of its command), which a reader of a section's log takes
# for trouble; the wait builtin right after the KILL, with no command run in between (any command's own wait reaps the job and
# reports it), is told of its end and reports nothing. Nothing is waited for when the KILL was not sent (the pid is not the
# process, or is gone): wait would last as long as the process does.
stop_own_job() {
  [ -n "${1:-}" ] && cmd_has "$1" "$2" || return 0
  kill -9 "$1" 2> /dev/null && wait "$1" 2> /dev/null
  return 0
}
# _iso_pid_stop FILE TEXT: stop_own for the pid recorded in FILE (nothing
# when there is none yet), and the record is used up: FILE is emptied, so
# that the exit hook, which runs the same cleanup at every exit, the normal
# one too, finds nothing to signal for a fixture that was already stopped. A
# pid recorded for good would be KILLed again 20 to 40 s later on a text
# match that other sections' processes also have ("jnv-" is every test run's
# tmux server, "perl" any perl), if the pid had been used again by then. The
# pid it read is left in _ISO_PID.
_iso_pid_stop() {
  _ISO_PID="$(cat "$1" 2>/dev/null)"
  if [ -s "$1" ]; then : > "$1"; fi
  stop_own "$_ISO_PID" "$2"
}
# _iso_sock_rm SOCKFILE PID: a tmux socket file of a server that is gone (PID
# was its server; the file is named jnv-... in the caller's tmux socket dir,
# where no sweep finds it once the run that recorded it is removed); the
# record is used up too. PID is usually a server that _iso_pid_stop has just
# sent KILL, and a KILLed process takes a moment to end: the socket is
# removed once the server is gone, after waiting up to 2 s for that (a
# decision taken at once kept the socket for good, as the record was already
# used up and nothing asks again), and kept when the server still runs then.
_iso_sock_rm() {
  local sock n=0
  sock="$(cat "$1" 2>/dev/null)"
  if [ -s "$1" ]; then : > "$1"; fi
  case "${sock##*/}" in
    jnv-?*)
      [ -S "$sock" ] || return 0
      while cmd_has "${2:-}" "jnv-" && [ "$n" -lt 20 ]; do sleep 0.1; n=$((n + 1)); done
      cmd_has "${2:-}" "jnv-" || rm -f "$sock" ;;
  esac
  return 0
}
# _iso_dir_rm FILE: the dir recorded in FILE, a dir this script made hard to
# remove (a file flagged immutable, a read-only dir: even its owner cannot
# remove it whole), made removable and removed, only under "$TMPDIR"/jnv.?*;
# the record is used up. The path is recorded before the dir becomes hard to
# remove, so a stop at any moment finds it: no sweep clears a file flag, and
# the section run's own removal of the temp dir stops at the flagged file.
_iso_dir_rm() {
  local d
  d="$(cat "$1" 2>/dev/null)"
  if [ -s "$1" ]; then : > "$1"; fi
  case "$d" in
    "$TMPDIR"/jnv.?*)
      [ -d "$d" ] || return 0
      if type -P chflags >/dev/null 2>&1; then chflags -R nouchg "$d" 2>/dev/null; fi
      chmod -R u+rwx "$d" 2>/dev/null
      rm -rf "$d" ;;
  esac
  return 0
}
# The fixtures of S5 and of the sweep checks that no run of theirs takes, from
# the files that record them (a stop can come at any moment, also before the
# variables below have been read; every one is stopped only while its command
# line still has its text, so a pid used again is never touched). Run by the
# exit hook, and by the checks that fixtures are never left.
#   _iso_s5_cleanup      the fresh run's own processes and server, a
#                        double-forked log holder (two), a (cmd &) job and
#                        two tails, then the tails' watchers (JNV_WATCH)
#   _iso_outsrv_cleanup  this script's tmux server of S5, started in the
#                        fresh run's dir
#   _iso_doom_cleanup [DOOM [KEPT]]
#                        the killed runs of the sweep checks, recorded in
#                        $R/DOOM.* and $R/KEPT.* (iso_doom and iso_kept; the
#                        exit hook also runs it for the second doom run, iso_stop,
#                        which has no kept run: iso_stop iso_nokept): the kept
#                        run and the doom run (its shell, tmux server, pane
#                        and orphans, its socket file), and both run dirs (a
#                        read-only and an unreadable dir in them)
#   _iso_hard_cleanup    the dir with a file flagged immutable (iso_stuck)
#                        and the run with a read-only dir (iso_locked) of the
#                        sweep checks, recorded before they became hard to
#                        remove
#   _iso_pane_cleanup    block P's orphan of a pane, the twin of it in this
#                        script's own tmux server and the process that holds
#                        the fresh pane's terminal on a descriptor above 2
#                        (the twin's server is stopped by its helper's exit,
#                        or by this script's own run once the helper is
#                        KILLed)
# Every record is used up by the cleanup that reads it, so the second run of
# the same cleanup, in the exit hook, signals and removes nothing.
_iso_s5_cleanup() {
  local L="$R/iso_lin"
  _iso_pid_stop "$L.pid" test_env.sh
  _iso_pid_stop "$L.own" iso-own; _iso_pid_stop "$L.daemon" iso-daemon
  _iso_pid_stop "$L.panedaemon" iso-panedaemon; _iso_pid_stop "$L.pane" iso-pane
  _iso_pid_stop "$L.srv" "jnv-"; _iso_sock_rm "$L.sock" "$_ISO_PID"
  _iso_pid_stop "$L.hold" iso-holder; _iso_pid_stop "$L.hold2" iso-holder2
  _iso_pid_stop "$L.paren" iso-paren
  _iso_pid_stop "$L.tail" core.log; _iso_pid_stop "$L.tail2" core.log
  _iso_pid_stop "$L.tail.w" JNV_WATCH; _iso_pid_stop "$L.tail2.w" JNV_WATCH
  return 0
}
_iso_outsrv_cleanup() {
  local L="$R/iso_lin"
  _iso_pid_stop "$L.opane" perl; _iso_pid_stop "$L.osrv" "jnv-"
  return 0
}
_iso_doom_cleanup() {
  local doom="${1:-iso_doom}" kept="${2:-iso_kept}" doom_srv_pid
  _iso_pid_stop "$R/$kept.pid" test_env.sh; _iso_pid_stop "$R/$doom.pid" tmux.sh
  _iso_pid_stop "$R/$doom.srv" "jnv-"; doom_srv_pid="$_ISO_PID"
  _iso_pid_stop "$R/$doom.pane" iso-pane
  _iso_pid_stop "$R/$doom.wait" iso-wait; _iso_pid_stop "$R/$doom.late" make_path
  _iso_pid_stop "$R/$kept.orphan" iso-kept
  _iso_sock_rm "$R/$doom.sock" "$doom_srv_pid"
  _iso_dir_rm "$R/$doom.root"; _iso_dir_rm "$R/$kept.root"
  return 0
}
_iso_hard_cleanup() {
  _iso_dir_rm "$R/iso_stuck.root"; _iso_dir_rm "$R/iso_locked.root"
  return 0
}
# _iso_sw_cleanup: the live run L of the owner-proof checks (its shell and its sleep, recorded in $R/iso_swl.*)
_iso_sw_cleanup() {
  _iso_pid_stop "$R/iso_swl.pid" test_env.sh; _iso_pid_stop "$R/iso_swl.sleep" "sleep 300"
  return 0
}
_iso_pane_cleanup() {
  local PP="$R/iso_p"
  _iso_pid_stop "$PP.fd3" iso-pane-fd3; _iso_pid_stop "$PP.twin" iso-pane-twin
  _iso_pid_stop "$PP.twin.kid" "sleep 300"
  _iso_pid_stop "$PP.orph" iso-pane-orphan; _iso_pid_stop "$PP.orph.kid" "sleep 300"
  return 0
}
_iso_fixtures_cleanup() {
  # (the dirs no sweep can remove first: a hook that a KILL cuts short must
  # leave the ones a later run's sweep can finish)
  _iso_hard_cleanup; _iso_sw_cleanup; _iso_s5_cleanup; _iso_outsrv_cleanup; _iso_pane_cleanup; _iso_doom_cleanup
  # the second doom run: its tmux server (exit-empty off, so it never ends by
  # itself), pane and socket file are in no section's process tree from the
  # moment this script KILLs its shell, and only these records name them
  _iso_doom_cleanup iso_stop iso_nokept
  return 0
}
# empty_records FILE...: every one is empty or not there (a record is used up
# by the cleanup that read it)
empty_records() {
  local f
  for f in "$@"; do
    [ ! -s "$f" ] || { echo "    ${f##*/} still holds: $(cat "$f")"; return 1; }
  done
}
# started_since_root PID...: every listed pid that still runs started after
# the run dir was created; prints the ones that did not. The start is the
# current time, read after ps returns, minus ps etime (elapsed, so no locale,
# time zone or DST takes part). etime is whole seconds, and macOS counts it
# from the second the process started in, so that estimate can be up to one
# second earlier than the real start, never more: a pid counts as older only
# when its estimate is at least one second before the run dir's birth, which
# a process started after the birth can never reach. The birth time comes
# from stat; where the file system keeps none, the earliest time stamp on the
# run dir and its entries stands in (never earlier than the birth).
started_since_root() {
  python3 -I -c '
import os, subprocess, sys, time
root, want = sys.argv[1], set(sys.argv[2:])
st = os.stat(root)
born = getattr(st, "st_birthtime", 0) or 0
if not born:
    try:
        out = subprocess.run(["stat", "-c", "%W", root], capture_output=True, text=True).stdout.strip()
        born = float(out) if out.isdigit() else 0
    except OSError:
        born = 0
if not born:
    stamps = [st.st_mtime, st.st_ctime]
    for e in os.scandir(root):
        s = e.stat(follow_symlinks=False)
        stamps += [s.st_mtime, s.st_ctime]
    born = min(stamps)
rows = subprocess.run(["ps", "-A", "-ww", "-o", "pid=,etime=,command="],
                      capture_output=True, text=True).stdout.splitlines()
now = time.time()

def secs(et):
    days, _, hms = et.rpartition("-")
    parts = [int(x) for x in hms.split(":")]
    while len(parts) < 3:
        parts.insert(0, 0)
    return int(days or 0) * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2]

bad = []
for row in rows:
    f = row.split(None, 2)
    if len(f) < 2 or f[0] not in want:
        continue
    try:
        start = now - secs(f[1])
    except ValueError:
        continue
    if start <= born - 1:
        bad.append("%s started %ds before the run dir: %s"
                   % (f[0], born - start, (f[2] if len(f) > 2 else "")[:120]))
for b in bad[:10]:
    print("    " + b)
if len(bad) > 10:
    print("    ... and %d more" % (len(bad) - 10))
sys.exit(1 if bad else 0)' "$R" "$@"
}

# The old process. It starts now, and once the fresh run dir further down
# exists it moves into that dir: its working dir then ties it to a run dir
# made after it started, which never makes it that run's. Its command line
# names this run, so this run's exit hook stops it if the spec is cut short.
(cd / && exec perl -e '
  my $go = shift; my $n = 0; my $o = $ENV{JNV_SPEC_OWNER} || 0;
  until (-s $go) { exit 1 if ++$n > 3000; exit 0 if $o > 1 && !kill("ZERO", $o); select(undef, undef, undef, 0.1) }
  open(my $f, "<", $go) or exit 1; chomp(my $d = <$f>); close $f;
  chdir $d or exit 1;
  open(my $r, ">", "$go.ready") or exit 1; close $r;
  eval $ENV{JNV_LIFE}; jnv_life(300)' "$R/iso-old-go" </dev/null >/dev/null 2>&1) &
old=$!; iso_bg "$old"

# Both run from / with no files open, so nothing but the marker in the
# command line ties either one to the run dir.
(cd / && exec perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' "$R/iso-marker" sleep 300 </dev/null >/dev/null 2>&1) &
marked=$!; iso_bg "$marked"
(cd / && exec perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 300 </dev/null >/dev/null 2>&1) &
unmarked=$!; iso_bg "$unmarked"
chk "the marked process started" wait_cmd "$marked" "$R/iso-marker"
chk "the unmarked process started" wait_cmd "$unmarked" perl
scan_out="$(procs scan 2>&1)"; scan_rc=$?
scan_pids="$(pids_of "$scan_out")"
listed() { printf '%s\n' "$scan_pids" | grep -qx "$1"; }
# The checks that show scan is selective. The list may hold other processes
# of this run, so its length is not checked. A scan that lists nothing is no
# proof that it would list only this run's processes, so the marked process
# must be in it too.
scan_ok=1
chk "scan exits 1 when it finds run processes (rc $scan_rc)" test "$scan_rc" = 1
chk "scan lists the marked process" listed "$marked" || scan_ok=0
chk "scan does not list an unmarked process" not listed "$unmarked" || scan_ok=0
# shellcheck disable=SC2086
chk "every process scan lists started after the run dir was created" \
  started_since_root $scan_pids || scan_ok=0
kill "$marked" "$unmarked" 2>/dev/null
wait "$marked" 2>/dev/null; wait "$unmarked" 2>/dev/null

# A run dir test_env.sh did not make is refused before anything is matched
# (rc 2). List mode only: a finder that took one of these would match
# processes outside any run.
mkdir -p "$R/tmp/iso-notrun" "$R/tmp/jnv.isodir"
ln -s iso-notrun "$R/tmp/jnv.isolink" 2>/dev/null
# scan_from DIR ENV...: scan (list mode) run from DIR, the run variables
# replaced by ENV; its exit status
scan_from() {
  local dir="$1"; shift
  ( cd "$dir" && deadline 60 env -u JNV_RUN_ROOT -u JNV_RUN_ID "$@" python3 -I "$PROCS" scan >/dev/null 2>&1 )
}
refused() { scan_from "$@"; [ "$?" = 2 ]; }
taken() { scan_from "$@"; [ "$?" = 0 ]; }
chk "scan refuses to run with JNV_RUN_ROOT unset (rc 2)" refused / || scan_ok=0
chk "scan refuses a relative run dir (rc 2)" \
  refused "$R/tmp" JNV_RUN_ROOT=jnv.isodir || scan_ok=0
chk "scan refuses / as the run dir (rc 2)" refused / JNV_RUN_ROOT=/ || scan_ok=0
chk "scan refuses a dir whose name does not start with jnv. (rc 2)" \
  refused / JNV_RUN_ROOT="$R/tmp/iso-notrun" || scan_ok=0
chk "scan refuses a jnv. link to a dir that is not a run dir (rc 2)" \
  refused / JNV_RUN_ROOT="$R/tmp/jnv.isolink" || scan_ok=0
chk "scan refuses a run dir that does not exist (rc 2)" \
  refused / JNV_RUN_ROOT="$R/tmp/jnv.isomissing" || scan_ok=0
chk "scan refuses a JNV_RUN_ID that does not match the run dir (rc 2)" \
  refused / JNV_RUN_ROOT="$R/tmp/jnv.isodir" JNV_RUN_ID=isoother || scan_ok=0
chk "scan takes that dir with its own JNV_RUN_ID (rc 0)" \
  taken / JNV_RUN_ROOT="$R/tmp/jnv.isodir" JNV_RUN_ID=isodir

# snapshot: a process without children, and one with a child. Each must list
# exactly its own tree; listing anything else is what makes it unsafe. The
# child is not a job of this shell, so the exit cleanup never sees it: it ends
# itself within a second of its parent, however the parent goes.
(cd / && exec perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 300 </dev/null >/dev/null 2>&1) &
leaf=$!; iso_bg "$leaf"
(cd / && exec perl -e 'my $pp = $$; my $c = fork(); exit 1 unless defined $c;
  if ($c == 0) { sleep 1 while getppid() == $pp; exit 0 } waitpid($c, 0)' \
  </dev/null >/dev/null 2>&1) &
parent=$!; iso_bg "$parent"
child=""
find_child() {
  child="$(ps -A -o pid=,ppid= | awk -v p="$parent" '$2 == p { print $1; exit }')"
  [ -n "$child" ]
}
chk "the childless process started" wait_cmd "$leaf" perl
snap_ok=1
snap_leaf="$(procs snapshot "$leaf" 2>/dev/null)"
pids_within "$snap_leaf" "$leaf" || snap_ok=0
chk "snapshot of a childless process lists only that process" same_pids "$snap_leaf" "$leaf"
if chk "the parent process started its child" poll_for 5 find_child; then
  snap_tree="$(procs snapshot "$parent" 2>/dev/null)"
  pids_within "$snap_tree" "$parent" "$child" || snap_ok=0
  chk "snapshot of a process with one child lists exactly those two" \
    same_pids "$snap_tree" "$parent" "$child"
else
  snap_ok=0
fi
[ -n "$child" ] && kill "$child" 2>/dev/null
kill "$parent" 2>/dev/null
wait "$parent" 2>/dev/null

# reap, fed only a snapshot already shown to hold exactly the childless one
if same_pids "$snap_leaf" "$leaf"; then
  printf '%s\n' "$snap_leaf" \
    | JNV_LEAKS_FILE="$R/iso_leaks" deadline 60 python3 -I "$PROCS" reap --timeout 1 --label iso \
        >/dev/null 2>&1
  reap_rc=$?
  chk "reap exits 1 when a process outlives its timeout (rc $reap_rc)" test "$reap_rc" = 1
  chk "reap stops that process" stopped "$leaf"
  leak_named() {
    awk -F '\t' -v p="$leaf" '$1 == "iso" && $2 == p { f = 1 } END { exit !f }' "$R/iso_leaks" 2>/dev/null
  }
  chk "the leaks file names that process" leak_named
else
  echo "FAIL reap not run: the snapshot it would be fed does not hold exactly the childless process"
  FAILS=$((FAILS + 1))
fi
stopped "$leaf" || kill -9 "$leaf" 2>/dev/null
wait "$leaf" 2>/dev/null

# A leaked nvim says where it hung. An nvim that gets a HUP (what a closed
# terminal sends) while it waits in vim.fn.system for a command starts its
# exit, and the exit waits for events that the wait it interrupted is still
# holding: it never ends, whatever the command does. That is how an nvim
# outlives a screen test that stops its session while a kernel probe runs.
# When reap gives up on a process whose command is nvim it takes the main
# thread's stack first (macOS: sample; elsewhere the state and wchan) and
# prints it as a LEAK-STACK line after the LEAK lines. A process that is not
# nvim is not sampled: a plain perl is left with the second one.
(cd / && exec nvim --headless --clean -n \
  --cmd 'lua vim.defer_fn(function() vim.fn.system({"perl", "-e", "eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])", "sleep", "120"}); vim.cmd("qa!") end, 50)' \
  </dev/null >"$R/iso-hang.out" 2>&1) &
hang=$!; iso_bg "$hang"
(cd / && exec perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 300 </dev/null >/dev/null 2>&1) &
plain=$!; iso_bg "$plain"
# reap ends the nvim with KILL (it does not take TERM while it hangs): out of
# the job table, so the shell does not print "Killed" for it
disown "$hang" "$plain"
hang_sleep=""
find_hang_sleep() {
  hang_sleep="$(ps -A -o pid=,ppid=,command= | awk -v p="$hang" \
    '$2 == p && $3 ~ /(^|\/)perl$/ && $(NF - 1) == "sleep" && $NF == "120" { print $1; exit }')"
  [ -n "$hang_sleep" ]
}
chk "the nvim for the stack check started its sleep child" poll_for 20 find_hang_sleep
chk "the plain process for the stack check started" wait_cmd "$plain" perl
snap_hang="$(procs snapshot "$hang" "$plain" 2>/dev/null)"
chk "snapshot lists that nvim" in_list "$snap_hang" "$hang"
chk "snapshot lists the plain process too" in_list "$snap_hang" "$plain"
# stack PID... is the same sample for any command, taken while nvim waits in its
# command (what a screen test's nv_sync timeout prints for each nvim of its
# pane and each process one started): one line for each process the run
# started, in the order given, with its command cut to 100 characters; a pid
# that is not the run's (here 1) is named on stderr, not sampled, and the exit
# is still 0. A command of 260 characters is the one that shows the cut.
long_arg="$(printf 'x%.0s' $(seq 1 240))"
(cd / && exec perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' -- "$long_arg" sleep 300 </dev/null >/dev/null 2>&1) &
longc=$!; iso_bg "$longc"; disown "$longc"
chk "the long-command process for the stack check started" wait_cmd "$longc" perl
# a short command with a program in a directory of 140 characters (a bash that
# execs sleep under that name): the directory is what a long command loses first
long_dir="/$(printf 'd%.0s' $(seq 1 70))/$(printf 'e%.0s' $(seq 1 70))"
(cd / && exec bash -c 'exec -a "$1" perl -e '"'"'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'"'"' sleep 300' _ "$long_dir/sleepx" </dev/null >/dev/null 2>&1) &
longp=$!; iso_bg "$longp"; disown "$longp"
chk "the long-program process for the stack check started" wait_cmd "$longp" sleepx
stk_out="$(procs stack "$hang" "$hang_sleep" "$plain" "$longc" "$longp" 1 2>"$R/iso-stack-cmd.err")"; stk_rc=$?
kill "$longc" "$longp" 2>/dev/null
chk "stack exits 0 (rc $stk_rc)" test "$stk_rc" = 0
chk "stack prints a line for each of the nvim, its sleep, the plain process and the two long ones, in that order, none for pid 1" \
  test "$(printf '%s\n' "$stk_out" | awk '{ printf "%s/%s ", $1, $2 }')" \
    = "stack/$hang stack/$hang_sleep stack/$plain stack/$longc stack/$longp "
chk "stack gives a process that is not nvim its frames too (the sleep)" \
  test -n "$(printf '%s\n' "$stk_out" | awk -v p="$hang_sleep" '$2 == p && $3 ~ /(^|\/)perl$/ && index($0, " sleep 120: ") > 0 && NF > 4')"
if [ "$(uname -s)" = Darwin ]; then
  stack_in_wait() { printf '%s\n' "$stk_out" | awk -v p="$hang" 'index($0, "stack " p " nvim ") == 1 && $0 ~ /: proc_wait/ { f = 1 } END { exit !f }'; }
  chk "stack says the nvim is in proc_wait, waiting for its command" stack_in_wait
else
  stack_no_sampler() { printf '%s\n' "$stk_out" | awk -v p="$hang" 'index($0, "stack " p " nvim ") == 1 && $0 ~ /: no stack sampler here \(state / { f = 1 } END { exit !f }'; }
  chk "stack says there is no sampler here, with the state and wchan" stack_no_sampler
fi
chk "stack cuts a command to 100 characters (260 given, the command's own words)" \
  test "$(printf '%s\n' "$stk_out" | awk -v p="$longc" '$2 == p { sub(/^stack [0-9]+ /, ""); print index($0, ": ") - 1 }')" = 100
chk "stack keeps the name of a long command's program and drops its directory (sleepx, then its arguments)" \
  test -n "$(printf '%s\n' "$stk_out" | awk -v p="$longp" '$2 == p && $3 == "sleepx" && $4 == "-e" && index($0, " sleep 300: ") > 0 && NF > 5')"
chk "stack names a pid that is not the run's on stderr and samples nothing for it" \
  grep -q "^run_procs: stack: 1 is not provably this run's" "$R/iso-stack-cmd.err"
# The innermost frame a stack names is that of the heaviest path: the graph
# lists a frame's branches heaviest first, so the last frame listed is a branch
# seen once. This report is a busy nvim's (most samples in mach_continuous_time).
chk "the innermost frame of a sample is that of its heaviest path, not the last one listed" \
  python3 -I -c '
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import run_procs
report = """Call graph:
    82 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
      82 start  (in dyld) + 6688  [0x1]
        82 main  (in nvim) + 10400  [0x2]
          82 lua_pcall  (in libluajit) + 152  [0x3]
            78 ???  (in libluajit)  load address 0x1 + 0x31cc  [0x4]
            + 56 luv_hrtime  (in libluv) + 20  [0x5]
            + ! 54 uv__hrtime  (in libuv) + 32  [0x6]
            + ! : 54 mach_continuous_time  (in libsystem_kernel) + 96  [0x7]
            + ! 2 uv__hrtime  (in libuv) + 28  [0x8]
            + 20 nlua_wait  (in nvim) + 676  [0x9]
            + ! 20 kevent  (in libsystem_kernel) + 8  [0xa]
            2 ???  (in <unknown binary>)  [0x330]
            + 1 last_listed  (in libluajit)  [0xb]
    80 Thread_2
      80 other_thread  (in nvim)  [0xc]

Total number in stack (recursive counted multiple, when >=5):
"""
names, leaf = run_procs.main_thread_frames(report)
ok = (names[:4] == ["start", "main", "lua_pcall", "???"] and names[-1] == "last_listed"
      and leaf == "mach_continuous_time" and "other_thread" not in names)
sys.exit(0 if ok else 1)' "$REPO/tests/lib/suite"
kill -HUP "$hang" 2>/dev/null
# What follows takes about 6 s (a second for the HUP to show, the sample, and
# the stop of a process that takes no TERM), so it runs in the background while
# the rest of S5 runs, and its checks come at the end of S5.
(
  sleep 1
  stopped "$hang"; echo $? > "$R/iso-stack.stopped"
  printf '%s\n' "$snap_hang" \
    | JNV_LEAKS_FILE="$R/iso_leaks_stack" deadline 60 python3 -I "$PROCS" reap --timeout 0.5 --label iso-stack \
        >"$R/iso-stack.out" 2>&1
  echo $? > "$R/iso-stack.rc"
) &
stack_job=$!; iso_bg "$stack_job"

# snapshot starts only from a process the run started: never from pid 1, from
# this script's parent (an ancestor of the checker, or older than the run), or
# from a process that started after the run dir but not in the run: here an
# orphan that someone else started (double-forked from / into a session of
# its own, as a GUI app or a daemon is, so its parent is pid 1 and it is in
# neither the run's process group nor a session of the run; its paths and no
# JNV_RUN_ROOT come in its environment). Each would hand reap processes to
# stop.
chk "snapshot 1 lists nothing" test -z "$(procs snapshot 1 2>/dev/null)" || snap_ok=0
chk "snapshot of this script's parent ($PPID) lists nothing" \
  test -z "$(procs snapshot "$PPID" 2>/dev/null)" || snap_ok=0
env -u JNV_RUN_ROOT ISO_OPID="$R/iso-orphan.pid" ISO_OSTOP="$R/iso-orphan.stop" perl -MPOSIX -e '
  defined(my $a = fork()) or exit 1; if ($a) { waitpid($a, 0); exit 0 }
  POSIX::setsid() or exit 1;
  defined(my $b = fork()) or exit 1; if ($b) { exit 0 }
  chdir "/"; open(my $f, ">", "$ENV{ISO_OPID}.part") or exit 1; print $f "$$\n"; close $f;
  rename("$ENV{ISO_OPID}.part", $ENV{ISO_OPID});
  my $n = 0; my $o = $ENV{JNV_SPEC_OWNER} || 0;
  until (-e $ENV{ISO_OSTOP} or ++$n > 1200) { exit 0 if $o > 1 && !kill("ZERO", $o); select(undef, undef, undef, 0.1) }' \
  </dev/null >/dev/null 2>&1
orphan=""
poll_for 5 test -s "$R/iso-orphan.pid" && orphan="$(cat "$R/iso-orphan.pid")"
# orphaned PID: PID runs and its parent is pid 1 or a subreaper, not this
# script (its parent in between has exited)
orphaned() {
  local pp; pp="$(ps -o ppid= -p "${1:-}" 2>/dev/null | tr -d ' ')"
  [ -n "$pp" ] && [ "$pp" != "$$" ]
}
# orphan_parent: the parent a process of this script gets once its own parent
# has exited: pid 1, or the nearest child subreaper above this script (on
# Linux systemd --user is one for what a desktop session starts)
orphan_parent() {
  local p pp
  p="$(bash -c 'perl -e '"'"'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'"'"' sleep 30 </dev/null >/dev/null 2>&1 & echo "$!"')"
  pp="$(ps -o ppid= -p "${p:-0}" 2>/dev/null | tr -d ' ')"
  [ -z "$p" ] || kill -KILL "$p" 2>/dev/null
  printf '%s\n' "$pp"
}
if chk "an orphan someone else started is running (no longer this script's child)" \
  orphaned "$orphan"; then
  chk "snapshot of that orphan lists nothing" \
    test -z "$(procs snapshot "$orphan" 2>/dev/null)" || snap_ok=0
else
  snap_ok=0
fi
: > "$R/iso-orphan.stop"  # it ends by itself within 0.1 s

# A kernel the backend starts leads a session of its own, and so does the
# backend's guard. Once the backend is gone their parent is pid 1, they are
# in no group or session of the run, and on macOS their environment cannot
# be read: what ties them to the run is their command line, which names a
# backend dir under the run's runtime dir (core-<token>-<pid>-<12 hex>): the
# kernel's connection file in it, or, for the guard, the dir itself. So scan
# lists such a session leader, and neither one that names only the run dir
# nor a process that names a backend dir but leads no session (an orphan of
# a session whose leader is gone, as any process someone else started can
# be). Each one forks, its parent exits at once, and the child calls setsid
# (the last one then forks again, and the child in between exits), writes
# its pid file through a rename and ends itself once the stop file exists
# (or after 120 s).
ISO_RT_PL='defined(my $c = fork()) or exit 1; exit 0 if $c;
  POSIX::setsid() or exit 1;
  if ($ENV{ISO_KTWICE}) { defined(my $d = fork()) or exit 1; exit 0 if $d }
  chdir "/"; open(my $f, ">", "$ENV{ISO_KPID}.part") or exit 1; print $f "$$\n"; close $f;
  rename("$ENV{ISO_KPID}.part", $ENV{ISO_KPID});
  my $n = 0; until (-e $ENV{ISO_KSTOP} or ++$n > 1200) { select(undef, undef, undef, 0.1) }'
rt_arg_k="$XDG_RUNTIME_DIR/jupynvim/core-isotoken-1-000000000000/kernel-00000000000000000000000000000000/connection.json"
rt_arg_g="$XDG_RUNTIME_DIR/jupynvim/core-isotoken-2-000000000000"
rt_arg_o="$R/iso-runtime-other/connection.json"
rt_arg_n="$XDG_RUNTIME_DIR/jupynvim/core-isotoken-3-000000000000/kernel-00000000000000000000000000000000/connection.json"
# rt_leader NAME ARG [twice]: start one with ARG as its argument (with
# twice, one that leads no session); prints its pid
rt_leader() {
  env -u JNV_RUN_ROOT ISO_KPID="$R/iso-rt-$1.pid" ISO_KSTOP="$R/iso-rt.stop" ISO_KTWICE="${3:-}" \
    perl -MPOSIX -e "$ISO_RT_PL" "$2" </dev/null >/dev/null 2>&1
  poll_for 5 test -s "$R/iso-rt-$1.pid" && cat "$R/iso-rt-$1.pid"
}
pid_k="$(rt_leader k "$rt_arg_k")"
pid_g="$(rt_leader g "$rt_arg_g")"
pid_o="$(rt_leader o "$rt_arg_o")"
pid_n="$(rt_leader n "$rt_arg_n" twice)"
# leads_session PID: PID runs and is the leader of its session
leads_session() {
  [ -n "${1:-}" ] && python3 -I -c '
import os, sys
p = int(sys.argv[1])
try:
    sys.exit(0 if os.getsid(p) == p else 1)
except OSError:
    sys.exit(1)' "$1"
}
# rt_ready: the first three run and lead their sessions, the last one runs
# and does not, and none is this script's child
rt_ready() {
  local p
  for p in "$pid_k" "$pid_g" "$pid_o"; do
    orphaned "$p" && leads_session "$p" || return 1
  done
  orphaned "$pid_n" && ! leads_session "$pid_n"
}
# not_in_list TEXT PID: TEXT does not list PID
not_in_list() { ! in_list "$@"; }
if chk "four processes that name paths in the run dir run, three of them as session leaders" \
  rt_ready; then
  scan_rt="$(procs scan 2>/dev/null)"
  chk "scan lists a session leader that names a backend dir of the run's runtime dir" \
    in_list "$scan_rt" "$pid_k"
  chk "scan lists a session leader whose argument is a backend dir" in_list "$scan_rt" "$pid_g"
  chk "scan does not list a session leader that names only the run dir" \
    not_in_list "$scan_rt" "$pid_o" || scan_ok=0
  chk "scan does not list a process that names a backend dir but leads no session" \
    not_in_list "$scan_rt" "$pid_n" || scan_ok=0
else
  scan_ok=0
fi
: > "$R/iso-rt.stop"  # each ends by itself within 0.1 s
for p in "$pid_k" "$pid_g" "$pid_o" "$pid_n"; do
  [ -n "$p" ] && poll_for 5 stopped "$p"
done
stop_own "$pid_k" "$rt_arg_k"; stop_own "$pid_g" "$rt_arg_g"; stop_own "$pid_o" "$rt_arg_o"
stop_own "$pid_n" "$rt_arg_n"

# A fresh run dir, made inside this one, and two processes tied to it only by
# their working dir: the old one, running for at least 4 s before the dir was
# made, and a young one started in it. Only the young one is that run's. (ps
# gives whole seconds, so the finder only skips a process that started at
# least a second before the dir; 4 s keeps the old one well past that.)
chk "the old process has run for 4 s before the fresh run dir is made" poll_for 20 ran_for "$old" 4
fresh="$(mktemp -d "$TMPDIR/jnv.XXXXXXXXXX")"
# This script made that dir, so it is its owner, as test_env.sh would record
# for the shell that made a run.
_jnv_owner_line "$$" > "$fresh/owner"
printf '%s\n' "$fresh" > "$R/iso-old-go.part" && mv "$R/iso-old-go.part" "$R/iso-old-go"
chk "the old process moved into the fresh run dir" poll_for 10 test -e "$R/iso-old-go.ready"
(cd "$fresh" && exec perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 300 </dev/null >/dev/null 2>&1) &
young=$!; iso_bg "$young"
chk "the young process started in the fresh run dir" wait_cmd "$young" perl
scan_f="$(procs_in "$fresh" scan 2>/dev/null)"
chk "scan of the fresh run dir lists the young process (working dir only)" in_list "$scan_f" "$young"
chk "scan of the fresh run dir does not list the old process" \
  not in_list "$scan_f" "$old" || scan_ok=0
# --kill acts on what scan found, so it runs only when scan found exactly
# the young process.
if [ "$scan_ok" = 1 ] && same_pids "$scan_f" "$young"; then
  procs_in "$fresh" scan --kill >/dev/null 2>&1
  chk "scan --kill of the fresh run dir stops the young process" poll_for 5 stopped "$young"
  chk "scan --kill of the fresh run dir leaves the old process running" \
    not stopped "$old" || scan_ok=0
else
  echo "FAIL scan --kill of the fresh run dir not run: scan did not find exactly the young process"
  FAILS=$((FAILS + 1)); scan_ok=0
fi
# reap is fed only the old process, by hand (snapshot would not list it), so
# the most it could signal is that process of this script's.
old_line="$(printf '%s\t%s\t%s' "$old" "$(jnv_proc_ident "$old")" "perl (old)")"
printf '%s\n' "$old_line" \
  | JNV_LEAKS_FILE="$R/iso_leaks_old" procs_in "$fresh" reap --timeout 1 --label iso-old >/dev/null 2>&1
reap_old_rc=$?
chk "reap counts the old process as left over at its timeout (rc $reap_old_rc)" test "$reap_old_rc" = 1
chk "reap does not signal the old process, which is not provably the run's" \
  not stopped "$old" || snap_ok=0
kill "$young" "$old" 2>/dev/null
wait "$young" 2>/dev/null; wait "$old" 2>/dev/null

# A tmux server the run's record names (pid and start, as tests/lib/screen/tmux.sh
# writes them) is the run's whatever else is known of it: here a daemon in a
# session of its own that names the fresh run dir, listed only once the
# record names it.
env -u JNV_RUN_ROOT ISO_RPID="$R/iso-rec.pid" perl -MPOSIX -e '
  defined(my $a = fork()) or exit 1; if ($a) { waitpid($a, 0); exit 0 }
  POSIX::setsid() or exit 1;
  defined(my $b = fork()) or exit 1; if ($b) { exit 0 }
  chdir "/"; open(my $f, ">", "$ENV{ISO_RPID}.part") or exit 1; print $f "$$\n"; close $f;
  rename("$ENV{ISO_RPID}.part", $ENV{ISO_RPID}); eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' "$fresh/iso-recorded" sleep 300 </dev/null >/dev/null 2>&1
rec=""
poll_for 5 test -s "$R/iso-rec.pid" && rec="$(cat "$R/iso-rec.pid")"
wait_cmd "$rec" iso-recorded
chk "a daemon that names the fresh run dir, with nothing else tying it to the run, is not listed" \
  not in_list "$(procs_in "$fresh" scan 2>/dev/null)" "$rec" || scan_ok=0
printf '%s\t%s\t%s\n' "$fresh/jnv-sock" "$rec" "$(jnv_proc_ident "$rec")" > "$fresh/tmux-sockets"
chk "the same daemon is listed once the run's record names it as a tmux server" \
  in_list "$(procs_in "$fresh" scan 2>/dev/null)" "$rec"
: > "$fresh/tmux-sockets"
stop_own "$rec" iso-recorded

# The checker's parents are never the run's, whatever ties them to it: one
# names the fresh run dir in its command line, one has its working dir there.
# Each writes its pid to a file and then runs scan (list mode) as its child.
PARENT_PL='my $pf = shift; shift; open(my $f, ">", $pf) or exit 1; print $f "$$\n"; close $f;
  system(@ARGV); exit($? >> 8)'
# parent_clean NAME RC: scan exited 0 and did not list the parent
parent_clean() {
  local pid; pid="$(cat "$R/iso-parent-$1.pid" 2>/dev/null)"
  [ "$2" = 0 ] && [ -n "$pid" ] && ! in_list "$(cat "$R/iso-parent-$1.out" 2>/dev/null)" "$pid"
}
deadline 60 env JNV_RUN_ROOT="$fresh" JNV_RUN_ID="${fresh##*/jnv.}" \
  perl -e "$PARENT_PL" "$R/iso-parent-argv.pid" "$fresh/named-by-the-parent" \
  python3 -I "$PROCS" scan > "$R/iso-parent-argv.out" 2>/dev/null
parent_rc=$?
chk "scan does not list its parent that names the run dir (rc $parent_rc)" \
  parent_clean argv "$parent_rc" || scan_ok=0
deadline 60 sh -c 'cd "$1" && shift && exec "$@"' sh "$fresh" \
  env JNV_RUN_ROOT="$fresh" JNV_RUN_ID="${fresh##*/jnv.}" \
  perl -e "$PARENT_PL" "$R/iso-parent-cwd.pid" - \
  python3 -I "$PROCS" scan > "$R/iso-parent-cwd.out" 2>/dev/null
parent_rc=$?
chk "scan does not list its parent whose working dir is in the run dir (rc $parent_rc)" \
  parent_clean cwd "$parent_rc" || scan_ok=0

# Only what a run started is its own. A fresh run made by test_env.sh, whose
# shell is its owner and leads a process group of its own (as a suite
# started from an interactive shell or by an agent's command does), starts:
#   - a process that names its run dir, and one it double-forks (its parent
#     is then pid 1, or a subreaper on Linux; it stays in the owner's group);
#   - a script that starts a tmux server with a pane, whose shell
#     double-forks a process that names the run dir (an orphan in the pane's
#     session, as a kernel orphaned under a pane's nvim is), and that is
#     then KILLed before its exit hook: the server, the pane and the pane's
#     orphan stay, and they are the run's.
# This script, which that run did not start, then starts processes that
# refer to the run (most of them with parent pid 1, which alone never makes
# a process the run's):
#   - one that names the run dir and one with its working dir there (its
#     children: a tail -F, a shell someone opened in the dir);
#   - one whose parent is pid 1 from birth, in a session of its own, that
#     holds the run's log open with no run path on its command line (a GUI
#     app opening a file: Console.app);
#   - a tmux server, on a private server of this run (not the fresh run's),
#     started with its working dir in the fresh run dir, with a pane;
#   - a `(cmd &)` job that names the run dir, and a tail -F of the run's log
#     left by a shell that then exits (orphans, in this script's group).
# The fresh run's scan, snapshot and reap must take its own and leave this
# script's alone, and so must its cleanup and its exit. Then, as in the
# suite's hygiene check (the run's own processes have ended, and someone
# has just started a tail -F of its log in the background and opened the
# log in an app), a scan --kill finds nothing and exits 0, and both still
# run. Run only when the checks above held: what the fresh run's finder
# takes is stopped.
if [ "$scan_ok" = 1 ] && [ "$snap_ok" = 1 ] && type -P tmux >/dev/null 2>&1; then
  L="$R/iso_lin"
  # the double fork: pid file written when the last process runs
  printf '%s\n' 'my ($mark, $pf) = @ARGV;' \
    'defined(my $a = fork()) or exit 1; if ($a) { waitpid($a, 0); exit 0 }' \
    'defined(my $b = fork()) or exit 1; if ($b) { exit 0 }' \
    'open(my $f, ">", "$pf.part") or exit 1; print $f "$$\n"; close $f; rename("$pf.part", $pf);' \
    'eval $ENV{JNV_LIFE}; jnv_life(300);' > "$R/iso_daemon.pl"
  # the fresh run's tmux script: a server and a pane whose shell double-forks
  # an orphan that names the run dir, then the pane runs on; KILLed later
  printf '%s\n' 'source "$1/tests/lib/screen/tmux.sh"' \
    "tmux new-session -d -s own -x 80 -y 20 \"perl '\$3' '\$JNV_RUN_ROOT/iso-panedaemon' '\$2.panedaemon'; exec perl -e 'eval \\\$ENV{JNV_LIFE}; jnv_life(\\\$ARGV[-1])' '\$JNV_RUN_ROOT/iso-pane' sleep 300\"" \
    'tmux list-panes -t =own: -F "#{pane_pid}" > "$2.pane"' \
    '_jnv_server_pid > "$2.srv"; echo "$_JNV_TMUX_SOCKET_PATH" > "$2.sock"' \
    'n=0; until [ -s "$2.panedaemon" ]; do n=$((n + 1)); [ "$n" -ge 100 ] && break; sleep 0.1; done' \
    'echo ready > "$2.tmuxready.part" && mv "$2.tmuxready.part" "$2.tmuxready"' \
    'exec perl -e "eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" sleep 300' > "$R/iso_tmuxown.sh"
  # this script's tmux server, started in the fresh run dir; stopped (by its
  # own exit hook) once told to
  printf '%s\n' 'cd "$3" || exit 1' 'source "$1/tests/lib/screen/tmux.sh"' \
    "tmux new-session -d -s out -x 80 -y 20 \"exec perl -e 'eval \\\$ENV{JNV_LIFE}; jnv_life(\\\$ARGV[-1])' sleep 300\"" \
    'tmux list-panes -t =out: -F "#{pane_pid}" > "$2.opane"' \
    '_jnv_server_pid > "$2.osrv"' \
    'echo ready > "$2.oready.part" && mv "$2.oready.part" "$2.oready"' \
    'n=0; until [ -e "$2.ostop" ]; do n=$((n + 1)); [ "$n" -ge 1200 ] && break; kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || break; sleep 0.1; done' \
    > "$R/iso_outsrv.sh"
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
    P="$1/tests/lib/suite/run_procs.py"
    echo "$$" > "$out.pid"
    : > "$JNV_RUN_ROOT/xdg/cache/jupynvim/core.log"
    perl -e "eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" "$JNV_RUN_ROOT/iso-own" sleep 300 </dev/null >/dev/null 2>&1 &
    echo "$!" > "$out.own"
    perl "$3" "$JNV_RUN_ROOT/iso-daemon" "$out.daemon" </dev/null >/dev/null 2>&1
    bash "$4" "$1" "$out" "$3" </dev/null >/dev/null 2>&1 &
    c=$!
    n=0; until [ -s "$out.daemon" ] && [ -s "$out.tmuxready" ]; do n=$((n + 1)); [ "$n" -ge 150 ] && break; sleep 0.1; done
    kill -KILL "$c"; wait "$c" 2>/dev/null
    echo "$JNV_RUN_ROOT" > "$out.root.part" && mv "$out.root.part" "$out.root"
    n=0; until [ -s "$out.go" ]; do n=$((n + 1)); [ "$n" -ge 300 ] && exit 9; kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 9; sleep 0.1; done
    read -r named cwd < "$out.go"
    python3 -I "$P" scan > "$out.scan" 2> "$out.scan.err"
    python3 -I "$P" snapshot "$named" "$cwd" > "$out.snapx" 2>/dev/null
    python3 -I "$P" snapshot "$(cat "$out.own")" "$(cat "$out.daemon")" > "$out.snapown" 2>/dev/null
    printf "%s\t%s\t%s\n" "$named" "$(jnv_proc_ident "$named")" "perl (named)" \
      | JNV_LEAKS_FILE="$out.leaks" python3 -I "$P" reap --timeout 0.5 --label iso-forged >/dev/null 2>&1
    echo "$?" > "$out.reaprc"
    python3 -I "$P" cleanup >/dev/null 2>&1
    echo "$?" > "$out.cleanuprc.part" && mv "$out.cleanuprc.part" "$out.cleanuprc"
    n=0; until [ -s "$out.go2" ]; do n=$((n + 1)); [ "$n" -ge 300 ] && exit 9; kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 9; sleep 0.1; done
    python3 -I "$P" scan --kill > "$out.kill" 2>/dev/null
    echo "$?" > "$out.killrc"
    exit 0' "$L" "$R/iso_daemon.pl" "$R/iso_tmuxown.sh" </dev/null 2>/dev/null &
  lin_pid=$!; iso_bg "$lin_pid"
  lnamed=""; lcwd=""; lroot=""; ldaemon=""; lown=""; lsrv=""; lpane=""; lpaned=""; lsock=""
  lhold=""; lout=""; losrv=""; lopane=""; lparen=""; ltail=""; ltail2=""; lhold2=""
  if poll_for 40 test -s "$L.root"; then
    lroot="$(cat "$L.root")"; ldaemon="$(cat "$L.daemon" 2>/dev/null)"; lown="$(cat "$L.own" 2>/dev/null)"
    lsrv="$(cat "$L.srv" 2>/dev/null)"; lpane="$(cat "$L.pane" 2>/dev/null)"
    lpaned="$(cat "$L.panedaemon" 2>/dev/null)"; lsock="$(cat "$L.sock" 2>/dev/null)"
    (cd / && exec perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' "$lroot/named-by-this-script" sleep 300 </dev/null >/dev/null 2>&1) &
    lnamed=$!; iso_bg "$lnamed"
    (cd "$lroot" && exec perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' sleep 300 </dev/null >/dev/null 2>&1) &
    lcwd=$!; iso_bg "$lcwd"
    # parent pid 1 from birth, a session of its own, the run's log open; its
    # command line names no run path (iso-holder only marks it for the stop)
    ISO_HOLD="$lroot/xdg/cache/jupynvim/core.log" ISO_HPID="$L.hold" perl -MPOSIX -e '
      defined(my $a = fork()) or exit 1; if ($a) { waitpid($a, 0); exit 0 }
      POSIX::setsid() or exit 1;
      defined(my $b = fork()) or exit 1; if ($b) { exit 0 }
      chdir "/"; open(my $h, "<", $ENV{ISO_HOLD}) or exit 1;
      open(my $f, ">", "$ENV{ISO_HPID}.part") or exit 1; print $f "$$\n"; close $f;
      rename("$ENV{ISO_HPID}.part", $ENV{ISO_HPID}); eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' iso-holder sleep 300 </dev/null >/dev/null 2>&1
    bash "$R/iso_outsrv.sh" "$REPO" "$L" "$lroot" </dev/null >/dev/null 2>&1 &
    lout=$!; iso_bg "$lout"
    ( cd / || exit 1
      perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' "$lroot/iso-paren" sleep 300 </dev/null >/dev/null 2>&1 &
      echo "$!" > "$L.paren" )
    bash -c 'tail -F "$1" </dev/null >/dev/null 2>&1 & t=$!; echo "$t" > "$2"; perl -e '"'"'eval $ENV{JNV_WATCH}; die $@'"'"' "$t" - 1800 </dev/null > "$3" 2>/dev/null' _ "$lroot/xdg/cache/jupynvim/core.log" "$L.tail" "$L.tail.w"
    poll_for 10 test -s "$L.hold"; poll_for 20 test -s "$L.oready"
    lhold="$(cat "$L.hold" 2>/dev/null)"; lparen="$(cat "$L.paren" 2>/dev/null)"; ltail="$(cat "$L.tail" 2>/dev/null)"
    losrv="$(cat "$L.osrv" 2>/dev/null)"; lopane="$(cat "$L.opane" 2>/dev/null)"
    wait_cmd "$lnamed" named-by-this-script; wait_cmd "$lcwd" perl
    wait_cmd "$lparen" iso-paren; wait_cmd "$ltail" core.log
    chk "the fresh run's double-forked process is no longer a child of its shell" \
      not test "$(ps -o ppid= -p "${ldaemon:-0}" 2>/dev/null | tr -d ' ')" = "$(cat "$L.pid" 2>/dev/null)"
    # (lost its parent: its parent is the one an orphan gets here, pid 1 or a
    # subreaper)
    adopter="$(orphan_parent)"
    adopted() { [ -n "$adopter" ] && [ "$(ps -o ppid= -p "${1:-0}" 2>/dev/null | tr -d ' ')" = "$adopter" ]; }
    chk "its tmux server, and the orphan in its pane's session, lost their parents (parent ${adopter:-unknown}, as an orphan's is here)" \
      eval 'adopted "$lsrv" && adopted "$lpaned"'
    chk "this script's log holder, tmux server, (cmd &) job and tail lost their parents (parent ${adopter:-unknown})" \
      eval 'adopted "$lhold" && adopted "$losrv" && adopted "$lparen" && adopted "$ltail"'
    printf '%s %s\n' "$lnamed" "$lcwd" > "$L.go.part" && mv "$L.go.part" "$L.go"
    # once its cleanup is done: a second tail -F and log holder, then the
    # hygiene scan
    if poll_for 40 test -s "$L.cleanuprc"; then
      bash -c 'tail -F "$1" </dev/null >/dev/null 2>&1 & t=$!; echo "$t" > "$2"; perl -e '"'"'eval $ENV{JNV_WATCH}; die $@'"'"' "$t" - 1800 </dev/null > "$3" 2>/dev/null' _ "$lroot/xdg/cache/jupynvim/core.log" "$L.tail2" "$L.tail2.w"
      ISO_HOLD="$lroot/xdg/cache/jupynvim/core.log" ISO_HPID="$L.hold2" perl -MPOSIX -e '
        defined(my $a = fork()) or exit 1; if ($a) { waitpid($a, 0); exit 0 }
        POSIX::setsid() or exit 1;
        defined(my $b = fork()) or exit 1; if ($b) { exit 0 }
        chdir "/"; open(my $h, "<", $ENV{ISO_HOLD}) or exit 1;
        open(my $f, ">", "$ENV{ISO_HPID}.part") or exit 1; print $f "$$\n"; close $f;
        rename("$ENV{ISO_HPID}.part", $ENV{ISO_HPID}); eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' iso-holder2 sleep 300 </dev/null >/dev/null 2>&1
      poll_for 10 test -s "$L.hold2"
      ltail2="$(cat "$L.tail2" 2>/dev/null)"; lhold2="$(cat "$L.hold2" 2>/dev/null)"
      wait_cmd "$ltail2" core.log
    fi
    echo go > "$L.go2.part" && mv "$L.go2.part" "$L.go2"
  else
    echo "FAIL the fresh run for the lineage checks did not start"; FAILS=$((FAILS + 1))
  fi
  wait "$lin_pid"; lin_rc=$?
  lscan="$(cat "$L.scan" 2>/dev/null)"
  chk "the fresh run ran its checks and exited 0 (rc $lin_rc)" test "$lin_rc" = 0
  chk "its scan lists the process it started" in_list "$lscan" "$lown"
  chk "its scan lists the process it double-forked" in_list "$lscan" "$ldaemon"
  chk "its scan lists its tmux server, whose script was KILLed" in_list "$lscan" "$lsrv"
  chk "its scan lists that server's pane" in_list "$lscan" "$lpane"
  chk "its scan lists the orphan in that pane's session" in_list "$lscan" "$lpaned"
  # name PID: not listed by the fresh run's scan (feeds scan_ok)
  not_taken() {
    local what="$1" p="$2"
    chk "its scan does not list $what" not in_list "$lscan" "$p" || scan_ok=0
  }
  not_taken "a process this script started that names its run dir" "$lnamed"
  not_taken "a process this script started in its run dir" "$lcwd"
  not_taken "a process with parent pid 1 from birth that holds its log open" "$lhold"
  not_taken "a tmux server of this script's started in its run dir" "$losrv"
  not_taken "that server's pane" "$lopane"
  not_taken "a (cmd &) job of this script's that names its run dir" "$lparen"
  not_taken "a tail -F of its log left by a shell that exited" "$ltail"
  says_left_alone() { grep -q "^run_procs: $1 refers to the run but the run did not start it" "$L.scan.err" 2>/dev/null; }
  chk "its scan reports the one that names its run dir as not started by the run" \
    says_left_alone "$lnamed"
  chk "its scan reports the one in its run dir as not started by the run" \
    says_left_alone "$lcwd"
  chk "and the log holder, the tmux server and pane, the (cmd &) job and the tail" \
    eval 'says_left_alone "$lhold" && says_left_alone "$losrv" && says_left_alone "$lopane" && says_left_alone "$lparen" && says_left_alone "$ltail"'
  chk "its snapshot of those two lists nothing" test -z "$(cat "$L.snapx" 2>/dev/null)" || snap_ok=0
  chk "its snapshot of its own two lists both" \
    same_pids "$(cat "$L.snapown" 2>/dev/null)" "$lown" "$ldaemon"
  chk "its reap, fed the first of them, counts it as left over (rc $(cat "$L.reaprc" 2>/dev/null))" \
    test "$(cat "$L.reaprc" 2>/dev/null)" = 1
  chk "its cleanup stops what the run started (rc $(cat "$L.cleanuprc" 2>/dev/null))" \
    test "$(cat "$L.cleanuprc" 2>/dev/null)" = 1
  chk "then, with a tail -F of its log and an app holding it just started, the hygiene scan --kill finds nothing (rc $(cat "$L.killrc" 2>/dev/null): $(tr '\n' ' ' < "$L.kill" 2>/dev/null))" \
    test "$(cat "$L.killrc" 2>/dev/null)" = 0 || scan_ok=0
  chk "the process it started is stopped" poll_for 5 not cmd_has "$lown" iso-own
  chk "the process it double-forked is stopped" poll_for 5 not cmd_has "$ldaemon" iso-daemon
  chk "its tmux server is stopped" poll_for 5 not cmd_has "$lsrv" "jnv-"
  chk "its pane and the orphan in the pane's session are stopped" \
    poll_for 5 eval 'not cmd_has "$lpane" iso-pane && not cmd_has "$lpaned" iso-panedaemon'
  chk "and its socket file is removed (${lsock##*/})" gone "$lsock"
  # still_runs WHAT PID TEXT: after the fresh run's reap, cleanup, scan
  # --kill and exit, this script's process still runs (feeds scan_ok)
  still_runs() {
    chk "after all that, $1 still runs" cmd_has "$2" "$3" || scan_ok=0
  }
  still_runs "this script's process that names its run dir" "$lnamed" named-by-this-script
  still_runs "this script's process in its run dir" "$lcwd" perl
  still_runs "the log holder" "$lhold" iso-holder
  still_runs "this script's tmux server" "$losrv" "jnv-"
  still_runs "that server's pane" "$lopane" perl
  still_runs "the (cmd &) job" "$lparen" iso-paren
  still_runs "the tail" "$ltail" core.log
  still_runs "the tail started after its cleanup" "$ltail2" core.log
  still_runs "the log holder started after its cleanup" "$lhold2" iso-holder2
  chk "the fresh run's dir is removed" gone "$lroot"
  # never leave them, even when failing: the cleanup this script's exit hook
  # runs (a stop in this block, a Ctrl-C of the suite, must leave none of
  # them either: the log holders are in a session of their own with parent
  # pid 1, so only their recorded pids find them), from the files that
  # record them
  _iso_s5_cleanup
  for p in $lnamed $lcwd; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
  s5_gone() {
    ! cmd_has "$lhold" iso-holder && ! cmd_has "$lhold2" iso-holder2 && ! cmd_has "$lparen" iso-paren \
      && ! cmd_has "$ltail" core.log && ! cmd_has "$ltail2" core.log
  }
  chk "this script's exit hook stops what no run takes: the two log holders, the (cmd &) job and the two tails" \
    poll_for 5 s5_gone
  chk "and S5's records are used up, so the hook at the exit signals none of those pids a second time" \
    empty_records "$L".{pid,own,daemon,panedaemon,pane,srv,sock,hold,hold2,paren,tail,tail2}
  : > "$L.ostop"
  [ -n "$lout" ] && wait "$lout" 2>/dev/null
  chk "this script's tmux server stops at its script's exit" poll_for 5 not cmd_has "$losrv" "jnv-"
  _iso_outsrv_cleanup
  chk "and so are the records of this script's tmux server and its pane" empty_records "$L".{opane,osrv}
elif [ "$scan_ok" = 1 ] && [ "$snap_ok" = 1 ]; then
  echo "FAIL tmux missing (the lineage checks)"; FAILS=$((FAILS + 1)); scan_ok=0
else
  echo "FAIL the lineage checks were not run: the checks above did not hold"
  FAILS=$((FAILS + 1)); scan_ok=0
fi

# The checks of the stack case (its job starts after the first reap checks of
# S5), at the end of S5, when its job has long ended.
wait "$stack_job" 2>/dev/null
stack_rc="$(cat "$R/iso-stack.rc" 2>/dev/null)"
chk "an nvim given a HUP inside vim.fn.system still runs 1 s later" \
  test "$(cat "$R/iso-stack.stopped" 2>/dev/null)" = 1
chk "reap exits 1 when the hung nvim outlives its timeout (rc ${stack_rc:-none})" test "$stack_rc" = 1
chk "reap prints a LEAK line for that nvim" grep -q "^LEAK iso-stack $hang " "$R/iso-stack.out"
if [ "$(uname -s)" = Darwin ]; then
  stack_names_hang() {
    awk -v p="$hang" 'index($0, "LEAK-STACK iso-stack " p " nvim: ") == 1 \
      && $0 ~ /proc_wait/ && ($0 ~ /preserve_exit/ || $0 ~ /os_exit/) { f = 1 } END { exit !f }' \
      "$R/iso-stack.out"
  }
  chk "reap says where that nvim hung: proc_wait, then preserve_exit or os_exit (LEAK-STACK)" \
    stack_names_hang
else
  chk "reap says it has no stack sampler here, with the state and wchan (LEAK-STACK)" \
    grep -q "^LEAK-STACK iso-stack $hang nvim: no stack sampler here (state " "$R/iso-stack.out"
fi
chk "reap prints a LEAK line for the plain process but no LEAK-STACK line for it" \
  test -n "$(grep "^LEAK iso-stack $plain " "$R/iso-stack.out")" \
  -a -z "$(grep "^LEAK-STACK iso-stack $plain " "$R/iso-stack.out")"
chk "reap prints one LEAK-STACK line, for the nvim, and none for the sleep or the plain process" \
  test "$(grep -c '^LEAK-STACK ' "$R/iso-stack.out")" = 1
chk "reap stopped that nvim" stopped "$hang"
chk "reap stopped the plain process" stopped "$plain"
chk "the sleep under that nvim is gone" stopped "$hang_sleep"
for hp in "$hang" "$plain" "$hang_sleep"; do
  [ -z "$hp" ] || stopped "$hp" || kill -9 "$hp" 2>/dev/null
done

# O: the open-file check reads only the processes that can be the run's:
# those that started after the run dir (rule 2). In a fresh run (only once the
# checks above have shown scan is selective) a process the run started holds a
# file of the run and names nothing of it, so only its open file ties it, and
# the holder above, older than the run dir, holds a file of it too. scan runs
# with a recording lsof first on PATH, which writes its arguments and then
# becomes the real lsof (exec: no process of its own).
if [ "$scan_ok" = 1 ]; then
  mkdir -p "$O.bin"
  printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$@" > "$JNV_ISO_LSOF_ARGS"' \
    "exec $(type -P lsof || echo /usr/sbin/lsof) \"\$@\"" > "$O.bin/lsof"
  chmod 755 "$O.bin/lsof"
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
    perl -e "eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" sleep 120 </dev/null >/dev/null 2> "$JNV_RUN_ROOT/iso-young-held" &
    echo "$!" > "$out.young"
    echo "$JNV_RUN_ROOT" > "$out.root.part" && mv "$out.root.part" "$out.root"
    n=0; until [ -e "$out.root.held" ]; do n=$((n + 1)); [ "$n" -ge 100 ] && break; sleep 0.1; done
    PATH="$3:$PATH" JNV_ISO_LSOF_ARGS="$out.args" bash -c '"'"'echo "$$" > "$1"; python3 -I "$2" scan > "$3" 2> "$4"'"'"' \
      _ "$out.shell" "$1/tests/lib/suite/run_procs.py" "$out.scan" "$out.scan.err"
    kill "$(cat "$out.young")"; wait
    exit 0' "$O" "$O.bin" </dev/null 2>/dev/null
  oyoung="$(cat "$O.young" 2>/dev/null)"
  of_pids() { awk 'f { print; exit } $0 == "-p" { f = 1 }' "$O.args" 2>/dev/null | tr ',' '\n'; }
  # of_old_seen: scan lists the older holder or names it as one it left alone
  of_old_seen() {
    in_list "$(cat "$O.scan" 2>/dev/null)" "$oold" \
      || grep -q "^run_procs: $oold refers to the run" "$O.scan.err" 2>/dev/null
  }
  chk "the open-file check: a process older than the run dir holds a file of it" test -e "$O.root.held"
  chk "the open-file check: scan lists the process the run started that holds a file of the run" \
    in_list "$(cat "$O.scan" 2>/dev/null)" "$oyoung"
  chk "the open-file check: scan neither lists nor names the older holder" \
    eval '[ -n "$oold" ] && ! of_old_seen'
  if [ "$(uname -s)" = Darwin ]; then
    chk "the open-file check gives lsof the processes to read (-p)" grep -qx -- -p "$O.args"
    chk "the open-file check reads the files of the process the run started that holds a file of it" \
      test -n "$oyoung" -a -n "$(of_pids | grep -x "$oyoung")"
    chk "the open-file check does not read the files of the holder older than the run dir" \
      test -n "$(of_pids)" -a -z "$(of_pids | grep -x "$oold")"
    chk "the open-file check walks no dir (no +D)" not grep -qx -- +D "$O.args"
    chk "the open-file check does not read the files of the checker's own parent (a young shell above the scan)" \
      test -n "$(of_pids)" -a -n "$(cat "$O.shell" 2>/dev/null)" -a -z "$(of_pids | grep -x "$(cat "$O.shell")")"
  fi
  stop_own_job "$oold" iso-ofiles-old
fi

# P: a stop of panes ties what a pane's program leaves to its pane by the
# pane's terminal (D39). Killed, nvim's TUI leaves its server: a session of
# its own, parent pid 1, nothing in its command line that only the run's
# tmux gives it, so nothing but the pane's terminal, which it still holds on
# fd 0 to 2, says whose it is: a process the run started that holds the
# terminal of a pane whose process the run started is under that pane. Here
# the pane's program (iso_tui.pl) forks and the child, which keeps the
# terminal, leads a session of its own; the fresh run KILLs the parent, as
# a crash of the TUI would, then takes the snapshot a stop of its pane takes
# (with the pane's terminal), and its scan and cleanup follow. Two processes
# this script starts stand beside it and must be left alone: a twin, the
# same shape in a pane of this script's own tmux server (another terminal),
# and a process that opened the fresh pane's terminal on a descriptor above 2. (Only
# once the checks above have shown scan is selective: what the fresh run's
# finder takes is stopped.)
if [ "$scan_ok" = 1 ] && type -P tmux >/dev/null 2>&1; then
  PP="$R/iso_p"
  # the pane's program: the child leads a session of its own, goes to the dir
  # of the mark (the run dir), keeps fd 0 to 2 and the mark in its command
  # line, starts a sleep with no terminal (as nvim's server starts a job: only
  # its parent ties it to the pane), and writes its pid; the parent writes its
  # pid and waits to be KILLed
  printf '%s\n' 'use POSIX;' 'my ($mark, $cpf, $ppf) = @ARGV;' \
    'defined(my $k = fork()) or exit 1;' \
    'if (!$k) {' \
    '  POSIX::setsid() or exit 1;' \
    '  (my $d = $mark) =~ s{/[^/]*$}{}; chdir $d or exit 1;' \
    '  defined(my $g = fork()) or exit 1;' \
    '  if (!$g) { open(STDIN, "<", "/dev/null"); open(STDOUT, ">", "/dev/null"); open(STDERR, ">", "/dev/null"); exec("perl", "-e", q(eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])), "sleep", "300") or exit 127 }' \
    '  open(my $h, ">", "$cpf.kid.part") or exit 1; print $h "$g\n"; close $h; rename("$cpf.kid.part", "$cpf.kid");' \
    '  open(my $f, ">", "$cpf.part") or exit 1; print $f "$$\n"; close $f; rename("$cpf.part", $cpf);' \
    '  eval $ENV{JNV_LIFE}; jnv_life(300); exit 0;' \
    '}' \
    'open(my $g, ">", "$ppf.part") or exit 1; print $g "$$\n"; close $g; rename("$ppf.part", $ppf);' \
    'eval $ENV{JNV_LIFE}; jnv_life(300);' > "$R/iso_tui.pl"
  # the twin's tmux server, this script's own (it sources tests/lib/screen/tmux.sh
  # here, in this script's run): the same pane program with its mark in the
  # fresh run's dir, KILLed as the fresh run's is; it writes the tty of its
  # pane, and its exit hook stops its server
  printf '%s\n' 'source "$1/tests/lib/screen/tmux.sh"' \
    'tmux new-session -d -s twin -x 80 -y 20 "perl $3 $4/iso-pane-twin $2.twin $2.twinp; exec perl -e '"'"'eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])'"'"' sleep 300"' \
    'n=0; until [ -s "$2.twin" ] && [ -s "$2.twinp" ] && [ -s "$2.twin.kid" ]; do n=$((n + 1)); [ "$n" -ge 100 ] && exit 9; sleep 0.1; done' \
    'tp="$(cat "$2.twinp")"; kill -KILL "$tp"' \
    'n=0; until [ "$(ps -o ppid= -p "$(cat "$2.twin")" | tr -d " ")" != "$tp" ]; do n=$((n + 1)); [ "$n" -ge 100 ] && exit 9; sleep 0.1; done' \
    'tmux list-panes -t =twin: -F "#{pane_pid} #{pane_tty}" > "$2.twintty.part" && mv "$2.twintty.part" "$2.twintty"' \
    'n=0; until [ -e "$2.pstop" ]; do n=$((n + 1)); [ "$n" -ge 1200 ] && break; kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || break; sleep 0.1; done' \
    > "$R/iso_ptwin.sh"
  # p_orphan_ok: the pane's orphan runs, has lost its parent (the KILLed
  # program's) and leads a process group (and, as setsid made it, a session) of
  # its own
  p_orphan_ok() {
    [ -n "$p_orph" ] && cmd_has "$p_orph" iso-pane-orphan && cmd_has "$p_kid" "sleep 300" \
      && [ "$(ps -o ppid= -p "$p_kid" 2>/dev/null | tr -d ' ')" = "$p_orph" ] \
      && [ "$(ps -o pgid= -p "$p_orph" 2>/dev/null | tr -d ' ')" = "$p_orph" ] \
      && [ "$(ps -o ppid= -p "$p_orph" 2>/dev/null | tr -d ' ')" != "$(cat "$PP.tui" 2>/dev/null)" ]
  }
  fresh_run 'source "$1/tests/lib/screen/tmux.sh"; out=$2
    tmux new-session -d -s p -x 80 -y 20 "perl $3 $JNV_RUN_ROOT/iso-pane-orphan $out.orph $out.tui; exec perl -e '"'"'eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])'"'"' sleep 300"
    tmux list-panes -t =p: -F "#{pane_pid} #{pane_tty}" > "$out.pane"
    n=0; until [ -s "$out.orph" ] && [ -s "$out.orph.kid" ] && [ -s "$out.tui" ]; do n=$((n + 1)); [ "$n" -ge 100 ] && exit 9; sleep 0.1; done
    tp="$(cat "$out.tui")"; kill -KILL "$tp"
    n=0; until [ "$(ps -o ppid= -p "$(cat "$out.orph")" | tr -d " ")" != "$tp" ]; do n=$((n + 1)); [ "$n" -ge 100 ] && exit 9; sleep 0.1; done
    echo "$JNV_RUN_ROOT" > "$out.root.part" && mv "$out.root.part" "$out.root"
    echo ready > "$out.ready.part" && mv "$out.ready.part" "$out.ready"
    n=0; until [ -s "$out.go" ]; do n=$((n + 1)); [ "$n" -ge 300 ] && exit 9; kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 9; sleep 0.1; done
    read -r panepid panetty < "$out.pane"; read -r twinpane twintty < "$out.go"
    P="$1/tests/lib/suite/run_procs.py"
    python3 -I "$P" snapshot --tty "$panetty" "$panepid" > "$out.snap" 2> "$out.snap.err"
    python3 -I "$P" snapshot --tty "$panetty" --tty "$twintty" "$panepid" > "$out.snap2" 2>/dev/null
    python3 -I "$P" snapshot --tty "$twintty" "$twinpane" > "$out.snap3" 2> "$out.snap3.err"
    ln -s "$panetty" "$out.ttylink"; python3 -I "$P" snapshot --tty "$out.ttylink" "$panepid" > "$out.snap4" 2>/dev/null
    python3 -I "$P" snapshot --tty > "$out.usage" 2>&1; echo "$?" > "$out.usagerc"
    python3 -I "$P" scan > "$out.scan" 2> "$out.scan.err"
    python3 -I "$P" cleanup >/dev/null 2>&1
    echo "$?" > "$out.cleanuprc.part" && mv "$out.cleanuprc.part" "$out.cleanuprc"
    jnv_tmux_stop
    exit 0' "$PP" "$R/iso_tui.pl" </dev/null >"$PP.out" 2>&1 &
  p_run=$!; iso_bg "$p_run"
  p_orph=""; p_twin=""; p_fd3=""; p_helper=""; p_root=""; p_tty=""; p_ttty=""; p_orph_up=0; p_out_up=0
  p_kid=""; p_twin_kid=""
  if poll_for 40 test -s "$PP.ready"; then
    p_root="$(cat "$PP.root")"; p_orph="$(cat "$PP.orph" 2>/dev/null)"
    read -r _ p_tty < "$PP.pane"
    bash "$R/iso_ptwin.sh" "$REPO" "$PP" "$R/iso_tui.pl" "$p_root" </dev/null >/dev/null 2>&1 &
    p_helper=$!; iso_bg "$p_helper"
    # the process that opens the fresh pane's terminal: its fd 0 to 2 are
    # /dev/null, so the terminal is a descriptor above 2: 3 when the parent
    # of this script left none open, a higher one when it left some (the
    # holder starts with its fd 3 taken here, so the check meets that case
    # in every run; the number goes in the file it writes once it holds the
    # terminal)
    # (started by a shell that ends, as the tails of S5 are: no job of this
    # script, so no "Killed" line of its own when the cleanup stops it)
    bash -c 'perl -e '"'"'open(my $t, "+<", $ARGV[0]) or exit 1;
      open(my $m, ">", "$ARGV[2].part") or exit 1; print $m fileno($t), "\n"; close $m;
      rename("$ARGV[2].part", $ARGV[2]); eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'"'"' "$1" "$2" "$3" sleep 300 </dev/null >/dev/null 2>&1 & echo "$!" > "$4"' \
      _ "$p_tty" "$p_root/iso-pane-fd3" "$PP.fd3held" "$PP.fd3" 3</dev/null
    poll_for 20 test -s "$PP.twintty"; poll_for 10 test -s "$PP.fd3held"
    p_fd3="$(cat "$PP.fd3" 2>/dev/null)"
    p_twin="$(cat "$PP.twin" 2>/dev/null)"; read -r p_tpane p_ttty < "$PP.twintty" 2>/dev/null
    p_kid="$(cat "$PP.orph.kid" 2>/dev/null)"; p_twin_kid="$(cat "$PP.twin.kid" 2>/dev/null)"
    # (read before the fresh run goes on: its cleanup stops the orphan)
    p_orph_up=0; p_orphan_ok && p_orph_up=1
    p_out_up=0
    p_held="$(cat "$PP.fd3held" 2>/dev/null)"
    if cmd_has "$p_twin" iso-pane-twin && cmd_has "$p_fd3" iso-pane-fd3 \
      && case "$p_held" in ''|*[!0-9]*) false ;; *) [ "$p_held" -ge 3 ] ;; esac; then p_out_up=1; fi
    printf '%s %s\n' "${p_tpane:-0}" "${p_ttty:-/dev/null}" > "$PP.go.part" && mv "$PP.go.part" "$PP.go"
  else
    echo "FAIL the fresh run for the pane checks did not start"; FAILS=$((FAILS + 1))
    printf '%s %s\n' 0 /dev/null > "$PP.go.part" && mv "$PP.go.part" "$PP.go"
  fi
  wait "$p_run"; p_rc=$?
  p_snap="$(cat "$PP.snap" 2>/dev/null)"; p_snap2="$(cat "$PP.snap2" 2>/dev/null)"
  p_snap3="$(cat "$PP.snap3" 2>/dev/null)"; p_scan="$(cat "$PP.scan" 2>/dev/null)"
  # p_alone PID: in none of the fresh run's snapshots or its scan
  p_alone() {
    ! in_list "$p_snap" "$1" && ! in_list "$p_snap2" "$1" && ! in_list "$p_snap3" "$1" && ! in_list "$p_scan" "$1"
  }
  chk "the fresh run for the pane checks ran its checks and exited 0 (rc $p_rc)" test "$p_rc" = 0
  chk "the orphan of the fresh run's pane ran, with its parent gone, leading a session of its own, when its stop came" \
    test "$p_orph_up" = 1
  p_orph_runs() { cmd_has "$p_orph" iso-pane-orphan; }
  chk "the twin of it, in a pane of this script's own server, ran, and so did the process that holds the fresh pane's terminal on a descriptor above 2" \
    test "$p_out_up" = 1
  chk "a stop of panes lists the process that holds its pane's terminal, whose parent has exited and which leads a session of its own" \
    in_list "$p_snap" "$p_orph"
  chk "and keeps it: scan lists it" in_list "$p_scan" "$p_orph"
  chk "a terminal given as a link to its device counts as that terminal" in_list "$(cat "$PP.snap4" 2>/dev/null)" "$p_orph"
  chk "and lists what runs under it, which has no terminal of its own, and scan lists that too" \
    eval 'in_list "$p_snap" "$p_kid" && in_list "$p_scan" "$p_kid"'
  chk "a snapshot given --tty and no terminal is a usage error (rc 2, naming --tty)" \
    eval '[ "$(cat "$PP.usagerc" 2>/dev/null)" = 2 ] && grep -q -- "--tty" "$PP.usage" 2>/dev/null'
  # (snap2 gives the twin's terminal beside the pane's, snap3 gives the twin's
  # own pane and terminal: a terminal that no pid of the run holds binds nothing)
  p_twin_alone() {
    p_alone "$p_twin" && p_alone "$p_twin_kid" \
      && grep -q "^run_procs: $p_twin refers to the run but the run did not start it" "$PP.scan.err" 2>/dev/null
  }
  chk "a process outside the run in a pane of another server, the same shape and naming the run dir, is not listed (also when that pane is the one given)" \
    p_twin_alone || { scan_ok=0; snap_ok=0; }
  chk "a pane that is not the run's, given to snapshot with its terminal, is skipped with a line on stderr" \
    grep -q "^run_procs: snapshot: $p_tpane is not provably this run's" "$PP.snap3.err"
  chk "a process outside the run that opened the run's pane terminal on another fd is not listed" \
    p_alone "$p_fd3" || { scan_ok=0; snap_ok=0; }
  p_kid_runs() { cmd_has "$p_kid" "sleep 300"; }
  chk "the run's cleanup stopped the orphan of its pane" poll_for 5 not p_orph_runs
  chk "and what ran under it" poll_for 5 not p_kid_runs
  chk "and left the outside twin, what runs under it and the holder of the pane's terminal running" \
    eval 'cmd_has "$p_twin" iso-pane-twin && cmd_has "$p_twin_kid" "sleep 300" && cmd_has "$p_fd3" iso-pane-fd3' \
    || { scan_ok=0; snap_ok=0; }
  # never leave them, even when failing: the orphan, the twin and the holder
  # of the pane's terminal are stopped by pid, as the exit hook does from the records, and
  # only then the twin's helper ends (its exit stops its server: it is this
  # script's run's own tmux server, so the twin, in its pane, is that run's
  # orphan, which its stop of the pane takes and reports as a leak)
  _iso_pane_cleanup
  : > "$PP.pstop"
  [ -z "$p_helper" ] || wait "$p_helper" 2>/dev/null
  chk "the twin's helper stopped its server and this script's records of block P are used up" \
    empty_records "$PP".{orph,orph.kid,twin,twin.kid,fd3}
  chk "the twin, the orphan, what ran under them and the holder of the pane's terminal are gone" \
    eval '! cmd_has "$p_twin" iso-pane-twin && ! cmd_has "$p_orph" iso-pane-orphan && ! cmd_has "$p_fd3" iso-pane-fd3 && ! cmd_has "$p_kid" "sleep 300" && ! cmd_has "$p_twin_kid" "sleep 300"'
elif [ "$scan_ok" = 1 ]; then
  echo "FAIL tmux missing (the pane checks)"; FAILS=$((FAILS + 1)); scan_ok=0
fi

# Q: the Linux readers of run_procs.py (by_files' and by_tty's /proc branches), on any machine: the module is loaded with
# LINUX on and os.listdir and os.readlink answer from a stand-in table and record what they were asked, so what a Linux run
# reads is checked here as well as by a run there: only the pids it is given (never the list of /proc), and for the
# terminals only fd 0 to 2 of those.
cat > "$R/iso_linux.py" <<'PY'
import importlib.util, os, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("run_procs", sys.argv[1])
rp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rp)
rp.LINUX = True
RUN = "/iso/run"


class FakeRun:
    def inside(self, p):
        return p == RUN or p.startswith(RUN + "/")


TABLE = {
    101: {"cwd": "/", 0: "/dev/pts/7", 1: "/dev/pts/7", 2: "/dev/pts/7", 3: "/dev/pts/9"},
    102: {"cwd": "/", 0: "/dev/null", 1: "/dev/null", 2: "/dev/null", 3: "/dev/pts/7"},
    103: {"cwd": RUN + "/x", 0: "/dev/pts/9", 1: "/dev/null", 2: "/dev/null"},
    104: {"cwd": "/", 2: "/dev/pts/7", 5: RUN + "/log (deleted)"},
    105: {"cwd": RUN},
}
asked = []


def readlink(p):
    asked.append(p)
    parts = p.split("/")
    if len(parts) >= 4 and parts[1] == "proc" and parts[2].isdigit() and int(parts[2]) in TABLE:
        key = "cwd" if parts[3] == "cwd" else (int(parts[4]) if parts[3] == "fd" and len(parts) > 4 and parts[4].isdigit() else None)
        if key in TABLE[int(parts[2])]:
            return TABLE[int(parts[2])][key]
    raise OSError(2, "no such link", p)


def listdir(p):
    asked.append(p)
    parts = p.split("/")
    if len(parts) == 4 and parts[1] == "proc" and parts[2].isdigit() and parts[3] == "fd" and int(parts[2]) in TABLE:
        return [str(k) for k in TABLE[int(parts[2])] if k != "cwd"]
    raise OSError(2, "not listed", p)


os.readlink, os.listdir = readlink, listdir


def pids_asked():
    return {int(p.split("/")[2]) for p in asked if p.startswith("/proc/") and p.split("/")[2].isdigit()}


def fd_links():
    return [p for p in asked if p.endswith("/cwd") is False and "/fd/" in p]


def show(name, ok):
    print(("ok " if ok else "FAIL ") + name)


found = rp.by_files(FakeRun(), [103, 104, 102])
show("by_files on Linux finds the pids with a working dir or an open file (a deleted one too) inside the run dir",
     found == {103, 104})
show("and reads only the pids it is given, never the list of /proc", pids_asked() == {102, 103, 104} and "/proc" not in asked)
asked.clear()
got = rp.by_tty(["/dev/pts/7"], [101, 102, 103, 104])
show("by_tty on Linux lists the pids that hold the terminal on fd 0 to 2, and only those",
     got == {101: {"/dev/pts/7"}, 104: {"/dev/pts/7"}})
show("and reads only fd 0 to 2 of the pids it is given, never the list of an fd dir",
     pids_asked() == {101, 102, 103, 104} and all(int(p.split("/")[4]) <= 2 for p in fd_links()) and "/proc" not in asked
     and not any(p.endswith("/fd") for p in asked))
asked.clear()
show("by_tty and by_files with no terminal or no pid read nothing",
     rp.by_tty([], [101]) == {} and rp.by_tty(["/dev/pts/7"], []) == {} and rp.by_files(FakeRun(), []) == set() and not asked)
PY
q_out="$(python3 -I -B "$R/iso_linux.py" "$PROCS" 2>&1)"
q_n=0
while IFS= read -r q_line; do
  case "$q_line" in
    "ok "*) echo "  ok ${q_line#ok }"; q_n=$((q_n + 1)) ;;
    "FAIL "*) echo "$q_line"; FAILS=$((FAILS + 1)) ;;
  esac
done <<< "$q_out"
chk "the stand-in /proc check of run_procs.py's Linux readers ran to its end and every one of its five results held" test "$q_n" = 5 \
  || printf '%s\n' "$q_out" | tail -n 4 | sed 's/^/    /'

scan_safe=$scan_ok
snap_safe=$snap_ok

# ── S2 unique and removed ───────────────────────────────
echo "S2 unique and removed"
if [ "$scan_safe" != 1 ]; then
  echo "FAIL S2 not run: scan lists processes this run did not start, and each fresh run calls scan --kill when it exits"
  FAILS=$((FAILS + 1))
else
# A listing of snapshot stays in the run dir: a process it holds that has lost
# its parent, leads a session of its own, ignores TERM and names nothing of the
# run (not even in its environment, so on Linux rule 3c does not take it
# either) is still the run's (scan lists it, cleanup stops it), as what a stop
# of a tmux server orphans is when the reap that took the listing was cut
# short. One with no line there, or with a line of another start, stays not
# the run's. The same run then proves the read order of find(), that the
# run's cleanup stops what a stop beside it orphans, and that a cleanup cut
# short in its stop leaves a listing the next one stops it from (see its
# script below).
# A fresh run of its own: its cleanup stops what it finds. Takes about 14 s.
KEPT_PL='
use POSIX;
my ($file, $ppidfile) = @ARGV;
if ($file) {
  defined(my $a = fork()) or exit 1;
  if ($a) { waitpid($a, 0); exit 0 }
  POSIX::setsid() or exit 1;
  defined(my $b = fork()) or exit 1;
  if ($b) { exit 0 }
} else {
  defined(my $a = fork()) or exit 1;
  if ($a) { open(my $f, ">", "$ppidfile.part") or exit 1; print $f "$a\n"; close $f;
            rename("$ppidfile.part", $ppidfile); eval $ENV{JNV_LIFE}; jnv_life(60) }
  POSIX::setsid() or exit 1;
}
$SIG{$_} = "IGNORE" for qw(TERM HUP INT);
alarm 60;
chdir "/";
if ($file) { open(my $f, ">", "$file.part") or exit 1; print $f "$$\n"; close $f; rename("$file.part", $file) }
eval $ENV{JNV_LIFE}; jnv_life(60);'
KEPT="$R/iso-kept"
cat > "$R/iso_kept.sh" <<'KEPTSH'
source "$1/tests/lib/suite/test_env.sh"
O="$2"; PL="$3"; P="$1/tests/lib/suite/run_procs.py"
env -i JNV_SPEC_OWNER="$JNV_SPEC_OWNER" JNV_LIFE="$JNV_LIFE" /usr/bin/perl -e "$PL" "" "$O.kid" </dev/null >/dev/null 2>&1 &
parent=$!
echo "$parent" > "$O.parent"
n=0; until [ -s "$O.kid" ] || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
python3 -I "$P" snapshot "$parent" > "$O.snap" 2>/dev/null </dev/null
cp "$JNV_RUN_ROOT/snapshots" "$O.kept" 2>/dev/null
ls -l "$JNV_RUN_ROOT/snapshots" > "$O.mode" 2>/dev/null
kill -KILL "$parent" 2>/dev/null
wait "$parent" 2>/dev/null
kid="$(cat "$O.kid" 2>/dev/null)"
n=0; until { pp="$(ps -o ppid= -p "${kid:-0}" 2>/dev/null | tr -d ' ')"; [ -n "$pp" ] && [ "$pp" != "$parent" ]; } || [ "$n" -ge 50 ]; do sleep 0.1; n=$((n + 1)); done
ps -o ppid= -p "${kid:-0}" 2>/dev/null | tr -d ' ' > "$O.ppid"
ps -o sess= -p "${kid:-0}" > /dev/null 2>&1
env -i JNV_SPEC_OWNER="$JNV_SPEC_OWNER" JNV_LIFE="$JNV_LIFE" /usr/bin/perl -e "$PL" "$O.kid2" </dev/null >/dev/null 2>&1
n=0; until [ -s "$O.kid2" ] || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
kid2="$(cat "$O.kid2" 2>/dev/null)"
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
python3 -I "$P" scan > "$O.scan" 2>/dev/null </dev/null
{ printf '%s\tMon Jan  1 00:00:00 2001\n' "$kid2"; printf '%s\t1\n' "$kid2"; } >> "$JNV_RUN_ROOT/snapshots"
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
python3 -I "$P" scan > "$O.scan2" 2>/dev/null </dev/null
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
python3 -I "$P" cleanup > /dev/null 2>&1 </dev/null
echo "$?" > "$O.cleanuprc"
# The read order of find(): the process table first, the kept listing after
# it. A stop lists a process before it stops anything, so a process the table
# shows with its parent gone is already in the listing, and one whose tmux
# server still ran has its line of descent in the table. The window between
# the two reads is a few milliseconds of a stop in flight, so a driver makes it
# as long as needed: it wraps the two reads of find() so that the first of them
# to finish waits (it writes ro.at, then waits up to 30 s for ro.go).
# The stand-in is a process in a pane of a private tmux server that leads a
# session of its own and ignores TERM and HUP; it is started from / with an
# empty environment, so nothing about it (argv, open files, environment) names
# the run, and only the listing that snapshot keeps ties it to the run. While
# the driver waits, this script keeps the pane's listing and stops the server
# (the stand-in loses its parent), then lets find() go on. With the table read
# first, find() has the stand-in under its server in the table and its line in
# the listing, and lists it. With the listing read first it has no line for it
# and a table in which nothing ties the orphan to the run, and misses it.
if type -P tmux >/dev/null 2>&1; then
source "$1/tests/lib/screen/tmux.sh"
RO="$JNV_RUN_ROOT"
STANDIN='POSIX::setsid(); $SIG{TERM} = $SIG{HUP} = "IGNORE"; print "ready\n"; close STDOUT; eval $ENV{JNV_LIFE}; jnv_life(120)'
RO_DRIVER='
import os, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import run_procs
def owner_alive():
    o = int(os.environ.get("JNV_SPEC_OWNER") or 0)
    try:
        return o <= 1 or (os.kill(o, 0) or True)
    except ProcessLookupError:
        return False
d = sys.argv[2]
state = []
def pause():
    if state:
        return
    state.append(1)
    open(os.path.join(d, "ro.at"), "w").close()
    end = time.time() + 30
    while not os.path.exists(os.path.join(d, "ro.go")) and time.time() < end and owner_alive():
        time.sleep(0.05)
procs_init = run_procs.Procs.__init__
def init(self):
    procs_init(self)
    pause()
read_kept = run_procs.kept_snapshots
def kept_snapshots(run_):
    out = read_kept(run_)
    pause()
    return out
run_procs.Procs.__init__ = init
run_procs.kept_snapshots = kept_snapshots
mine, other = run_procs.find(run_procs.Run(), True)
for p in sorted(mine):
    print("found", p)
for p in sorted(other):
    print("other", p)
'
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
tmux new-session -d -s ro -x 80 -y 24 "cd / && { env -i JNV_SPEC_OWNER=$JNV_SPEC_OWNER JNV_LIFE='$JNV_LIFE' /usr/bin/perl -MPOSIX -e '$STANDIN' </dev/null >'$RO/ro.ready' 2>/dev/null & echo \$! > '$RO/ro.pid'; wait; }"
n=0; until { [ -s "$RO/ro.ready" ] && [ -s "$RO/ro.pid" ]; } || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
sid="$(cat "$RO/ro.pid" 2>/dev/null)"
pane="$(tmux display-message -p -t '=ro:' '#{pane_pid}' 2>/dev/null)"
echo "$sid" > "$O.ro.pid"; echo "$pane" > "$O.ro.pane"
ps -o ppid= -p "${sid:-0}" 2>/dev/null | tr -d ' ' > "$O.ro.ppid0"
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
python3 -I -c "$RO_DRIVER" "$1/tests/lib/suite" "$RO" > "$O.ro.found" 2> "$O.ro.err" </dev/null &
drv=$!
n=0; until [ -e "$RO/ro.at" ] || ! kill -0 "$drv" 2>/dev/null || [ "$n" -ge 300 ]; do sleep 0.1; n=$((n + 1)); done
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
python3 -I "$P" snapshot "${pane:-0}" > "$O.ro.snap" 2>/dev/null </dev/null
_jnv_tmux kill-server 2>/dev/null
n=0; until { pp="$(ps -o ppid= -p "${sid:-0}" 2>/dev/null | tr -d ' ')"; [ -n "$pp" ] && [ "$pp" != "$pane" ]; } || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
ps -o ppid= -p "${sid:-0}" 2>/dev/null | tr -d ' ' > "$O.ro.ppid"
if kill -0 "$drv" 2>/dev/null && [ -e "$RO/ro.at" ] && [ ! -e "$RO/ro.go" ]; then echo 1 > "$O.ro.paused"; fi
: > "$RO/ro.go"
n=0; while kill -0 "$drv" 2>/dev/null && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
if kill -0 "$drv" 2>/dev/null; then kill -KILL "$drv" 2>/dev/null; echo hung > "$O.ro.rc"; else wait "$drv"; echo "$?" > "$O.ro.rc"; fi
case "$(ps -ww -o command= -p "${sid:-0}" 2>/dev/null)" in *POSIX::setsid*) kill -KILL "$sid" 2>/dev/null ;; esac
n=0; until { st="$(ps -o stat= -p "${sid:-0}" 2>/dev/null | tr -d ' ')"; [ -z "$st" ] || [ "${st#Z}" != "$st" ]; } || [ "$n" -ge 50 ]; do sleep 0.1; n=$((n + 1)); done
[ -z "$st" ] || [ "${st#Z}" != "$st" ] && echo 1 > "$O.ro.gone"
# The run's cleanup is a stop too, and can be the one that orphans: it runs
# beside a stop whose listing may not be kept yet (a lane's tmux stop at the
# same exit). A driver lets cleanup() read the table and the listing, then
# waits (the later of the two reads writes cu.at and waits up to 30 s for
# cu.go). Meanwhile a subshell with a tmux server of its own does what a
# lane's tmux stop does: it keeps its pane's listing (too late for that
# cleanup) and stops its server, so the stand-in in the pane, in a session of
# its own and named by nothing of the run, loses its parent. Then cleanup()
# goes on and must stop the stand-in (it ends on TERM, so no stop wait): the
# table that cleanup read has it under the server, and the server is the
# run's as that table showed it, though it has ended since.
CU_STANDIN='POSIX::setsid(); $SIG{HUP} = "IGNORE"; print "ready\n"; close STDOUT; eval $ENV{JNV_LIFE}; jnv_life(120)'
CU_DRIVER='
import os, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import run_procs
def owner_alive():
    o = int(os.environ.get("JNV_SPEC_OWNER") or 0)
    try:
        return o <= 1 or (os.kill(o, 0) or True)
    except ProcessLookupError:
        return False
d = sys.argv[2]
reads = []
def read():
    reads.append(1)
    if len(reads) != 2:
        return
    open(os.path.join(d, "cu.at"), "w").close()
    end = time.time() + 30
    while not os.path.exists(os.path.join(d, "cu.go")) and time.time() < end and owner_alive():
        time.sleep(0.05)
procs_init = run_procs.Procs.__init__
def init(self):
    procs_init(self)
    read()
read_kept = run_procs.kept_snapshots
def kept_snapshots(run_):
    out = read_kept(run_)
    for p in sorted(out):
        print("read", p)
    read()
    return out
run_procs.Procs.__init__ = init
run_procs.kept_snapshots = kept_snapshots
stopped, _ = run_procs.cleanup(run_procs.Run())
for p in sorted(stopped):
    print("stopped", p)
'
(
source "$1/tests/lib/screen/tmux.sh"
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
tmux new-session -d -s cu -x 80 -y 24 "cd / && { env -i JNV_SPEC_OWNER=$JNV_SPEC_OWNER JNV_LIFE='$JNV_LIFE' /usr/bin/perl -MPOSIX -e '$CU_STANDIN' </dev/null >'$RO/cu.ready' 2>/dev/null & echo \$! > '$RO/cu.pid'; wait; }"
n=0; until { [ -s "$RO/cu.ready" ] && [ -s "$RO/cu.pid" ]; } || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
csid="$(cat "$RO/cu.pid" 2>/dev/null)"
cpane="$(tmux display-message -p -t '=cu:' '#{pane_pid}' 2>/dev/null)"
echo "$csid" > "$O.cu.pid"; echo "$cpane" > "$O.cu.pane"
ps -o ppid= -p "${csid:-0}" 2>/dev/null | tr -d ' ' > "$O.cu.ppid0"
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
python3 -I -c "$CU_DRIVER" "$1/tests/lib/suite" "$RO" > "$O.cu.out" 2> "$O.cu.err" </dev/null &
drv=$!
n=0; until [ -e "$RO/cu.at" ] || ! kill -0 "$drv" 2>/dev/null || [ "$n" -ge 300 ]; do sleep 0.1; n=$((n + 1)); done
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
python3 -I "$P" snapshot "${cpane:-0}" > "$O.cu.snap" 2>/dev/null </dev/null
_jnv_tmux kill-server 2>/dev/null
n=0; until { pp="$(ps -o ppid= -p "${csid:-0}" 2>/dev/null | tr -d ' ')"; [ -n "$pp" ] && [ "$pp" != "$cpane" ]; } || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
ps -o ppid= -p "${csid:-0}" 2>/dev/null | tr -d ' ' > "$O.cu.ppid"
if kill -0 "$drv" 2>/dev/null && [ -e "$RO/cu.at" ] && [ ! -e "$RO/cu.go" ]; then echo 1 > "$O.cu.paused"; fi
: > "$RO/cu.go"
n=0; while kill -0 "$drv" 2>/dev/null && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
if kill -0 "$drv" 2>/dev/null; then kill -KILL "$drv" 2>/dev/null; echo hung > "$O.cu.rc"; else wait "$drv"; echo "$?" > "$O.cu.rc"; fi
# (right after cleanup returned: gone, or ended and not yet reaped)
st="$(ps -o stat= -p "${csid:-0}" 2>/dev/null | tr -d ' ')"
[ -z "$st" ] || [ "${st#Z}" != "$st" ] && echo 1 > "$O.cu.gone"
case "$(ps -ww -o command= -p "${csid:-0}" 2>/dev/null)" in *POSIX::setsid*) kill -KILL "$csid" 2>/dev/null ;; esac
)
# A cleanup cut short in its stop: its TERM ends a tmux server, and it is
# KILLed in the wait before its KILL (as a run whose shell is KILLed then, the
# dir left for the next run's sweep). The process of the pane, which ignores
# TERM and HUP and names nothing of the run, has lost its parent and its
# session; the next cleanup (the sweep's) must still stop it, from the listing
# the cut one kept before it signalled anything. The driver's first sleep of
# run_procs (the stop's wait, after its TERM) writes ck.at and waits there.
CK_DRIVER='
import os, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import run_procs
d = sys.argv[2]
class Clock:
    def __getattr__(self, name):
        return getattr(time, name)
    def sleep(self, secs):
        open(os.path.join(d, "ck.at"), "w").close()
        time.sleep(30)
run_procs.time = Clock()
run_procs.cleanup(run_procs.Run())
'
(
source "$1/tests/lib/screen/tmux.sh"
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
tmux new-session -d -s ck -x 80 -y 24 "cd / && { env -i JNV_SPEC_OWNER=$JNV_SPEC_OWNER JNV_LIFE='$JNV_LIFE' /usr/bin/perl -MPOSIX -e '$STANDIN' </dev/null >'$RO/ck.ready' 2>/dev/null & echo \$! > '$RO/ck.pid'; wait; }"
n=0; until { [ -s "$RO/ck.ready" ] && [ -s "$RO/ck.pid" ]; } || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
ksid="$(cat "$RO/ck.pid" 2>/dev/null)"
kpane="$(tmux display-message -p -t '=ck:' '#{pane_pid}' 2>/dev/null)"
echo "$ksid" > "$O.ck.pid"; echo "$kpane" > "$O.ck.pane"
ps -o ppid= -p "${ksid:-0}" 2>/dev/null | tr -d ' ' > "$O.ck.ppid0"
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
python3 -I -c "$CK_DRIVER" "$1/tests/lib/suite" "$RO" > "$O.ck.out" 2>&1 </dev/null &
drv=$!
n=0; until [ -e "$RO/ck.at" ] || ! kill -0 "$drv" 2>/dev/null || [ "$n" -ge 300 ]; do sleep 0.1; n=$((n + 1)); done
n=0; until { pp="$(ps -o ppid= -p "${ksid:-0}" 2>/dev/null | tr -d ' ')"; [ -n "$pp" ] && [ "$pp" != "$kpane" ]; } || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
if [ -e "$RO/ck.at" ] && kill -0 "$drv" 2>/dev/null; then echo 1 > "$O.ck.inwait"; fi
kill -KILL "$drv" 2>/dev/null
wait "$drv" 2>/dev/null
ps -o ppid= -p "${ksid:-0}" 2>/dev/null | tr -d ' ' > "$O.ck.ppid"
cmd_srv="$(_jnv_server_pid)"; [ -z "$cmd_srv" ] && echo 1 > "$O.ck.srvgone"
kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 0
python3 -I "$P" cleanup > /dev/null 2>&1 </dev/null
st="$(ps -o stat= -p "${ksid:-0}" 2>/dev/null | tr -d ' ')"
[ -z "$st" ] || [ "${st#Z}" != "$st" ] && echo 1 > "$O.ck.gone"
case "$(ps -ww -o command= -p "${ksid:-0}" 2>/dev/null)" in *POSIX::setsid*) kill -KILL "$ksid" 2>/dev/null ;; esac
)
fi
KEPTSH
fresh_run "$(cat "$R/iso_kept.sh")" "$KEPT" "$KEPT_PL" > "$KEPT.out" 2>&1
kept_rc=$?
kept_kid="$(cat "$KEPT.kid" 2>/dev/null)"; kept_kid2="$(cat "$KEPT.kid2" 2>/dev/null)"
# (scan's output is pid<TAB>command, the lines of pid_of's in_list)
kept_line() { [ -n "$kept_kid" ] && awk -F '\t' -v p="$kept_kid" '$1 == p { n = 1 } END { exit !n }' "$KEPT.kept"; }
same_pidstart() { [ "$(cut -f 1,2 "$KEPT.snap" 2>/dev/null)" = "$(cat "$KEPT.kept" 2>/dev/null)" ] && [ -s "$KEPT.snap" ]; }
chk "the fresh run ran its kept-listing checks (rc $kept_rc)" test "$kept_rc" = 0
chk "snapshot keeps what it lists in the run dir: pid and start, one line each, no command" same_pidstart
chk "that listing has the process under the one it was asked for" kept_line
chk "the kept listing is readable by its owner alone" eval 'grep -q "^-rw-------" "$KEPT.mode"'
chk "the listed process lost its parent" eval '[ -n "$(cat "$KEPT.ppid" 2>/dev/null)" ] && [ "$(cat "$KEPT.ppid")" != "$(cat "$KEPT.parent" 2>/dev/null)" ]'
chk "scan lists the listed process, which names nothing of the run" in_list "$(cat "$KEPT.scan" 2>/dev/null)" "$kept_kid"
chk "scan does not list one with no line there" not in_list "$(cat "$KEPT.scan" 2>/dev/null)" "$kept_kid2"
chk "nor one whose line has another start" not in_list "$(cat "$KEPT.scan2" 2>/dev/null)" "$kept_kid2"
chk "the run's cleanup stopped the listed process, which ignores TERM" not test -n "$(ps -o pid= -p "${kept_kid:-0}" 2>/dev/null)"
chk "and left the other alone" test -n "$(ps -o pid= -p "${kept_kid2:-0}" 2>/dev/null)"
[ -z "$kept_kid" ] || kill -KILL "$kept_kid" 2>/dev/null
[ -z "$kept_kid2" ] || kill -KILL "$kept_kid2" 2>/dev/null
# The read order: the stand-in is in the pane's listing (made while find() waited between
# its two reads), had the pane for a parent until the first read ended and had lost it
# before the second; find() lists it, and the driver ends.
ro_sid="$(cat "$KEPT.ro.pid" 2>/dev/null)"
ro_between() {
  [ -n "$ro_sid" ] || return 1
  awk -F '\t' -v p="$ro_sid" '$1 == p { n = 1 } END { exit !n }' "$KEPT.ro.snap" 2>/dev/null || return 1
  [ -n "$(cat "$KEPT.ro.pane" 2>/dev/null)" ] && [ "$(cat "$KEPT.ro.ppid0" 2>/dev/null)" = "$(cat "$KEPT.ro.pane" 2>/dev/null)" ] || return 1
  [ -n "$(cat "$KEPT.ro.ppid" 2>/dev/null)" ] && [ "$(cat "$KEPT.ro.ppid")" != "$(cat "$KEPT.ro.pane")" ] \
    && [ "$(cat "$KEPT.ro.paused" 2>/dev/null)" = 1 ]
}
ro_found() { [ -n "$ro_sid" ] && awk -v p="$ro_sid" '$1 == "found" && $2 == p { n = 1 } END { exit !n }' "$KEPT.ro.found" 2>/dev/null; }
chk "a process of the run's tmux server, kept by a listing made meanwhile, lost its parent while find() waited between its two reads" ro_between
chk "find() lists it: its table was read before the listing, so it has the process under the server and the listing has its line" ro_found
chk "and the driver ended (rc $(cat "$KEPT.ro.rc" 2>/dev/null))" test "$(cat "$KEPT.ro.rc" 2>/dev/null)" = 0
if [ "$(cat "$KEPT.ro.gone" 2>/dev/null)" != 1 ]; then
  echo "FAIL the read-order stand-in is still running after its KILL (process ${ro_sid:-none})"; FAILS=$((FAILS + 1))
fi
[ -z "$ro_sid" ] || { cmd_has "$ro_sid" POSIX::setsid && kill -KILL "$ro_sid" 2>/dev/null; }
# The cleanup beside a stop in flight: it read the table and the listing
# before that stop kept its pane's listing and orphaned the stand-in, and it
# still stopped the stand-in (from the server's line of descent in its table).
cu_sid="$(cat "$KEPT.cu.pid" 2>/dev/null)"
cu_between() {
  [ -n "$cu_sid" ] || return 1
  awk -F '\t' -v p="$cu_sid" '$1 == p { n = 1 } END { exit !n }' "$KEPT.cu.snap" 2>/dev/null || return 1
  [ -e "$KEPT.cu.out" ] || return 1
  if awk -v p="$cu_sid" '$1 == "read" && $2 == p { n = 1 } END { exit !n }' "$KEPT.cu.out" 2>/dev/null; then return 1; fi
  [ -n "$(cat "$KEPT.cu.pane" 2>/dev/null)" ] && [ "$(cat "$KEPT.cu.ppid0" 2>/dev/null)" = "$(cat "$KEPT.cu.pane")" ] || return 1
  [ -n "$(cat "$KEPT.cu.ppid" 2>/dev/null)" ] && [ "$(cat "$KEPT.cu.ppid")" != "$(cat "$KEPT.cu.pane")" ] \
    && [ "$(cat "$KEPT.cu.paused" 2>/dev/null)" = 1 ]
}
chk "the run's cleanup read the table and the listing, then a tmux server's stop kept its pane's listing and orphaned a process of the pane" cu_between
chk "the cleanup stopped that process: its table has it under the server, the run's server as that table showed it" \
  eval '[ "$(cat "$KEPT.cu.gone" 2>/dev/null)" = 1 ] && grep -qx "stopped ${cu_sid:-none}" "$KEPT.cu.out"'
chk "and that driver ended (rc $(cat "$KEPT.cu.rc" 2>/dev/null))" test "$(cat "$KEPT.cu.rc" 2>/dev/null)" = 0
[ -z "$cu_sid" ] || { cmd_has "$cu_sid" POSIX::setsid && kill -KILL "$cu_sid" 2>/dev/null; }
# The cleanup cut short in its stop wait: its TERM ended the server and the
# stand-in lost its parent; the next cleanup stops it from the cut one's listing.
ck_sid="$(cat "$KEPT.ck.pid" 2>/dev/null)"
ck_cut() {
  [ -n "$ck_sid" ] && [ "$(cat "$KEPT.ck.inwait" 2>/dev/null)" = 1 ] && [ "$(cat "$KEPT.ck.srvgone" 2>/dev/null)" = 1 ] || return 1
  [ -n "$(cat "$KEPT.ck.pane" 2>/dev/null)" ] && [ "$(cat "$KEPT.ck.ppid0" 2>/dev/null)" = "$(cat "$KEPT.ck.pane")" ] || return 1
  [ -n "$(cat "$KEPT.ck.ppid" 2>/dev/null)" ] && [ "$(cat "$KEPT.ck.ppid")" != "$(cat "$KEPT.ck.pane")" ]
}
chk "a run's cleanup KILLed in its stop wait: its TERM ended the tmux server, and the pane's process, which ignores TERM, lost its parent" ck_cut
chk "the next cleanup stops it: the cut one kept its listing before it signalled anything" test "$(cat "$KEPT.ck.gone" 2>/dev/null)" = 1
[ -z "$ck_sid" ] || { cmd_has "$ck_sid" POSIX::setsid && kill -KILL "$ck_sid" 2>/dev/null; }

  S2A="$R/iso_s2_a"; S2B="$R/iso_s2_b"; S2C="$R/iso_s2_c"
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; echo "$JNV_RUN_ROOT" > "$2"; sleep 1' "$S2A" &
  pa=$!; iso_bg "$pa"
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; echo "$JNV_RUN_ROOT" > "$2"; sleep 1' "$S2B" &
  pb=$!; iso_bg "$pb"
  wait "$pa"; rca=$?
  wait "$pb"; rcb=$?
  ra="$(cat "$S2A" 2>/dev/null)"; rb="$(cat "$S2B" 2>/dev/null)"
  both_ok() { [ "$rca" = 0 ] && [ "$rcb" = 0 ]; }
  chk "two runs started at once both finish (rc $rca and $rcb)" both_ok
  differ() { [ -n "$1" ] && [ -n "$2" ] && [ "$1" != "$2" ]; }
  chk "two runs started at once get different run dirs" differ "$ra" "$rb"
  chk "the first run's dir is removed when it exits" gone "$ra"
  chk "the second run's dir is removed when it exits" gone "$rb"
  # Two runs started by the same command share its process group. One
  # leaves an orphan there that refers to nothing (a section's leftover);
  # the other, ending normally, still removes its dir: at a run's own exit
  # only what runs under its owner keeps the dir.
  printf '%s\n' 'source "$1/tests/lib/suite/test_env.sh"; echo "$JNV_RUN_ROOT" > "$2.b"' \
    'n=0; until [ -e "$2.bgo" ]; do n=$((n + 1)); [ "$n" -ge 300 ] && exit 9; kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 9; sleep 0.1; done' \
    > "$R/iso_shared_b.sh"
  printf '%s\n' 'source "$1/tests/lib/suite/test_env.sh"' \
    '( cd / || exit 1; perl -e "eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" sleep 30 </dev/null >/dev/null 2>&1 & echo "$!" > "$2.orphan" )' \
    > "$R/iso_shared_a.sh"
  fresh_run 'out=$2
    bash "$3/iso_shared_b.sh" "$1" "$out" </dev/null 2>/dev/null &
    b=$!
    n=0; until [ -s "$out.b" ]; do n=$((n + 1)); [ "$n" -ge 300 ] && exit 9; kill -0 "$JNV_SPEC_OWNER" 2>/dev/null || exit 9; sleep 0.1; done
    bash "$3/iso_shared_a.sh" "$1" "$out" </dev/null 2>/dev/null
    : > "$out.bgo"
    wait "$b"' "$R/iso_shared" "$R" </dev/null 2>/dev/null
  rcsh=$?
  shared_orphan="$(cat "$R/iso_shared.orphan" 2>/dev/null)"
  chk "a run sharing its process group with another run's orphan still removes its dir when it ends (rc $rcsh)" \
    eval '[ "$rcsh" = 0 ] && gone "$(cat "$R/iso_shared.b" 2>/dev/null)"'
  chk "and leaves that orphan alone" cmd_has "$shared_orphan" "sleep 30"
  stop_own "$shared_orphan" "sleep 30"
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; echo "$JNV_RUN_ROOT" > "$2"; exit 3' "$S2C"
  rcc=$?
  rc3="$(cat "$S2C" 2>/dev/null)"
  chk "a run that exits 3 keeps its exit status (rc $rcc)" test "$rcc" = 3
  chk "a run that exits 3 still removes its run dir" gone "$rc3"

  # The exit hooks. A fresh run made inside a subshell belongs to that
  # subshell: it is removed when the subshell exits, while the shell around it
  # keeps its own run dir until it exits itself.
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
    echo "$JNV_RUN_ROOT" > "$out.outer"
    ( unset JNV_RUN_ENV_READY; source "$1/tests/lib/suite/test_env.sh"; echo "$JNV_RUN_ROOT" > "$out.inner" )
    inner="$(cat "$out.inner" 2>/dev/null)"
    if [ -n "$inner" ] && [ "$inner" != "$JNV_RUN_ROOT" ] && [ ! -e "$inner" ]; then i=removed; else i=left; fi
    if [ -d "$JNV_RUN_ROOT" ]; then o=kept; else o=removed; fi
    echo "inner=$i outer=$o" > "$out.state"' "$R/iso_sub" </dev/null
  rcs=$?
  sub_state="$(cat "$R/iso_sub.state" 2>/dev/null)"
  has() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
  chk "a fresh run made in a subshell is removed when the subshell exits ($sub_state)" \
    has "$sub_state" inner=removed
  chk "the shell around that subshell keeps its own run dir meanwhile" has "$sub_state" outer=kept
  outer_done() { [ "$rcs" = 0 ] && gone "$(cat "$R/iso_sub.outer" 2>/dev/null)"; }
  chk "and removes it when it exits itself (rc $rcs)" outer_done

  # A subshell that sources test_env.sh again reuses the run, and leaves it
  # in place when it exits: only the shell that made a run removes it.
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
    echo "$JNV_RUN_ROOT" > "$out.root"
    ( source "$1/tests/lib/suite/test_env.sh"; echo "$JNV_RUN_ROOT" > "$out.inner" )
    if [ "$(cat "$out.inner" 2>/dev/null)" = "$JNV_RUN_ROOT" ] && [ -d "$JNV_RUN_ROOT" ]; then
      echo kept; else echo removed; fi > "$out.state"' "$R/iso_resrc" </dev/null
  rcr=$?
  chk "a subshell that sources test_env.sh again reuses the run and leaves it in place ($(cat "$R/iso_resrc.state" 2>/dev/null))" \
    test "$(cat "$R/iso_resrc.state" 2>/dev/null)" = kept
  resrc_done() { [ "$rcr" = 0 ] && gone "$(cat "$R/iso_resrc.root" 2>/dev/null)"; }
  chk "the shell that made it still removes it when it exits (rc $rcr)" resrc_done

  # Nothing a hook does keeps the hooks after it, or the run dir removal, from
  # running, and the script's own exit status stays. Each run below adds a
  # hook that logs "last", then the hook under test, then one that logs
  # "first" (the last added runs first), and exits 0. MODE is plain, errexit
  # (set -e), nounset (set -u) or posix (set -o posix). Helpers: iso_fail
  # exits; iso_guard stops at an `|| exit 0` guard (iso_empty is never set)
  # and logs "after" past it. Each run starts in a dir of its own,
  # $R/iso_hook_NAME.wd.
  hook_run() {  # hook_run NAME MODE HOOK
    mkdir -p "$R/iso_hook_$1.wd" || return 1
    ( cd "$R/iso_hook_$1.wd" && fresh_run '[ "$3" = posix ] && set -o posix
      [ "$3" = nounset ] && set -u
      [ "$3" = errexit ] && set -e
      iso_fail() { exit 5; }
      iso_guard() { [ -n "${iso_empty:-}" ] || exit 0; echo after >> "$out.log"; }
      source "$1/tests/lib/suite/test_env.sh"; out=$2
      echo "$JNV_RUN_ROOT" > "$out.root"
      jnv_on_exit "echo last >> \"\$out.log\""
      jnv_on_exit "$4"
      jnv_on_exit "echo first >> \"\$out.log\""
      exit 0' "$R/iso_hook_$1" "$2" "$3" )
  }
  hooks_ran() { [ "$2" = 0 ] && [ "$(tr '\n' ' ' < "$R/iso_hook_$1.log" 2>/dev/null)" = "first last " ]; }
  hook_root_gone() { gone "$(cat "$R/iso_hook_$1.root" 2>/dev/null)"; }
  # hook_case NAME WHAT MODE HOOK: run it (stdin is the caller's) and check
  hook_case() {
    local rc
    hook_run "$1" "$3" "$4"; rc=$?
    chk "$2: the hooks after it run and status 0 stays (rc $rc)" hooks_ran "$1" "$rc"
    chk "$2: the run dir is still removed" hook_root_gone "$1"
  }
  # hook_stops NAME WHAT MODE HOOK: hook_case, and the hook itself ended
  # there: nothing after that point logged "after"
  ended_there() { [ -f "$R/iso_hook_$1.log" ] && ! grep -q after "$R/iso_hook_$1.log"; }
  hook_stops() {
    hook_case "$@"
    chk "$2: the hook ends there (nothing after it in the hook runs)" ended_there "$1"
  }
  hook_case fail "a hook that fails under set -e" errexit 'false' </dev/null
  # Under set -e a failed command ends the hook it is in, as it would end a
  # plain EXIT trap, so nothing meant to follow a step that failed runs.
  hook_stops errexit "a hook whose command fails under set -e" errexit \
    'false; echo after >> "$out.log"' </dev/null
  # Without set -e a failed command does not end its hook, as in a plain
  # EXIT trap, so a cleanup step after one that failed still runs.
  hook_run plainfail plain 'false; echo after >> "$out.log"' </dev/null; rcpf=$?
  goes_on() { [ "$2" = 0 ] && [ "$(tr '\n' ' ' < "$R/iso_hook_$1.log" 2>/dev/null)" = "first after last " ]; }
  chk "a hook whose command fails without set -e goes on past it, then the hooks after it run (rc $rcpf)" \
    goes_on plainfail "$rcpf"
  chk "a hook whose command fails without set -e: the run dir is still removed" hook_root_gone plainfail
  hook_case unset "a hook that reads an unset variable under set -u" nounset \
    ': "$iso_no_such_var"' </dev/null 2> "$R/iso_hook_unset.err"
  hook_case stdin "a hook that reads stdin" plain 'cat > "$out.stdin"' <<< "from-stdin"
  chk "that hook reads the script's stdin, not the hook list" \
    test "$(cat "$R/iso_hook_stdin.stdin" 2>/dev/null)" = from-stdin
  # exit, return and break end the hook they are in, and only that hook,
  # wherever they are: at its top level, in a helper, in posix mode.
  hook_stops exit "a hook that calls exit 4" plain 'exit 4; echo after >> "$out.log"' </dev/null
  hook_stops helper "a hook whose helper calls exit" plain \
    'iso_fail; echo after >> "$out.log"' </dev/null
  hook_stops guard "a hook whose helper meets its || exit 0 guard" plain 'iso_guard' </dev/null
  hook_stops posix "in posix mode, a hook that calls exit 4" posix \
    'exit 4; echo after >> "$out.log"' </dev/null
  hook_stops return "a hook that calls return 3" plain 'return 3; echo after >> "$out.log"' </dev/null
  hook_stops break "a hook that calls break" plain 'break; echo after >> "$out.log"' </dev/null
  # `cd DIR || exit` in a subshell of a hook stops that subshell, so nothing
  # meant for DIR runs in the hook's own dir.
  hook_case cdexit "a hook whose subshell runs cd DIR || exit 1 on a missing DIR" plain \
    '( cd "$out.missing" 2>/dev/null || exit 1; : > "$PWD/iso-wrongdir" )' </dev/null
  chk "that subshell stops at its exit and writes nothing in the hook's working dir" \
    not test -e "$R/iso_hook_cdexit.wd/iso-wrongdir"
  # A signal to the script while the hooks run: TERM, INT or HUP sent to the
  # script's shell alone does not cut the hooks short, and a Ctrl-C ends only
  # the hook that is running. A Ctrl-C sends INT to every process in the
  # terminal's foreground group: here the script's shell ($$) and the hook's
  # subshell (the parent of the sh it starts; bash 3.2 has no BASHPID), the
  # shell first, since a signal a process sends itself lands at once.
  iso_signals=1
  hook_case term "a hook during which the script gets TERM" plain 'kill -TERM $$' </dev/null
  hook_case int "a hook during which the script gets INT" plain 'kill -INT $$' </dev/null
  hook_case hup "a hook during which the script gets HUP" plain 'kill -HUP $$' </dev/null
  hook_case quit "a hook during which the script gets QUIT" plain 'kill -QUIT $$' </dev/null
  # What a hook starts with: HUP ignored (a second HUP of a closing terminal,
  # which arrives within milliseconds of the first, cannot end a hook in the
  # instant between its start and its own first command: a trap that runs a
  # command is reset in a subshell, one set to '' is kept). INT stays at its
  # default there, so that a Ctrl-C ends only the hook that runs (below).
  hook_run dispo plain 'trap -p HUP > "$out.hup"' </dev/null
  dispo_ok() {
    [ "$(sed "s/'//g; s/  */ /g" "$R/iso_hook_dispo.hup" 2>/dev/null)" = "trap -- SIGHUP" ]
  }
  chk "a hook starts with HUP ignored (trap -- '' SIGHUP)" dispo_ok
  # A run made with JNV_EXIT_MARK, which a parallel suite gives each of its
  # section runs, writes its shell's pid into that file as its exit begins,
  # before its first hook (so the suite's stop can tell a run that is in its
  # own exit from one that is not), and passes the variable on to nothing it
  # starts. The hook reads the file as it finds it; the script records its
  # own pid and what a program it starts gets of the variable.
  fresh_run 'export JNV_EXIT_MARK="$3"; source "$1/tests/lib/suite/test_env.sh"; out=$2; mk=$3
    echo "$$" > "$out.pid"
    sh -c "printf \"%s\\n\" \"\${JNV_EXIT_MARK-unset}\"" > "$out.env"
    jnv_on_exit "m=; { IFS= read -r m < \"\$mk\"; } 2>/dev/null; printf \"%s\\n\" \"\${m:-none}\" > \"\$out.mark\""' \
    "$R/iso_exitm" "$R/iso_exitmark" </dev/null
  exitmark_ok() {
    [ -s "$R/iso_exitm.pid" ] && [ "$(cat "$R/iso_exitm.mark" 2>/dev/null)" = "$(cat "$R/iso_exitm.pid" 2>/dev/null)" ]
  }
  chk "a run made with JNV_EXIT_MARK writes its shell's pid there as its exit begins, before its first hook" exitmark_ok
  chk "and what that run starts does not get JNV_EXIT_MARK" \
    test "$(cat "$R/iso_exitm.env" 2>/dev/null)" = unset
  # A run made with JNV_EXIT_STATUS, which a parallel suite gives each of its runs (and tests/run_concurrent.sh each copy
  # of the suite), leaves its exit status there as the very last thing its shell does: after its hooks and the removal of
  # its run dir, so that a status in the file says the run is over, whatever bash still knows of its child. The script
  # wraps the cleanup to look at the file before and after it; the status is read from the file as the suite reads it.
  fresh_run 'export JNV_EXIT_STATUS="$3"; source "$1/tests/lib/suite/test_env.sh"; out=$2; st=$3
    echo "$$" > "$out.pid"; echo "$JNV_RUN_ROOT" > "$out.root"
    sh -c "printf \"%s\\n\" \"\${JNV_EXIT_STATUS-unset}\"" > "$out.env"
    eval "$(declare -f _jnv_cleanup_root | sed "1s/^_jnv_cleanup_root/_iso_real_cleanup/")"
    _jnv_cleanup_root() {
      if [ -e "$st" ]; then echo present > "$out.before"; else echo absent > "$out.before"; fi
      _iso_real_cleanup
      if [ -e "$JNV_RUN_ROOT" ]; then echo dir > "$out.after"; elif [ -e "$st" ]; then echo present > "$out.after"; else echo absent > "$out.after"; fi
    }
    exit 7' "$R/iso_exits" "$R/iso_exitstatus" </dev/null
  exitstatus_ok() {
    [ "$(cat "$R/iso_exitstatus" 2>/dev/null)" = 7 ] && [ "$(wc -l < "$R/iso_exitstatus" 2>/dev/null | tr -d ' ')" = 1 ]
  }
  chk "a run made with JNV_EXIT_STATUS that exits 7 leaves 7 there, one line" exitstatus_ok
  exitstatus_last() {
    [ "$(cat "$R/iso_exits.before" 2>/dev/null)" = absent ] && [ "$(cat "$R/iso_exits.after" 2>/dev/null)" = absent ]
  }
  chk "written last: not there while its cleanup starts, nor once its run dir is gone ($(cat "$R/iso_exits.before" 2>/dev/null), $(cat "$R/iso_exits.after" 2>/dev/null))" exitstatus_last
  chk "and what that run starts does not get JNV_EXIT_STATUS" \
    test "$(cat "$R/iso_exits.env" 2>/dev/null)" = unset
  fresh_run 'export JNV_EXIT_STATUS="$3"; source "$1/tests/lib/suite/test_env.sh"; out=$2
    echo "$$" > "$out.pid.part" && mv "$out.pid.part" "$out.pid"
    n=0; until [ -e "$out.go" ] || [ "$n" -ge 600 ] || ! kill -0 "$JNV_SPEC_OWNER" 2>/dev/null; do n=$((n + 1)); sleep 0.1; done
    exit 0' "$R/iso_exitt" "$R/iso_exitstatus_t" </dev/null >/dev/null 2>&1 &
  est_job=$!; iso_bg "$est_job"
  if poll_for 30 test -s "$R/iso_exitt.pid"; then kill -TERM "$(cat "$R/iso_exitt.pid")"; fi
  wait "$est_job" 2>/dev/null
  chk "a run made with JNV_EXIT_STATUS that TERM stops leaves 143 there" \
    test "$(cat "$R/iso_exitstatus_t" 2>/dev/null)" = 143
  hook_stops ctrlc "a hook during which the script and the hook get INT (Ctrl-C)" plain \
    'sh -c "echo \$PPID > \"\$1\"" sh "$out.hp"; read -r hp < "$out.hp"; kill -INT $$ "$hp"; sleep 2; echo after >> "$out.log"' </dev/null
  # A HUP to the script's shell alone while a command runs in the foreground
  # (as TERM): the run and its dir stay until that command returns, then the
  # script exits 129 and the hooks run. (Untrapped, bash would run the hooks
  # at once and remove the run dir under the command still running.)
  # The foreground command waits for the HUP to be sent, gives an untrapped
  # shell 1.5 s to remove the run dir, then records whether it is still there.
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
    echo "$JNV_RUN_ROOT" > "$out.root"
    jnv_on_exit "echo hook >> \"\$out.log\""
    echo "$$" > "$out.pid.part" && mv "$out.pid.part" "$out.pid"
    perl -e "my \$n = 0; my \$o = \$ENV{JNV_SPEC_OWNER} || 0; until (-e \$ARGV[1] or ++\$n > 300) { exit 0 if \$o > 1 && !kill(\"ZERO\", \$o); select(undef, undef, undef, 0.05) }
      select(undef, undef, undef, 1.5); print((-d \$ARGV[0]) ? \"kept\n\" : \"gone\n\")" \
      "$JNV_RUN_ROOT" "$out.sent" </dev/null > "$out.fg"
    echo after >> "$out.log"
    exit 0' "$R/iso_hupfg" </dev/null &
  hup_job=$!; iso_bg "$hup_job"
  hup_root=""
  # has_child PID: PID has a child process (its foreground command)
  has_child() { ps -A -o ppid= | tr -d ' ' | grep -qx "$1"; }
  if poll_for 30 test -s "$R/iso_hupfg.pid"; then
    hup_sh="$(cat "$R/iso_hupfg.pid")"; hup_root="$(cat "$R/iso_hupfg.root" 2>/dev/null)"
    poll_for 5 has_child "$hup_sh"
    kill -HUP "$hup_sh"
    : > "$R/iso_hupfg.sent"
  fi
  wait "$hup_job"; rchup=$?
  chk "a HUP to a run's shell while a command runs in the foreground leaves its run dir until the command returns" \
    test "$(cat "$R/iso_hupfg.fg" 2>/dev/null)" = kept
  chk "then that run exits 129 (rc $rchup)" test "$rchup" = 129
  chk "and its hooks run (and nothing after the command)" \
    test "$(cat "$R/iso_hupfg.log" 2>/dev/null)" = hook
  chk "and its run dir is removed" gone "$hup_root"
  # A QUIT (Ctrl-\ at the terminal) to a run's shell ends it like an INT does,
  # through its hooks, with status 131: untrapped, a bash 3.2 dies of it with
  # no exit hook, and a newer one ignores it.
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
    echo "$JNV_RUN_ROOT" > "$out.root"
    jnv_on_exit "echo hook >> \"\$out.log\""
    kill -QUIT $$
    echo after >> "$out.log"
    exit 0' "$R/iso_quit" </dev/null
  rcq=$?
  chk "a QUIT to a run's shell ends it with status 131 through its hooks, and nothing after it runs (rc $rcq)" \
    eval '[ "$rcq" = 131 ] && [ "$(cat "$R/iso_quit.log" 2>/dev/null)" = hook ]'
  chk "and its run dir is removed" gone "$(cat "$R/iso_quit.root" 2>/dev/null)"
  iso_signals=""

  # A write of the script's own to a pipe nobody reads any more (`bash
  # tests/run_all.sh | head`): bash dies of SIGPIPE without running its EXIT
  # trap, which would leave the run and whatever it still runs. test_env.sh
  # makes it exit 141 through the hooks instead. Here the run's stdout is a
  # pipe whose reader ends once it has read the run's first line; the run
  # waits for that, then writes. The reader closes the pipe's only read end
  # (fd 0) before it creates the file the run waits for: with the end still
  # open until the reader's shell exits, a run that saw the file and wrote
  # both lines in that moment would have them taken by the pipe's buffer, and
  # exit 0.
  # Under bash 3.2 a builtin whose write fails keeps the bytes, and writes
  # them with the next output of that shell or of a subshell it forks,
  # wherever that goes: so the cases run once in this spec's bash and once in
  # /bin/bash where that is bash 3.2. P1 is the row above (stdout a pipe), and
  # what the failed write left must not come out on the run's stderr either,
  # also through a hook that writes a message there (as the stop of the
  # parallel runner does);
  # P2 has stdout and stderr one pipe (`2>&1 | head`) and a failing write to
  # stderr; P3 has a parallel suite's exit mark, which must hold only the
  # run shell's pid; P4 has a dead stderr and a stdout that lives (a file),
  # where a message of the run's own exit must not come out on that stdout;
  # P5 the same streams and a hook that ignores SIGPIPE (as the stop of the
  # parallel runner does) and writes to that stderr, then takes a command
  # substitution and ends with exit: what it failed to write must not come
  # out in that substitution, nor on stdout as its subshell exits. P6 is this
  # script itself with a stdout that has no reader from the start: its PIPE
  # trap takes the way out that skips the exit hooks (before S5), whose
  # listing must not get what the script failed to write.
  # (P6's stdout: a pipe whose read end is closed before it starts)
  ISO_DEAD_STDOUT='pipe(my $r, my $w) or exit 126; close $r; open(STDOUT, ">&", $w) or exit 126; close $w; $SIG{PIPE} = "DEFAULT"; exec @ARGV or exit 127'
  pipe_cases() {
    local tag="$1" sfx _first rcp rcp4 rcp5 rcp6 j1 j2 j3 j4 j5 j6 inner
    sfx="$(printf '%s' "$tag" | tr -c 'A-Za-z0-9' '_')"
    # The four runs go at once (each has its own files, and every run of this
    # script is isolated from the others: a run's setup leaves another run's
    # dir alone while its owner runs): the cases cost one run's time, not four.
    # Each job writes its run's status to a file of its own.
    # P1: stdout a pipe with no reader, stderr a file.
    ( fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
        echo "$JNV_RUN_ROOT" > "$out.root"
        jnv_on_exit "echo hook >> \"\$out.log\""
        jnv_on_exit "echo \"a message of a hook\" >&2"
        echo first
        n=0; until [ -e "$out.go" ] || [ "$n" -ge 100 ]; do n=$((n + 1)); sleep 0.1; done
        echo "a line for a pipe with no reader"
        echo "another one"
        echo after >> "$out.log"
        exit 0' "$R/iso_pipe$sfx" </dev/null 2> "$R/iso_pipe$sfx.err" | { IFS= read -r _first; exec 0<&-; : > "$R/iso_pipe$sfx.go"; }
      echo "${PIPESTATUS[0]}" > "$R/iso_pipe$sfx.rc" ) &
    j1=$!; iso_bg "$j1"
    # P2: one pipe for both streams, the failing write to stderr.
    ( fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
        echo "$JNV_RUN_ROOT" > "$out.root"
        jnv_on_exit "echo hook >> \"\$out.log\""
        echo first
        n=0; until [ -e "$out.go" ] || [ "$n" -ge 100 ]; do n=$((n + 1)); sleep 0.1; done
        echo "a message for a pipe with no reader" >&2
        echo "another one" >&2
        echo after >> "$out.log"
        exit 0' "$R/iso_pipe_both$sfx" </dev/null 2>&1 | { IFS= read -r _first; exec 0<&-; : > "$R/iso_pipe_both$sfx.go"; }
      echo "${PIPESTATUS[0]}" > "$R/iso_pipe_both$sfx.rc" ) &
    j2=$!; iso_bg "$j2"
    # P3: the exit mark a parallel suite names for a run (JNV_EXIT_MARK).
    ( fresh_run 'out=$2; echo "$$" > "$out.pid"; JNV_EXIT_MARK="$out.mark"
        source "$1/tests/lib/suite/test_env.sh"
        echo "$JNV_RUN_ROOT" > "$out.root"
        echo first
        n=0; until [ -e "$out.go" ] || [ "$n" -ge 100 ]; do n=$((n + 1)); sleep 0.1; done
        echo "a line for a pipe with no reader"
        echo "another one"
        exit 0' "$R/iso_pipe_mark$sfx" </dev/null 2>/dev/null | { IFS= read -r _first; exec 0<&-; : > "$R/iso_pipe_mark$sfx.go"; }
      echo "${PIPESTATUS[0]}" > "$R/iso_pipe_mark$sfx.rc" ) &
    j3=$!; iso_bg "$j3"
    # P4: a dead stderr, stdout a file. The run's own exit writes a message
    # to that stderr (a kept run says so), which must not come out on stdout.
    ( iso_keep_nested=1
      fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
        echo "$JNV_RUN_ROOT" > "$out.root"
        echo "a stdout line of the script"
        echo first >&2
        n=0; until [ -e "$out.go" ] || [ "$n" -ge 100 ]; do n=$((n + 1)); sleep 0.1; done
        echo "a line for a stderr with no reader" >&2
        exit 0' "$R/iso_pipe_err$sfx" </dev/null 2>&1 > "$R/iso_pipe_err$sfx.out" | { IFS= read -r _first; exec 0<&-; : > "$R/iso_pipe_err$sfx.go"; }
      echo "${PIPESTATUS[0]}" > "$R/iso_pipe_err$sfx.rc" ) &
    j4=$!; iso_bg "$j4"
    # P5: P4's streams, and a hook that ignores SIGPIPE writes to that stderr,
    # takes a command substitution and ends with exit (the hooks run the last
    # added first). It writes what it took with a program, which takes
    # nothing of its buffer, so what is left there comes out as it exits.
    ( fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
        pipe_hook() {
          trap "" PIPE
          echo "a message of a hook that ignores SIGPIPE" >&2
          c="$(echo captured)"
          env printf "%s\n" "cap=[$c]" > "$out.cap"
          exit 0
        }
        jnv_on_exit "echo hook >> \"\$out.log\""
        jnv_on_exit pipe_hook
        echo "a stdout line of the script"
        echo first >&2
        n=0; until [ -e "$out.go" ] || [ "$n" -ge 100 ]; do n=$((n + 1)); sleep 0.1; done
        echo "a line for a stderr with no reader" >&2
        exit 0' "$R/iso_pipe_hook$sfx" </dev/null 2>&1 > "$R/iso_pipe_hook$sfx.out" | { IFS= read -r _first; exec 0<&-; : > "$R/iso_pipe_hook$sfx.go"; }
      echo "${PIPESTATUS[0]}" > "$R/iso_pipe_hook$sfx.rc" ) &
    j5=$!; iso_bg "$j5"
    # P6: this script, its first write (in S1) to a stdout with no reader;
    # its cleanup's listing written to a file (ISO_EXIT_TRACE).
    ( fresh_run 'ISO_EXIT_TRACE="$2.kids" exec perl -e "$3" "$BASH" "$1/tests/spec/suite/isolation_spec.sh"' \
        "$R/iso_self$sfx" "$ISO_DEAD_STDOUT" </dev/null > /dev/null 2> "$R/iso_self$sfx.err"
      echo "$?" > "$R/iso_self$sfx.rc" ) &
    j6=$!; iso_bg "$j6"
    wait "$j1" "$j2" "$j3" "$j4" "$j5" "$j6" 2>/dev/null

    rcp="$(cat "$R/iso_pipe$sfx.rc" 2>/dev/null)"
    chk "a run that writes to a pipe with no reader exits 141 (rc $rcp)$tag" test "$rcp" = 141
    chk "its hooks run, and nothing after the write does$tag" \
      test "$(tr '\n' ' ' 2>/dev/null < "$R/iso_pipe$sfx.log")" = "hook "
    chk "and its run dir is removed$tag" gone "$(cat "$R/iso_pipe$sfx.root" 2>/dev/null)"
    pipe_err_ok() {
      ! grep -q 'a line for a pipe with no reader' "$R/iso_pipe$sfx.err" \
        && [ "$(grep -c 'write error' "$R/iso_pipe$sfx.err")" = 1 ] \
        && [ "$(grep -c '^a message of a hook$' "$R/iso_pipe$sfx.err")" = 1 ]
    }
    chk "and nothing it failed to write comes out on its stderr$tag" pipe_err_ok

    rcp="$(cat "$R/iso_pipe_both$sfx.rc" 2>/dev/null)"
    chk "a run whose stdout and stderr are one pipe with no reader exits 141 (rc $rcp)$tag" test "$rcp" = 141
    chk "its hooks run, and nothing after the write does (2>&1)$tag" \
      test "$(tr '\n' ' ' 2>/dev/null < "$R/iso_pipe_both$sfx.log")" = "hook "
    chk "and its run dir is removed (2>&1)$tag" gone "$(cat "$R/iso_pipe_both$sfx.root" 2>/dev/null)"

    rcp="$(cat "$R/iso_pipe_mark$sfx.rc" 2>/dev/null)"
    pipe_mark_ok() {
      [ "$rcp" = 141 ] && [ -s "$R/iso_pipe_mark$sfx.pid" ] \
        && printf '%s\n' "$(cat "$R/iso_pipe_mark$sfx.pid")" | cmp -s - "$R/iso_pipe_mark$sfx.mark"
    }
    chk "the exit mark holds only the run shell's pid (rc $rcp)$tag" pipe_mark_ok

    rcp4="$(cat "$R/iso_pipe_err$sfx.rc" 2>/dev/null)"
    pipe_errout_ok() {
      [ "$rcp4" = 141 ] \
        && [ "$(cat "$R/iso_pipe_err$sfx.out" 2>/dev/null)" = "a stdout line of the script" ]
    }
    chk "a message its exit writes to a stderr with no reader does not come out on its stdout (rc $rcp4)$tag" pipe_errout_ok
    # (the run was kept, which is why its exit has a message to write at all;
    # the kept dir is removed here, its kept file first)
    pipe_kept="$(cat "$R/iso_pipe_err$sfx.root" 2>/dev/null)"
    pipe_kept_rm() {
      is_dir_under "$pipe_kept" "$TMPDIR" && [ -e "$pipe_kept/kept" ] || return 1
      case "$pipe_kept" in "$TMPDIR"/jnv.?*) rm -f "$pipe_kept/kept"; rm -rf "$pipe_kept" ;; esac
      gone "$pipe_kept"
    }
    chk "and that run's dir was kept (its kept file is there), and is removed here$tag" pipe_kept_rm

    rcp5="$(cat "$R/iso_pipe_hook$sfx.rc" 2>/dev/null)"
    pipe_hook_cap="$(tr '\n' '|' 2>/dev/null < "$R/iso_pipe_hook$sfx.cap")"
    chk "a hook that ignores SIGPIPE and fails to write to a stderr with no reader gets only its own output in its next command substitution ($pipe_hook_cap, rc $rcp5)$tag" \
      test "$rcp5 $pipe_hook_cap" = "141 cap=[captured]|"
    pipe_hook_ok() {
      [ "$(cat "$R/iso_pipe_hook$sfx.out" 2>/dev/null)" = "a stdout line of the script" ] \
        && [ "$(tr '\n' ' ' 2>/dev/null < "$R/iso_pipe_hook$sfx.log")" = "hook " ]
    }
    chk "and nothing of that message comes out on the run's stdout as the hook ends, and the next hook runs$tag" pipe_hook_ok

    rcp6="$(cat "$R/iso_self$sfx.rc" 2>/dev/null)"
    pipe_self_kids="$(cat "$R/iso_self$sfx.kids" 2>/dev/null)"
    pipe_self_ok() {
      [ "$rcp6" = 141 ] || return 1
      case "$pipe_self_kids" in "kids=["*"]") ;; *) return 1 ;; esac
      inner="${pipe_self_kids#kids=[}"
      inner="${inner%]}"
      case "$inner" in *[!0-9\ ]*) return 1 ;; esac
      return 0
    }
    chk "this script's own way out before S5, after its first write to a stdout with no reader, lists only processes in its cleanup ($(printf '%s' "$pipe_self_kids" | tr '\n' '|'), rc $rcp6)$tag" pipe_self_ok
  }
  pipe_cases ""
  # /bin/bash where it is bash 3.2 (as the tmux check of S4 finds it)
  b32=""
  case "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"' 2>/dev/null)" in 3) b32=/bin/bash ;; esac
  if [ -n "$b32" ]; then
    iso_shell="$b32"; pipe_cases " (bash 3.2)"; iso_shell=""
  else
    echo "  -- bash 3.2: /bin/bash here is not 3.2 (the pipe cases ran once)"
  fi

  # jnv_on_exit with no command is a usage error the script survives.
  fresh_run 'set -u; source "$1/tests/lib/suite/test_env.sh"; out=$2
    echo "$JNV_RUN_ROOT" > "$out.root"
    jnv_on_exit 2> "$out.err"; echo "$?" > "$out.rc"; exit 0' "$R/iso_noarg" </dev/null
  rcn=$?
  noarg_ok() {
    [ "$rcn" = 0 ] && [ "$(cat "$R/iso_noarg.rc" 2>/dev/null)" = 2 ] \
      && grep -q 'jnv_on_exit' "$R/iso_noarg.err" 2>/dev/null
  }
  chk "jnv_on_exit with no command says so, returns 2 and the script goes on (rc $rcn)" noarg_ok
  chk "after that usage error the run dir is still removed" gone "$(cat "$R/iso_noarg.root" 2>/dev/null)"

  # The dir removed at exit is the one the shell made, even when the script
  # has pointed JNV_RUN_ROOT at another dir.
  decoy="$R/tmp/jnv.isodecoy"
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
    echo "$JNV_RUN_ROOT" > "$out.root"
    mkdir -p "$3" && JNV_RUN_ROOT="$3"
    exit 0' "$R/iso_decoy" "$decoy" </dev/null
  rcy=$?
  own_gone() { [ "$rcy" = 0 ] && gone "$(cat "$R/iso_decoy.root" 2>/dev/null)"; }
  chk "a run whose script points JNV_RUN_ROOT at another jnv. dir removes its own (rc $rcy)" own_gone
  chk "and leaves that other dir alone" test -d "$decoy"

  # The shell that made a run stops what is left of it when it exits: here a
  # process that names the run dir, left running in the background.
  fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
    echo "$JNV_RUN_ROOT" > "$out.root"
    perl -e "eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" "$JNV_RUN_ROOT/iso-left" sleep 300 </dev/null >/dev/null 2>&1 &
    echo "$!" > "$out.pid"
    n=0
    until ps -ww -o command= -p "$!" 2>/dev/null | grep -q iso-left; do
      n=$((n + 1)); [ "$n" -ge 50 ] && break; sleep 0.1
    done
    exit 0' "$R/iso_left" </dev/null
  rcl=$?
  left_pid="$(cat "$R/iso_left.pid" 2>/dev/null)"
  # left_running: that pid is still the process the run left
  left_running() {
    [ -n "$left_pid" ] && ps -ww -o command= -p "$left_pid" 2>/dev/null | grep -q iso-left
  }
  left_done() { [ "$rcl" = 0 ] && gone "$(cat "$R/iso_left.root" 2>/dev/null)"; }
  chk "a run that leaves a process behind exits 0 and removes its run dir (rc $rcl)" left_done
  chk "and stops that process when it exits" poll_for 5 not left_running
  left_running && kill -9 "$left_pid" 2>/dev/null

  # The matplotlib font cache. With fontlist files in the caller's
  # MPLCONFIGDIR, those are copied into the run, and never matplotlibrc.
  mkdir -p "$R/iso_mplsrc"
  printf '{"iso": "fontlist"}\n' > "$R/iso_mplsrc/fontlist-v999.json"
  printf 'backend: iso\n' > "$R/iso_mplsrc/matplotlibrc"
  fresh_run 'out=$2; MPLCONFIGDIR="$3"; export MPLCONFIGDIR
    source "$1/tests/lib/suite/test_env.sh"
    echo "$JNV_RUN_ROOT" > "$out.root"; echo "$MPLCONFIGDIR" > "$out.dir"
    ls -A "$MPLCONFIGDIR" > "$out.ls"
    cat "$MPLCONFIGDIR/fontlist-v999.json" > "$out.json" 2>/dev/null
    exit 0' "$R/iso_mplcopy" "$R/iso_mplsrc" </dev/null 2> "$R/iso_mplcopy.err"
  rcm=$?
  mpl_in_run() {
    [ "$rcm" = 0 ] && is_under "$(cat "$R/iso_mplcopy.dir" 2>/dev/null)" "$(cat "$R/iso_mplcopy.root" 2>/dev/null)"
  }
  chk "a run gets an MPLCONFIGDIR of its own when the caller has one (rc $rcm)" mpl_in_run
  chk "the caller's fontlist files are copied into it" \
    cmp -s "$R/iso_mplsrc/fontlist-v999.json" "$R/iso_mplcopy.json"
  chk "the caller's matplotlibrc is not" not grep -qx matplotlibrc "$R/iso_mplcopy.ls"
  chk "nothing is built when the cache was copied" not grep -q 'font cache' "$R/iso_mplcopy.err"
  chk "the caller's MPLCONFIGDIR is left as it was" \
    test "$(ls -A "$R/iso_mplsrc" | tr '\n' ' ')" = "fontlist-v999.json matplotlibrc "
  # With none to copy, the run builds one with the kernel's python, in the
  # run, when that python has matplotlib; the stand-in python below logs each
  # call with the MPLCONFIGDIR it got, and has matplotlib when ISO_FAKE_MPL=1.
  # With ISO_FAKE_TERM=PID it logs its TMPDIR and sends PID a TERM when the
  # run checks for ipykernel.
  mkdir -p "$R/iso_mplempty"
  printf '%s\n' '#!/bin/sh' \
    'printf "%s|%s\n" "$*" "${MPLCONFIGDIR:-}" >> "$ISO_FAKE_LOG"' \
    'case "$*:${ISO_FAKE_TERM:-}" in *ipykernel*:?*)' \
    '  printf "tmp|%s\n" "$TMPDIR" >> "$ISO_FAKE_LOG"; kill -TERM "$ISO_FAKE_TERM" ;; esac' \
    'case "$*" in *find_spec*) [ "${ISO_FAKE_MPL:-}" = 1 ] ;; esac' > "$R/iso_fakepy"
  chmod 755 "$R/iso_fakepy"
  mpl_build_run() {  # mpl_build_run NAME HAS_MATPLOTLIB
    fresh_run 'out=$2; MPLCONFIGDIR="$3" JUPYNVIM_TEST_KERNEL_PYTHON="$4" ISO_FAKE_LOG="$2.log" ISO_FAKE_MPL="$5"
      export MPLCONFIGDIR JUPYNVIM_TEST_KERNEL_PYTHON ISO_FAKE_LOG ISO_FAKE_MPL
      source "$1/tests/lib/suite/test_env.sh"
      echo "$JNV_RUN_ROOT" > "$out.root"; echo "$MPLCONFIGDIR" > "$out.dir"
      exit 0' "$R/iso_$1" "$R/iso_mplempty" "$R/iso_fakepy" "$2" </dev/null 2> "$R/iso_$1.err"
  }
  # built_in_run NAME: the log shows the build, run with the run's MPLCONFIGDIR
  built_in_run() {
    local d; d="$(cat "$R/iso_$1.dir" 2>/dev/null)"
    [ -n "$d" ] && is_under "$d" "$(cat "$R/iso_$1.root" 2>/dev/null)" \
      && grep -qxF -- "-c import matplotlib.font_manager|$d" "$R/iso_$1.log"
  }
  mpl_build_run mplbuild 1; rcb1=$?
  chk "with no cache to copy and matplotlib in the kernel, the run builds one (rc $rcb1)" \
    built_in_run mplbuild
  chk "and says so" grep -q 'building the matplotlib font cache' "$R/iso_mplbuild.err"
  mpl_build_run mplnone 0; rcb0=$?
  chk "with no cache to copy and no matplotlib in the kernel, nothing is built (rc $rcb0)" \
    not grep -q font_manager "$R/iso_mplnone.log"
  chk "nothing is written to the caller's empty MPLCONFIGDIR" test -z "$(ls -A "$R/iso_mplempty")"

  # The caller's Python and matplotlib settings do not reach the run: a
  # caller with a startup file (it writes a marker when it runs), a Python
  # path, a matplotlib backend and rc file and the rest of the list makes a
  # run in which all of them are unset, the kernel's python sees none of
  # them, and an interactive python (which would run a startup file) leaves
  # no marker. That interactive python also saves its history when it exits:
  # Python 3.13 and later into PYTHON_HISTORY, which must be in the run, an
  # older one into $HOME/.python_history. So it is given a HOME in this run
  # (iso_home), never the user's, and with 3.13 or later nothing may land
  # there.
  mkdir -p "$R/iso_pypath" "$R/iso_home"
  printf '%s\n' 'import os' 'open(os.environ["ISO_PYMARK"], "w").write("ran")' > "$R/iso_pystartup.py"
  ( export ISO_PYMARK="$R/iso_pyenv.ran" PYTHONSTARTUP="$R/iso_pystartup.py" \
      PYTHONPATH="$R/iso_pypath" PYTHONSAFEPATH=1 PYTHONWARNINGS=default PYTHONBREAKPOINT=0 \
      PYTHONPYCACHEPREFIX="$R/iso_pyc" PYTHONIOENCODING=utf-8 PYTHONUTF8=1 MPLBACKEND=iso-bogus \
      MATPLOTLIBRC="$R/iso_mplrc" JUPYTER_CONFIG_PATH="$R/iso_jcfg" JUPYTER_PREFER_ENV_PATH=1 \
      JUPYTER_PLATFORM_DIRS=1
    fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
      for v in $3; do eval "[ -z \"\${$v+set}\" ]" || echo "$v"; done > "$out.left"
      "$JNV_KERNEL_PYTHON" -c "import os, sys; print(\" \".join(v for v in sys.argv[1:] if v in os.environ))" $3 > "$out.kenv"
      "$JNV_KERNEL_PYTHON" -c "import sys; print(int(sys.version_info >= (3, 13)))" > "$out.py313" 2>/dev/null
      HOME="$4" "$JNV_KERNEL_PYTHON" -i </dev/null >/dev/null 2>&1
      h="${PYTHON_HISTORY:-}"
      case "$h" in "$JNV_RUN_ROOT"/*) [ -e "$h" ] && echo "in the run" ;; esac > "$out.hist"
      exit 0' "$R/iso_pyenv" "$ISO_PY_VARS" "$R/iso_home" </dev/null 2>/dev/null )
  rcpy=$?
  chk "a caller's Python and matplotlib settings are unset in the run (rc $rcpy; left: $(tr '\n' ' ' < "$R/iso_pyenv.left" 2>/dev/null))" \
    test "$rcpy" = 0 -a -f "$R/iso_pyenv.left" -a ! -s "$R/iso_pyenv.left"
  chk "the kernel's python sees none of them ($(cat "$R/iso_pyenv.kenv" 2>/dev/null))" \
    test -f "$R/iso_pyenv.kenv" -a -z "$(tr -d '\n' < "$R/iso_pyenv.kenv" 2>/dev/null)"
  chk "an interactive python in the run does not run the caller's startup file" \
    not test -e "$R/iso_pyenv.ran"
  if [ "$(cat "$R/iso_pyenv.py313" 2>/dev/null)" = 1 ]; then
    chk "that interactive python saves its history in the run (PYTHON_HISTORY)" \
      test "$(cat "$R/iso_pyenv.hist" 2>/dev/null)" = "in the run"
    chk "and writes nothing in the HOME it was given ($(ls -A "$R/iso_home" | tr '\n' ' '))" \
      test -z "$(ls -A "$R/iso_home")"
  else
    echo "  -- the kernel python is older than 3.13: it saves its history into HOME, here a HOME in this run"
    chk "that interactive python saves its history into the HOME it was given, in this run" \
      test -e "$R/iso_home/.python_history"
  fi

  # A caller's JUPYNVIM_RUNTIME_DIR stays out of a run too: the backend would
  # put the run's kernel connection files there, outside the run dir.
  fresh_run 'export JUPYNVIM_RUNTIME_DIR="$3"; source "$1/tests/lib/suite/test_env.sh" >/dev/null 2>&1; printf %s "${JUPYNVIM_RUNTIME_DIR-unset}" > "$2"' \
    "$R/iso_rtd.out" "$R/elsewhere" </dev/null 2>/dev/null
  rcrtd=$?
  chk "test_env.sh does not pass on JUPYNVIM_RUNTIME_DIR (rc $rcrtd: $(cat "$R/iso_rtd.out" 2>/dev/null))" \
    test "$(cat "$R/iso_rtd.out" 2>/dev/null)" = unset

  # The caller's terminal variables stay out of the run by prefix, not by a
  # list of names: Ghostty 1.4 sets GHOSTTY_SURFACE_ID, which a fixed list
  # let into every pane, and GHOSTTY_ISO_LATER stands for a name a later
  # release adds. The run's shell has none of them and exports none.
  ( export GHOSTTY_RESOURCES_DIR=/iso/ghostty GHOSTTY_SURFACE_ID=0x1 GHOSTTY_ISO_LATER=1
    fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
      { set; env; } | grep -o "^GHOSTTY_[A-Za-z0-9_]*" | sort -u > "$out.left"
      exit 0' "$R/iso_ghostty" </dev/null 2>/dev/null )
  rcgh=$?
  chk "a caller's GHOSTTY_ variables, new names included, are unset in the run (rc $rcgh; left: $(tr '\n' ' ' < "$R/iso_ghostty.left" 2>/dev/null))" \
    test "$rcgh" = 0 -a -f "$R/iso_ghostty.left" -a ! -s "$R/iso_ghostty.left"

  # The run's umask is 022 whatever the caller's: under a caller's 002 (a
  # Linux account's default) the run's dirs would be open to the group, and
  # the backend never puts kernel files below such a dir. A run started
  # under 002 has 0022, a dir made in it is 755, and so is one of its own.
  ( umask 002
    fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
      umask > "$out.umask"
      mkdir "$out.dir"
      python3 -I -c "import os, sys; print(\" \".join(\"%o\" % (os.stat(p).st_mode & 0o777) for p in sys.argv[1:]))" \
        "$out.dir" "$JNV_RUN_ROOT/xdg" > "$out.modes"
      exit 0' "$R/iso_umask" </dev/null 2>/dev/null )
  rcum=$?
  chk "a run started under a caller's umask 002 has umask 0022 and makes dirs 755, its own too (rc $rcum; umask $(cat "$R/iso_umask.umask" 2>/dev/null); modes $(cat "$R/iso_umask.modes" 2>/dev/null))" \
    test "$rcum" = 0 -a "$(cat "$R/iso_umask.umask" 2>/dev/null)" = 0022 -a "$(cat "$R/iso_umask.modes" 2>/dev/null)" = "755 755"

  # A TERM while the run is being made ends the script with 143 and removes
  # the half made run dir.
  iso_signals=1
  fresh_run 'ISO_FAKE_LOG="$2.log" ISO_FAKE_TERM=$$ JUPYNVIM_TEST_KERNEL_PYTHON="$3"
    export ISO_FAKE_LOG ISO_FAKE_TERM JUPYNVIM_TEST_KERNEL_PYTHON
    source "$1/tests/lib/suite/test_env.sh"
    echo made > "$2.made"; exit 0' "$R/iso_setupterm" "$R/iso_fakepy" </dev/null 2>/dev/null
  rcst=$?
  iso_signals=""
  half="$(sed -n 's/^tmp|//p' "$R/iso_setupterm.log" 2>/dev/null | head -n 1)"
  half="${half%/*}"  # that TMPDIR is the run dir's tmp
  setup_cut() { [ "$rcst" = 143 ] && [ ! -e "$R/iso_setupterm.made" ]; }
  chk "a TERM while the run is being made ends the script with 143 (rc $rcst)" setup_cut
  half_gone() { case "$half" in "$TMPDIR"/jnv.?*) gone "$half" ;; *) return 1 ;; esac; }
  chk "and removes the half made run dir (${half##*/})" half_gone

  # A script of a run that is killed before its exit hook (KILL, a tool
  # timeout) leaves its private tmux server running and its socket file in
  # tmux's dir. The run's owner stops the server when it exits, and removes
  # that socket file too, once no server answers on it. The same holds when
  # the server's record (pid and start) could not be written (here its file
  # is a dir): the server's command line, its private socket name and the
  # run's tmux.conf, ties it to the run.
  if type -P tmux >/dev/null 2>&1; then
    printf '%s\n' 'source "$1/tests/lib/screen/tmux.sh"' \
      'echo "$_JNV_TMUX_SOCKET_PATH" > "$2.sock"; _jnv_server_pid > "$2.srv"' \
      'echo "$$" > "$2.child.part" && mv "$2.child.part" "$2.child"' \
      'exec perl -e "eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" "$JNV_RUN_ROOT/iso-child" sleep 300' > "$R/iso_tmuxchild.sh"
    for so_mode in recorded unrecorded; do
      fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2
        echo "$JNV_RUN_ROOT" > "$out.root"
        [ "$4" = unrecorded ] && mkdir "$JNV_RUN_ROOT/tmux-sockets"
        bash "$3" "$1" "$out" </dev/null >/dev/null 2>&1 &
        c=$!
        n=0; until [ -s "$out.child" ] && [ -s "$out.srv" ]; do n=$((n + 1)); [ "$n" -ge 100 ] && break; sleep 0.1; done
        kill -KILL "$c"; wait "$c" 2>/dev/null
        [ -S "$(cat "$out.sock" 2>/dev/null)" ] && echo yes > "$out.left"
        [ -f "$JNV_RUN_ROOT/tmux-sockets" ] || echo none > "$out.record"
        exit 0' "$R/iso_sock_$so_mode" "$R/iso_tmuxchild.sh" "$so_mode" </dev/null 2>/dev/null
      rcso=$?
      so="$R/iso_sock_$so_mode"
      so_sock="$(cat "$so.sock" 2>/dev/null)"; so_srv="$(cat "$so.srv" 2>/dev/null)"
      if [ "$so_mode" = recorded ]; then
        so_what="a script killed in a run"
      else
        so_what="a script killed in a run whose server record could not be written"
        chk "($so_what: no record was written)" test "$(cat "$so.record" 2>/dev/null)" = none
      fi
      chk "$so_what leaves its tmux socket behind (rc $rcso)" \
        test "$(cat "$so.left" 2>/dev/null)" = yes
      chk "$so_what: the run's owner stops that script's tmux server when it exits" \
        poll_for 5 not cmd_has "$so_srv" "jnv-"
      chk "$so_what: and removes its socket file (${so_sock##*/})" gone "$so_sock"
      chk "$so_what: and its run dir" gone "$(cat "$so.root" 2>/dev/null)"
      # never leave them, even when failing
      stop_own "$so_srv" "jnv-"
      case "${so_sock##*/}" in jnv-?*) [ -S "$so_sock" ] && ! cmd_has "$so_srv" "jnv-" && rm -f "$so_sock" ;; esac
    done
  else
    echo "FAIL tmux missing (socket cleanup)"; FAILS=$((FAILS + 1))
  fi

  # A caller's JNV_KEEP_RUN=1 (a suite started to keep its run for a look) is
  # in this script's own environment, and a run this script starts must not
  # inherit it (D33, fresh_run): the export below stands for that caller.
  ( export JNV_KEEP_RUN=1; fresh_run 'source "$1/tests/lib/suite/test_env.sh"; out=$2; printf %s "${JNV_KEEP_RUN-unset}" > "$out.keep"; echo "$JNV_RUN_ROOT" > "$out.root"' "$R/iso_nokeep" </dev/null >/dev/null 2>&1 )
  chk "a caller's JNV_KEEP_RUN=1 does not reach a run this script starts (it saw $(cat "$R/iso_nokeep.keep" 2>/dev/null))" test "$(cat "$R/iso_nokeep.keep" 2>/dev/null)" = unset
  chk "and that run's dir is removed" gone "$(cat "$R/iso_nokeep.root" 2>/dev/null)"

  # A run whose owner is killed cleans nothing up itself. The next run made
  # in the same temp dir does: it stops that run's processes (its tmux server
  # and pane, an orphan that names its dir) and removes its socket file. A
  # section of that run that does not refer to it (an orphan in the killed
  # owner's process group, which writes into the run dir later, as nvim makes
  # its stdpath dirs and the backend its runtime dir with mkdir -p) still
  # runs, so the dir stays, owner file and all, until a later sweep finds the
  # run idle and removes it; several sweeps at once say so once. Every sweep
  # leaves alone a run whose owner still runs (the fresh dir of S5, owned by
  # this script), a dir with no owner file, a kept run (JNV_KEEP_RUN=1,
  # marked when it is made, so also when it is killed), and a process
  # someone else (this script) started that names the killed run's dir.
  if type -P tmux >/dev/null 2>&1; then
    # The kept run first: every run made sweeps at its setup, so the run
    # under test below must be the first one made after the kill.
    ( iso_keep_nested=1
      fresh_run 'source "$1/tests/lib/suite/test_env.sh"; echo "$JNV_RUN_ROOT" > "$2.root"
        perl -e "eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" "$JNV_RUN_ROOT/iso-kept" sleep 300 </dev/null >/dev/null 2>&1 &
        echo "$!" > "$2.orphan"
        echo "$$" > "$2.pid.part" && mv "$2.pid.part" "$2.pid"
        wait' "$R/iso_kept" </dev/null >/dev/null 2>&1 ) &
    kept_job=$!; iso_bg "$kept_job"
    kept_root=""; kept_orphan=""
    if poll_for 30 test -s "$R/iso_kept.pid"; then
      kept_root="$(cat "$R/iso_kept.root")"; kept_orphan="$(cat "$R/iso_kept.orphan" 2>/dev/null)"
      poll_for 5 cmd_has "$kept_orphan" iso-kept
      kill -KILL "$(cat "$R/iso_kept.pid")"
    fi
    wait "$kept_job" 2>/dev/null
    # (the doom run's script, once more below for the stop check)
    doom_script='source "$1/tests/lib/screen/tmux.sh"; out=$2
      echo "$JNV_RUN_ROOT" > "$out.root"; echo "$_JNV_TMUX_SOCKET_PATH" > "$out.sock"
      _jnv_server_pid > "$out.srv"
      tmux new-session -d -s doom -x 80 -y 20 "exec perl -e '"'"'eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])'"'"' $JNV_RUN_ROOT/iso-pane sleep 300"
      tmux list-panes -t =doom: -F "#{pane_pid}" > "$out.pane"
      perl -e "eval \$ENV{JNV_LIFE}; jnv_life(\$ARGV[-1])" "$JNV_RUN_ROOT/iso-wait" sleep 300 </dev/null >/dev/null 2>&1 &
      echo "$!" > "$out.wait"
      ISO_LATE_GO="$out.late.go" perl -MFile::Path=make_path -e "
        my \$n = 0; my \$o = \$ENV{JNV_SPEC_OWNER} || 0; until (-e \$ENV{ISO_LATE_GO} or ++\$n > 1200) { exit 0 if \$o > 1 && !kill(\"ZERO\", \$o); select(undef, undef, undef, 0.1) }
        make_path(\"\$ENV{TMPDIR}/late\"); exit 0" </dev/null >/dev/null 2>&1 &
      echo "$!" > "$out.late"
      mkdir "$JNV_RUN_ROOT/iso-locked" && : > "$JNV_RUN_ROOT/iso-locked/f" && chmod 500 "$JNV_RUN_ROOT/iso-locked"
      mkdir "$JNV_RUN_ROOT/iso-sealed" && : > "$JNV_RUN_ROOT/iso-sealed/f" && chmod 000 "$JNV_RUN_ROOT/iso-sealed"
      echo "$$" > "$out.pid.part" && mv "$out.pid.part" "$out.pid"
      wait'
    fresh_run "$doom_script" "$R/iso_doom" </dev/null >/dev/null 2>&1 &
    doom_job=$!; iso_bg "$doom_job"
    doom_root=""; doom_sock=""; doom_srv=""; doom_pane=""; doom_wait=""; doom_late=""
    if poll_for 30 test -s "$R/iso_doom.pid"; then
      doom_root="$(cat "$R/iso_doom.root")"; doom_sock="$(cat "$R/iso_doom.sock")"
      doom_srv="$(cat "$R/iso_doom.srv")"; doom_pane="$(cat "$R/iso_doom.pane")"
      doom_wait="$(cat "$R/iso_doom.wait")"; doom_late="$(cat "$R/iso_doom.late")"
      poll_for 5 cmd_has "$doom_pane" iso-pane
      kill -KILL "$(cat "$R/iso_doom.pid")"
    fi
    wait "$doom_job" 2>/dev/null
    doom_left() {
      [ -d "$doom_root" ] && [ -S "$doom_sock" ] && cmd_has "$doom_srv" "jnv-" \
        && cmd_has "$doom_pane" iso-pane && cmd_has "$doom_wait" iso-wait && cmd_has "$doom_late" make_path
    }
    chk "a run whose shell is killed leaves its dir, tmux server, pane, orphans and socket" doom_left
    (cd / && exec perl -e 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' "$doom_root/iso-someone-else" sleep 300 </dev/null >/dev/null 2>&1) &
    doom_other=$!; iso_bg "$doom_other"
    wait_cmd "$doom_other" iso-someone-else
    base_mode() { python3 -I -c 'import os, stat, sys; print("%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode))' "$TMPDIR"; }
    mode_before="$(base_mode)"
    # the next run, in the same temp dir, while the killed run's section runs
    fresh_run 'source "$1/tests/lib/suite/test_env.sh"; echo "$JNV_RUN_ROOT" > "$2.root"; exit 0' \
      "$R/iso_sweeper" </dev/null 2> "$R/iso_sweeper.err"
    rcsw=$?
    chk "the next run (rc $rcsw) stops the killed run's tmux server" not cmd_has "$doom_srv" "jnv-"
    chk "its pane's process" not cmd_has "$doom_pane" iso-pane
    chk "and its orphan" not cmd_has "$doom_wait" iso-wait
    chk "and removes its socket file (${doom_sock##*/})" gone "$doom_sock"
    chk "it leaves the killed run's section running (it does not refer to the run)" \
      cmd_has "$doom_late" make_path
    chk "and leaves the killed run's dir in place meanwhile, its owner file too" \
      test -f "$doom_root/owner"
    chk "and says so" grep -q "left .*/${doom_root##*/} in place" "$R/iso_sweeper.err"
    # the section ends: it makes its dir under the killed run's TMPDIR, then exits
    : > "$R/iso_doom.late.go"
    chk "the killed run's section has ended" poll_for 15 not cmd_has "$doom_late" make_path
    # Later sweeps, three at once (each run made in the temp dir sweeps it)
    sw_pids=""
    for i in 1 2 3; do
      procs_in "$fresh" sweep 2> "$R/iso_sweep$i.err" &
      sw_pids="$sw_pids $!"; iso_bg "$!"
    done
    for p in $sw_pids; do wait "$p"; done
    sw_removed="$(cat "$R"/iso_sweep[123].err 2>/dev/null | grep -c "removed .*/${doom_root##*/}, left by a run")"
    chk "once that run is idle, a later sweep removes its dir; of three at once, one says so ($sw_removed)" \
      test "$sw_removed" = 1 || sed 's/^/    sweep said: /' "$R"/iso_sweep[123].err
    # gone, under its own name and under a sweep's claim (<dir>.removing-<pid>)
    gone_all() { gone "$1" && [ -z "$(cd "${1%/*}" 2>/dev/null && ls -d "${1##*/}".removing-* 2>/dev/null)" ]; }
    chk "the killed run's dir is gone (a read-only and an unreadable dir in it too, and the dir its section made)" gone_all "$doom_root"
    chk "the temp dir around it keeps its mode ($mode_before)" test "$(base_mode)" = "$mode_before"
    # Another sweep may have removed a dir first: removing it again changes
    # nothing around it.
    gone_again() {
      python3 -I -c 'import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1])
import run_procs
sys.exit(0 if run_procs.remove_tree(sys.argv[2]) and not run_procs.remove_run_dir(sys.argv[2]) else 1)' \
        "$REPO/tests/lib/suite" "$doom_root" && [ "$(base_mode)" = "$mode_before" ]
    }
    chk "removing a run dir that is already gone succeeds and leaves the temp dir's mode" gone_again
    chk "a process this script started that names the killed run's dir still runs" \
      cmd_has "$doom_other" iso-someone-else
    chk "a run whose owner still runs is left alone" test -d "$fresh"
    chk "a dir with no owner file is left alone" test -d "$R/tmp/jnv.isodir"
    chk "a kept run whose shell was killed is left alone" is_dir_under "$kept_root" "$TMPDIR"
    chk "and so is the process it left" cmd_has "$kept_orphan" iso-kept
    # never leave them, even when failing: the cleanup this script's exit hook
    # runs, from the files that record them
    kill "$doom_other" 2>/dev/null; wait "$doom_other" 2>/dev/null
    _iso_doom_cleanup
    kept_gone() { ! cmd_has "$kept_orphan" iso-kept && [ ! -e "$kept_root" ] && [ ! -e "$doom_root" ]; }
    chk "this script's exit hook removes the kept run: its process and its dir" poll_for 5 kept_gone
    chk "and the records of the doom run and the kept run are used up (no pid is signalled again at the exit)" \
      empty_records "$R"/iso_doom.{pid,srv,pane,wait,late,sock,root} "$R"/iso_kept.{pid,orphan,root}

    # A stop while these fixtures are up (a Ctrl-C of the suite lands there
    # for a few seconds of every run of this spec) must leave none of them:
    # the doom run's tmux server and pane, its orphans, its socket in the
    # caller's tmux socket dir (no sweep finds it once the run that recorded
    # it is gone) and its dirs, one read-only and one unreadable, which its
    # owner cannot remove. The same run once more, as a stop leaves it (its
    # shell KILLed, no run made since: a new one would sweep it first), then
    # the cleanup the exit hook runs.
    fresh_run "$doom_script" "$R/iso_stop" </dev/null >/dev/null 2>&1 &
    stop_job=$!; iso_bg "$stop_job"
    stop_root=""; stop_sock=""; stop_srv=""; stop_pane=""; stop_wait=""; stop_late=""
    if poll_for 30 test -s "$R/iso_stop.pid"; then
      stop_root="$(cat "$R/iso_stop.root")"; stop_sock="$(cat "$R/iso_stop.sock")"
      stop_srv="$(cat "$R/iso_stop.srv")"; stop_pane="$(cat "$R/iso_stop.pane")"
      stop_wait="$(cat "$R/iso_stop.wait")"; stop_late="$(cat "$R/iso_stop.late")"
      poll_for 5 cmd_has "$stop_pane" iso-pane
      kill -KILL "$(cat "$R/iso_stop.pid")"
    fi
    wait "$stop_job" 2>/dev/null
    stop_up() {
      [ -d "$stop_root" ] && [ -S "$stop_sock" ] && cmd_has "$stop_srv" "jnv-" \
        && cmd_has "$stop_pane" iso-pane && cmd_has "$stop_wait" iso-wait && cmd_has "$stop_late" make_path
    }
    chk "a run stopped in the middle of the fixtures leaves its dir, tmux server, pane, orphans and socket" stop_up
    # the exit hook itself (with no background job of this script to stop):
    # a hook that does not name this run's records leaves all of it
    ( ISO_BG=""; _iso_cleanup )
    stop_down() {
      ! cmd_has "$stop_srv" "jnv-" && ! cmd_has "$stop_pane" iso-pane && ! cmd_has "$stop_wait" iso-wait \
        && ! cmd_has "$stop_late" make_path && [ ! -e "$stop_sock" ] && [ ! -e "$stop_root" ]
    }
    chk "this script's exit hook leaves none of it: server, pane, orphans, socket file and dir (the read-only and the unreadable dir too)" \
      poll_for 5 stop_down
    chk "and that run's records are used up too" empty_records "$R"/iso_stop.{pid,srv,pane,wait,late,sock,root}
    stop_own "$stop_srv" "jnv-"; stop_own "$stop_pane" iso-pane; stop_own "$stop_wait" iso-wait
    stop_own "$stop_late" make_path
  else
    echo "FAIL tmux missing (sweep)"; FAILS=$((FAILS + 1))
  fi

  # A sweep removes a run dir's owner file last, after everything else in
  # it: a sweep that is cut short, or that cannot remove an entry, leaves the
  # owner file, so a later sweep can still tell whose dir it is and finish.
  # The order, recorded on a dir like a killed run's ...
  order_dir="$(mktemp -d "$TMPDIR/jnv.XXXXXXXXXX")"
  printf '1\tx\n' > "$order_dir/owner"; printf 'pgid=1\n' > "$order_dir/owner.info"
  mkdir -p "$order_dir/a" "$order_dir/z"
  for f in a/f b c zz z/g kept.x; do : > "$order_dir/$f"; done
  owner_last() {
    python3 -I -c 'import os, sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1])
import run_procs
done = []
real = os.unlink
def unlink(p, *a, **k):
    done.append(os.path.basename(p))
    return real(p, *a, **k)
os.unlink = unlink
gone = run_procs.remove_run_dir(sys.argv[2])
print(" ".join(done))
sys.exit(0 if gone and done[-2:] == ["owner.info", "owner"] and not os.path.lexists(sys.argv[2]) else 1)' \
      "$REPO/tests/lib/suite" "$order_dir"
  }
  order_out="$(owner_last)"; order_rc=$?
  chk "a sweep removes owner.info and then the owner file last ($order_out)" test "$order_rc" = 0
  case "$order_dir" in "$TMPDIR"/jnv.?*) rm -rf "$order_dir" ;; esac
  # Only the sweep that removed a dir says so: here another sweep removes
  # it while this one is still stopping that run's processes (the three at
  # once above overlap that way only now and then).
  race_dir="$(mktemp -d "$TMPDIR/jnv.XXXXXXXXXX")"
  printf '1\tx\n' > "$race_dir/owner"; : > "$race_dir/f"
  race_out="$(JNV_RUN_ROOT="$fresh" JNV_RUN_ID="${fresh##*/jnv.}" python3 -I -c '
import os, shutil, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import run_procs
target = os.path.realpath(sys.argv[2])
real = run_procs.cleanup
def cleanup(run_):
    out = real(run_)
    if run_.real == target:
        shutil.rmtree(target)  # the other sweep is done first
    return out
run_procs.cleanup = cleanup
run_procs.cmd_sweep([])' "$REPO/tests/lib/suite" "$race_dir" 2>&1)"
  race_said() { printf '%s\n' "$race_out" | grep -q "removed .*/${race_dir##*/}"; }
  chk "a sweep that another sweep beat to a dir does not say it removed it" not race_said
  case "$race_dir" in "$TMPDIR"/jnv.?*) rm -rf "$race_dir" ;; esac
  # A sweep claims a dead run's dir by renaming it to <dir>.removing-<pid>
  # (two rmdir calls on one dir can both succeed on macOS; two renames
  # cannot). A claimed dir is left to its sweep while that runs (here this
  # script stands in for it), and finished by the next sweep once that sweep
  # has died (here a pid that has ended).
  claim_live="$(mktemp -d "$TMPDIR/jnv.XXXXXXXXXX")"
  mv "$claim_live" "$claim_live.removing-$$" && claim_live="$claim_live.removing-$$"
  sh -c 'exit 0' & claim_gone_pid=$!; wait "$claim_gone_pid"
  claim_dead="$(mktemp -d "$TMPDIR/jnv.XXXXXXXXXX")"
  mv "$claim_dead" "$claim_dead.removing-$claim_gone_pid" && claim_dead="$claim_dead.removing-$claim_gone_pid"
  for d in "$claim_live" "$claim_dead"; do printf '1\tx\n' > "$d/owner"; : > "$d/f"; done
  procs_in "$fresh" sweep 2>/dev/null
  chk "a dir a running sweep claimed is left to it" test -f "$claim_live/owner"
  chk "a dir whose sweep has died is finished by the next sweep" gone "$claim_dead"
  for d in "$claim_live" "$claim_dead"; do
    case "$d" in "$TMPDIR"/jnv.?*) rm -rf "$d" ;; esac
  done
  # ... and a dead run with an entry that cannot be removed (macOS: a file
  # flagged immutable, which even its owner cannot remove until the flag is
  # cleared): the sweep keeps the owner file and says so, and once the
  # flag is cleared a later sweep removes the dir.
  if _jnv_darwin && type -P chflags >/dev/null 2>&1; then
    stuck="$(mktemp -d "$TMPDIR/jnv.XXXXXXXXXX")"
    # (recorded before the file is flagged: a stop in the next second finds
    # the dir through this record, the exit hook removes it)
    echo "$stuck" > "$R/iso_stuck.root"
    printf '1\tx\n' > "$stuck/owner"; : > "$stuck/f"; : > "$stuck/immutable"
    chflags uchg "$stuck/immutable"
    procs_in "$fresh" sweep 2> "$R/iso_stuck1.err"
    chk "a sweep that cannot remove an entry keeps the run dir's owner file" test -f "$stuck/owner"
    chk "and says it could not remove all of it" grep -q "could not remove all of .*/${stuck##*/}" "$R/iso_stuck1.err"
    chflags nouchg "$stuck/immutable"
    procs_in "$fresh" sweep 2> "$R/iso_stuck2.err"
    chk "a later sweep removes it" gone "$stuck"
    # never leave it, even when failing
    _iso_dir_rm "$R/iso_stuck.root"
  fi

  # A run dir that its owner cannot remove whole (a dir in it made read
  # only) is reported, and the script's exit status stays, under set -e too.
  # Its owner file is removed last, so it stays, and a later sweep removes
  # the dir (making the read-only dir writable).
  fresh_run 'set -e; source "$1/tests/lib/suite/test_env.sh"; out=$2
    echo "$JNV_RUN_ROOT" > "$out.root"
    mkdir "$JNV_RUN_ROOT/iso-locked"; : > "$JNV_RUN_ROOT/iso-locked/f"
    chmod 500 "$JNV_RUN_ROOT/iso-locked"
    exit 0' "$R/iso_locked" </dev/null 2> "$R/iso_locked.err"
  rck=$?
  locked="$(cat "$R/iso_locked.root" 2>/dev/null)"
  chk "a run dir that cannot be removed whole keeps status 0 under set -e (rc $rck)" test "$rck" = 0
  if [ -n "$locked" ] && [ -d "$locked" ]; then
    chk "and the run says it could not remove it" grep -q 'could not remove' "$R/iso_locked.err"
    chk "and keeps its owner file" test -f "$locked/owner"
    procs_in "$fresh" sweep 2>/dev/null
    chk "which a later sweep removes" gone "$locked"
    # never leave it, even when failing (its path is in $R/iso_locked.root
    # since before the run made the read-only dir)
    _iso_dir_rm "$R/iso_locked.root"
  else
    echo "  -- a read only dir did not stop the removal here (root?)"
    _iso_dir_rm "$R/iso_locked.root"
  fi

  # A stop while one of these two is up (a Ctrl-C lands in the second of the
  # flagged file, and in the one after the run made the read-only dir) must
  # leave neither: the section run's own removal of its temp dir stops at the
  # flagged file or the read-only dir, no sweep clears a file flag, and every
  # later run in that temp dir would say it could not remove the dir for good.
  # Both again as a stop leaves them (their paths are recorded, the dirs are
  # not removed), then the cleanup the exit hook runs, here the whole hook,
  # as the stop calls it (ISO_BG empty: it signals no job of this script).
  hard_stuck=""; hard_locked=""
  if _jnv_darwin && type -P chflags >/dev/null 2>&1; then
    hard_stuck="$(mktemp -d "$TMPDIR/jnv.XXXXXXXXXX")"
    echo "$hard_stuck" > "$R/iso_stuck.root"
    printf '1\tx\n' > "$hard_stuck/owner"; : > "$hard_stuck/immutable"
    chflags uchg "$hard_stuck/immutable"
  fi
  fresh_run 'set -e; source "$1/tests/lib/suite/test_env.sh"; out=$2
    echo "$JNV_RUN_ROOT" > "$out.root"
    mkdir "$JNV_RUN_ROOT/iso-locked"; : > "$JNV_RUN_ROOT/iso-locked/f"
    chmod 500 "$JNV_RUN_ROOT/iso-locked"
    exit 0' "$R/iso_locked" </dev/null 2>/dev/null
  hard_locked="$(cat "$R/iso_locked.root" 2>/dev/null)"
  hard_up() {
    [ -d "$hard_locked" ] || return 1
    [ -z "$hard_stuck" ] || [ -e "$hard_stuck/immutable" ]
  }
  chk "a run stopped while it holds a flagged file and a read-only dir leaves both dirs" hard_up
  ( ISO_BG=""; _iso_cleanup )
  hard_down() {
    [ ! -e "$hard_locked" ] && { [ -z "$hard_stuck" ] || [ ! -e "$hard_stuck" ]; }
  }
  chk "this script's exit hook removes them: the dir with the flagged file and the run with the read-only dir" hard_down
  # never leave them, even when failing
  _iso_dir_rm "$R/iso_stuck.root"; _iso_dir_rm "$R/iso_locked.root"
  # the exit hook runs the whole cleanup: read by calling it with each part
  # stubbed (a mutant of the hook that leaves a part out, or does not call
  # the cleanup, is caught here and by the checks above)
  # (each stub records its name and its arguments: the second doom run is
  # cleaned by the same function as the first, called with other records)
  hook_calls() {
    local got want
    rm -f "$R/iso_hook.calls"
    ( ISO_BG=""
      hook_rec() { echo "$*" >> "$R/iso_hook.calls"; }
      for f in _iso_s5_cleanup _iso_outsrv_cleanup _iso_pane_cleanup _iso_doom_cleanup _iso_hard_cleanup _iso_sw_cleanup; do
        eval "$f() { hook_rec $f \"\$@\"; }"
      done
      _iso_cleanup )
    got="$(sort "$R/iso_hook.calls" 2>/dev/null | tr '\n' '|')"
    want="_iso_doom_cleanup|_iso_doom_cleanup iso_stop iso_nokept|_iso_hard_cleanup|_iso_outsrv_cleanup|_iso_pane_cleanup|_iso_s5_cleanup|_iso_sw_cleanup|"
    [ "$got" = "$want" ] || { echo "    the hook called: $got"; return 1; }
  }
  chk "the exit hook of this script runs the cleanup of S5's, block P's, the sweep checks' (both doom runs') and the hard-to-remove dirs' fixtures, and of the owner-proof checks' live run" hook_calls
  # _iso_sock_rm: the server this script has just KILLed is still ending for
  # a moment, and the socket of a server that is gone is removed all the same
  # (cmd_has says the server runs for its first three asks); the socket of
  # one that still runs after the wait is kept
  python3 -I -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$R/jnv-sockrm" 2>/dev/null
  printf '%s\n' "$R/jnv-sockrm" > "$R/iso_sockrm.rec"
  : > "$R/iso_sockrm.asks"
  sockrm_after_ending() {
    ( cmd_has() { echo x >> "$R/iso_sockrm.asks"; [ "$(( $(wc -l < "$R/iso_sockrm.asks") ))" -le 3 ]; }
      _iso_sock_rm "$R/iso_sockrm.rec" 4242 )
    [ ! -e "$R/jnv-sockrm" ] && [ ! -s "$R/iso_sockrm.rec" ]
  }
  chk "the socket of a server that was still ending when its cleanup asked is removed, and the record used up" sockrm_after_ending
  python3 -I -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$R/jnv-sockrm" 2>/dev/null
  printf '%s\n' "$R/jnv-sockrm" > "$R/iso_sockrm.rec"
  sockrm_alive() {
    ( cmd_has() { return 0; }
      _iso_sock_rm "$R/iso_sockrm.rec" 4242 )
    [ -S "$R/jnv-sockrm" ] && [ ! -s "$R/iso_sockrm.rec" ]
  }
  chk "and the socket of a server that still runs after the wait is kept" sockrm_alive
  rm -f "$R/jnv-sockrm"

  # A sweep decides that a run is dead only on proof. The process table it reads is one reading of a busy host: it can fail,
  # come back short or cut off, or leave out one process, and a run whose owner it does not show is not on that account
  # dead: the sweep would stop its processes and remove its dir under it. Here a live run L (a shell of its own that lives
  # 300 s under an alarm of 310 s, with a sleep in its run dir), a dead run D (its owner KILLed after its setup) and the run
  # Z that sweeps, all in a dir of their own, and a ps first on the sweep's PATH that fails the way a loaded host does
  # (FAKE_PS_MODE): v1 the first full listing prints nothing and fails, v2 the first leaves out the owner of L, v3 the
  # first prints its first five rows, v4 the first prints the rows before the owner of L and then ends by TERM, v5 every
  # full listing prints nothing and fails; count passes every call and logs it. L's dir, owner file and sleep stay whatever
  # the listing says, D is removed whenever a listing is good (and stays when none is). A dir that a sweep claimed
  # (<run>.removing-<pid>) is left to that sweep while its pid exists, whatever the listing says.
  swx="$(mktemp -d "$JNV_RUN_ROOT/sw.XXXXXX")"
  swz="$swx/jnv.sweeper"; mkdir "$swz"
  mkdir -p "$swx/fakeps"
  cat > "$swx/fakeps/ps" <<'FAKEPS'
#!/bin/sh
# FAKE_PS_MODE v1 to v5 and count (isolation_spec.sh): the full listing (-A) fails; any other call runs the real ps
here=${0%/*}
PATH=${PATH#"$here:"}
[ "${FAKE_PS_MODE:-}" != count ] || echo "ps $*" >> "$FAKE_PS_LOG"
case " $* " in *" -A "*) ;; *) exec ps "$@" ;; esac
n=0
[ ! -r "$FAKE_PS_STATE" ] || read -r n < "$FAKE_PS_STATE"
n=$((n + 1))
echo "$n" > "$FAKE_PS_STATE"
case "${FAKE_PS_MODE:-}:$n" in
  v1:1) exit 1 ;;
  v5:*) exit 1 ;;
  v2:1) ps "$@" | awk -v l=" ${FAKE_PS_LEAVE:-} " 'index(l, " " $1 " ") == 0' ;;
  v3:1) ps "$@" | head -n 5 ;;
  v4:1) ps "$@" | awk -v l=" ${FAKE_PS_LEAVE:-} " 'index(l, " " $1 " ") { exit } { print }'; kill -TERM $$ ;;
  *) exec ps "$@" ;;
esac
FAKEPS
  chmod 755 "$swx/fakeps/ps"
  # (their pids are recorded for this script's exit hook: _iso_sw_cleanup)
  swl="$R/iso_swl"
  env -u JNV_RUN_ENV_READY -u JNV_RUN_ROOT -u JNV_RUN_ID -u JNV_RUN_REPO -u JNV_KEEP_RUN "TMPDIR=$swx" \
    perl -e 'alarm 310; setpgrp(0, 0) or exit 126; exec @ARGV or exit 127' "${BASH:-bash}" -c \
    'source "$1/tests/lib/suite/test_env.sh"; out=$2
     echo "$JNV_RUN_ROOT" > "$out.root"
     ( cd "$JNV_RUN_ROOT" && exec perl -e '"'"'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])'"'"' sleep 300 </dev/null >/dev/null 2>&1 ) &
     echo "$!" > "$out.sleep"
     echo "$$" > "$out.pid.part" && mv "$out.pid.part" "$out.pid"
     n=0; until [ -e "$out.go" ] || [ "$n" -ge 3000 ] || ! kill -0 "$JNV_SPEC_OWNER" 2>/dev/null; do n=$((n + 1)); sleep 0.1; done' \
    _ "$REPO" "$swl" </dev/null >/dev/null 2>&1 &
  sw_job=$!; iso_bg "$sw_job"
  sw_l=""; sw_sleep=""; sw_owner=""
  if poll_for 30 test -s "$swl.pid"; then
    sw_l="$(cat "$swl.root")"; sw_sleep="$(cat "$swl.sleep")"; sw_owner="$(cat "$swl.pid")"
  fi
  # sw_dead NAME: a run of its own in the dir whose owner is KILLed after its setup: its dir and owner file stay
  sw_dead() {
    TMPDIR="$swx" fresh_run 'source "$1/tests/lib/suite/test_env.sh"; echo "$JNV_RUN_ROOT" > "$2.root"; kill -KILL $$' \
      "$swx/$1" </dev/null >/dev/null 2>&1
    sw_d="$(cat "$swx/$1.root" 2>/dev/null)"
  }
  # sw_sweep MODE [PIDS]: the sweep of Z with the fake ps in MODE (PIDS: FAKE_PS_LEAVE); the sweep's status in sw_rc
  sw_sweep() {
    rm -f "$swx/ps.n" "$swx/ps.log"
    deadline 120 env "PATH=$swx/fakeps:$PATH" "FAKE_PS_MODE=$1" "FAKE_PS_LEAVE=${2:-}" "FAKE_PS_STATE=$swx/ps.n" \
      "FAKE_PS_LOG=$swx/ps.log" "JNV_RUN_ROOT=$swz" "JNV_RUN_ID=${swz##*/jnv.}" python3 -I "$PROCS" sweep \
      > "$swx/sw.out" 2> "$swx/sw.err" </dev/null
    sw_rc=$?
  }
  sw_live_whole() { [ -f "$sw_l/owner" ] && [ -d "$sw_l" ]; }
  sw_sleep_runs() { [ -n "$sw_sleep" ] && cmd_has "$sw_sleep" "sleep 300"; }
  sw_gone() { [ ! -e "$1" ] && [ -z "$(cd "${1%/*}" 2>/dev/null && ls -d "${1##*/}".removing-* 2>/dev/null)" ]; }
  sw_d_gone() { [ -n "$sw_d" ] && sw_gone "$sw_d"; }
  sw_d_stays() { [ -n "$sw_d" ] && [ -f "$sw_d/owner" ]; }
  # sw_mode LABEL MODE LEAVE WANT: a dead run, one sweep in MODE, then L whole and D gone (WANT removed) or left (WANT left)
  sw_mode() {
    local label="$1" mode="$2" leave="$3" want="$4"
    sw_dead "d$mode"
    sw_sweep "$mode" "$leave"
    chk "$label: the live run's dir and owner file stay (sweep rc $sw_rc)" sw_live_whole
    chk "$label: and its sleep still runs" sw_sleep_runs
    if [ "$want" = removed ]; then
      chk "$label: the dead run is removed all the same" sw_d_gone
    else
      chk "$label: the dead run is left in place, nothing decided" sw_d_stays
    fi
  }
  if [ -n "$sw_l" ] && [ -n "$sw_sleep" ] && sw_live_whole && sw_sleep_runs; then
    sw_mode "ps v1 (the first full listing prints nothing and fails)" v1 "" removed
    sw_mode "ps v2 (the first listing leaves out the live run's owner)" v2 "$sw_owner" removed
    sw_mode "ps v3 (the first listing is its first five rows)" v3 "" removed
    sw_mode "ps v4 (the first listing is cut off before the live run's owner, then ends by TERM)" v4 "$sw_owner" removed
    # no dead run: one full listing and no other call of ps
    sw_sweep count ""
    sw_calls() { local n; n="$(grep -c '^ps ' "$swx/ps.log" 2>/dev/null)"; echo "${n:-0}"; }
    sw_full() { local n; n="$(grep -c ' -A ' "$swx/ps.log" 2>/dev/null)"; echo "${n:-0}"; }
    chk "a sweep with no dead run reads the process table once and starts no other ps ($(sw_full) full listing, $(sw_calls) calls)" \
      test "$(sw_full)" = 1 -a "$(sw_calls)" = 1
    # the claim member: a dir claimed by a sweep (the pid of L's sleep stands for it) that the listing leaves out
    sw_claim="$swx/jnv.claim.removing-$sw_sleep"
    mkdir "$sw_claim" && printf '1\tx\n' > "$sw_claim/owner" && : > "$sw_claim/f"
    sw_sweep v2 "$sw_sleep"
    chk "a dir a sweep claimed is left to it while its pid exists, also when the listing leaves that pid out" test -f "$sw_claim/owner"
    rm -rf "$sw_claim"
    sw_mode "ps v5 (every full listing prints nothing and fails)" v5 "" left
    chk "ps v5: the sweep says it has no process table and ends 2 ($(head -c 120 "$swx/sw.err" | tr '\n' ' '))" \
      eval 'test "$sw_rc" = 2 && grep -q "ps failed" "$swx/sw.err"'
    # what else reads the process table takes it on the same terms: scan --kill, cleanup, snapshot and reap of the live run's own
    # dir, with every listing failing (v5), end 2 and signal nothing, and with the first one failing (v1) go on once it is read again
    sw_run() {
      local mode="$1"; shift
      rm -f "$swx/ps.n"
      deadline 120 env "PATH=$swx/fakeps:$PATH" "FAKE_PS_MODE=$mode" "FAKE_PS_STATE=$swx/ps.n" "FAKE_PS_LOG=$swx/ps.log" \
        "JNV_RUN_ROOT=$sw_l" "JNV_RUN_ID=${sw_l##*/jnv.}" python3 -I "$PROCS" "$@" > "$swx/rp.out" 2> "$swx/rp.err" < "${SW_IN:-/dev/null}"
      sw_rc=$?
    }
    sw_refuses() { [ "$sw_rc" = 2 ] && grep -q "ps failed" "$swx/rp.err" && sw_sleep_runs; }
    printf '%s\t%s\n' "$sw_sleep" "$(jnv_proc_ident "$sw_sleep")" > "$swx/rp.in"
    sw_run v5 scan --kill
    chk "ps v5: scan --kill of the live run's dir ends 2 with no process table and stops nothing (rc $sw_rc)" sw_refuses
    sw_run v5 cleanup
    chk "ps v5: cleanup ends 2 with no process table and stops nothing (rc $sw_rc)" sw_refuses
    sw_run v5 snapshot "$sw_owner"
    chk "ps v5: snapshot ends 2 with no process table (rc $sw_rc)" sw_refuses
    SW_IN="$swx/rp.in" sw_run v5 reap --timeout 1 --label iso-sw
    chk "ps v5: reap of a process that outlives its timeout ends 2 with no process table and stops nothing (rc $sw_rc)" sw_refuses
    sw_run v1 scan
    chk "ps v1: scan of the live run's dir reads the table again and lists the run's sleep (rc $sw_rc)" \
      eval '[ "$sw_rc" = 1 ] && grep -q "^$sw_sleep$(printf "\t")" "$swx/rp.out"'
    pid_gone_unit() {
      python3 -I -c 'import os, sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1])
import run_procs as r
sys.exit(0 if r.pid_gone(0) and r.pid_gone(-5) and r.pid_gone(2 ** 40) and not r.pid_gone(os.getpid()) and not r.pid_gone(os.getppid()) else 1)' \
        "$REPO/tests/lib/suite"
    }
    chk "pid_gone: pid 0, a negative pid and a pid out of range are gone, a running process and its parent are not" pid_gone_unit
    # a listing counts as complete when it holds this process and its parent (a parent outside this pid space, which reads 0, is not looked for)
    listing_unit() {
      python3 -I -c 'import os, sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1])
import run_procs as r
me = os.getpid()
rows = lambda *p: "\n".join("  %d 1 1 S 00:01 Sat Nov 14 00:00:00 2026 cmd" % x for x in p)
os.getppid = lambda: 4242
ok = r.listing_complete(rows(me, 4242, 1)) and not r.listing_complete(rows(4242, 1)) and not r.listing_complete(rows(me, 1)) and not r.listing_complete("")
os.getppid = lambda: 0
ok = ok and r.listing_complete(rows(me)) and not r.listing_complete(rows(4242))
sys.exit(0 if ok else 1)' "$REPO/tests/lib/suite"
    }
    chk "listing_complete: a listing that holds this process and its parent is complete, one without either is not" listing_unit
    # the dead run v5 left, swept with a good listing: removed, and the cost of that sweep is the count's
    sw_sweep count ""
    chk "with a good listing the sweep removes the dead run it left" sw_d_gone
    echo "  -- a sweep that removes a dead run: $(sw_full) full listings and $(( $(sw_calls) - $(sw_full) )) other calls of ps"
  else
    chk "the live run L is up (its dir, owner file and sleep): the sweep cases cannot run without it" sw_live_whole
  fi
  # L ends: released, then it removes its own run (and stops its sleep), and its pids are not signalled a second time
  : > "$swl.go"
  wait "$sw_job" 2>/dev/null
  _iso_sw_cleanup
  case "$swx" in "$R"/sw.?*) rm -rf "$swx" ;; esac
fi

# ── S3 nvim ─────────────────────────────────────────────
echo "S3 nvim"
# nvim with a deadline, so a hang fails this check instead of the run
nv() { deadline 60 nvim "$@"; }
NV_PATHS=()
while IFS= read -r line; do NV_PATHS+=("$line"); done < <(
  nv --headless -u NONE \
    -c 'lua io.stdout:write(table.concat({vim.fn.stdpath("config"), vim.fn.stdpath("data"), vim.fn.stdpath("state"), vim.fn.stdpath("cache"), vim.fn.stdpath("log"), vim.fn.stdpath("run"), vim.fn.tempname(), vim.v.servername}, "\n") .. "\n")' \
    -c 'qa!' </dev/null 2>/dev/null)
chk "nvim prints eight paths (${#NV_PATHS[@]})" test "${#NV_PATHS[@]}" -eq 8
i=0
for what in 'stdpath("config")' 'stdpath("data")' 'stdpath("state")' 'stdpath("cache")' \
            'stdpath("log")' 'stdpath("run")' 'tempname()' 'v:servername'; do
  chk "nvim $what is under the run dir (${NV_PATHS[$i]:-})" is_under "${NV_PATHS[$i]:-}" "$R"
  i=$((i + 1))
done
sn="${NV_PATHS[7]:-}"
sn_short() { [ -n "$sn" ] && [ "${#sn}" -lt 100 ]; }
chk "nvim's server socket path is shorter than 100 characters (${#sn})" sn_short
if [ -n "${JNV_TS_SITE:-}" ]; then
  ts_out="$(nv --headless -u NONE \
    -c 'lua local ok, p = pcall(vim.treesitter.get_string_parser, "x=1", "python"); io.stdout:write(tostring(ok and p ~= nil) .. "\n" .. tostring(vim.api.nvim_get_runtime_file("parser/python.so", false)[1]) .. "\n")' \
    -c 'qa!' </dev/null 2>/dev/null)"
  ts_ok="$(printf '%s\n' "$ts_out" | sed -n 1p)"
  ts_so="$(printf '%s\n' "$ts_out" | sed -n 2p)"
  chk "nvim loads the python parser" test "$ts_ok" = true
  chk "the python parser comes from the run dir ($ts_so)" is_under "$ts_so" "$R"
else
  echo "  -- parsers: none"
fi

# ── S4 tmux ─────────────────────────────────────────────
echo "S4 tmux"
# The wrapper is a function, its socket name is this run's, and its text
# routes calls through that name. All checked before the first tmux call.
wrapper_ready() {
  [ "$(type -t tmux)" = function ] || return 1
  case "${JNV_TMUX_SOCKET:-}" in "jnv-${JNV_RUN_ID:-unset}-"?*) ;; *) return 1 ;; esac
  declare -f tmux | grep -q '_jnv_tmux' && declare -f _jnv_tmux | grep -q 'JNV_TMUX_SOCKET'
}
if ! type -P tmux >/dev/null 2>&1; then
  echo "FAIL tmux missing"; FAILS=$((FAILS + 1))
elif [ "$scan_safe" != 1 ] || [ "$snap_safe" != 1 ]; then
  # jnv_tmux_stop stops what run_procs.py snapshot lists
  echo "FAIL S4 not run: run_procs.py lists processes this run did not start, and stopping the tmux server acts on its list"
  FAILS=$((FAILS + 1))
elif ! source "$REPO/tests/lib/screen/tmux.sh"; then
  echo "FAIL tests/lib/screen/tmux.sh could not be sourced"; FAILS=$((FAILS + 1))
elif ! wrapper_ready; then
  # Never reach another server: without a wrapper bound to this run, stop here.
  echo "FAIL tests/lib/screen/tmux.sh defines no tmux wrapper bound to this run's socket"
  FAILS=$((FAILS + 1))
else
  tmux new-session -d -s iso -x 80 -y 20
  iso_srv="$(_jnv_server_pid)"
  iso_w="$(perl -e 'eval $ENV{JNV_WATCH}; die $@' "$iso_srv" "$(jnv_proc_ident "$iso_srv")" 1800)"
  sock="$(tmux display-message -p -t iso '#{socket_path}' 2>/dev/null)"
  wrapper_sock() { [ -n "$sock" ] && [ "${sock##*/}" = "$JNV_TMUX_SOCKET" ]; }
  chk "tmux runs on the wrapper's socket (${sock##*/})" wrapper_sock
  run_unique() { case "${sock##*/}" in "jnv-${JNV_RUN_ID:-unset}-"*) return 0 ;; esac; return 1; }
  chk "the socket name is unique to this run" run_unique
  # The run's config and nothing else: a wrapper without its -f would load
  # the user's ~/.tmux.conf (and its plugins) into the private server.
  cfg="$(tmux display-message -p '#{config_files}' 2>/dev/null)"
  chk "the server loaded only the run's tmux.conf (${cfg:-none})" test "$cfg" = "$R/tmux.conf"
  # The pane's environment, then its shell's own HISTFILE (set or not), written
  # whole and then renamed, so the reader never sees half of it.
  tmux send-keys -t iso "{ env; printf 'PANE_HISTFILE=%s\n' \"\${HISTFILE-}\"; } > '$R/iso_env.part' && mv '$R/iso_env.part' '$R/iso_env'" Enter
  chk "the pane writes its environment" jnv_wait_lines "$R/iso_env" 1
  # The pane's pid is its shell. tmux runs the run's default-command as `default-shell -c COMMAND`; under a /bin/sh that does
  # not exec a plain -c command (dash on Debian and Ubuntu) a command without `exec` leaves `sh -c /bin/sh` as the pane's
  # process and the shell as its child, and a test that takes the pane's pid for the shell misreads the tree.
  chk "the run's tmux.conf starts each pane's shell with exec" grep -qx 'set -g default-command "exec /bin/sh"' "$R/tmux.conf"
  iso_pp="$(tmux display-message -p -t iso '#{pane_pid}' 2>/dev/null)"
  pane_pid_is_shell() {
    local a
    a="$(LC_ALL=C ps -o args= -p "$iso_pp" 2>/dev/null)"
    [ -n "$a" ] || return 1
    case "$a" in *" -c "*) return 1 ;; esac
    return 0
  }
  chk "the pane's pid is its shell, not a sh -c that runs it" pane_pid_is_shell
  pane_var() { sed -n "s/^$1=//p" "$R/iso_env" 2>/dev/null | head -n 1; }
  chk "the pane has SHELL=/bin/sh" grep -qx 'SHELL=/bin/sh' "$R/iso_env"
  chk "the pane has KITTY_WINDOW_ID=1" grep -qx 'KITTY_WINDOW_ID=1' "$R/iso_env"
  chk "the pane has TERM_PROGRAM=tmux" grep -qx 'TERM_PROGRAM=tmux' "$R/iso_env"
  # the build's own default decides otherwise (conda-forge's tmux gives screen, which has no
  # italics: the ansi screen test then fails on Linux), so the run's config sets it
  chk "the run's tmux.conf sets default-terminal tmux-256color" grep -qx 'set -g default-terminal tmux-256color' "$R/tmux.conf"
  # allow-passthrough is an option of tmux 3.3 and later: -q lets a tmux before it (3.2a) take the config with no error (it shows
  # the error in the first client's pane, in a mode that takes keys), and a tmux that has the option still gets it set
  chk "the run's tmux.conf sets allow-passthrough with -q (a tmux before 3.3 has no such option)" grep -qx 'set -gq allow-passthrough on' "$R/tmux.conf"
  passthrough_set_where_known() {
    local v
    v="$(tmux show-options -gv allow-passthrough 2>/dev/null)" || return 0
    [ "$v" = on ]
  }
  chk "a tmux that has allow-passthrough has it on in this run" passthrough_set_where_known
  chk "the pane has TERM=tmux-256color" grep -qx 'TERM=tmux-256color' "$R/iso_env"
  chk "the pane's TMPDIR is under the run dir" is_under "$(pane_var TMPDIR)" "$R"
  chk "the pane's XDG_CACHE_HOME is under the run dir" is_under "$(pane_var XDG_CACHE_HOME)" "$R"
  no_ghostty() { [ -f "$R/iso_env" ] && ! grep -q '^GHOSTTY_' "$R/iso_env"; }
  chk "the pane has no GHOSTTY_ variable" no_ghostty
  chk "the pane has HISTFILE, /dev/null or under the run dir ($(pane_var HISTFILE))" \
    hist_ok "$(pane_var HISTFILE)"
  # what the pane's shell will save its history to: unset or empty saves none
  shell_hist_ok() {
    grep -q '^PANE_HISTFILE=' "$R/iso_env" 2>/dev/null || return 1
    local h; h="$(pane_var PANE_HISTFILE)"
    [ -z "$h" ] || hist_ok "$h"
  }
  chk "the pane's shell keeps its history out of HOME ($(pane_var PANE_HISTFILE))" shell_hist_ok
  chk "the pane's TMUX_TMPDIR is under the run dir ($(pane_var TMUX_TMPDIR))" \
    is_under "$(pane_var TMUX_TMPDIR)" "$R"
  # tmux run around the wrapper (no -L or -S, no TMUX), as a Python or Lua
  # test that runs the binary itself would, looks for its server in the run
  # dir and finds none: it can never reach the user's server.
  plain_sock="$(_jnv_plain_socket 2>/dev/null)"
  chk "tmux run around the wrapper looks for its server in the run dir ($plain_sock)" \
    is_under "$plain_sock" "$R"
  # A subshell that sources tests/lib/screen/tmux.sh again gets a server of its own
  # (named after its own pid, not the parent's $$), and its exit stops that
  # server, not this script's.
  ( source "$REPO/tests/lib/screen/tmux.sh"
    printf '%s\n%s\n' "$JNV_TMUX_SOCKET" "$_JNV_TMUX_SOCKET_PATH" > "$R/iso_subtmux" )
  sub_name="$(sed -n 1p "$R/iso_subtmux" 2>/dev/null)"; sub_path="$(sed -n 2p "$R/iso_subtmux" 2>/dev/null)"
  chk "a subshell that sources tests/lib/screen/tmux.sh gets a server of its own (${sub_name:-none})" \
    eval '[ -n "$sub_name" ] && [ "$sub_name" != "$JNV_TMUX_SOCKET" ]'
  iso_session_up() { tmux has-session -t =iso 2>/dev/null; }
  chk "its exit leaves this script's server and session alone" iso_session_up
  chk "and stops its own server and removes its socket (${sub_path##*/})" gone "$sub_path"
  # tests/lib is bash 3.2 compatible (macOS /bin/bash runs the suite where
  # no newer bash comes first on PATH): a bash 3.2 script sources
  # tests/lib/screen/tmux.sh, gets a working server, and a subshell of it one of
  # its own, which leaves the script's alone.
  b32=""
  case "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"' 2>/dev/null)" in 3) b32=/bin/bash ;; esac
  if [ -n "$b32" ]; then
    printf '%s\n' 'source "$1/tests/lib/screen/tmux.sh"' \
      'tmux new-session -d -s s32 -x 40 -y 5 && echo "server ok"' \
      '( source "$1/tests/lib/screen/tmux.sh"; echo "sub $JNV_TMUX_SOCKET" )' \
      'echo "main $JNV_TMUX_SOCKET"' \
      'tmux has-session -t =s32 2>/dev/null && echo "still ok"' > "$R/iso_b32.sh"
    out32="$(deadline 60 "$b32" "$R/iso_b32.sh" "$REPO" 2>&1)"
    b32_ok() {
      local sub main
      sub="$(printf '%s\n' "$out32" | sed -n 's/^sub //p')"; main="$(printf '%s\n' "$out32" | sed -n 's/^main //p')"
      printf '%s\n' "$out32" | grep -qx 'server ok' && printf '%s\n' "$out32" | grep -qx 'still ok' \
        && [ -n "$sub" ] && [ -n "$main" ] && [ "$sub" != "$main" ]
    }
    chk "under bash 3.2, tests/lib/screen/tmux.sh starts a server, and a subshell gets its own ($(printf '%s' "$out32" | tr '\n' ' '))" b32_ok
  else
    echo "  -- bash 3.2: /bin/bash here is not 3.2"
  fi
  # A clean stop: the server and the pane's shell end by themselves, so the
  # stop returns 0 and adds no line to the leaks file (a process it had to
  # stop would be a LEAK there).
  leaks_file="${JNV_LEAKS_FILE:-$R/leaks}"
  leak_lines() { if [ -f "$leaks_file" ]; then wc -l < "$leaks_file" | tr -d ' '; else echo 0; fi; }
  leaks_before="$(leak_lines)"
  jnv_tmux_stop
  stop_rc=$?
  # (the server's watcher, JNV_WATCH: a process no stop can find, that ends as
  # soon as the server is gone)
  iso_w_gone() { case "${iso_w:-}" in ''|*[!0-9]*) return 1 ;; esac; ! cmd_has "$iso_w" JNV_WATCH; }
  chk "the server's watcher (${iso_w:-none}) ends once the server is stopped" poll_for 5 iso_w_gone
  stop_own "${iso_w:-}" JNV_WATCH
  chk "jnv_tmux_stop returns 0 (rc $stop_rc)" test "$stop_rc" = 0
  chk "jnv_tmux_stop adds no LEAK line" test "$(leak_lines)" = "$leaks_before"
  chk "the socket is removed when the server stops" gone "$sock"
  server_gone() { ! tmux ls >/dev/null 2>&1; }
  chk "the server is gone (tmux ls fails)" server_gone
  # The screen tests' barriers really wait: nv_sync returns only once nvim
  # has taken every key sent before it (here a :sleep 2 still running), and
  # jnv_wait_nvim_exit only once nvim has quit (after a :sleep 2). A barrier
  # that returned at once would let a test read the screen too early. A
  # script of its own (tests/lib/screen/screen_lib.sh, its own tmux server) runs them; its
  # nvim (on no file) starts through nvim_in_pane, as every pane nvim there does,
  # so a timeout's evidence says how that nvim ended.
  printf '%s\n' 'source "$1/tests/lib/screen/screen_lib.sh"' \
    'now() { perl -MTime::HiRes=time -e "printf q(%.2f), time"; }' \
    'took() { perl -e "exit !(\$ARGV[1] - \$ARGV[0] >= \$ARGV[2])" "$1" "$2" "$3"; }' \
    'tmux new-session -d -s "$S" -x 100 -y 20' \
    'nvim_in_pane "$WORK/init.lua" ""' \
    'jnv_wait_nvim_up 20 || { echo "FAIL nvim did not start"; FAILS=$((FAILS + 1)); finish "sync barriers"; }' \
    'nv_sync' \
    't0=$(now); tmux send-keys -t "$S" ":sleep 2" Enter; nv_sync; t1=$(now)' \
    'holds "nv_sync waits for a command nvim is still running ($t0 to $t1)" "took $t0 $t1 1.8"' \
    't0=$(now); tmux send-keys -t "$S" ":sleep 2 | qa!" Enter; jnv_wait_nvim_exit 15; rc=$?; t1=$(now)' \
    'holds "jnv_wait_nvim_exit waits until nvim has quit (rc $rc, $t0 to $t1)" "[ $rc = 0 ] && took $t0 $t1 1.8"' \
    'finish "sync barriers"' > "$R/iso_sync.sh"
  sync_out="$(deadline 90 bash "$R/iso_sync.sh" "$REPO" 2>&1)"; sync_rc=$?
  if printf '%s\n' "$sync_out" | grep -q '^SKIP'; then
    echo "  -- sync barriers: $(printf '%s\n' "$sync_out" | grep '^SKIP' | head -n 1)"
  else
    printf '%s\n' "$sync_out" | grep -E '^(ok|FAIL) ' | sed 's/^/    /'
    sync_ok() { [ "$sync_rc" = 0 ] && printf '%s\n' "$sync_out" | grep -qx 'sync barriers: ALL OK'; }
    chk "nv_sync and jnv_wait_nvim_exit wait for nvim (rc $sync_rc)" sync_ok
  fi
fi

# ── S6 backend and kernel ───────────────────────────────
echo "S6 backend and kernel"
deadline 300 python3 "$REPO/tests/e2e/isolation_spec.py"
py_rc=$?
chk "the backend and its kernel stay in the run dir (isolation_spec.py rc $py_rc)" test "$py_rc" = 0

# ── S7 every helper of 10 s or more ends with this script ─
echo "S7 every helper of 10 s or more ends with this script"
# life_text_bad FILE: the lines of FILE (code, not comments) that hold a sleep of 10 s or more outside a line that calls
# jnv_life, or a sleep that never ends. What only looks like one is allowed, by its text:
#   cmd_has, stop_own, stop_own_job, _iso_pid_stop ... "sleep 300"   a check or a stop of a helper by its command line (the helper's
#                                                      arguments end in the words sleep 300)
#   index($0, " sleep 120: ")                          a check of a stack line, which shows a helper's command
life_text_bad() {
  awk '
    /^[ \t]*#/ { next }
    /jnv_life/ { next }
    /(cmd_has|stop_own|stop_own_job|_iso_pid_stop) .*"sleep [0-9]+"/ { next }
    /index\(\$0, " sleep [0-9]+: "\)/ { next }
    /sleep[ \t]+[0-9][0-9]+/ || /sleep.*while[ ]1/ { printf "%d: %s\n", NR, $0 }
  ' "$1"
}
# life_text_case: the check finds the lines it is for, and only those (a planted file), and this script has none
life_text_case() {
  local f="$R/iso_life.text" bad
  {
    printf "perl -e 'sleep %s' marker\n" 300
    printf 'exec perl -e "alarm 9; sleep %s while %s"\n' 300 1
    printf "perl -e '%s' sleep %s\n" 'eval $ENV{JNV_LIFE}; jnv_life($ARGV[-1])' 300
    printf '# a comment about sleep %s\n' 300
    printf 'cmd_has "$pid" "sleep %s" || alive=1\n' 300
    printf 'sleep 0.1; sleep 2; sleep %s\n' 9
  } > "$f"
  bad="$(life_text_bad "$f" | cut -d: -f1 | tr '\n' ' ')"
  [ "$bad" = "1 2 " ] || { echo "    the planted file's bad lines: '$bad' (1 2 wanted)"; return 1; }
  bad="$(life_text_bad "$0")"
  [ -z "$bad" ] || { printf '%s\n' "$bad" | head -n 5 | cut -c1-160 | sed 's/^/    /'; return 1; }
}
chk "life: this script holds no sleep of 10 s or more outside a call of jnv_life, and no sleep that never ends (the check finds the planted ones)" life_text_case

echo
if [ "$FAILS" -eq 0 ]; then
  echo "ALL ISOLATION CHECKS PASSED"
  iso_exit 0
fi
echo "$FAILS ISOLATION CHECKS FAILED"
iso_exit 1
