#!/usr/bin/env bash
# The image library on Linux, in a container: the questions it asks fontconfig (`fc-match`) when an SVG with text is
# drawn, inside Neovim 0.11.5 for Linux with the real library. On macOS that is Neovim for Linux arm64 and the library
# cross-built for aarch64-unknown-linux-gnu (glibc 2.17); on a Linux machine (the CI's Ubuntu job) it is this machine's
# own: its Neovim 0.11.5 and the library the suite built (cargo build --release), in an image of its processor:
#   a  the machine has /usr/bin/fc-match and LD_LIBRARY_PATH is set: it is asked 7 times, never with the variable
#      (an environment's own libfontconfig would answer otherwise)
#   b  another fc-match is first on PATH beside it: that one is not asked at all
#   c  the machine has none and one is first on PATH: it is asked 7 times, and keeps the variable
#   d  there is none anywhere: nothing is asked and the drawing still comes (the fixed lists decide)
#   e  no child process of the editor is left in any of the four
# The programs in the container are stand-ins that record what they are asked (tests/lib/outputs/image_fc_ask.sh), so
# no fontconfig is needed in the image. It runs `--network none --pull never` on an image the host already has (Debian or Ubuntu, below).
#
# What it needs on the host, each found in $JNV_ENV or the folder env/ of a parent of this tree, else the case prints one
# SKIP line and the section passes with it (tests/ci/check_log.py fails a CI run on any SKIP line but the macOS job's
# "no docker", which GitHub's macOS runners cannot help):
#   docker, with the image IMAGE names by its digest (JNV_LINUX_IMAGE names another): on macOS debian:bookworm-slim for
#     arm64 (the cross-built library needs glibc 2.17 alone); on Linux ubuntu:24.04 for this machine's processor, the
#     release of the CI's runner, where the library the suite built there loads (it needs that glibc, 2.39, which
#     bookworm's 2.36 is not); tests/ci/provision.sh pulls it on the CI's Linux job;
#   on macOS, a Neovim 0.11.5 for Linux arm64 unpacked (JNV_NVIM_LINUX_ARM64 names its nvim-linux-arm64 folder, else
#     env/nvim-linux-arm64-0.11.5/nvim-linux-arm64), and the cross toolchain of the release build (RUSTUP_HOME with the
#     aarch64-unknown-linux-gnu standard library, cargo-zigbuild and zig in a venv: JNV_RUSTUP_CROSS and JNV_ZIG_VENV,
#     else env/rustup-cross and env/w2lib-zig-venv); the library is built into core/target/linux-test (ignored by
#     git, kept between runs);
#   on Linux, a Neovim 0.11.5 (JNV_NVIM_0115 names the folder of its nvim, as for the screen tests) and
#     core/target/release/libjupynvim.so.
#
#   bash tests/container/outputs/image_linux.sh
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
source "$ROOT/tests/lib/suite/test_env.sh" || exit 2
FAILS=0
fail() { echo "FAIL image_linux: $1" >&2; FAILS=$((FAILS + 1)); }
skip() { echo "SKIP image_linux: $1"; exit 0; }

# env_dir NAME: a folder of the isolated environments the run prepared: JNV_ENV, or env/ in a parent of the tree
env_dir() {
  local p d
  if [ -n "${JNV_ENV:-}" ] && [ -e "$JNV_ENV/$1" ]; then printf '%s' "$JNV_ENV/$1"; return 0; fi
  p="$ROOT"
  while [ "$p" != "/" ] && [ -n "$p" ]; do
    d="$p/env/$1"
    if [ -e "$d" ]; then printf '%s' "$d"; return 0; fi
    p="$(dirname "$p")"
  done
  return 1
}

command -v docker > /dev/null 2>&1 || skip "no docker"
docker info > /dev/null 2>&1 || skip "docker does not answer"
if [ "$(uname -s)" = Linux ]; then
  IMAGE="${JNV_LINUX_IMAGE:-ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b}"
else
  IMAGE="${JNV_LINUX_IMAGE:-debian:bookworm-slim@sha256:734a72b3d6142a71993b4bc580ca01d8ca687f77a2c422d96a961d3376b179bc}"
fi
docker image inspect "$IMAGE" > /dev/null 2>&1 || skip "the image $IMAGE is not on this machine (docker pull $IMAGE)"
ARCH=arm64
if [ "$(uname -s)" = Linux ]; then
  case "$(uname -m)" in
    x86_64) ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) skip "no image for $(uname -m)" ;;
  esac
fi
[ "$(docker image inspect "$IMAGE" --format '{{.Architecture}}')" = "$ARCH" ] || skip "the image $IMAGE is not $ARCH"
if [ "$(uname -s)" = Linux ]; then
  NV="${JNV_NVIM_0115:+${JNV_NVIM_0115%/*}}"
  [ -n "$NV" ] && [ -x "$NV/bin/nvim" ] || skip "no Neovim 0.11.5 (JNV_NVIM_0115 names its folder)"
  SO="$ROOT/core/target/release"
  [ -f "$SO/libjupynvim.so" ] || skip "build core first (cargo build --release)"
  echo "the library of this Linux machine: $SO/libjupynvim.so, Neovim 0.11.5 from $NV"
else
  NV="${JNV_NVIM_LINUX_ARM64:-$(env_dir nvim-linux-arm64-0.11.5/nvim-linux-arm64)}" || NV=""
  [ -n "$NV" ] && [ -x "$NV/bin/nvim" ] || skip "no Neovim 0.11.5 for Linux arm64 (JNV_NVIM_LINUX_ARM64)"
  RU="${JNV_RUSTUP_CROSS:-$(env_dir rustup-cross)}" || RU=""
  VENV="${JNV_ZIG_VENV:-$(env_dir w2lib-zig-venv)}" || VENV=""
  [ -n "$RU" ] && [ -n "$VENV" ] && [ -x "$VENV/bin/cargo-zigbuild" ] || skip "no cross toolchain (JNV_RUSTUP_CROSS, JNV_ZIG_VENV)"

  TARGET=aarch64-unknown-linux-gnu
  TG="$ROOT/core/target/linux-test"
  LOG="$TMPDIR/image_linux_build.log"
  echo "building libjupynvim for $TARGET (glibc 2.17) into core/target/linux-test"
  (
    cd "$ROOT/core" || exit 2
    env -u CC -u CXX -u LD -u LDFLAGS -u CFLAGS -u CPPFLAGS -u SDKROOT -u CONDA_BUILD_SYSROOT -u ZIG \
      PATH="$VENV/bin:$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin" RUSTUP_HOME="$RU" \
      RUSTUP_TOOLCHAIN="${JNV_CROSS_TOOLCHAIN:-1.95.0-aarch64-apple-darwin}" CARGO_TARGET_DIR="$TG" \
      perl -e 'alarm 3000; exec @ARGV' cargo zigbuild --release -p libjupynvim --target "$TARGET.2.17"
  ) > "$LOG" 2>&1 || { tail -n 15 "$LOG" >&2; fail "the library did not build for $TARGET ($LOG)"; echo "image linux: $FAILS FAILED"; exit 1; }
  SO="$TG/$TARGET/release"
  [ -f "$SO/libjupynvim.so" ] || { fail "no libjupynvim.so in $SO"; echo "image linux: $FAILS FAILED"; exit 1; }
fi

NAME="jnv-image-linux-$$"
jnv_on_exit "docker rm -f $NAME > /dev/null 2>&1 || true"
OUT="$TMPDIR/image_linux.out"
perl -e 'alarm 240; exec @ARGV' docker run --rm --network none --pull never --memory 2g --platform "linux/$ARCH" --name "$NAME" --tmpfs /jnvtmp:rw,exec -e TMPDIR=/jnvtmp \
  -v "$ROOT/lua:/r/lua:ro" -v "$ROOT/core/Cargo.toml:/r/core/Cargo.toml:ro" -v "$SO:/so:ro" -v "$ROOT/tests/lib/outputs:/l:ro" -v "$NV:/n:ro" \
  "$IMAGE" sh /l/image_fc_ask.sh > "$OUT" 2>&1
rc=$?
cat "$OUT" | cut -c1-240
[ "$rc" -eq 0 ] || fail "the container ended with status $rc"

# fact NAME KEY: the number after KEY in the line `FACT NAME ...`
fact() { sed -n "s/^FACT $1 .*$2=\([0-9][0-9]*\).*/\1/p" "$OUT" | head -n 1; }
want() { # want WHAT NAME KEY VALUE
  local got
  got="$(fact "$2" "$3")"
  if [ "$got" = "$4" ]; then echo "ok image_linux $1: $3=$got"; else fail "$1: $3 is '${got:-missing}', $4 expected"; fi
}
want "a: the machine's fc-match is asked seven times" a calls 7
want "a: and never with the library path set" a keeping 0
want "b: the machine's is asked beside one on PATH" b machine 7
want "b: the one on PATH is not asked" b path 0
want "c: with none of the machine's, the one on PATH is asked seven times" c calls 7
want "c: and keeps the library path set (no program of the machine to hold it back)" c keeping 7
want "d: with none anywhere, nothing is asked" d calls 0
for s in a b c d; do
  if grep -q "^$s: took .* ok true" "$OUT"; then echo "ok image_linux $s: the SVG with text is drawn"; else fail "$s: the SVG with text was not drawn ($(grep "^$s: " "$OUT" | grep -v status | head -n 2 | tr '\n' ' '))"; fi
  if grep -q "^$s: children: \[\]" "$OUT"; then echo "ok image_linux $s: no child process is left"; else fail "$s: a child process is left ($(grep "^$s: children" "$OUT"))"; fi
done
if [ -z "$(docker ps -aq --filter "name=$NAME")" ]; then echo "ok image_linux: the container is gone"; else fail "the container $NAME is still there"; fi
if [ "$FAILS" -eq 0 ]; then echo "image linux: ALL OK"; else echo "image linux: $FAILS FAILED"; fi
exit $((FAILS > 0))
