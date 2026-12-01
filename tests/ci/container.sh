#!/usr/bin/env bash
# The steps of .github/workflows/ci.yml in a clean Ubuntu container, for the
# proof that the workflow works when nothing can run on GitHub:
#
#   bash tests/ci/container.sh LABEL [--platform P] [--second] [--steps K] [--part K/N] [--out DIR]
#
# P is linux/amd64 (the default, what the runner is) or linux/arm64. K runs only
# the first K steps (the default is all of them). --part K/N is the job of part
# K of the workflow's suite in N parts: every step gets JNV_SUITE_PART=K/N and
# the JNV_JOBS of the workflow's Linux jobs (JOBS below; the container is
# Linux), as the workflow's suite job gives each of its steps (its env); with
# no --part the steps run the whole suite, as many sections at a time as
# run_all.sh's default. The first
# run of a LABEL starts from tests/ci/Dockerfile with its four volumes removed,
# as a CI run with no cache does. What the actions do on a runner is done here: the files
# tests/ci/tree_files.sh lists for this copy (what git add -A would stage, with
# every exclude of the person's git; with no .git, the .gitignore files alone)
# are laid out as a checkout, nothing is committed, rust-toolchain is in the
# image, and named volumes stand in for rust-cache and actions/cache. On
# Docker Desktop's engine (`docker info` names it), which is a VM as a runner
# is, the container runs with no seccomp or AppArmor profile of Docker's and
# its system paths unmasked, as a runner runs its processes: WebKit's sandbox
# (bubblewrap, for the web sections' WebKitGTK) makes namespaces and mounts in
# them. On any other engine the container keeps Docker's defaults (see SANDBOX
# below), and WebKit's sandbox cannot start in it. A green
# first run is saved with docker commit. --second is the next CI run: a new
# container from what the first run's system step left, the same volumes, and
# no network at all, so anything that would download fails. Every `run:` of
# the workflow is taken from the workflow itself (tests/spec/ci/ci_spec.py --step) and run with the flags GitHub
# gives `shell: bash`. Logs land in DIR (any folder, inside this copy or not;
# the default is ci-out-LABEL here): steps.log, and jupynvim-ci-logs/ when the
# suite step ran; both are made new by every run and are never part of the
# checkout. The last line is `container LABEL [second ]rc=N`, and N is the exit
# status. INT, TERM, HUP and ALRM end the run at once and remove the container.
# Needs docker.
set -u
ROOT="$(CDPATH='' cd "$(dirname "$0")/../.." && pwd -P)"
USAGE='usage: container.sh LABEL [--platform P] [--second] [--steps K] [--part K/N] [--out DIR]'
[ "$#" -ge 1 ] || { echo "$USAGE" >&2; exit 2; }
LABEL="$1"; shift
PLATFORM=linux/amd64; SECOND=""; STEPS=""; PART=""; OUT="$ROOT/ci-out-$LABEL"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --platform|--steps|--part|--out) [ "$#" -ge 2 ] || { echo "container.sh: $1 needs a value" >&2; exit 2; } ;;
  esac
  case "$1" in
    --platform) PLATFORM="$2"; shift 2 ;;
    --second) SECOND=1; shift ;;
    --steps) STEPS="$2"; shift 2 ;;
    --part) PART="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) echo "container.sh: unknown argument $1" >&2; echo "$USAGE" >&2; exit 2 ;;
  esac
done
case "$LABEL" in
  ''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) echo "container.sh: LABEL is letters, digits, _ . - and starts with a letter or digit" >&2; exit 2 ;;
esac
case "$STEPS" in
  *[!0-9]*|0*) echo "container.sh: --steps K is a whole number from 1" >&2; exit 2 ;;
esac
# --part K/N: whole numbers from 1, K at most N, as tests/run_all.sh takes JNV_SUITE_PART
# the sections at a time of the workflow's Linux jobs (the jobs of its ubuntu-24.04 matrix rows; tests/spec/ci/ci_spec.py D22)
JOBS=2
PART_ENV=()
if [ -n "$PART" ]; then
  case "$PART" in
    [1-9]/[1-9]|[1-9]/[1-9][0-9]|[1-9][0-9]/[1-9][0-9]) ;;
    *) PART=bad ;;
  esac
  if [ "$PART" = bad ] || [ "${PART%/*}" -gt "${PART#*/}" ]; then
    echo "container.sh: --part K/N takes whole numbers with 1 <= K <= N <= 99" >&2
    exit 2
  fi
  PART_ENV=(-e "JNV_SUITE_PART=$PART" -e "JNV_JOBS=$JOBS")
fi
C="jnv-ci-$LABEL"
IMAGE="jnv-ci-image:$LABEL"
AFTER="jnv-ci-image:$LABEL-after"
H=/home/runner
T="$H/work/jupynvim/jupynvim"
# both paths physical, so a DIR inside this copy is known as such however it is spelled
if ! mkdir -p "$OUT" || ! OUT="$(CDPATH='' cd "$OUT" && pwd -P)"; then
  echo "container.sh: cannot make $OUT" >&2
  exit 1
fi
# DIR relative to this copy when the copy holds it (. for the copy itself), so
# the checkout below leaves out this run's logs and nothing else
outrel=""
case "$OUT" in
  "$ROOT") outrel=. ;;
  "$ROOT"/*) outrel="${OUT#"$ROOT"/}" ;;
esac
# nothing of an earlier run into the same DIR is left to be taken for this one's
rm -rf "$OUT/jupynvim-ci-logs"
: > "$OUT/steps.log"

# The docker calls that can take long run in the background while this script
# waits for them, so a signal ends the run at once instead of when the call
# returns. JOB is such a call, PIPE one whose output also goes to steps.log.
# bgrun drops the call's output (with -q its errors too) itself: a redirection
# around the bgrun call would also take the status line of a bye run while
# bgrun waits.
JOB=""; PIPE=""
bgrun() {
  if [ "$1" = -q ]; then shift; "$@" >/dev/null 2>&1 & else "$@" >/dev/null & fi
  JOB=$!
  wait "$JOB"
  set -- "$?"
  JOB=""
  return "$1"
}
# the status is the call's own, not tee's
logged() {
  ( "$@" 2>&1 | tee -a "$OUT/steps.log"; exit "${PIPESTATUS[0]}" ) &
  PIPE=$!
  wait "$PIPE"
  set -- "$?"
  PIPE=""
  return "$1"
}

# Always remove the container, also when interrupted, and end with the status
# line: a build, run, cp or commit still going is stopped first, and removing
# the container ends a step that is running, whose last output then lands in
# steps.log before the status line.
LISTDIR=""
bye() {
  if [ -n "$JOB" ]; then kill "$JOB" 2>/dev/null; wait "$JOB" 2>/dev/null; fi
  docker rm -f "$C" >/dev/null 2>&1
  if [ -n "$PIPE" ]; then wait "$PIPE" 2>/dev/null; fi
  if [ -n "$LISTDIR" ]; then rm -rf "$LISTDIR"; fi
  echo "container $LABEL ${SECOND:+second }rc=$1" | tee -a "$OUT/steps.log"
  exit "$1"
}
trap 'bye 129' HUP
trap 'bye 130' INT
trap 'bye 142' ALRM
trap 'bye 143' TERM

docker rm -f "$C" >/dev/null 2>&1
if [ -n "$SECOND" ]; then
  have="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$AFTER" 2>/dev/null)" \
    || { echo "container.sh: no image $AFTER; run $LABEL once without --second first" | tee -a "$OUT/steps.log" >&2; bye 1; }
  [ "$have" = "$PLATFORM" ] \
    || { echo "container.sh: $AFTER is $have, not $PLATFORM" | tee -a "$OUT/steps.log" >&2; bye 1; }
  IMAGE="$AFTER"
  NET=(--network none)
else
  NET=()
  # a first run starts cold, as a CI run with no cache does, and leaves no
  # image of an older run for --second
  docker volume rm -f "$C-cache" "$C-registry" "$C-gitdeps" "$C-target" >/dev/null 2>&1
  docker rmi -f "$AFTER" >/dev/null 2>&1
  bgrun docker build --platform "$PLATFORM" -q -t "$IMAGE" "$ROOT/tests/ci" \
    || { echo "container.sh: docker build failed" | tee -a "$OUT/steps.log" >&2; bye 1; }
fi
# What WebKit's sandbox needs of the container (seccomp and AppArmor
# unconfined, the system paths unmasked) also hands the steps' root (sudo, as
# on a runner) the kernel's /proc/sys and /proc/sysrq-trigger. That is a VM's
# on Docker Desktop, as it is a runner's; any other engine may be this
# machine's own kernel, so there the container keeps Docker's defaults, WebKit's
# sandbox cannot start in it, and the web sections' WebKitGTK cases fail with
# that reason.
ENGINE="$(perl -e 'alarm 30; exec @ARGV' docker info --format '{{.OperatingSystem}}' 2>/dev/null)"
if [ "$ENGINE" = "Docker Desktop" ]; then
  SANDBOX=(--security-opt seccomp=unconfined --security-opt systempaths=unconfined --security-opt apparmor=unconfined)
  echo "container.sh: the engine is Docker Desktop's VM: the container gets what WebKit's sandbox needs" | tee -a "$OUT/steps.log"
else
  SANDBOX=()
  echo "container.sh: the engine is ${ENGINE:-unknown}, not Docker Desktop's VM: Docker's default security, so WebKit's sandbox cannot start and the web sections' WebKitGTK cases fail" | tee -a "$OUT/steps.log"
fi
bgrun docker run -d --init --platform "$PLATFORM" --name "$C" "${NET[@]+"${NET[@]}"}" \
  --cpus=4 --memory=7g --shm-size=1g "${SANDBOX[@]+"${SANDBOX[@]}"}" \
  -v "$ROOT:/src:ro" \
  -v "$C-cache:$H/.cache/jupynvim-ci" -v "$C-registry:$H/.cargo/registry" \
  -v "$C-gitdeps:$H/.cargo/git" -v "$C-target:$T/core/target" \
  "$IMAGE" sleep 14400 \
  || { echo "container.sh: docker run failed" | tee -a "$OUT/steps.log" >&2; bye 1; }

# The checkout: the files tests/ci/tree_files.sh lists for this copy, laid out
# the way actions/checkout lays out a checkout, in an empty git repository; and
# an empty runner temp dir, which a runner has at the start of every job. The
# list is made on this machine when git runs here, because only this machine's
# git reads the person's excludes (the copy's .git/info/exclude, core.excludesFile
# or git's default excludes file); with no git here the container makes it, from
# the copy mounted at /src, with the same script. Either way the container lays
# out exactly that list. The list lives in a folder of its own (under TMPDIR, the
# home folder when TMPDIR is empty or unset), which bye removes.
[ -n "${TMPDIR:-}" ] || TMPDIR="${HOME:-}"
if [ -z "$TMPDIR" ] || ! LISTDIR="$(mktemp -d "$TMPDIR/container-list.XXXXXX")"; then
  echo "container.sh: cannot make a temporary folder" | tee -a "$OUT/steps.log" >&2
  bye 1
fi
# shellcheck disable=SC2329 # run by logged
lay_out() {
  if git --version >/dev/null 2>&1; then
    "$BASH" "$ROOT/tests/ci/tree_files.sh" "$ROOT" "$outrel" > "$LISTDIR/list" || return 1
  else
    echo "container.sh: no git runs on this machine, so the container lists the copy (the excludes of this machine's git are not read)"
    docker exec -e SRC=/src -e OUTREL="$outrel" "$C" bash -c 'bash "$SRC/tests/ci/tree_files.sh" "$SRC" "$OUTREL"' > "$LISTDIR/list" || return 1
  fi
  # shellcheck disable=SC2016 # the script is expanded in the container
  docker exec -i -e SRC=/src -e T="$T" -e RUNNER_TEMP="$H/work/_temp" "$C" bash -eo pipefail -c '
    find "$RUNNER_TEMP" -mindepth 1 -delete
    find "$T" -mindepth 1 -maxdepth 1 ! -name core -exec rm -rf {} +
    find "$T/core" -mindepth 1 -maxdepth 1 ! -name target -exec rm -rf {} +
    cd "$SRC"
    tar --null --no-recursion -T - -cf - | tar -C "$T" -xf -
    git -C "$T" init -q' < "$LISTDIR/list"
}
logged lay_out \
  || { echo "container.sh: laying out the tree failed" | tee -a "$OUT/steps.log" >&2; bye 1; }

rc=0; n=0
while [ -z "$STEPS" ] || [ "$n" -lt "$STEPS" ]; do
  step="$(python3 -I "$ROOT/tests/spec/ci/ci_spec.py" --step "$n")"; got=$?
  [ "$got" = 3 ] && break
  if [ "$got" != 0 ]; then
    echo "== could not read step $n of the workflow (tests/spec/ci/ci_spec.py --step exited $got)" | tee -a "$OUT/steps.log"
    rc=1; break
  fi
  echo "== step $n: $step" | tee -a "$OUT/steps.log"
  began=$SECONDS
  logged docker exec -w "$T" -e CI=true -e GITHUB_ACTIONS=true -e RUNNER_OS=Linux -e RUNNER_TEMP="$H/work/_temp" \
    "${PART_ENV[@]+"${PART_ENV[@]}"}" "$C" bash --noprofile --norc -eo pipefail -c "$step"
  rc=$?
  echo "== step $n rc=$rc after $((SECONDS - began)) s" | tee -a "$OUT/steps.log"
  [ "$rc" = 0 ] || { echo "== step $n failed (rc $rc)" | tee -a "$OUT/steps.log"; break; }
  n=$((n + 1))
done
if [ "$rc" = 0 ] && [ "$n" = 0 ]; then
  echo "== the workflow has no run steps to take" | tee -a "$OUT/steps.log"
  rc=1
fi
bgrun -q docker cp "$C:$H/work/_temp/jupynvim-ci-logs" "$OUT/"
if [ "$rc" = 0 ] && [ -z "$SECOND" ]; then
  bgrun docker commit "$C" "$AFTER" || rc=1
fi
bye "$rc"
