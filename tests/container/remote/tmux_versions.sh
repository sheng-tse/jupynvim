#!/usr/bin/env bash
# The paced uploads and the tmux answers on the tmux versions of two Linux distributions, in containers:
#
#   bash tests/container/remote/tmux_versions.sh
#
# For each BASE=VERSION of JNV_TMUXV_BASES (default: ubuntu:22.04=3.2a debian:bookworm-slim=3.3a) a container of the
# image built from tests/fixtures/remote_tmux/Dockerfile (the distribution's own tmux, the suite's pinned kernel
# environment and Neovim 0.12.6, built with the network once and used again until the Dockerfile, provision.sh or
# environment.yml change) holds this tree, a library and a backend built for Linux, and runs with no network:
#
#   route  tests/lib/remote/tmux_route_probe.py: a request wrapped for the terminal is answered to the pane that asks
#          while it is the only pane, and to the pane that has the focus while another pane has it
#   pace   tests/screen/remote/upload_pace_screen.sh 2 4 5: a 2 MB upload over a 1 MB/s link inside that tmux does not make
#          typing wait behind it (B2: the key echo p95 with the upload at most the p95 without it plus 150 ms), with
#          another pane focused the picture comes up and that pane reads no status answer, and the focus moving to
#          another pane mid-upload leaves the upload going (that pane reads at most one status answer)
#
# The environment is the one tests/ci/run_suite.sh sets up (its own lines are run), with one change: the folder of the image
# that holds only a tmux symlink to /usr/bin/tmux (/opt/distro-tmux) comes first on PATH, so that the tmux under test is the
# distribution's and not the 3.5a of the kernel environment; the probe prints what `tmux -V` says, and it must be VERSION or
# the version fails.
#
# One line per check, `tmux <version>: route ok|FAIL` and `tmux <version>: pace ok|FAIL` (with case 2's B2 numbers), and
# last `tmux-versions ok` when every line is ok, `tmux-versions FAILED` and exit 1 otherwise. Exit 2 with one line when
# docker is not usable. A release check outside the suite (like remote_container.sh): the CI runners have no docker for it.
#
# What it builds, on this machine: libjupynvim and jupynvim-core for Linux of the image's architecture (remote_lib.sh:
# rl_lib and rl_core, with the toolchains the release build uses). Knobs: JNV_TMUXV_BASES, JNV_RL_LIB and JNV_RL_CORE (a
# library and a backend that are built), JNV_TMUXV_LOGS=DIR (keeps each version's whole output there as
# tmuxv-<version>.log; the run's folder otherwise, which goes with the run), JNV_RL_BUILD_LOG_DIR (the build logs).
# Only the containers this run starts are touched: --rm, named jnv-tmuxv-<pid>-<version>, stopped and removed by that
# name when the script ends, and each runs under a timeout of its own.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$ROOT" || exit 2
# shellcheck source=../../lib/suite/test_env.sh
source "$ROOT/tests/lib/suite/test_env.sh" || exit 2
# shellcheck source=remote_lib.sh
source "$ROOT/tests/container/remote/remote_lib.sh" || exit 2

if ! command -v docker > /dev/null 2>&1 || ! docker info > /dev/null 2>&1; then
  echo "tmux-versions: SKIPPED, docker is not running (it needs a docker daemon)"
  exit 2
fi

BASES="${JNV_TMUXV_BASES:-ubuntu:22.04=3.2a debian:bookworm-slim=3.3a}"
LOGS="${JNV_TMUXV_LOGS:-$TMPDIR}"
mkdir -p "$LOGS" || exit 2
FAILS=0
bad() { echo "tmux $1: $2"; FAILS=$((FAILS + 1)); }

# what runs in the container, as the user jnv in the tree: the environment of run_suite.sh, the distribution's tmux first
# on PATH, then the probe (its first line says what `tmux -V` printed) and the screen; each ends with a line of its status
INNER='
set -u
cd /home/jnv/jupynvim || exit 2
export JNV_CI_CACHE=/opt/jnvci JNV_CI_LOGS=/home/jnv/ci-logs
eval "$(grep -E "^(C|L)=|^export " tests/ci/run_suite.sh)"
mkdir -p "$L"
export PATH="/opt/distro-tmux:$PATH"
python3 -I tests/lib/remote/tmux_route_probe.py
echo "ROUTE_RC $?"
bash tests/screen/remote/upload_pace_screen.sh 2 4 5
echo "PACE_RC $?"
'

# one_version BASE VERSION
one_version() {
  local base="$1" ver="$2" tag image arch lib core tree name out
  tag="$(printf '%s' "$base" | tr ':/' '--')"
  image="$(rl_image "tmuxv-$tag" "$ROOT/tests/fixtures/remote_tmux" --build-arg "BASE=$base")" || { bad "$ver" "route FAIL, pace FAIL: no image for $base"; return; }
  arch="$(rl_arch "$image")" || { bad "$ver" "route FAIL, pace FAIL: no architecture for $image"; return; }
  lib="$(rl_lib "$arch")" || { bad "$ver" "route FAIL, pace FAIL: no library for $arch"; return; }
  core="$(rl_core "$arch")" || { bad "$ver" "route FAIL, pace FAIL: no backend for $arch"; return; }
  tree="$(mktemp -d "$TMPDIR/jnv-tmuxv-tree.XXXXXX")" || return
  rl_tree "$tree" || { bad "$ver" "route FAIL, pace FAIL: the tree was not copied"; return; }
  # (where the plugin and the screens find them: core/target/release, as a build of the tree there leaves them)
  mkdir -p "$tree/core/target/release"
  cp "$lib" "$tree/core/target/release/libjupynvim.so" && cp "$core" "$tree/core/target/release/jupynvim-core" \
    && chmod 755 "$tree/core/target/release/jupynvim-core" || { bad "$ver" "route FAIL, pace FAIL: no library or backend in the tree"; return; }

  name="jnv-tmuxv-$$-$ver"
  jnv_on_exit "docker rm -f $name > /dev/null 2>&1 || true"
  # (--network none: nothing is fetched; the timeout ends the container by itself when this script is killed first)
  docker run -d --rm --network none --name "$name" "$image" timeout 3000 sleep 3000 > /dev/null \
    || { bad "$ver" "route FAIL, pace FAIL: the container did not start"; return; }
  docker cp "$tree/." "$name:/home/jnv/jupynvim" > /dev/null \
    && docker exec -u root "$name" chown -R jnv:jnv /home/jnv/jupynvim \
    || { bad "$ver" "route FAIL, pace FAIL: the tree was not copied into the container"; return; }

  out="$LOGS/tmuxv-$ver.log"
  echo "tmux $ver: running on $base ($arch), log $out"
  perl -e 'alarm 2400; exec @ARGV' docker exec -i -u jnv -e HOME=/home/jnv -e TERM=xterm-256color -e LANG=C.UTF-8 -e LC_ALL=C.UTF-8 \
    "$name" bash -s < <(printf '%s\n' "$INNER") > "$out" 2>&1
  docker rm -f "$name" > /dev/null 2>&1 || true

  # the tmux that ran is the one asked for
  local got
  got="$(sed -n 's/^tmux -V: tmux //p' "$out" | head -n 1)"
  if [ "$got" != "$ver" ]; then
    bad "$ver" "route FAIL, pace FAIL: tmux -V in the container printed 'tmux $got' (expected 'tmux $ver'; $out)"
    return
  fi
  # route: the probe's status and its two lines
  if grep -q '^ROUTE_RC 0$' "$out" && [ "$(grep -c "^tmux $ver route .* ok$" "$out")" = 2 ]; then
    echo "tmux $ver: route ok"
  else
    bad "$ver" "route FAIL"
  fi
  grep "^tmux $ver route " "$out" | sed 's/^/  /'
  # pace: the screen's status, case 2's B2 line judged ok, case 4's sibling line
  local b2 sib
  b2="$(grep '^B2 tu:' "$out" | tail -n 1)"
  sib="$(grep '^ok sibling:' "$out" | tail -n 1)"
  if grep -q '^PACE_RC 0$' "$out" && grep -q '^upload pace screen: ALL OK$' "$out" \
    && [ -n "$b2" ] && [ "${b2%-> ok}" != "$b2" ] && [ -n "$sib" ]; then
    echo "tmux $ver: pace ok (${b2% -> ok}; $sib)"
  else
    bad "$ver" "pace FAIL (${b2:-no B2 line for case 2}; ${sib:-no ok line for case 4})"
    grep -aE '^(FAIL|SKIP|note |B1 |B2 )' "$out" | head -n 20 | sed 's/^/  /'
    tail -n 5 "$out" | cut -c1-200 | sed 's/^/  | /'
  fi
}

for pair in $BASES; do
  case "$pair" in
    *=*) one_version "${pair%%=*}" "${pair#*=}" ;;
    *) echo "tmux-versions: JNV_TMUXV_BASES entry '$pair' is not BASE=VERSION"; exit 2 ;;
  esac
done

if [ "$FAILS" -eq 0 ]; then
  echo "tmux-versions ok"
  exit 0
fi
echo "tmux-versions FAILED ($FAILS)"
exit 1
