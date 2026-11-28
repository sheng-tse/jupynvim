#!/bin/sh
# A stand-in for ssh: the remote of the remote deploy tests, on this machine.
#
# A test puts a directory first on PATH that holds an executable `ssh`
# running `exec /bin/sh <repo>/tests/lib/remote/fake_ssh.sh "$@"`. It takes ssh's
# argument list as the plugin passes it: options are skipped (-O check and
# -O exit only log the word and exit 0), the first other word is the host
# (ignored), and the rest, joined with single spaces, is the command, as
# sshd receives it. The command runs the way sshd runs it, through the login
# shell with -c, in the remote's home, in an emptied environment:
#
#   env -i HOME=$JNV_FAKE_HOME PATH=${JNV_FAKE_PATH:-/usr/bin:/bin} \
#     USER=${USER:-u} [WORK=$JNV_FAKE_WORK] [LANG=$JNV_FAKE_LANG LC_ALL=$JNV_FAKE_LANG] \
#     ${JNV_FAKE_SHELL:-/bin/sh} -c "<command>"
#
# with this script's stdin as its stdin (an upload's bytes). The remote is
# this machine, but what it says it is decides what a deploy sends it, so
# `uname -sm` in a command is answered here: Linux whatever this machine runs
# (what a release goes up to), and this machine's CPU.
#
# Variables:
#   JNV_FAKE_HOME      the remote's home (required; nothing runs without it)
#   JNV_FAKE_PATH      the remote's PATH (default /usr/bin:/bin)
#   JNV_FAKE_WORK      when set, the remote's environment has WORK set to it,
#                      as a cluster's login environment has $WORK or $SCRATCH
#   JNV_FAKE_LANG      when set, the remote's LANG and LC_ALL (a UTF-8 locale,
#                      as sshd passes on from the client), else the C locale
#   JNV_FAKE_SHELL     the remote's login shell (default /bin/sh)
#   JNV_FAKE_OS        the OS in the answer to uname -sm (default Linux)
#   JNV_FAKE_MACHINE   the CPU in that answer (default this machine's)
#   JNV_FAKE_UNAME_OUT when set, that whole answer instead (no " in it)
#   JNV_FAKE_FLOOD     when set, the answer is this many bytes on one line
#   JNV_FAKE_REFUSE    when set, a file that stands for a channel that
#                      cannot open: while it exists, the next command is
#                      refused (exit 255, nothing run) and the file goes,
#                      so the command after it works
#   JNV_FAKE_TRUNCATE  when set, only this many bytes of stdin reach the
#                      remote, as from a connection cut during an upload
#   JNV_FAKE_FLIP      when set (and JNV_FAKE_TRUNCATE is not), the stdin byte
#                      at this offset (from 0) reaches the remote XORed with 1,
#                      the length unchanged, as from an upload damaged in
#                      transit (perl, in binary mode)
#   JNV_FAKE_UPLOAD_KEEP when set, an upload (the command whose $0 is
#                      jnv-deploy) is not run: it answers "jnv-deploy keep
#                      could not write <path>.up.<pid>" and exits 1, as the
#                      upload does when its bytes cannot be written beside a
#                      backend that can run in a directory that can be
#                      written (a home over its quota, a full disk)
#   JNV_FAKE_SSH_LOG   a file each call appends one line to: "check" or
#                      "exit" for -O, "master <host>" for -N, "run
#                      <command>" for a command
#   JNV_FAKE_MASTER    when set, a file that stands for the ControlMaster:
#                      -O check answers 255 until it exists, -O exit
#                      removes it, and -N (the connect's auth terminal)
#                      asks for a password on its terminal as a login
#                      does, then makes it once a line is typed. Unset,
#                      -O check always answers 0 (a master is up) and -N
#                      is refused.
#
# env, head, perl and rm are named by path, so a test may give the caller a
# PATH without them. Besides the log, JNV_FAKE_MASTER and JNV_FAKE_REFUSE it
# touches no file, and it sets no trap. It runs a backend's wrapper as a child (see the end).

log() {
  if [ -n "${JNV_FAKE_SSH_LOG:-}" ]; then printf '%s\n' "$1" >> "$JNV_FAKE_SSH_LOG"; fi
}

master=0
while [ $# -gt 0 ]; do
  case $1 in
    -O)
      [ $# -ge 2 ] || { echo "fake ssh: -O needs a command" >&2; exit 255; }
      case $2 in
        check)
          log check
          if [ -n "${JNV_FAKE_MASTER:-}" ] && [ ! -e "$JNV_FAKE_MASTER" ]; then
            echo "Control socket connect(fake): No such file or directory" >&2; exit 255
          fi
          exit 0 ;;
        exit)
          log exit
          if [ -n "${JNV_FAKE_MASTER:-}" ]; then /bin/rm -f "$JNV_FAKE_MASTER"; fi
          exit 0 ;;
        *) echo "fake ssh: -O $2 is not supported" >&2; exit 255 ;;
      esac ;;
    -o|-i|-p|-l|-J|-F|-S|-E|-b|-c|-D|-L|-R|-W|-w|-e|-m|-Q|-B|-I)
      [ $# -ge 2 ] || { echo "fake ssh: $1 needs an argument" >&2; exit 255; }
      shift 2 ;;
    -N) master=1; shift ;;
    --) shift; break ;;
    -*) shift ;;
    *) break ;;
  esac
done

[ $# -ge 1 ] || { echo "fake ssh: no host" >&2; exit 255; }
host=$1
shift
if [ "$master" = 1 ]; then
  [ -n "${JNV_FAKE_MASTER:-}" ] || { echo "fake ssh: -N needs JNV_FAKE_MASTER" >&2; exit 255; }
  log "master $host"
  printf "%s's password: " "$host"
  IFS= read -r answer || exit 255
  : > "$JNV_FAKE_MASTER"
  exit 0
fi
[ $# -ge 1 ] || { echo "fake ssh: no command (an interactive session is not supported)" >&2; exit 255; }
[ -n "${JNV_FAKE_HOME:-}" ] || { echo "fake ssh: JNV_FAKE_HOME is not set" >&2; exit 255; }
command=$*
log "run $command"
if [ -n "${JNV_FAKE_REFUSE:-}" ] && [ -e "$JNV_FAKE_REFUSE" ]; then
  /bin/rm -f "$JNV_FAKE_REFUSE"
  echo "mux_client_request_session: session request failed: Session open refused by peer" >&2
  exit 255
fi
if [ -n "${JNV_FAKE_UPLOAD_KEEP:-}" ]; then
  case $command in
    *" jnv-deploy '"*)
      up=${command##*" jnv-deploy '"}
      up=${up%%\'*}
      echo "jnv-deploy keep could not write $up.up.$$"
      exit 1 ;;
  esac
fi
cd "$JNV_FAKE_HOME" || { echo "fake ssh: cannot enter $JNV_FAKE_HOME" >&2; exit 255; }

# The remote's environment, as the argument list of env -i.
set -- HOME="$JNV_FAKE_HOME" PATH="${JNV_FAKE_PATH:-/usr/bin:/bin}" USER="${USER:-u}"
if [ -n "${JNV_FAKE_WORK:-}" ]; then set -- "$@" WORK="$JNV_FAKE_WORK"; fi
if [ -n "${JNV_FAKE_LANG:-}" ]; then set -- "$@" LANG="$JNV_FAKE_LANG" LC_ALL="$JNV_FAKE_LANG"; fi

# The answer to `uname -sm`, as shell put in its place: the probe is a word
# in single quotes, so it has none of its own.
case $command in
  *"uname -sm"*)
    if [ -n "${JNV_FAKE_FLOOD:-}" ]; then
      answer="/usr/bin/head -c $JNV_FAKE_FLOOD /dev/zero | /usr/bin/tr \"\\000\" x"
    elif [ -n "${JNV_FAKE_UNAME_OUT:-}" ]; then
      answer="echo \"$JNV_FAKE_UNAME_OUT\""
    else
      answer="echo \"${JNV_FAKE_OS:-Linux} ${JNV_FAKE_MACHINE:-$( { /usr/bin/uname -m || /bin/uname -m; } 2>/dev/null)}\""
    fi
    command=${command%%uname -sm*}$answer${command#*uname -sm} ;;
esac

if [ -n "${JNV_FAKE_TRUNCATE:-}" ]; then
  /usr/bin/head -c "$JNV_FAKE_TRUNCATE" | /usr/bin/env -i "$@" "${JNV_FAKE_SHELL:-/bin/sh}" -c "$command"
  exit $?
fi
if [ -n "${JNV_FAKE_FLIP:-}" ]; then
  /usr/bin/perl -e '
    binmode STDIN; binmode STDOUT;
    my ($at, $n) = ($ARGV[0], 0);
    while (my $got = read(STDIN, my $buf, 65536)) {
      if ($at >= $n && $at < $n + $got) {
        substr($buf, $at - $n, 1) = chr(ord(substr($buf, $at - $n, 1)) ^ 1);
      }
      print $buf or exit 1;
      $n += $got;
    }' "$JNV_FAKE_FLIP" | /usr/bin/env -i "$@" "${JNV_FAKE_SHELL:-/bin/sh}" -c "$command"
  exit $?
fi
# The backend's own command (the waiting sh of _build_ssh_cmd: `exec env
# JNV_CMD=...`) is a session on the remote, with the ssh client a process of its
# own beside it: a signal to the client (Client:stop sends SIGTERM) ends the
# client alone, and the session ends as sshd ends it, by the close of its stdin,
# which the backend reads to its end. Run by exec, the client and the waiting sh
# would be one process, and the sh, which traps TERM to wait for its child's
# status, would outlive the stop. Every other command is exec'd as before.
case $command in
  "exec env JNV_CMD="*)
    /usr/bin/env -i "$@" "${JNV_FAKE_SHELL:-/bin/sh}" -c "$command"
    exit $? ;;
esac
exec /usr/bin/env -i "$@" "${JNV_FAKE_SHELL:-/bin/sh}" -c "$command"
