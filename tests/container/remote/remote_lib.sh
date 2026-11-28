# shellcheck shell=bash
# What the container scripts of tests/container/remote/ share (tmux_versions.sh, and the matrix that runs the plugin
# against a real sshd): the Linux builds of the library and the backend, the working tree as a plain folder, and a
# docker image that is built once. Source it after tests/lib/suite/test_env.sh, with ROOT set to the tree's root:
#
#   source "$ROOT/tests/lib/suite/test_env.sh"
#   source "$ROOT/tests/container/remote/remote_lib.sh"
#
# Every function prints its result (a path or an image tag) on stdout, its progress and its errors on stderr, and returns
# 1 when it could not make it. A TRIPLE is an architecture (aarch64, x86_64, arm64 and amd64 too) or a Linux triple of
# one; only the architecture is read, the functions name their own targets.
#
#   rl_lib TRIPLE        libjupynvim.so for <arch>-unknown-linux-gnu (glibc 2.17), built as
#                        tests/container/outputs/image_linux.sh builds it, into core/target/linux-test (git ignores it;
#                        it is kept between runs). The cross toolchain is found in JNV_RUSTUP_CROSS and JNV_ZIG_VENV, else
#                        in env/rustup-cross and env/w2lib-zig-venv of this tree or a parent of it (JNV_ENV: a folder
#                        that holds them); JNV_CROSS_TOOLCHAIN names the rustup toolchain.
#   rl_core TRIPLE       jupynvim-core for <arch>-unknown-linux-musl, as remote_container.sh builds it: cargo zigbuild
#                        --release --package jupynvim-core in core/, the conda compiler variables unset.
#   rl_tree DEST         the working tree in DEST (made when it is not there): the files tests/ci/tree_files.sh lists
#                        (what `git ls-files --cached --others --exclude-standard` lists, and, in a copy of the tree that
#                        has no .git of its own, the .gitignore files alone), copied by tar. No build output, no .git.
#   rl_image NAME DIR [DOCKER BUILD ARGS]
#                        the image jnv-NAME:<hash> built from the Dockerfile in DIR, and the tag on stdout. The hash is
#                        taken over that Dockerfile, tests/ci/provision.sh, tests/ci/environment.yml, tests/lib/outputs/
#                        make_gif.py (the files provision.sh reads) and the build arguments, so an image is built once
#                        and used again for as long as none of them changes. The build context is a folder of its own
#                        that holds DIR and, at their places in the tree, those three files; the Dockerfile copies them
#                        from there (COPY tests/ci/provision.sh and so on).
#   rl_arch IMAGE        aarch64 or x86_64 for a docker image (what `docker image inspect` calls arm64 or amd64).
#
# JNV_RL_LIB and JNV_RL_CORE name a library and a backend that are already built: rl_lib and rl_core print them and
# build nothing. JNV_RL_BUILD_LOG_DIR keeps the build logs (the run's $TMPDIR otherwise, which goes with the run).

_RL_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${ROOT:-$(cd "$_RL_HERE/../../.." && pwd)}"
_rl_log_dir() { printf '%s' "${JNV_RL_BUILD_LOG_DIR:-$TMPDIR}"; }
_rl_err() { echo "remote_lib: $*" >&2; }

# rl_env_dir NAME: a folder of the isolated environments the run prepared: JNV_ENV, or env/ in this tree or a parent of it
rl_env_dir() {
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

# _rl_target TRIPLE LIBC: <arch>-unknown-linux-<libc>
_rl_target() {
  case "$1" in
    aarch64* | arm64*) printf 'aarch64-unknown-linux-%s' "$2" ;;
    x86_64* | amd64*) printf 'x86_64-unknown-linux-%s' "$2" ;;
    *) _rl_err "no Linux target for '$1' (aarch64 and x86_64 are built for)"; return 1 ;;
  esac
}

rl_arch() {
  case "$(docker image inspect --format '{{.Architecture}}' "$1" 2>/dev/null)" in
    arm64) printf aarch64 ;;
    amd64) printf x86_64 ;;
    *) _rl_err "the image $1 is neither arm64 nor amd64 (or is not there)"; return 1 ;;
  esac
}

rl_lib() {
  local target ru venv tg log so
  if [ -n "${JNV_RL_LIB:-}" ]; then
    [ -f "$JNV_RL_LIB" ] || { _rl_err "JNV_RL_LIB names no file: $JNV_RL_LIB"; return 1; }
    printf '%s\n' "$JNV_RL_LIB"
    return 0
  fi
  target="$(_rl_target "$1" gnu)" || return 1
  ru="${JNV_RUSTUP_CROSS:-$(rl_env_dir rustup-cross)}" || ru=""
  venv="${JNV_ZIG_VENV:-$(rl_env_dir w2lib-zig-venv)}" || venv=""
  if [ -z "$ru" ] || [ ! -x "$venv/bin/cargo-zigbuild" ]; then
    _rl_err "no cross toolchain for the library (JNV_RUSTUP_CROSS, JNV_ZIG_VENV), or JNV_RL_LIB"
    return 1
  fi
  tg="$ROOT/core/target/linux-test"
  log="$(_rl_log_dir)/remote_lib_lib_$target.log"
  echo "remote_lib: building libjupynvim for $target (glibc 2.17) into core/target/linux-test" >&2
  (
    cd "$ROOT/core" || exit 2
    env -u CC -u CXX -u LD -u LDFLAGS -u CFLAGS -u CPPFLAGS -u SDKROOT -u CONDA_BUILD_SYSROOT -u ZIG \
      PATH="$venv/bin:$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin" RUSTUP_HOME="$ru" \
      RUSTUP_TOOLCHAIN="${JNV_CROSS_TOOLCHAIN:-1.95.0-aarch64-apple-darwin}" CARGO_TARGET_DIR="$tg" \
      perl -e 'alarm 3000; exec @ARGV' cargo zigbuild --release -p libjupynvim --target "$target.2.17"
  ) > "$log" 2>&1 || { tail -n 15 "$log" >&2; _rl_err "the library did not build for $target ($log)"; return 1; }
  so="$tg/$target/release/libjupynvim.so"
  [ -f "$so" ] || { _rl_err "no libjupynvim.so at $so"; return 1; }
  printf '%s\n' "$so"
}

rl_core() {
  local target log bin
  if [ -n "${JNV_RL_CORE:-}" ]; then
    [ -f "$JNV_RL_CORE" ] || { _rl_err "JNV_RL_CORE names no file: $JNV_RL_CORE"; return 1; }
    printf '%s\n' "$JNV_RL_CORE"
    return 0
  fi
  target="$(_rl_target "$1" musl)" || return 1
  log="$(_rl_log_dir)/remote_lib_core_$target.log"
  echo "remote_lib: building jupynvim-core for $target" >&2
  (
    cd "$ROOT/core" || exit 2
    env -u CC -u CXX -u LD -u LDFLAGS -u CFLAGS -u CPPFLAGS -u SDKROOT -u CONDA_BUILD_SYSROOT \
      perl -e 'alarm 3000; exec @ARGV' cargo zigbuild --release --package jupynvim-core --target "$target"
  ) > "$log" 2>&1 || { tail -n 15 "$log" >&2; _rl_err "the backend did not build for $target ($log)"; return 1; }
  bin="$ROOT/core/target/$target/release/jupynvim-core"
  [ -x "$bin" ] || { _rl_err "no backend at $bin"; return 1; }
  printf '%s\n' "$bin"
}

rl_tree() {
  local dest="$1" list
  mkdir -p "$dest" || return 1
  list="$(mktemp "$TMPDIR/remote_lib_tree.XXXXXX")" || return 1
  bash "$ROOT/tests/ci/tree_files.sh" "$ROOT" > "$list" 2> "$list.err" \
    || { cat "$list.err" >&2; rm -f "$list" "$list.err"; _rl_err "the files of the tree could not be listed"; return 1; }
  [ -s "$list" ] || { rm -f "$list" "$list.err"; _rl_err "the tree lists no file"; return 1; }
  # (COPYFILE_DISABLE: the tar of macOS adds ._ files for extended attributes otherwise)
  if ! (cd "$ROOT" && COPYFILE_DISABLE=1 tar -cf - --null -T "$list") | tar -xf - -C "$dest"; then
    rm -f "$list" "$list.err"
    _rl_err "the tree could not be copied to $dest"
    return 1
  fi
  rm -f "$list" "$list.err"
}

_rl_sha256() { if command -v sha256sum > /dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

rl_image() {
  local name="$1" dir="$2" ctx hash tag log
  shift 2
  [ -f "$dir/Dockerfile" ] || { _rl_err "no Dockerfile in $dir"; return 1; }
  hash="$({ cat "$dir/Dockerfile" "$ROOT/tests/ci/provision.sh" "$ROOT/tests/ci/environment.yml" "$ROOT/tests/lib/outputs/make_gif.py"; printf '%s\n' "$@"; } | _rl_sha256)" || return 1
  tag="jnv-$name:${hash:0:12}"
  if docker image inspect "$tag" > /dev/null 2>&1; then
    echo "remote_lib: the image $tag is there, used again" >&2
    printf '%s\n' "$tag"
    return 0
  fi
  ctx="$(mktemp -d "$TMPDIR/remote_lib_ctx.XXXXXX")" || return 1
  mkdir -p "$ctx/tests/ci" "$ctx/tests/lib/outputs"
  cp -R "$dir/." "$ctx/" \
    && cp "$ROOT/tests/ci/provision.sh" "$ROOT/tests/ci/environment.yml" "$ctx/tests/ci/" \
    && cp "$ROOT/tests/lib/outputs/make_gif.py" "$ctx/tests/lib/outputs/" || { _rl_err "the build context could not be made"; return 1; }
  log="$(_rl_log_dir)/remote_lib_image_$name.log"
  echo "remote_lib: building the image $tag (the network is used for this step only; log $log)" >&2
  if ! perl -e 'alarm 3000; exec @ARGV' docker build -t "$tag" "$@" "$ctx" > "$log" 2>&1; then
    tail -n 25 "$log" >&2
    rm -rf "$ctx"
    _rl_err "the image $tag did not build ($log)"
    return 1
  fi
  rm -rf "$ctx"
  printf '%s\n' "$tag"
}
