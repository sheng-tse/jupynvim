#!/usr/bin/env bash
# The remote save and the exit names of a remote backend against a real sshd:
# a Debian container (tests/fixtures/remote_container/Dockerfile) with one
# user, the backend cross-built for its architecture, and the headless spec
# tests/spec/remote/remote_container_spec.lua driving it through the editor.
#
#   bash tests/container/remote/remote_container.sh
#
# A release check, not a section of tests/run_all.sh: it needs a running
# docker daemon and a cross-built backend, which the macOS runners of the CI
# do not have. The fake-ssh cases of tests/spec/restart/restart_guard2_spec.lua
# (G27, G41 to G44) hold the same code in the suite. Run it before a release
# and after a change to the remote save, the ssh wrapper of
# lua/jupynvim/backend/connect.lua or the exit names.
#
# Cases (the spec's header says each in full): C1 a remote :w with the backend
# gone writes the file over ssh (BatchMode=yes, the mode kept, within 2 s);
# C2 the container paused: the local copy within the bound; C3 the session
# group SIGKILLed: a lost session, then SIGKILL after the respawn; C4 the
# backend alone SIGKILLed; C5 the group SIGTERMed; C6 the container paused for
# 20 s (past the ssh client's ServerAlive window) then unpaused, then
# :JupynvimRecover; C7 a key the container does not accept: no prompt, the
# local copy within the bound; C8 a file of another owner is written in place
# and keeps its owner.
#
# Prints REMOTE CONTAINER: ALL OK and exits 0, or the failed checks and
# REMOTE CONTAINER: FAILED and exits 1; exits 2 when docker is not usable.
# Only the container this run starts is touched: --rm, named jnv-rc-<pid>,
# removed by that name when the script ends, and its sshd runs under timeout.
#
# Knobs: JNV_RC_CORE=<path> uses that Linux backend instead of building one
# (the build is `cargo zigbuild --release --package jupynvim-core --target
# <arch>-unknown-linux-musl` in core/, which for aarch64 needs cargo-zigbuild
# 0.23.0 or newer, with the conda compiler variables unset);
# JNV_RC_CASES="C1 C7" runs only those cases; JNV_RC_LOG=<path> copies the
# spec's whole log there (the run dir goes when the script ends).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$ROOT" || exit 2
# shellcheck source=../../lib/suite/test_env.sh
source "$ROOT/tests/lib/suite/test_env.sh" || exit 2

fail() { echo "REMOTE CONTAINER: FAILED, $1"; exit 1; }

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  echo "REMOTE CONTAINER: SKIPPED, docker is not running (it needs a docker daemon)"
  exit 2
fi

work="$(mktemp -d "$TMPDIR/jnv-rc.XXXXXX")" || exit 2
name="jnv-rc-$$"
image="jnv-remote-ssh:1"
# the container goes by its name, unpaused first so that it can be removed at once
jnv_on_exit "docker unpause $name >/dev/null 2>&1; docker rm -f $name >/dev/null 2>&1"

if ! docker image inspect "$image" >/dev/null 2>&1; then
  docker build -q -t "$image" "$ROOT/tests/fixtures/remote_container" >"$work/build-image.log" 2>&1 \
    || { tail -n 20 "$work/build-image.log"; fail "the image $image did not build"; }
fi

arch="$(docker image inspect --format '{{.Architecture}}' "$image")"
case "$arch" in
  arm64) triple="aarch64-unknown-linux-musl" ;;
  amd64) triple="x86_64-unknown-linux-musl" ;;
  *) fail "the image is $arch; only arm64 and amd64 are built for" ;;
esac

core="${JNV_RC_CORE:-}"
if [ -z "$core" ]; then
  (
    cd "$ROOT/core" || exit 2
    env -u CC -u CXX -u LD -u LDFLAGS -u CFLAGS -u CPPFLAGS -u SDKROOT -u CONDA_BUILD_SYSROOT \
      cargo zigbuild --release --package jupynvim-core --target "$triple"
  ) >"$work/build-core.log" 2>&1 || { tail -n 20 "$work/build-core.log"; fail "the backend did not build for $triple"; }
  core="$ROOT/core/target/$triple/release/jupynvim-core"
fi
[ -x "$core" ] || fail "no backend at $core"

# one key the container takes and one it does not
ssh-keygen -q -t ed25519 -N '' -f "$work/key" || fail "ssh-keygen"
ssh-keygen -q -t ed25519 -N '' -f "$work/key-other" || fail "ssh-keygen"

docker run -d --rm --name "$name" -p 127.0.0.1::22 "$image" >/dev/null || fail "the container did not start"
port="$(docker port "$name" 22/tcp | sed -n '1s/.*://p')"
[ -n "$port" ] || fail "the container has no port"
docker cp "$work/key.pub" "$name:/home/jnv/.ssh/authorized_keys" >/dev/null || fail "docker cp of the key"
docker cp "$core" "$name:/home/jnv/.local/bin/jupynvim-core" >/dev/null || fail "docker cp of the backend"
docker exec -u root "$name" sh -c \
  'chown jnv:jnv /home/jnv/.ssh/authorized_keys /home/jnv/.local/bin/jupynvim-core; chmod 600 /home/jnv/.ssh/authorized_keys; chmod 755 /home/jnv/.local/bin/jupynvim-core' \
  || fail "the key and the backend are not in place"

ssh_real="$(command -v ssh)"
up=0
for _ in $(seq 1 60); do
  if "$ssh_real" -p "$port" -i "$work/key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR \
    -o UserKnownHostsFile="$work/kh" -o StrictHostKeyChecking=accept-new jnv@127.0.0.1 true >/dev/null 2>&1; then
    up=1
    break
  fi
  sleep 0.5
done
[ "$up" = 1 ] || fail "sshd did not answer within 30 s"

export JNV_RC_NAME="$name" JNV_RC_PORT="$port" JNV_RC_KEY="$work/key" JNV_RC_KEY_OTHER="$work/key-other"
export JNV_RC_DIR="$work" JNV_RC_SSH="$ssh_real"
if [ -z "${JUPYNVIM_TEST_CORE:-}" ] && [ -x "$ROOT/core/target/release/jupynvim-core" ]; then
  export JUPYNVIM_TEST_CORE="$ROOT/core/target/release/jupynvim-core"
fi

log="$work/spec.log"
perl -e 'alarm 900; exec { $ARGV[0] } @ARGV or do { print STDERR "exec $ARGV[0]: $!\n"; exit 127 }' \
  nvim --headless -u NONE -c "luafile $ROOT/tests/spec/remote/remote_container_spec.lua" -c 'cquit 3' >"$log" 2>&1
rc=$?
[ -z "${JNV_RC_LOG:-}" ] || cp "$log" "$JNV_RC_LOG"
grep -aoE '(^|\\)FAIL[: ].*' "$log" | sed 's/^\\//' | head -n 40
if [ "$rc" -eq 0 ]; then
  echo "REMOTE CONTAINER: ALL OK ($(grep -ac '^  ok ' "$log") checks)"
  exit 0
fi
echo "---- the last lines of the spec's log"
tail -n 15 "$log"
fail "the spec exited $rc"
