#!/usr/bin/env bash
# Everything the suite needs that a clean runner does not have, in one dir that
# actions/cache keeps ($JNV_CI_CACHE, default ~/.cache/jupynvim-ci): the kernel
# env (python and its packages, tmux), the tools env (node, of which only the
# one command is linked into tools-bin), Neovim, the Neovim 0.11.5 the screen
# tests' oldest-supported cases run (JNV_NVIM_0115), the python treesitter
# parser, and the language servers' env of tests/lib/lsp/provision.sh in lsp/
# (JUPYNVIM_TEST_LSP_ENV), with the uv and the Julia it is made with. Nothing
# is installed outside it but these, which are the system's, and only on a
# runner (GITHUB_ACTIONS=true; elsewhere what is missing is said and nothing of
# the system is changed): the system packages (WebKitGTK and an X server for the
# web sections among them) and R on Linux (R from Posit's build for Ubuntu
# 24.04, in /opt/R), R on macOS (CRAN's installer, in /Library/Frameworks), and
# Linux's limit on user namespaces lifted for WebKit's sandbox; and on any Linux
# with docker the Ubuntu image of tests/container/outputs/image_linux.sh in
# docker's own store.
# Every download is pinned to a version and a SHA-256, the image to its digest.
# An env made for this very spec is reused and nothing is fetched into it; the
# language servers' env keeps a stamp of its own (its script and fixtures).
set -euo pipefail
ROOT="$(CDPATH='' cd "$(dirname "$0")/../.." && pwd)"
C="${JNV_CI_CACHE:-$HOME/.cache/jupynvim-ci}"
MM_VERSION=2.5.0-1
NVIM_VERSION=v0.12.6
# the oldest Neovim the plugin supports
NVIM_OLD_VERSION=v0.11.5
TS_PY_VERSION=0.25.0
TS_PY_SHA=4609a3665a620e117acf795ff01b9e965880f81745f287a16336f4ca86cf270c
# node (tests/spec/markdown/mathgrammar_spec.sh) gets an env of its own, and only
# that command reaches the suite's PATH: a tools env's own commands (a fontconfig
# among them) would answer tests/lib/vkitty/fonts.py in place of the system's.
# The stream screens make their GIFs with tests/lib/outputs/make_gif.py (Pillow,
# in the kernel env).
TOOLS="nodejs=26.10.0"
# The language servers' env: uv makes its Python envs, Julia runs
# LanguageServer.jl and R the R languageserver; the versions the real-server
# matrix was measured with (tests/lib/lsp/provision.sh: Julia 1.12, R 4.5).
UV_VERSION=0.11.12
JULIA_VERSION=1.12.1
R_VERSION=4.5.1
# Julia's package caches (LanguageServer.jl, the kernel's project) are machine code. Built for the CPU of the machine
# that made them (Julia's default, -C native) they are rejected on a runner with another CPU, and every start of the
# server compiles them again, for minutes, under the spec that started it. They are built instead for JL_CPU
# (JULIA_CPU_TARGET), set below for each machine: Julia's generic target, which every CPU of the arch loads (what
# Julia's pkgimg docs give for a cache shared by different CPUs), and on Linux one more target that clones every
# function for the CPUs of today's machines (the second target of the official x86_64 binaries, as Julia 1.12's sysimg
# docs give it; Neoverse N1 on ARM). A target costs memory: JuliaWorkspaces, the largest of LanguageServer.jl's
# packages, took 3.9 GB to build on Linux for this CPU or for generic, 5.6 GB for two targets and 6.8 GB for three (too
# close to the 7 GB of tests/ci/container.sh's containers for Julia's list of three for x86_64), and in such a
# container Julia's list for Linux on ARM (six) was killed at 7.1 GB; on a Mac it took 4.1 GB for one target and 6.3 GB
# for two (generic and the M1), over what a macOS runner's 7 GB leave, so macOS builds generic alone (Base's own code,
# in Julia's sysimage, keeps its targets for every CPU). A run loads its caches with no compile and needs no
# JULIA_CPU_TARGET of its own (the check at the end of this script).
# The image tests/container/outputs/image_linux.sh runs in on a Linux machine
# (its IMAGE names the same digest, a multi-arch index: docker pulls this
# machine's platform): the runner's own Ubuntu, whose glibc the library the
# suite builds here needs.
LINUX_IMAGE=ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b
# fd: the pinned LazyVim fixture's plugins ask for it on a Python file (venv-selector: "Cannot find any fd
# binary on your system", then a hit-enter prompt that held the fast-open screen's opens for 10 s on the
# macOS runner); the published SHA-256 of each release asset
FD_VERSION=10.5.2
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    MM=micromamba-linux-64
    MM_SHA=dd9899873602972ae3b9ec02fc11b2fb1ab51f5eab5eacdf23ef385313f22491
    NV=nvim-linux-x86_64
    NV_SHA=474430d53e6264f6d6dd18db42d6dc9df3a1b56ca9e88a325bbf860e1a811d87
    NV_OLD_SHA=b2f91117be5b5ea39edd7297156dc2a4a8df4add6c95a90809a8df19e7ab6f52
    JL=linux/x64 JLF=linux-x86_64
    JL_SHA=7d2add9ee74ee2f12b5c268bc194794cc52ea440f8687fbab29db6afefbf69b7
    UVA=uv-x86_64-unknown-linux-gnu
    UV_SHA=9acdecddacba550ee616c02bb4616d894352022550c5977524556fd5077ce1d4
    RP="r-${R_VERSION}_1_amd64.deb"
    R_SHA=899c1b7e1875e4e46f0006f212772c6f9f1e4328fefd48eec2705fbabbb2b7f3
    JL_CPU='generic;sandybridge,-xsaveopt,clone_all'
    FDA=fd-v${FD_VERSION}-x86_64-unknown-linux-gnu
    FD_SHA=985e24041e9ef6e9a38e9e088743405dde23d7220aa96740f091862167d9ff28 ;;
  Linux-aarch64)
    MM=micromamba-linux-aarch64
    MM_SHA=534dd24fb57a8b72a79b883d69b959d7f1c7958be9918be9ddd907a0ffdfdf0e
    NV=nvim-linux-arm64
    NV_SHA=8f1f64a0bdb97247034038c3823c6cbad5bdf9ecd5751b85494b71c3ee04c815
    NV_OLD_SHA=ea4f9a31b11cc1477ff014aebb7b207684e7280f94ffa97abdab6cacd9b98519
    JL=linux/aarch64 JLF=linux-aarch64
    JL_SHA=2e3d6ca07e251721fa3e0cd3460fc240e60f2a9bd97bae0ea2144f586da19297
    UVA=uv-aarch64-unknown-linux-gnu
    UV_SHA=d6e3e5183e71bbd40400da3d2913743cefb98835d8312a5e7908c33865597515
    RP="r-${R_VERSION}_1_arm64.deb"
    R_SHA=1e9ce86480a8cdc0d9e2ceb481383984af0b1d84b905e807975b27ff7c1a3fb1
    JL_CPU='generic;neoverse-n1,clone_all'
    FDA=fd-v${FD_VERSION}-aarch64-unknown-linux-gnu
    FD_SHA=4b144f38bd7352cd4c95020b58e8e575476e60edcdf1dc5e0733e3d01efba6dd ;;
  Darwin-arm64)
    MM=micromamba-osx-arm64
    MM_SHA=1fb48de51d18d07b224ea2bf8d6b3b2e3262512affbcb7e8c0e3fe64b46f3e76
    NV=nvim-macos-arm64
    NV_SHA=1dbd148222b051ba6c307c4d17a318ed083df018a4f6a5a0ce46955ffc9ab87b
    NV_OLD_SHA=79143d3b408f7034f90b7cf59af2276de09ef8a4c2f1a28e4c99581b249d3107
    JL=mac/aarch64 JLF=macaarch64
    JL_SHA=cc65620b71a725380e59d0e31dc0b4140f30229b70a4b8eec8e32c222bc54fc1
    UVA=uv-aarch64-apple-darwin
    UV_SHA=bb7c6ef869ec00cd1452f4884acf23d00b153c356ba9197ae99a1bc1ceadb7f3
    RP="R-${R_VERSION}-arm64.pkg"
    R_SHA=38a0035f72e12711748107075b842e01639f4aef027f045a492d83ab1a66d690
    JL_CPU='generic'
    FDA=fd-v${FD_VERSION}-aarch64-apple-darwin
    FD_SHA=81bf98a16d3d7230e4a9123fcede243d71ea31a577113476ed43f1cdf4773162 ;;
  *) echo "provision: no pinned tools for $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac
# where each system's R lives
if [ "$(uname -s)" = Linux ]; then
  R_URL="https://cdn.posit.co/r/ubuntu-2404/pkgs/$RP"
  R_BIN="/opt/R/$R_VERSION/bin"
else
  R_URL="https://cran.r-project.org/bin/macosx/big-sur-arm64/base/$RP"
  R_BIN="/Library/Frameworks/R.framework/Versions/${R_VERSION%.*}-arm64/Resources/bin"
fi

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
# r_is R: that R runs and is R $R_VERSION
r_is() {
  local v
  v="$("$1" --version 2>/dev/null)" || return 1
  case "$v" in "R version $R_VERSION "*) return 0 ;; esac
  return 1
}

# fetch URL SHA FILE: download, then refuse anything but the pinned bytes
fetch() {
  curl -fsSL --retry 5 --retry-all-errors -o "$3" "$1"
  [ "$(sha256 "$3")" = "$2" ] || { echo "provision: $1 is not the pinned file" >&2; exit 1; }
}

mkdir -p "$C"
# Linux system packages: tests/lib/vkitty draws with fontconfig's DejaVu Sans
# Mono, Noto Sans CJK SC and Noto Color Emoji (macOS has its own fonts).
# tests/spec/remote/deploy_real_ssh_spec.sh runs a real sshd and the release
# signing specs a real ssh-keygen (macOS has its own). The isolation spec puts a
# recording lsof in front of the real one (macOS reads open files through it,
# Linux through /proc, and a Linux run has it too, so that wrapper finds it;
# macOS has /usr/sbin/lsof). R goes in with them when it is not there (the deb
# is checked before apt-get sees it; apt-get brings what it depends on), and so
# do the libraries the R packages of the language servers' env load that R does
# not bring: libxml2 (xml2) and libuv (fs).
LINUX_PACKAGES="fontconfig fonts-dejavu-core fonts-noto-cjk fonts-noto-color-emoji openssh-client openssh-server lsof"
R_SYSTEM_PACKAGES="libxml2 libuv1t64"
# The web sections' engines on Linux are fake, WebKitGTK and Chrome
# (core/web/tests/support/fixtures.rs; the runner has Google Chrome). WebKitGTK
# needs its library, an X display (tests/ci/run_suite.sh runs the suite under
# xvfb-run -a: xvfb and xauth), its sandbox (bubblewrap) and Mesa's EGL and GL
# drivers, which --no-install-recommends leaves out.
WEB_PACKAGES="libwebkit2gtk-4.1-0 xvfb xauth bubblewrap libegl-mesa0 libgl1-mesa-dri"
# A runner (GITHUB_ACTIONS=true: GitHub's, or tests/ci/container.sh's container)
# is changed to fit: the packages and R installed, the user namespace limit
# lifted. Any other machine (a developer's own) is never changed: what it lacks
# is said, and what needs it is left out (with no R the language servers' env is
# made without its R part). A CI run that lacks anything fails below.
RUNNER=""
[ "${GITHUB_ACTIONS:-}" = true ] && RUNNER=1
HAVE_R=1
if [ "$(uname -s)" = Linux ]; then
  r_missing=""
  dpkg -s "r-$R_VERSION" >/dev/null 2>&1 || r_missing=1
  pk_missing=""
  # shellcheck disable=SC2086
  for pk in $WEB_PACKAGES $R_SYSTEM_PACKAGES $LINUX_PACKAGES; do
    dpkg -s "$pk" >/dev/null 2>&1 || pk_missing="$pk_missing $pk"
  done
  userns="$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)"
  if [ -n "$RUNNER" ]; then
    r_deb=""
    if [ -n "$r_missing" ]; then
      fetch "$R_URL" "$R_SHA" "$C/$RP"
      r_deb="$C/$RP"
    fi
    if [ -n "$r_deb" ] || [ -n "$pk_missing" ]; then
      sudo apt-get update -qq
      # shellcheck disable=SC2086
      sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends ${r_deb:+"$r_deb"} $WEB_PACKAGES $R_SYSTEM_PACKAGES $LINUX_PACKAGES
      rm -f "$C/$RP"
    fi
    # WebKit's sandbox makes a user namespace, which Ubuntu 23.10 and later let
    # only programs with an AppArmor profile make: lifted here, as
    # .github/workflows/web-engine.yml lifts it. A kernel without the setting
    # (Docker Desktop's) is left as it is; a container on a host that has it
    # cannot lift it, and says so.
    if [ "$userns" != 0 ]; then
      sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 \
        || { echo "provision: kernel.apparmor_restrict_unprivileged_userns is 1 and cannot be lifted here (in a container, lift it on the host), so WebKit's sandbox cannot start" >&2; exit 1; }
    fi
  else
    if [ -n "$r_missing" ]; then
      HAVE_R=""
      echo "provision: R $R_VERSION is not installed here (Posit's r-$R_VERSION, $R_URL), so the language servers' env is made without its R part; a runner installs it"
    fi
    if [ -n "$pk_missing" ]; then
      echo "provision: not installed here:$pk_missing (sudo apt-get install$pk_missing); a runner installs them, and the tests that need them fail or skip without"
    fi
    if [ "$userns" != 0 ]; then
      echo "provision: kernel.apparmor_restrict_unprivileged_userns is $userns, so WebKit's sandbox cannot start (sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0); a runner lifts it"
    fi
  fi
  # docker's store is no part of the cache, so the image is pulled on every
  # run. A machine with no docker (tests/ci/container.sh's container) has the
  # image_linux SKIP instead, which fails the log check on Linux.
  if command -v docker >/dev/null 2>&1; then
    # (three tries, as curl's --retry gives the downloads)
    for try in 1 2 3; do
      if docker pull -q "$LINUX_IMAGE" >/dev/null; then break; fi
      [ "$try" != 3 ] || { echo "provision: docker cannot pull $LINUX_IMAGE" >&2; exit 1; }
      sleep 10
    done
  else
    echo "provision: no docker here, so tests/container/outputs/image_linux.sh will skip and tests/ci/check_log.py fail the run"
  fi
elif ! r_is "$R_BIN/R"; then
  # A Mac's own R is never replaced: only a runner gets CRAN's installer.
  if [ -n "$RUNNER" ]; then
    fetch "$R_URL" "$R_SHA" "$C/$RP"
    sudo installer -pkg "$C/$RP" -target /
    rm -f "$C/$RP"
  else
    HAVE_R=""
    echo "provision: R $R_VERSION is not in $R_BIN (CRAN's $RP, $R_URL), so the language servers' env is made without its R part; a runner installs it"
  fi
fi

stamp="$(cat "$ROOT/tests/ci/environment.yml" "$ROOT/tests/ci/provision.sh" | { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; } | cut -d' ' -f1)"
if [ "$(cat "$C/ready" 2>/dev/null || true)" = "$stamp" ]; then
  echo "provision: kernel env reused ($stamp), nothing downloaded"
else
  echo "provision: making the kernel env ($stamp)"
  # (the language servers' env too: it was made with this script's uv, Julia and R)
  rm -rf "$C/env" "$C/tools" "$C/tools-bin" "$C/nvim" "$C/nvim-0.11.5" "$C/julia" "$C/uv" "$C/lsp" "$C/site" "$C/micromamba" "$C/ready"
  fetch "https://github.com/mamba-org/micromamba-releases/releases/download/$MM_VERSION/$MM" "$MM_SHA" "$C/micromamba"
  chmod +x "$C/micromamba"
  # A copy: micromamba writes a temporary file next to the spec it reads.
  cp "$ROOT/tests/ci/environment.yml" "$C/environment.yml"
  MAMBA_ROOT_PREFIX="$C/mamba" "$C/micromamba" create -y -q -p "$C/env" -f "$C/environment.yml"
  # shellcheck disable=SC2086
  MAMBA_ROOT_PREFIX="$C/mamba" "$C/micromamba" create -y -q -p "$C/tools" -c conda-forge --override-channels $TOOLS
  mkdir -p "$C/tools-bin"
  ln -s ../tools/bin/node "$C/tools-bin/"
  rm -rf "$C/mamba" "$C/environment.yml"

  fetch "https://github.com/neovim/neovim/releases/download/$NVIM_VERSION/$NV.tar.gz" "$NV_SHA" "$C/nvim.tar.gz"
  mkdir -p "$C/nvim"
  tar -xzf "$C/nvim.tar.gz" --strip-components=1 -C "$C/nvim"
  rm -f "$C/nvim.tar.gz"
  fetch "https://github.com/neovim/neovim/releases/download/$NVIM_OLD_VERSION/$NV.tar.gz" "$NV_OLD_SHA" "$C/nvim-old.tar.gz"
  mkdir -p "$C/nvim-0.11.5"
  tar -xzf "$C/nvim-old.tar.gz" --strip-components=1 -C "$C/nvim-0.11.5"
  rm -f "$C/nvim-old.tar.gz"
  fetch "https://github.com/sharkdp/fd/releases/download/v$FD_VERSION/$FDA.tar.gz" "$FD_SHA" "$C/fd.tar.gz"
  mkdir -p "$C/fd-unpack"
  tar -xzf "$C/fd.tar.gz" --strip-components=1 -C "$C/fd-unpack"
  mv "$C/fd-unpack/fd" "$C/tools-bin/fd"
  rm -rf "$C/fd-unpack" "$C/fd.tar.gz"

  fetch "https://github.com/tree-sitter/tree-sitter-python/archive/refs/tags/v$TS_PY_VERSION.tar.gz" "$TS_PY_SHA" "$C/ts.tar.gz"
  mkdir -p "$C/ts" "$C/site/parser" "$C/site/queries/python"
  tar -xzf "$C/ts.tar.gz" --strip-components=1 -C "$C/ts"
  cc -shared -fPIC -O2 -I "$C/ts/src" "$C/ts/src/parser.c" "$C/ts/src/scanner.c" -o "$C/site/parser/python.so"
  cp "$C/ts/queries/highlights.scm" "$C/site/queries/python/highlights.scm"
  rm -rf "$C/ts" "$C/ts.tar.gz"

  fetch "https://julialang-s3.julialang.org/bin/$JL/${JULIA_VERSION%.*}/julia-$JULIA_VERSION-$JLF.tar.gz" "$JL_SHA" "$C/julia.tar.gz"
  mkdir -p "$C/julia"
  tar -xzf "$C/julia.tar.gz" --strip-components=1 -C "$C/julia"
  rm -f "$C/julia.tar.gz"
  fetch "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/$UVA.tar.gz" "$UV_SHA" "$C/uv.tar.gz"
  mkdir -p "$C/uv"
  tar -xzf "$C/uv.tar.gz" --strip-components=1 -C "$C/uv"
  rm -f "$C/uv.tar.gz"
fi

# The language servers' env, made or checked by its own script: with its stamp
# in place it does nothing. Its tools come first on its PATH (uv's own Pythons
# only, so no Python of the machine decides what its envs are), and the kernel
# env's python3 runs its helpers (a clean image has none of its own).
# (with no R, its parts but R's: such a run writes no stamp of its own)
# (Julia's package caches for JL_CPU, every CPU of the arch, not this machine's alone)
only=()
[ -n "$HAVE_R" ] || only=(env "JNV_PROV_ONLY=py julia plugins")
PATH="$C/julia/bin:$C/uv:$R_BIN:$C/env/bin:$PATH" UV_PYTHON_PREFERENCE=only-managed JULIA_CPU_TARGET="$JL_CPU" \
  "${only[@]+"${only[@]}"}" bash "$ROOT/tests/lib/lsp/provision.sh" "$C/lsp"

# What the suite never reads goes before the cache is saved (the step that
# needs one makes it again): micromamba (it made the envs), npm (only node is
# linked), Julia's docs and tests, and of the language servers' env its uv
# cache, the home, cache and scratch folders its script's runs used, and the
# CRAN tarball in that cache.
rm -rf "$C/micromamba" "$C/tools/lib/node_modules" "$C/julia/share/doc" "$C/julia/share/julia/test" \
  "$C/lsp/uv-cache" "$C/lsp/home" "$C/lsp/cache" "$C/lsp/tmp"

# Reused or new, what the suite needs is checked here, so a broken env fails
# this step and not a section far into the run, and is never saved.
"$C/env/bin/python" -c '
import importlib.metadata as m, sys
import ipykernel, jupyter_client, ipywidgets, tqdm, numpy, matplotlib, msgpack, zmq, fontTools
from PIL import features
assert features.check("raqm"), "Pillow has no raqm"
assert int(m.version("ipywidgets").split(".")[0]) >= 8
print("provision: python", sys.version.split()[0], "ipykernel", ipykernel.__version__, "jupyter_client", jupyter_client.__version__, "ipywidgets", ipywidgets.__version__, "tqdm", tqdm.__version__)'
"$C/nvim/bin/nvim" --version | head -n 1
fd_version="$("$C/tools-bin/fd" --version)"
[ "$fd_version" = "fd $FD_VERSION" ] || { echo "provision: $C/tools-bin/fd is $fd_version, not fd $FD_VERSION" >&2; exit 1; }
printf 'provision: %s\n' "$fd_version"
old="$("$C/nvim-0.11.5/bin/nvim" --version)"
old="${old%%$'\n'*}"
[ "$old" = "NVIM $NVIM_OLD_VERSION" ] || { echo "provision: $C/nvim-0.11.5 is $old, not NVIM $NVIM_OLD_VERSION" >&2; exit 1; }
printf 'provision: the oldest supported Neovim, %s\n' "$old"
compgen -G "$C/env/conda-meta/tmux-3.5a-*.json" >/dev/null || { echo "provision: the env has no tmux 3.5a" >&2; exit 1; }
node_version="$("$C/tools-bin/node" --version)"
printf 'provision: node %s\n' "$node_version"
# the GIFs of the stream screens: the kernel env's Pillow writes one
"$C/env/bin/python" -I "$ROOT/tests/lib/outputs/make_gif.py" "$C/probe.gif" 8 8 2 8 \
  || { echo "provision: tests/lib/outputs/make_gif.py cannot write a GIF with the kernel env" >&2; exit 1; }
rm -f "$C/probe.gif"
# The language servers: every one the specs run is there (the test of each is
# tests/lib/lsp/servers.lua's own), on the Julia and the R pinned above.
# (A machine with no R, never a runner, was told above that the R servers are left out.)
if [ -n "$HAVE_R" ]; then
  [ -s "$C/lsp/ready" ] || { echo "provision: $C/lsp has no ready stamp" >&2; exit 1; }
fi
for want in "julia $JULIA_VERSION" ${HAVE_R:+"R $R_VERSION"}; do
  grep -qx "$want" "$C/lsp/versions.txt" \
    || { echo "provision: the language servers' env was not made with $want ($C/lsp/versions.txt)" >&2; exit 1; }
done
JNV_ROOT="$ROOT" JNV_LSP="$C/lsp" JNV_LSP_R="$HAVE_R" PATH="$C/julia/bin:$PATH" "$C/nvim/bin/nvim" --clean --headless --cmd 'lua
  local S = dofile(vim.env.JNV_ROOT .. "/tests/lib/lsp/servers.lua")
  local have, miss = S.available(vim.env.JNV_LSP), {}
  for _, n in ipairs(vim.list_extend(vim.deepcopy(S.names), { "r_language_server_0318" })) do
    if not have[n] and (vim.env.JNV_LSP_R ~= "" or not n:find("^r_language_server")) then miss[#miss + 1] = n end
  end
  if vim.fn.filereadable(vim.env.JNV_LSP .. "/plugins/ready") ~= 1 then miss[#miss + 1] = "the editor plugins" end
  if #miss > 0 then io.stderr:write("provision: the language servers env lacks " .. table.concat(miss, ", ") .. "\n") vim.cmd("cquit 1") end
  io.stdout:write("provision: language servers " .. table.concat(S.names, " ") .. " r_language_server_0318\n")
  vim.cmd("qa!")'
"$C/julia/bin/julia" --version
# Julia's package caches load on this machine's CPU with nothing to compile, reused (made on another runner) or new:
# LanguageServer.jl as tests/lib/lsp/servers.lua starts it and the kernel's project, each in a fresh process whose
# depot of its own comes first, as in a run, with no JULIA_CPU_TARGET (a run has none). A cache Julia would reject
# here (built for another CPU) fails the step before it compiles anything, and nothing is marked ready.
# (a folder of its own under TMPDIR, or under the cache dir when TMPDIR is empty or unset, as a runner leaves it; it
# goes before this step ends, and a step that does not end green saves no cache)
[ -n "${TMPDIR:-}" ] || TMPDIR="$C"
jl_load="$(mktemp -d "$TMPDIR/jnv-julia-load.XXXXXX")"
for jl_what in "ls LanguageServer" "kernelproj JnvKernelOnly"; do
  env -u JULIA_CPU_TARGET -u JULIA_PROJECT -u JULIA_LOAD_PATH JULIA_DEPOT_PATH="$jl_load/depot:$C/lsp/julia/depot" \
    JULIA_PKG_OFFLINE=true JULIA_PKG_PRECOMPILE_AUTO=0 HOME="$jl_load" \
    "$C/julia/bin/julia" --startup-file=no --history-file=no -e '
    pushfirst!(LOAD_PATH, ARGS[1])
    pkg = Base.identify_package(ARGS[2])
    if pkg === nothing || !Base.isprecompiled(pkg)
        println(stderr, "provision: ", ARGS[2], " has no cache in ", ARGS[1], " that Julia loads on this CPU (",
                Base.current_image_targets()[1].name, "): every run would compile it again")
        exit(1)
    end
    Base.require(Main, Symbol(ARGS[2]))
    println("provision: Julia loads ", ARGS[2], " from its cache with nothing to compile")' \
    "$C/lsp/julia/${jl_what% *}" "${jl_what#* }" || { rm -rf "$jl_load"; exit 1; }
done
if [ -n "$(find "$jl_load/depot/compiled" -name '*.ji' 2>/dev/null)" ]; then
  echo "provision: loading the language servers' Julia packages compiled caches anew: $(find "$jl_load/depot/compiled" -name '*.ji' | head -n 3 | tr '\n' ' ')" >&2
  rm -rf "$jl_load"
  exit 1
fi
rm -rf "$jl_load"
"$C/uv/uv" --version
# (on macOS the suite finds R by name, through the links CRAN's installer makes)
if [ "$(uname -s)" = Darwin ] && [ -n "$RUNNER" ]; then
  r_is R || { echo "provision: the R on PATH is not R $R_VERSION" >&2; exit 1; }
fi
if [ "$(uname -s)" = Linux ] && command -v docker >/dev/null 2>&1; then
  arch="$(docker image inspect "$LINUX_IMAGE" --format '{{.Architecture}}')" \
    || { echo "provision: docker has no $LINUX_IMAGE" >&2; exit 1; }
  printf 'provision: %s (%s)\n' "$LINUX_IMAGE" "$arch"
fi
cargo --version
# Marked ready only once it passed, so a broken env is never reused.
printf '%s\n' "$stamp" > "$C/ready"
