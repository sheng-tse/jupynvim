#!/usr/bin/env bash
# The release check of how a Slurm step that runs out of memory ends: srun exits
# 253 for it (its documented return value), and the editor names that exit
# "out of memory (SIGKILL)" for an alias that runs in a Slurm job
# (lua/jupynvim/backend/recover.lua, M._exit_reason). The name holds only when
# the 253 reaches the editor, so this runs a step that allocates more than it
# may, twice, and expects 253 from both:
#
#   plain    the srun command as the remote login shell gets it
#   wrapper  the same command as the backend, inside the remote wrapper that
#            M._build_ssh_cmd makes (a headless editor prints it), which must
#            pass the status on: one that returned srun's 253 as anything else
#            would show "code=N" for a step that ran out of memory
#
# usage: psc_exit_check.sh <ssh words...> -- <jobid>
#   <ssh words...>  how to reach the cluster; the remote command is appended as
#                   the last word, as ssh takes it (for example
#                   `ssh -o BatchMode=yes psc`)
#   <jobid>         a running job of yours whose allocation holds 64 MiB more
#
# A real run needs a cluster and a job (a release step, run by hand); the
# suite dry-runs the script through tests/lib/remote/fake_ssh.py with a fake
# srun that exits 253 (tests/spec/restart/restart_guard2_spec.lua, G43b).
#
# Exit status: 0 when both runs ended with 253, 1 when one did not, 2 on a
# wrong command line, 3 when the wrapper could not be made.
set -u

usage() {
  echo "usage: $0 <ssh words...> -- <jobid>" >&2
  exit 2
}

ssh_words=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
  ssh_words+=("$1")
  shift
done
[ $# -eq 2 ] && [ "$1" = "--" ] && [ "${#ssh_words[@]}" -gt 0 ] || usage
job=$2
case "$job" in
  '' | *[!0-9_+]*) echo "psc_exit_check: not a Slurm job id: $job" >&2; exit 2 ;;
esac

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd) || exit 3

# The step: the allocation is limited to 64 MiB and the program takes 512.
slurm="srun --jobid=$job --overlap --mem=64M"
program='python3 -c "b=bytearray(512<<20)"'

# The remote wrapper of the backend's command, from a headless editor that
# shares nothing with the user's own: its state and logs go to a folder of the
# script's own in the caller's temp dir (TMPDIR, or the system's that Python
# names when TMPDIR is unset, as on a Linux login; never the home folder),
# removed when the script ends, also when it is interrupted.
if [ -z "${TMPDIR:-}" ]; then
  TMPDIR=$(python3 -c 'import tempfile; print(tempfile.gettempdir())') || exit 3
fi
export TMPDIR
# the traps first: a signal that comes once the folder is made removes it
scratch=""
cleanup() { [ -z "$scratch" ] || rm -rf "$scratch"; }
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP
scratch=$(mktemp -d "$TMPDIR/psc-exit-check.XXXXXX") || exit 3
mkdir -p "$scratch/config" "$scratch/data" "$scratch/state" "$scratch/cache" "$scratch/log"
wrapper=$(
  XDG_CONFIG_HOME="$scratch/config" XDG_DATA_HOME="$scratch/data" \
    XDG_STATE_HOME="$scratch/state" XDG_CACHE_HOME="$scratch/cache" \
    JUPYNVIM_LOG_DIR="$scratch/log" \
    JNV_SLURM="$slurm" JNV_PROGRAM="$program" JNV_ROOT="$root" \
    nvim --headless -u NONE -i NONE --cmd "set runtimepath^=$root" \
      -c 'lua local J = require("jupynvim"); local c = J._build_ssh_cmd({ host = "psc-exit-check", label = "psc-exit-check", core_path = vim.env.JNV_PROGRAM, slurm = vim.env.JNV_SLURM }); io.stdout:write(c[#c])' \
      -c 'qa!' 2>/dev/null
)
if [ -z "$wrapper" ]; then
  echo "psc_exit_check: the headless editor gave no wrapper command" >&2
  cleanup
  exit 3
fi

status=0
check() {
  local name=$1 rc=$2
  echo "$name: exit $rc"
  if [ "$rc" != 253 ]; then
    echo "psc_exit_check: $name ended with $rc, not 253" >&2
    status=1
  fi
}

${ssh_words[@]+"${ssh_words[@]}"} "$slurm $program" < /dev/null > /dev/null 2> "$scratch/plain.err"
check plain $?
${ssh_words[@]+"${ssh_words[@]}"} "$wrapper" < /dev/null > /dev/null 2> "$scratch/wrapper.err"
check wrapper $?

if [ "$status" != 0 ]; then
  for name in plain wrapper; do
    echo "--- $name stderr (last lines)" >&2
    tail -n 5 "$scratch/$name.err" >&2
  done
  cleanup
  exit 1
fi
cleanup
echo "psc_exit_check: ok, srun's 253 reaches the editor plain and under the wrapper"
