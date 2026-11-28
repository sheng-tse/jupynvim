#!/usr/bin/env bash
# Everything the suite needs that a clean runner does not have, in one dir that
# actions/cache keeps ($JNV_CI_CACHE, default ~/.cache/jupynvim-ci): the kernel
# env (python and its packages, tmux), the tools env (node, of which only the
# one command is linked into tools-bin), Neovim and the python
# treesitter parser. Nothing is installed outside it but the system packages on
# Linux. Every download is pinned to a version and a SHA-256. An env made for
# this very spec is reused and nothing is fetched.
set -euo pipefail
ROOT="$(CDPATH='' cd "$(dirname "$0")/../.." && pwd)"
C="${JNV_CI_CACHE:-$HOME/.cache/jupynvim-ci}"
MM_VERSION=2.5.0-1
NVIM_VERSION=v0.12.6
TS_PY_VERSION=0.25.0
TS_PY_SHA=4609a3665a620e117acf795ff01b9e965880f81745f287a16336f4ca86cf270c
# node (tests/spec/markdown/mathgrammar_spec.sh) gets an env of its own, and only
# that command reaches the suite's PATH: a tools env's own commands (a fontconfig
# among them) would answer tests/lib/vkitty/fonts.py in place of the system's.
# The stream screens make their GIFs with tests/lib/outputs/make_gif.py (Pillow,
# in the kernel env).
TOOLS="nodejs=26.10.0"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    MM=micromamba-linux-64
    MM_SHA=dd9899873602972ae3b9ec02fc11b2fb1ab51f5eab5eacdf23ef385313f22491
    NV=nvim-linux-x86_64
    NV_SHA=474430d53e6264f6d6dd18db42d6dc9df3a1b56ca9e88a325bbf860e1a811d87 ;;
  Linux-aarch64)
    MM=micromamba-linux-aarch64
    MM_SHA=534dd24fb57a8b72a79b883d69b959d7f1c7958be9918be9ddd907a0ffdfdf0e
    NV=nvim-linux-arm64
    NV_SHA=8f1f64a0bdb97247034038c3823c6cbad5bdf9ecd5751b85494b71c3ee04c815 ;;
  Darwin-arm64)
    MM=micromamba-osx-arm64
    MM_SHA=1fb48de51d18d07b224ea2bf8d6b3b2e3262512affbcb7e8c0e3fe64b46f3e76
    NV=nvim-macos-arm64
    NV_SHA=1dbd148222b051ba6c307c4d17a318ed083df018a4f6a5a0ce46955ffc9ab87b ;;
  *) echo "provision: no pinned tools for $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

# fetch URL SHA FILE: download, then refuse anything but the pinned bytes
fetch() {
  curl -fsSL --retry 5 --retry-all-errors -o "$3" "$1"
  [ "$(sha256 "$3")" = "$2" ] || { echo "provision: $1 is not the pinned file" >&2; exit 1; }
}

# Linux system packages: tests/lib/vkitty draws with fontconfig's DejaVu Sans
# Mono, Noto Sans CJK SC and Noto Color Emoji (macOS has its own fonts).
# tests/spec/remote/deploy_real_ssh_spec.sh runs a real sshd and the release
# signing specs a real ssh-keygen (macOS has its own). The isolation spec puts a
# recording lsof in front of the real one (macOS reads open files through it,
# Linux through /proc, and a Linux run has it too, so that wrapper finds it;
# macOS has /usr/sbin/lsof).
LINUX_PACKAGES="fontconfig fonts-dejavu-core fonts-noto-cjk fonts-noto-color-emoji openssh-client openssh-server lsof"
if [ "$(uname -s)" = Linux ]; then
  # shellcheck disable=SC2086
  if ! dpkg -s $LINUX_PACKAGES >/dev/null 2>&1; then
    sudo apt-get update -qq
    # shellcheck disable=SC2086
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends $LINUX_PACKAGES
  fi
fi

mkdir -p "$C"
stamp="$(cat "$ROOT/tests/ci/environment.yml" "$ROOT/tests/ci/provision.sh" | { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; } | cut -d' ' -f1)"
if [ "$(cat "$C/ready" 2>/dev/null || true)" = "$stamp" ]; then
  echo "provision: kernel env reused ($stamp), nothing downloaded"
else
  echo "provision: making the kernel env ($stamp)"
  rm -rf "$C/env" "$C/tools" "$C/tools-bin" "$C/nvim" "$C/site" "$C/micromamba" "$C/ready"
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

  fetch "https://github.com/tree-sitter/tree-sitter-python/archive/refs/tags/v$TS_PY_VERSION.tar.gz" "$TS_PY_SHA" "$C/ts.tar.gz"
  mkdir -p "$C/ts" "$C/site/parser" "$C/site/queries/python"
  tar -xzf "$C/ts.tar.gz" --strip-components=1 -C "$C/ts"
  cc -shared -fPIC -O2 -I "$C/ts/src" "$C/ts/src/parser.c" "$C/ts/src/scanner.c" -o "$C/site/parser/python.so"
  cp "$C/ts/queries/highlights.scm" "$C/site/queries/python/highlights.scm"
  rm -rf "$C/ts" "$C/ts.tar.gz"
fi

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
compgen -G "$C/env/conda-meta/tmux-3.5a-*.json" >/dev/null || { echo "provision: the env has no tmux 3.5a" >&2; exit 1; }
node_version="$("$C/tools-bin/node" --version)"
printf 'provision: node %s\n' "$node_version"
# the GIFs of the stream screens: the kernel env's Pillow writes one
"$C/env/bin/python" -I "$ROOT/tests/lib/outputs/make_gif.py" "$C/probe.gif" 8 8 2 8 \
  || { echo "provision: tests/lib/outputs/make_gif.py cannot write a GIF with the kernel env" >&2; exit 1; }
rm -f "$C/probe.gif"
cargo --version
# Marked ready only once it passed, so a broken env is never reused.
printf '%s\n' "$stamp" > "$C/ready"
